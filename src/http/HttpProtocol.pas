unit HttpProtocol;
{ HTTP/1.1 as an IConnectionProtocol: the adapter that lets the reactor stop
  knowing what HTTP is.

  THE POINT OF THIS UNIT is that it is the only place where "bytes" become
  "a request". Everything below it (`src/server`) hands over a buffer and gets
  back an action; everything above it (`src/http`'s parser and response) never
  learns a descriptor exists.

  It is also the honest test of the seam. If this adapter needs to reach into
  the reactor, or the seam needs a method added for HTTP specifically, then
  `IConnectionProtocol` was drawn wrong and it is better to find that here -
  with one implementation - than after a WebSocket depends on it.

  WHAT IT DOES NOT DO YET, stated rather than hidden: streaming bodies
  (`bmStreaming`) need the reactor's pull-on-writable loop, because a producer
  is asked for a chunk when the socket can take one. The seam can express that
  (TakeOutput returns empty until data is ready), but this adapter does not
  implement the pull. A handler that chooses streaming gets an explicit 501
  rather than a truncated response - failing loudly is the whole point. }

{$mode delphi}{$H+}

interface

uses
  { NetWebSocketFrame for TWsRole: a unit does NOT re-export the identifiers of
    the units it uses, so wrServer has to come in explicitly. }
  SysUtils, SupportSlice, SupportArena, NetProtocol, NetWebSocketFrame,
  NetWebSocket, HttpTypes, HttpParser, HttpResponse, HttpWebSocketUpgrade;

type
  { Produces a response for a parsed request. Same shape as the reactor's
    TResponseHandler, but declared HERE because `src/http` may not use
    `src/server` - and the reactor adapts to this, not the other way round. }
  THttpProtocolHandler = function(const ARequest: TRequest;
    var AResponse: TResponse): Boolean of object;

  { Called with a freshly created WebSocket protocol so the application can
    attach its message and close handlers.

    WHY A HOOK AND NOT A PARAMETER. The protocol is built inside TakeUpgrade,
    which the reactor calls - not the application - so there is nowhere to pass
    handlers in. Without this, TakeUpgrade produced a protocol that answered
    pings and nothing else: correct, useless, and it is why the acceptance tests
    used ping/pong instead of a message.

    The connection has ALREADY been upgraded when this runs, so a handler here
    cannot refuse - the decision was made by the 101 the application returned.
    That separation is deliberate: policy at the handler, wiring here. }
  TWebSocketReady = procedure(AProto: TWebSocketProtocol) of object;

  THttpProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FLimits: TParseLimits;
    FHandler: THttpProtocolHandler;
    FOnWebSocket: TWebSocketReady;
    { Bytes received but not yet consumed. A request may arrive split across
      any number of reads, and pipelined requests mean the buffer can hold more
      than one. }
    FInput: AnsiString;
    FOutput: AnsiString;
    FOutputPending: Boolean;
    FArena: TArena;
    FHeaders: array[0..63] of THeader;
    { A SEPARATE array for the response's headers, and the separation is a bug
      fix rather than tidiness.

      These used to be one array: the request was parsed into FHeaders and then
      FResponse.Init(@FHeaders[0], ...) REUSED it, so the first SetHeader on the
      response wrote over the request's first header. A handler that read the
      request's headers after touching the response saw corrupted data - which is
      exactly how the WebSocket upgrade failed with "Connection header does not
      include Upgrade" against a request that plainly carried it.

      The tell was that the same check passed in a unit test and failed through
      the adapter, because the unit test never set a response header first. }
    FRespHeaders: array[0..63] of THeader;
    FResponse: TResponse;
    FClosed: Boolean;
    FLongLived: Boolean;
    FRequestsServed: Integer;
    { Set when the response was a 101 produced from a valid WebSocket upgrade.
      TakeUpgrade reads it; nothing else does. }
    FUpgradeReady: Boolean;
    procedure BuildErrorResponse(AStatus: Word; const ABody: string;
      AKeepAlive: Boolean);
    { Serialise whatever the response describes into FOutput. Returns False
      when the response uses a mode this adapter cannot express. }
    function Serialise: Boolean;
  public
    constructor Create(const ALimits: TParseLimits; const AHandler: THttpProtocolHandler);
    destructor Destroy; override;
    { Requests answered. Exposed so a test - and a metric - can see progress
      without reaching into private state. }
    property RequestsServed: Integer read FRequestsServed;
    { Attach application handlers to a WebSocket created by an upgrade. Nil is
      legal: the connection still works for ping/pong and close. }
    property OnWebSocket: TWebSocketReady read FOnWebSocket write FOnWebSocket;
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

implementation

constructor THttpProtocol.Create(const ALimits: TParseLimits;
  const AHandler: THttpProtocolHandler);
begin
  inherited Create;
  FLimits := ALimits;
  FHandler := AHandler;
  FOnWebSocket := nil;
  FInput := '';
  FOutput := '';
  FOutputPending := False;
  FClosed := False;
  FLongLived := False;
  FRequestsServed := 0;
  { The arena is this connection's own. It is reset per request, never grown,
    and freed with the connection - the same policy the reactor uses, because
    the response holds SLICES into it rather than copies. }
  FArena.Init(64 * 1024);
end;

destructor THttpProtocol.Destroy;
begin
  FResponse.ReleaseBody;
  FArena.Done;
  inherited Destroy;
end;

procedure THttpProtocol.BuildErrorResponse(AStatus: Word; const ABody: string;
  AKeepAlive: Boolean);
begin
  FArena.Reset;
  FResponse.ReleaseBody;
  FResponse.Init(@FHeaders[0], Length(FHeaders), @FArena, AStatus);
  if AKeepAlive then
    FResponse.SetHeader('Connection', 'keep-alive')
  else
    FResponse.SetHeader('Connection', 'close');
  FResponse.SetHeader('Content-Type', 'text/plain');
  FResponse.SetBodyText(ABody);
end;

function THttpProtocol.Serialise: Boolean;
var
  HeadLen, Total: PtrUInt;
  HeadBuf: array[0..4095] of Byte;
begin
  Result := False;
  if FResponse.Mode = bmStreaming then
  begin
    { Not implemented here, and deliberately NOT degraded into a truncated
      body. A caller that asked to stream gets a clear refusal. }
    Exit;
  end;
  HeadLen := FResponse.WriteHead(@HeadBuf[0], SizeOf(HeadBuf));
  if HeadLen = 0 then
    Exit;
  Total := HeadLen + FResponse.Body.Len;
  SetLength(FOutput, Total);
  if HeadLen > 0 then
    Move(HeadBuf[0], FOutput[1], HeadLen);
  if FResponse.Body.Len > 0 then
    Move(FResponse.Body.P^, FOutput[HeadLen + 1], FResponse.Body.Len);
  FOutputPending := True;
  Result := True;
end;

function THttpProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Res: TParseResult;
  Req: TRequest;
  OldLen: Integer;
  Buf: TSlice;
  KeepAlive: Boolean;
  Ok: Boolean;
begin
  Result := paContinue;
  if FClosed then
    Exit(paClose);

  { Output must be flushed before another request is interpreted, or two
    responses would interleave in one buffer. }
  if FOutputPending then
    Exit(paRespond);

  if AIncoming.Len > 0 then
  begin
    OldLen := Length(FInput);
    SetLength(FInput, OldLen + AIncoming.Len);
    Move(AIncoming.P^, FInput[OldLen + 1], AIncoming.Len);
  end;

  if FInput = '' then
    Exit(paContinue);

  Buf := SliceOf(PAnsiChar(FInput), PtrUInt(Length(FInput)));
  Res := ParseRequest(Buf, FLimits, @FHeaders[0], Length(FHeaders), Req);

  case Res.Outcome of
    poIncomplete:
      Exit(paContinue);
    poRejected:
      begin
        { A rejected request is answered, not dropped: the client deserves to
          know why, and the reactor should not have to guess. }
        BuildErrorResponse(Res.Status, ReasonPhrase(Res.Status) + #10, False);
        if not Serialise then
          BuildErrorResponse(Status500InternalServerError,
            'Internal Server Error' + #10, False);
        if not Serialise then
          Exit(paClose);
        Delete(FInput, 1, Res.Consumed);
        Inc(FRequestsServed);
        Exit(paClose);
      end;
    poAccepted:
      ;   { fall through }
  end;

  KeepAlive := Req.KeepAlive;
  FArena.Reset;
  FResponse.ReleaseBody;
  FResponse.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, Status200OK);
  if KeepAlive then
    FResponse.SetHeader('Connection', 'keep-alive')
  else
    FResponse.SetHeader('Connection', 'close');

  { THE UPGRADE DECISION, made only when the application actually answered 101.

    The handler owns the POLICY - a route decides a WebSocket is wanted - and this
    adapter owns the MECHANICS. A 101 is honoured only if the request was a genuine
    RFC 6455 upgrade, so an app returning 101 by accident cannot silently switch a
    connection into a framing mode nobody asked for. }
  FUpgradeReady := False;
  Ok := False;
  if Assigned(FHandler) then
    Ok := FHandler(Req, FResponse);

  if Ok and (FResponse.Status = 101) then
  begin
    if WsCheckUpgrade(Req).Ok then
      FUpgradeReady := True
    else
    begin
      { A 101 that is not a valid upgrade is an application bug. Answer it plainly
        rather than leaving a client waiting for frames that never come. }
      BuildErrorResponse(Status400BadRequest,
        'Upgrade requested but the handshake was not valid' + #10, False);
      Delete(FInput, 1, Res.Consumed);
      Inc(FRequestsServed);
      Exit(paClose);
    end;
  end;

  if not Ok then
  begin
    BuildErrorResponse(Status500InternalServerError,
      'Internal Server Error' + #10, KeepAlive);
  end
  else if FResponse.Mode = bmStreaming then
  begin
    { The adapter cannot pull a producer here; say so rather than emit a
      Content-Length that will never be met. }
    BuildErrorResponse(Status501NotImplemented,
      'Streaming bodies are not supported by this adapter yet' + #10, KeepAlive);
  end;

  if not Serialise then
  begin
    BuildErrorResponse(Status500InternalServerError,
      'Internal Server Error' + #10, KeepAlive);
    if not Serialise then
      Exit(paClose);
  end;

  { Consume exactly what this request used; the rest may be a pipelined
    request and must survive. }
  Delete(FInput, 1, Res.Consumed);
  Inc(FRequestsServed);

  { paUpgrade, NOT paRespond. The reactor acts on the action, not on the status:
    paRespond would flush the 101 and keep reading HTTP, so the very next bytes
    from the peer - the first WebSocket frames - would be fed to the HTTP parser
    and rejected as a malformed request. Only paUpgrade makes the reactor ask
    TakeUpgrade for the replacement protocol. }
  if FUpgradeReady then
    Result := paUpgrade
  else if KeepAlive then
    Result := paRespond
  else
    Result := paClose;
end;

function THttpProtocol.TakeOutput: TSlice;
begin
  if FOutputPending then
  begin
    Result := SliceOf(PAnsiChar(FOutput), PtrUInt(Length(FOutput)));
    FOutputPending := False;
  end
  else
    Result := SliceEmpty;
end;

procedure THttpProtocol.OnClosed;
begin
  FClosed := True;
end;

function THttpProtocol.TakeUpgrade: IConnectionProtocol;
var
  Ws: TWebSocketProtocol;
begin
  { A protocol ONLY when this connection's last response was a valid 101 upgrade.
    Nil otherwise - the honest answer for an ordinary request, which is what
    HttpNeverUpgrades asserts. }
  if not FUpgradeReady then
    Exit(nil);
  FUpgradeReady := False;

  { THE MOMENT THE SEAM EARNS ITS KEEP: a live connection, with its descriptor,
    buffers and arena, changes protocol without the reactor doing anything
    special. ServerHttpReactor is untouched by this feature. }
  { Create the OBJECT first, then assign it to the interface result. A cast from
    IConnectionProtocol back to the class is rejected - "types are not related" -
    because an interface has no static relationship to its implementor. Keeping a
    typed local is both legal and clearer than casting. }
  Ws := TWebSocketProtocol.Create(wrServer);
  if Assigned(FOnWebSocket) then
    FOnWebSocket(Ws);
  Result := Ws;
end;

function THttpProtocol.IsLongLived: Boolean;
begin
  Result := FLongLived;
end;

end.
