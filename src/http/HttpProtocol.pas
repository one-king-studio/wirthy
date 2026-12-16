unit HttpProtocol;
{ HTTP/1.1 as an IConnectionProtocol: the adapter that lets the reactor stop
  knowing what HTTP is.

  THE POINT OF THIS UNIT is that it is the only place where "bytes" become
  "a request". Everything below it (`src/server`) hands over a buffer and gets
  back an action; everything above it (`src/http`'s parser and response) never
  learns a descriptor exists.

  PHASE 2 (docs/features/Http_As_Protocol/): the DISPATCH CASCADE moved in here.
  The built-in path used to be the only one with a router, middleware, a request
  lifecycle and request scopes - `THttpDispatcher` owned all of it and this
  adapter answered from a bare handler. Now this unit OWNS a `THttpDispatcher`
  and a `TRequestState`, so a routed route, a middleware link, a lifecycle
  observer and a streamed body all behave on the protocol path exactly as they
  did on the built-in one.

  SERIALISATION IS STILL THE ONE SERIALISER. `HttpRespond.BuildResponseFromTo`
  writes through a `TResponseSink`; the sink here APPENDS to FOutput rather than
  writing into a connection's write buffer, which is the whole reason the sink
  exists. There is no second head format in this unit any more - the old
  `Serialise` (and its deliberate 501 for `bmStreaming`) is gone.

  STREAMING. A producer response's head is serialised first; subsequent
  `TakeOutput` calls pull one bounded chunk per flush and frame it (chunked when
  the response is `bmStreaming`). A producer that reports `bsNotReady` has
  nowhere to park: the seam has no wake path, so the connection simply waits for
  the next readable event. Stated rather than hidden.

  THE THREE HOOKS ARE NOT HERE. `Offload`, `Outbound` and `FileHook` are reactor
  machinery (a work pool, `FCore.SubmitOutbound`, sendfile in the write path) and
  `TProtocolAction` has no value that means "park me; something will wake me".
  They stay in the reactor until the seam grows one. }

{$mode delphi}{$H+}

interface

uses
  { NetWebSocketFrame for TWsRole: a unit does NOT re-export the identifiers of
    the units it uses, so wrServer has to come in explicitly. }
  SysUtils, Slice, NetProtocol, NetWebSocketFrame,
  NetWebSocket, HttpTypes, HttpParser, HttpResponse, HttpWebSocketUpgrade,
  HttpContext, HttpRespond, HttpDispatch, HttpRequestState, HttpLifecycle;

type
  { Produces a response for a parsed request. Same shape as the reactor's
    TResponseHandler, but declared HERE because `src/http` may not use
    `src/server` - and the reactor adapts to this, not the other way round.

    AN ALIAS NOW, not a separate declaration. The two were always structurally
    identical, and FPC treats two distinct procedural type declarations as
    incompatible even when their signatures match - so the protocol could not
    hand its handler to the dispatcher's ResponseHandler without an adapter for
    no benefit. The alias keeps every existing caller (tests use this type
    implicitly through their own methods) working. }
  THttpProtocolHandler = TResponseHandler;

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
    FDispatcher: THttpDispatcher;
    { ONE slot: a protocol is one connection, and the slot index only exists to
      key the lifecycle and the request scope. }
    FRequestState: TRequestState;
    FOnWebSocket: TWebSocketReady;
    { Bytes received but not yet consumed. A request may arrive split across
      any number of reads, and pipelined requests mean the buffer can hold more
      than one. }
    FInput: AnsiString;
    { The response bytes, accumulated by the sink and drained by TakeOutput. }
    FOutput: AnsiString;
    FOutLen: PtrUInt;
    { Where the current Reserve block starts, so Commit can set an ABSOLUTE
      length after appending to what was already there. }
    FOutBase: PtrUInt;
    FSink: TResponseSink;
    FHeaders: array[0..63] of THeader;
    FClosed: Boolean;
    FLongLived: Boolean;
    FRequestsServed: Integer;
    { Set when the response was a 101 produced from a valid WebSocket upgrade.
      TakeUpgrade reads it; nothing else does. }
    FUpgradeReady: Boolean;
    { The streaming disposition, bound from the dispatcher's StreamSink hook -
      the same way the reactor keeps its per-slot arrays. }
    FStreamBody: Boolean;
    FStreamDone: Boolean;
    FStreamMode: TBodyMode;
    FStreamProducer: TBodyProduce;
    procedure SinkReserveBlock(ANeed: PtrUInt; out ADest: PByte);
    procedure SinkCommitBlock(AUsed: PtrUInt);
    function AppendBytes(const AData: PByte; ALen: PtrUInt): Boolean;
    function BuildErrorResponse(AStatus: Word; const ABody: string;
      AKeepAlive: Boolean): Boolean;
    { The dispatcher's StreamSink: called synchronously during Run with a
      producer response's mode and producer. }
    procedure StoreStream(ASlot: Integer; AMode: TBodyMode;
      AProducer: TBodyProduce);
    { Pull one bounded chunk of a streaming body into FOutput. Returns True when
      bytes were queued. }
    function PullChunk: Boolean;
    function GetObserver: TStageObserver;
    procedure SetObserver(AValue: TStageObserver);
  public
    constructor Create(const ALimits: TParseLimits; const AHandler: THttpProtocolHandler);
    destructor Destroy; override;
    { Requests answered. Exposed so a test - and a metric - can see progress
      without reaching into private state. }
    property RequestsServed: Integer read FRequestsServed;
    { Attach application handlers to a WebSocket created by an upgrade. Nil is
      legal: the connection still works for ping/pong and close. }
    property OnWebSocket: TWebSocketReady read FOnWebSocket write FOnWebSocket;
    { The dispatch cascade. Read-only property on purpose: the dispatcher is
      where the route table, the middleware chain and the context handler are set
      before the first byte arrives, and the reactor wires them there. }
    property Dispatcher: THttpDispatcher read FDispatcher;
    { Optional lifecycle observer. Nil (the default) creates no lifecycle at
      all - observability is never a precondition for serving a request.
      Read through methods, not a nested field: FPC's property specifier accepts
      a field of THIS object, and FRequestState.Observer is a field of another
      one ("Record or object type expected"). }
    property Observer: TStageObserver read GetObserver write SetObserver;
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

implementation

{ ---- the appending sink ----------------------------------------------------

  A PLAIN function, because the sink holds plain function pointers - an
  `of object` method reference would carry an interface reference on the
  per-response path. The context is the protocol object itself: it outlives the
  sink, and the sink is caller-owned exactly as TResponseSink demands. }

function ProtoSinkReserve(AContext: Pointer; ANeed: PtrUInt): PByte;
var
  Dest: PByte;
begin
  THttpProtocol(AContext).SinkReserveBlock(ANeed, Dest);
  Result := Dest;
end;

procedure ProtoSinkCommit(AContext: Pointer; AUsed: PtrUInt);
begin
  THttpProtocol(AContext).SinkCommitBlock(AUsed);
end;

constructor THttpProtocol.Create(const ALimits: TParseLimits;
  const AHandler: THttpProtocolHandler);
begin
  inherited Create;
  FLimits := ALimits;
  FOnWebSocket := nil;
  FInput := '';
  FOutput := '';
  FOutLen := 0;
  FOutBase := 0;
  FClosed := False;
  FLongLived := False;
  FRequestsServed := 0;
  FUpgradeReady := False;
  FStreamBody := False;
  FStreamDone := False;
  FStreamMode := bmEmpty;
  FStreamProducer := nil;
  { No container: the protocol layer never names one (docs/features/
    Http_As_Protocol: DI stays optional). TRequestState returns a nil scope and
    the whole path works without DI. }
  FRequestState := TRequestState.Create(1);
  FDispatcher := THttpDispatcher.Create(nil, FRequestState);
  FDispatcher.ResponseHandler := AHandler;
  FDispatcher.StreamSink := StoreStream;
  FSink.Context := Pointer(Self);
  FSink.Reserve := @ProtoSinkReserve;
  FSink.Commit := @ProtoSinkCommit;
end;

destructor THttpProtocol.Destroy;
begin
  FRequestState.Free;
  FDispatcher.Free;
  inherited Destroy;
end;

function THttpProtocol.GetObserver: TStageObserver;
begin
  Result := FRequestState.Observer;
end;

procedure THttpProtocol.SetObserver(AValue: TStageObserver);
begin
  { MUST be set before the first request: a lifecycle created without an
    observer is never created at all (TRequestState.EnsureLifecycle returns nil
    when there is no observer). }
  FRequestState.Observer := AValue;
end;

procedure THttpProtocol.SinkReserveBlock(ANeed: PtrUInt; out ADest: PByte);
var
  Total: PtrUInt;
begin
  { APPEND, never overwrite: the head is written first and each streamed chunk
    follows it, so one sink and one buffer serve the whole response. }
  FOutBase := FOutLen;
  Total := FOutLen + ANeed;
  if PtrUInt(Length(FOutput)) < Total then
    SetLength(FOutput, Total);
  ADest := @FOutput[FOutBase + 1];
end;

procedure THttpProtocol.SinkCommitBlock(AUsed: PtrUInt);
begin
  { AUsed is the size of the reserved block, so the length is absolute. }
  FOutLen := FOutBase + AUsed;
end;

function THttpProtocol.AppendBytes(const AData: PByte; ALen: PtrUInt): Boolean;
var
  Dest: PByte;
begin
  Result := True;
  if ALen = 0 then
    Exit;
  SinkReserveBlock(ALen, Dest);
  if Dest = nil then
    Exit(False);
  Move(AData^, Dest^, ALen);
  SinkCommitBlock(ALen);
end;

function THttpProtocol.BuildErrorResponse(AStatus: Word; const ABody: string;
  AKeepAlive: Boolean): Boolean;
var
  CloseAfter: Boolean;
begin
  { Through the ONE serialiser, so an error response cannot drift from the
    format a handler's response gets. }
  Result := HttpRespond.BuildResponseTo(FSink, AStatus, ABody, AKeepAlive,
    CloseAfter);
end;

procedure THttpProtocol.StoreStream(ASlot: Integer; AMode: TBodyMode;
  AProducer: TBodyProduce);
begin
  { Called synchronously from inside Run. The per-connection stream state is
    this protocol's, exactly as it used to be the reactor's per-slot arrays. }
  FStreamMode := AMode;
  FStreamProducer := AProducer;
  FStreamBody := True;
  FStreamDone := False;
end;

function THttpProtocol.PullChunk: Boolean;
var
  Chunk: array[0..16383] of Byte;
  Wire: array[0..16415] of Byte;
  Produced: Integer;
  State: TBodyState;
  WireLen: PtrUInt;
begin
  Result := False;
  if (not FStreamBody) or FStreamDone or (not Assigned(FStreamProducer)) then
    Exit;

  Produced := 0;
  State := FStreamProducer(@Chunk[0], SizeOf(Chunk), Produced);

  case State of
    bsNotReady:
      { NOTHING TO SEND YET, and no wake path on this seam: the connection
        returns to read interest and the next readable event tries again. The
        built-in path parked with FCore.Unwatch and relied on the bridge; a
        protocol has no such hook yet. Stated in the unit header. }
      Exit;
    bsError:
      begin
        { The producer failed mid-body. There is no way to un-send the
          Content-Length or the chunk stream already promised, so the body ends
          here and the connection is closed rather than left waiting. }
        FStreamDone := True;
        Exit;
      end;
    bsMore, bsDone:
      ;
  end;

  if Produced > 0 then
  begin
    if FStreamMode = bmStreaming then
    begin
      WireLen := EncodeChunkWire(@Wire[0], SizeOf(Wire), @Chunk[0],
        PtrUInt(Produced));
      if WireLen = 0 then
        Exit;   { the chunk cannot be framed at this size; drop it }
      if not AppendBytes(@Wire[0], WireLen) then
        Exit;
    end
    else
    begin
      if not AppendBytes(@Chunk[0], PtrUInt(Produced)) then
        Exit;
    end;
    Result := True;
  end;

  if State = bsDone then
  begin
    FStreamDone := True;
    if FStreamMode = bmStreaming then
    begin
      WireLen := EncodeLastChunkWire(@Wire[0], SizeOf(Wire));
      if (WireLen > 0) and AppendBytes(@Wire[0], WireLen) then
        Result := True;
    end;
  end;
end;

function THttpProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Res: TParseResult;
  Req: TRequest;
  OldLen: Integer;
  Buf: TSlice;
  KeepAlive: Boolean;
  Ok: Boolean;
  Ctx: TRequestContext;
  Check: TWsUpgradeCheck;
begin
  Result := paContinue;
  if FClosed then
    Exit(paClose);

  { Output must be flushed before another request is interpreted, or two
    responses would interleave in one buffer. }
  if FOutLen > 0 then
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
        if not BuildErrorResponse(Res.Status, ReasonPhrase(Res.Status) + #10,
          False) then
          Exit(paClose);
        Delete(FInput, 1, Res.Consumed);
        Inc(FRequestsServed);
        Exit(paClose);
      end;
    poAccepted:
      ;   { fall through }
  end;

  KeepAlive := Req.KeepAlive;

  { A protocol with no handler at all cannot answer: say so rather than calling
    a nil method reference. The dispatcher would reach its string-handler branch
    and fault, which is a crash where a 500 belongs. StringHandler is the last
    branch in the cascade, so testing all four is the complete "nothing to run".
    The dispatcher owns the response arena and resets it itself. }
  if (FDispatcher.Router = nil) and (not Assigned(FDispatcher.ResponseHandler)) and
     (not Assigned(FDispatcher.ContextHandler)) and
     (not Assigned(FDispatcher.StringHandler)) then
  begin
    BuildErrorResponse(Status500InternalServerError,
      'Internal Server Error' + #10, KeepAlive);
    Delete(FInput, 1, Res.Consumed);
    Inc(FRequestsServed);
    if KeepAlive then
      Exit(paRespond)
    else
      Exit(paClose);
  end;

  { THE LIFECYCLE, per request and per slot 0. Created before dispatch so a
    middleware observer sees rsReceived; finished after it, so rsCompleted fires
    exactly once on every path - including the failure one below. }
  FRequestState.EnsureLifecycle(0);
  FRequestState.EnsureScope(0);
  FRequestState.AdvanceStage(0, rsReceived);
  FRequestState.AdvanceStage(0, rsHandling);

  FStreamBody := False;
  FStreamDone := False;
  FStreamMode := bmEmpty;
  FStreamProducer := nil;

  Ctx := Default(TRequestContext);
  Ok := False;
  { THE ERROR BOUNDARY. A handler that raises is this connection's problem, not
    the process's: the frame is abandoned and the connection closes. Not a 500 -
    the response may be half-built, and a partial response that lies about its
    Content-Length is worse than a closed socket. }
  try
    Ok := FDispatcher.Run(0, FSink, nil, Req, KeepAlive, Ctx);
  except
    on E: Exception do
      Ok := False;
  end;

  FRequestState.AdvanceStage(0, rsResponded);
  FRequestState.FinishLifecycle(0);
  FRequestState.FinishScope(0);

  { THE UPGRADE DECISION, made only when the application actually answered 101 -
    and BEFORE the request bytes are consumed.

    THE ORDER IS LOAD-BEARING. Req's headers are SLICES into FInput, so the
    Delete below moves the bytes out from under them. Deciding after the Delete
    read garbage and every WebSocket handshake was refused: measured as two
    failing upgrade tests, not as a theory.

    The handler owns the POLICY - a route decides a WebSocket is wanted - and this
    adapter owns the MECHANICS. A 101 is honoured only if the request was a genuine
    RFC 6455 upgrade, so an app returning 101 by accident cannot silently switch a
    connection into a framing mode nobody asked for. }
  FUpgradeReady := False;
  if FDispatcher.LastStatus = 101 then
  begin
    Check := WsCheckUpgrade(Req);
    if Check.Ok then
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

  { Consume exactly what this request used; the rest may be a pipelined
    request and must survive. }
  Delete(FInput, 1, Res.Consumed);
  Inc(FRequestsServed);
  if not Ok then
    Exit(paClose);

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
  if FOutLen = 0 then
  begin
    { The head has been flushed. A streaming body is pulled ONE bounded chunk
      per call, which is exactly one flush cycle: the reactor asks again once
      the previous bytes are on the socket. }
    if FStreamBody and FStreamDone then
      Exit(SliceEmpty);
    if not (FStreamBody and not FStreamDone) then
      Exit(SliceEmpty);
    if not PullChunk then
      Exit(SliceEmpty);
  end;
  Result := SliceOf(PAnsiChar(FOutput), FOutLen);
  { The buffer keeps its capacity for the next response; only the LENGTH is
    cleared, and the slice the caller took stays valid until the next write. }
  FOutLen := 0;
end;

procedure THttpProtocol.OnClosed;
begin
  { The connection is going, possibly mid-request: finish the lifecycle so
    rsCompleted is never missed, and drop the producer. }
  FRequestState.FinishLifecycle(0);
  FRequestState.FinishScope(0);
  FStreamBody := False;
  FStreamProducer := nil;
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
