program jsonrpc_server;
{$mode delphi}{$H+}
{ A SERVER WITH NO ROUTER — one handler, and a firewall that works without one.

  WHY THIS EXAMPLE EXISTS. The firewall is a PLUGGABLE module, and so is the
  router. An application that serves a single JSON-RPC endpoint has no use for a
  route table: every POST answers the same way, and the path decides nothing.
  So this server assigns NO `Router` at all and hands the reactor one context
  handler.

  WHAT IT SHOWS, which no unit test can: the assembled shape.

    - no router  ->  every request reaches the ONE handler
    - --firewall ->  the gate runs OUTERMOST, with no router in the picture
    - a `route` rule is REFUSED (there is no router to name a pattern), while a
      path rule, a peer rule and a gate all work

  USAGE: jsonrpc_server [--port N] [--firewall DIR]

    --firewall DIR   arm the gate over the IStorage root DIR (rules at
                     DIR/firewall/rules/<id>.rule). Omit it and no firewall is
                     built: that IS the pluggable case, and the default. }

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, BaseUnix,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json,
  Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpContext, Wirthy.HttpMiddleware,
  Wirthy.HttpFirewall, Wirthy.Storage, Wirthy.CacheStore,
  Wirthy.ServerHttpReactor;

type
  TJsonRpc = class
  private
    FFirewall: TFirewall;
    FChain: TMiddlewareChain;
    FRate: IFirewallRateCounter;
  public
    constructor Create(const ARulesDir: string);
    destructor Destroy; override;
    { THE ONE HANDLER. No route table: the path is ignored, the body is the
      request. }
    function Handle(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext): Boolean;
    { The TRequestHandler shape — what the reactor's CONSTRUCTOR requires (it
      has no response to hand over yet). Delegates to Handle, so there is one
      implementation: assign Handle as the ContextHandler and this as the
      constructor argument. }
    function Simple(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    { THE PER-TURN HOOK the firewall's version poll runs on. }
    procedure OnTurn;
    property Firewall: TFirewall read FFirewall;
    property Chain: TMiddlewareChain read FChain;
  end;

constructor TJsonRpc.Create(const ARulesDir: string);
var
  Root: TStorageRoot;
  Store: IStorage;
  Rate: TFirewallCacheRateCounter;
begin
  inherited Create;
  FFirewall := nil;
  FChain := nil;
  FRate := nil;
  if ARulesDir = '' then
    Exit;                     { NO FIREWALL: the pluggable default }
  Root := Default(TStorageRoot);
  Root.Path := ARulesDir;
  Store := LocalStorage(Root);
  Rate := TFirewallCacheRateCounter.Create;
  FRate := Rate;
  { NO ROUTER LOOKUP: the firewall has no router dependency (the router is an
    optional module), and this server keeps no route table — so a route rule
    is refused rather than left inert. }
  FFirewall := TFirewall.Create(Store, FRate);
  FChain := TMiddlewareChain.Create;
  FChain.Add(FFirewall.AsMiddleware);   { outermost, so the gate runs first }
end;

destructor TJsonRpc.Destroy;
begin
  FFirewall.Free;
  FChain.Free;
  FRate := nil;
  inherited Destroy;
end;

function TJsonRpc.Simple(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
var
  Resp: TResponse;
  Headers: array[0..15] of THeader;
  Arena: TArena;
begin
  AStatus := 500;
  ABody := '{"error":"unhandled"}' + #10;
  Arena.Init(64 * 1024);
  Resp.Init(@Headers[0], Length(Headers), @Arena, 200);
  try
    if Handle(ARequest, Resp, Default(TRequestContext)) then
    begin
      AStatus := Resp.Status;
      ABody := SliceText(Resp.Body);
    end;
  finally
    Resp.ReleaseBody;
    Arena.Done;
  end;
  Result := True;
end;

procedure TJsonRpc.OnTurn;
begin
  if FFirewall <> nil then
    FFirewall.OnTurn;
end;

function TJsonRpc.Handle(const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext): Boolean;
var
  Arena: TArena;
  Val, Reply: TSerializable;
  Consumed: PtrUInt;
  Err: TJsonError;
  Buf: array[0..1023] of Byte;
  Written: PtrUInt;
  Body: string;
begin
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'application/json');

  if ARequest.Body.Len = 0 then
  begin
    AResponse.Status := 400;
    AResponse.SetBodyText('{"error":"empty body"}');
    Exit(True);
  end;

  { A PER-REQUEST ARENA, local and freed here: the decode owns everything it
    allocates. SetBodyText COPIES the encoded bytes into the response's own
    arena, so freeing this one on the way out is safe. }
  Arena.Init(64 * 1024);
  try
    if JsonDecode(ARequest.Body, @Arena, DefaultJsonLimits, Val, Consumed, Err)
      <> jrComplete then
    begin
      AResponse.Status := 400;
      AResponse.SetBodyText('{"error":"invalid json"}');
      Exit(True);
    end;

    { ECHO THE BYTE COUNT BACK, through our own encoder — enough to prove the
      body was read and the reply is built, without a dispatch table this
      example has no use for. }
    Reply := ValueAggregate(vkMap);
    ValueAppend(@Arena, Reply, ValueString(@Arena, 'result'));
    ValueAppend(@Arena, Reply, ValueInt64(Integer(ARequest.Body.Len)));

    if not JsonEncode(TJsonValue(Reply), @Buf[0], SizeOf(Buf), Written, Err) then
    begin
      AResponse.Status := 500;
      AResponse.SetBodyText('{"error":"encode failed"}');
      Exit(True);
    end;
    SetLength(Body, Written);
    if Written > 0 then
      Move(Buf[0], Body[1], Written);
    AResponse.SetBodyText(Body);
    Result := True;
  finally
    Arena.Done;
  end;
end;

var
  App: TJsonRpc;
  Reactor: TReactor;
  Port: Integer;
  RulesDir: string;
  I: Integer;
  Arg: string;

begin
  Port := 8099;
  RulesDir := '';
  I := 1;
  while I <= ParamCount do
  begin
    Arg := ParamStr(I);
    if (Arg = '--port') and (I < ParamCount) then
    begin
      Inc(I);
      Port := StrToIntDef(ParamStr(I), 8099);
    end
    else if (Arg = '--firewall') and (I < ParamCount) then
    begin
      Inc(I);
      RulesDir := ParamStr(I);
    end;
    Inc(I);
  end;

  App := TJsonRpc.Create(RulesDir);
  { NO ROUTER ASSIGNED — the whole point of the example. }
  Reactor := TReactor.Create(Port, App.Simple);
  Reactor.ContextHandler := App.Handle;
  Reactor.Middleware := App.Chain;
  Reactor.OnTurn := App.OnTurn;
  if not Reactor.Listen then
  begin
    WriteLn(StdErr, 'could not listen on port ', Port);
    Halt(1);
  end;
  WriteLn('jsonrpc-server listening on port ', Reactor.BoundPort, ' (no router)');
  Flush(Output);
  Reactor.Run;
  Reactor.Free;
  App.Free;
end.
