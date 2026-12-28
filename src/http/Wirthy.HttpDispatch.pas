unit Wirthy.HttpDispatch;
{ The HTTP dispatch cascade — extraction step 3.

  WHAT THIS OWNS. The four handler shapes (router, context-, response-, and
  string-handler), the assembled middleware chain, the response scratch (the
  request arena, the header array and the TResponse record), and the parked
  fields TNextLink's signature cannot carry: the slot, the keep-alive decision,
  the connection, its HTTP state and the buffer pool.

  WHY THEY ARE PARKED. TNextLink takes (request, response, context) and nothing
  else. A dispatch needs a slot (to bind the request scope and advance the
  lifecycle), the keep-alive decision (to frame the response with the right
  Connection header), and the connection/HTTP state/pool (to serialise into the
  write buffer). All five are bound for the duration of ONE synchronous dispatch
  on the reactor thread; dispatch does not re-enter.

  WHAT IT DOES NOT OWN. No sockets, no loop, no lifecycle object, no pool. The
  connection, its HTTP state, the pool and the request state arrive as
  parameters, so the cascade is exercisable with no reactor. The error boundary
  stays with the CALLER: an exception raised here propagates, and the reactor
  logs it and counts it — which is where the counter lives.

  STREAMING. A producer response's mode and producer are REPORTED on the
  dispatcher (StreamBody/StreamMode/StreamProducer) after Run, not pushed out
  through a callback.

  WHY REPORTED AND NOT A CALLBACK. One dispatcher now serves EVERY connection
  on the reactor thread, so a callback would have to be re-bound per connection
  before each dispatch and unbound after it - a write to shared state on the hot
  path, and a window in which the wrong connection's sink is installed. The
  values are already fields the dispatcher holds; reading them after Run costs
  nothing and cannot be mis-bound. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpRouter, Wirthy.HttpContext,
  Wirthy.HttpMiddleware, Wirthy.HttpLifecycle, Wirthy.HttpRequestState,
  Wirthy.HttpRespond, Wirthy.NetReactorCore, Wirthy.NetBufferPool;
{ NO ContainerRegistry. The container is a FRAMEWORK component, not runtime: the
  dispatcher never names one - the scope arrives inside ACtx, which is nil when
  no container is wired, and the whole reactor runs without one. The only unit
  in the HTTP layer that names the container is HttpRequestState, which creates
  the optional scope, and HttpContext, which holds it in TRequestContext. }

type
  THttpDispatcher = class
  private
    FRequestState: TRequestState;
    FRouter: TRouter;
    FHandler: TRequestHandler;
    FResponseHandler: TResponseHandler;
    FContextHandler: TContextHandler;
    FMiddleware: TMiddlewareChain;
    FDispatch: TNextLink;
    { THE STREAMING DISPOSITION of the response just serialised - reported, not
      pushed through a callback (see the unit header). Reset at the start of
      Run, so a caller that does not check StreamBody cannot read the previous
      request's producer. }
    FStreamBody: Boolean;
    FStreamMode: TBodyMode;
    FStreamProducer: TBodyProduce;
    { Bound for ONE synchronous dispatch — see the unit header. }
    FLinkSlot: Integer;
    FLinkKeepAlive: Boolean;
    FLinkSink: TResponseSink;
    FLinkHttp: PConnHttp;
    { True once the terminal has serialised the response. A middleware that
      SHORT-CIRCUITS never calls next, so nothing has built the response and the
      dispatcher must — without this a short-circuit produced no bytes at all. }
    FTerminalRan: Boolean;
    { The status of the response just serialised. NEEDED BY THE PROTOCOL: the
      upgrade decision is "the application actually answered 101", and after the
      move the response belongs to the dispatcher, not to the caller. Recorded
      on every branch, including the 405/404 BuildFixed paths, so it describes
      what went on the wire rather than only what a handler chose. }
    FLastStatus: Word;
    { THE RESPONSE ASKED TO BE PARKED. Read after Run, exactly like StreamBody:
      reported rather than pushed through a callback, because one dispatcher
      serves every connection. Reset at the start of Run, so a caller that does
      not check it cannot read the previous request's await. }
    FAwaiting: Boolean;
    { THE CONTENT TYPE THE HANDLER DECLARED BEFORE IT PARKED. A JSON
      cache-aside route sets Content-Type and then Await; the resumed response
      is framed by the ONE serialiser, which without this answered text/plain -
      so the same route answered application/json on a cache HIT and text/plain
      on the parked MISS. The header is read off FResp here, where it is still
      live, and reported alongside Awaiting. }
    FAwaitContentType: string;
    { The response scratch. One arena and one header array serve every connection
      on this thread, like the reactor's own parse scratch. }
    FRespHeaders: array[0..31] of THeader;
    FRequestArena: TArena;
    { The arena is created on FIRST DISPATCH, not in the constructor. A
      dispatcher is now owned per connection by THttpProtocol, and a 64 KiB
      arena per connection would be 640 MiB at 10,000 - for a connection that
      may never send a request. One boolean per dispatcher buys the difference
      between an idle keep-alive socket costing a pointer and costing 64 KiB. }
    FArenaReady: Boolean;
    FResp: TResponse;
    function DispatchAsLink(const AReq: TRequest; var AResp: TResponse;
      const ACtx: TRequestContext): Boolean;
    function DispatchTerminal(ASlot: Integer; const ASink: TResponseSink;
      AHttp: PConnHttp; const AReq: TRequest;
      AKeepAlive: Boolean; const ACtx: TRequestContext): Boolean;
    function SerialiseFResp(ASlot: Integer; const ASink: TResponseSink;
      AHttp: PConnHttp; AKeepAlive: Boolean): Boolean;
    function BuildFixed(ASlot: Integer; const ASink: TResponseSink;
      AHttp: PConnHttp; AStatus: Word; const ABody: string;
      AKeepAlive: Boolean): Boolean;
    { Allocate the arena on first use and reset it. One call so no Reset can
      ever run against an uninitialised arena. }
    procedure ResetArena;
  public
    constructor Create(AHandler: TRequestHandler; ARequestState: TRequestState);
    destructor Destroy; override;

    { Assemble the middleware chain ONCE, after every setting is in place. With
      no middleware FDispatch stays nil and the cascade is a direct call, so the
      default path pays one Assigned test and nothing else. }
    procedure BuildChain;

    { Dispatch one request: reset the response, bind the scope, run the chain
      (or the terminal), serialise the result. Returns False when the handler
      asked for the connection to be closed. MAY RAISE — the caller owns the
      error boundary. }
    function Run(ASlot: Integer; const ASink: TResponseSink; AHttp: PConnHttp;
      const AReq: TRequest; AKeepAlive: Boolean;
      const ACtx: TRequestContext): Boolean;

    property Router: TRouter read FRouter write FRouter;
    property Middleware: TMiddlewareChain read FMiddleware write FMiddleware;
    property ResponseHandler: TResponseHandler read FResponseHandler
      write FResponseHandler;
    property ContextHandler: TContextHandler read FContextHandler
      write FContextHandler;
    { The streaming disposition of the response just serialised: read these
      AFTER Run returns. A producer response sets all three; anything else
      leaves StreamBody False. Reported rather than pushed through a callback,
      because one dispatcher now serves every connection (see the unit header). }
    property StreamBody: Boolean read FStreamBody;
    property StreamMode: TBodyMode read FStreamMode;
    property StreamProducer: TBodyProduce read FStreamProducer;
    { The string-shaped handler, exposed so a caller can tell whether the
      cascade has ANY branch to run before it dispatches into a nil one - and
      writable, because a protocol that owns one dispatcher per connection
      needs to be configured after construction, when the reactor applies its
      settings to a protocol the factory already built. }
    property StringHandler: TRequestHandler read FHandler write FHandler;
    { The status of the last response Run (or a BuildFixed branch) produced.
      Read after Run returns: a protocol asks it whether the application
      answered 101 and therefore wants the connection upgraded. }
    property LastStatus: Word read FLastStatus;
    { THE RESPONSE ASKED TO BE PARKED: a handler set TResponse.Await and has
      not answered. The protocol parks the connection on this and the reactor
      resumes it later through ResolveParked. False for every ordinary
      response. }
    property Awaiting: Boolean read FAwaiting;
    { The Content-Type the handler declared before Await, or '' when it set
      none. Read after Run, like Awaiting. }
    property AwaitContentType: string read FAwaitContentType;
  end;

implementation

constructor THttpDispatcher.Create(AHandler: TRequestHandler;
  ARequestState: TRequestState);
begin
  inherited Create;
  FHandler := AHandler;
  FRequestState := ARequestState;
  { NO ARENA YET - see FArenaReady. The first dispatch allocates it. A
    dispatcher per connection means an idle keep-alive socket must not pay 64
    KiB for a request it may never send. }
  FArenaReady := False;
end;

destructor THttpDispatcher.Destroy;
begin
  { The last response may hold a heap-backed body if its size exceeded the
    arena. Without this the process leaks exactly one body at shutdown. }
  FResp.ReleaseBody;
  if FArenaReady then
    FRequestArena.Done;
  inherited;
end;

procedure THttpDispatcher.ResetArena;
begin
  if not FArenaReady then
  begin
    { The request arena is FIXED, never growable: a relocating arena would
      invalidate every header slice already stored, and the response holds
      slices rather than copies. 64 KiB is plenty for headers and the small
      bodies the response path serves; anything larger streams. }
    FRequestArena.Init(64 * 1024);
    FArenaReady := True;
    Exit;
  end;
  FRequestArena.Reset;
end;

procedure THttpDispatcher.BuildChain;
begin
  if Assigned(FMiddleware) and (FMiddleware.Count > 0) then
    { No `@`: in Delphi mode a method name IS the method reference. }
    FDispatch := FMiddleware.Build(DispatchAsLink);
end;

function THttpDispatcher.SerialiseFResp(ASlot: Integer;
  const ASink: TResponseSink; AHttp: PConnHttp;
  AKeepAlive: Boolean): Boolean;
var
  CloseAfterWrite, StreamBody: Boolean;
  StreamMode: TBodyMode;
  Producer: TBodyProduce;
begin
  { NOT YET. The handler set Await: there is nothing to serialise and the
    connection must park. Reported through FAwaiting exactly like the streaming
    disposition - read after Run. Checked HERE, in the one function every
    cascade branch reaches, so no branch can miss it and half-send a response. }
  if FResp.Await and (not FResp.BodyStarted) then
  begin
    FAwaiting := True;
    FLastStatus := FResp.Status;
    { THE HANDLER'S CONTENT TYPE, read while FResp is still live: this is the
      only moment it exists. Empty when the handler set none, and the resume
      then falls back to text/plain. }
    FAwaitContentType := '';
    if FResp.HasHeader('Content-Type') then
      FAwaitContentType := SliceText(FResp.GetHeader('Content-Type'));
    Exit(True);
  end;
  { AN AWAIT RESPONSE MUST CARRY NOTHING (SPEC decision 8). A handler that set
    a body and THEN asked to be parked has contradicted itself: the answer
    would come from the resume and those bytes would vanish in silence, a wrong
    response nobody can diagnose. So the body wins - the dispatcher serialises
    what was set and does NOT park - which puts the bug in the reply where it
    can be seen, rather than in a log nobody reads. }
  Result := Wirthy.HttpRespond.BuildResponseFromTo(ASink, FResp, AKeepAlive,
    CloseAfterWrite, StreamBody, StreamMode, Producer);
  { What went on the wire, for a caller that must react to the status - the
    protocol's 101 upgrade decision is the only such caller today. }
  FLastStatus := FResp.Status;
  { The per-connection HTTP state is the caller's: a protocol has no
    connection, so this is nil-tolerant. }
  if AHttp <> nil then
  begin
    AHttp^.CloseAfterWrite := CloseAfterWrite;
    AHttp^.StreamBody := StreamBody;
    if StreamBody then
      AHttp^.StreamDone := False;
  end;
  { REPORT the streaming disposition for the caller to read after Run. Set
    only on success: a failed serialise must not leave a previous request's
    producer in place for the write path to pull. }
  if Result and StreamBody then
  begin
    FStreamBody := True;
    FStreamMode := StreamMode;
    FStreamProducer := Producer;
  end;
end;

function THttpDispatcher.BuildFixed(ASlot: Integer;
  const ASink: TResponseSink; AHttp: PConnHttp; AStatus: Word;
  const ABody: string; AKeepAlive: Boolean): Boolean;
var
  CloseAfterWrite: Boolean;
begin
  { A fixed body has no producer, so there is no stream disposition to hand
    back — only the framing decision the caller still needs. }
  Result := Wirthy.HttpRespond.BuildResponseTo(ASink, AStatus, ABody,
    AKeepAlive, CloseAfterWrite);
  FLastStatus := AStatus;
  if AHttp <> nil then
    AHttp^.CloseAfterWrite := CloseAfterWrite;
end;

function THttpDispatcher.Run(ASlot: Integer; const ASink: TResponseSink;
  AHttp: PConnHttp; const AReq: TRequest;
  AKeepAlive: Boolean; const ACtx: TRequestContext): Boolean;
var
  Ctx: TRequestContext;
begin
  { Park everything the chain's signature cannot carry. }
  FLinkSlot := ASlot;
  FLinkKeepAlive := AKeepAlive;
  FLinkSink := ASink;
  FLinkHttp := AHttp;
  { CLEAR THE REPORTED STREAMING DISPOSITION. One dispatcher serves every
    connection, so a caller that reads these after Run must not see the
    PREVIOUS request's producer - the shape of bug this codebase has paid for
    four times. SerialiseFResp sets them again only when this response streams. }
  FStreamBody := False;
  FStreamMode := bmEmpty;
  FStreamProducer := nil;
  { And the await, for the same reason: a parked request from the PREVIOUS
    dispatch must not leave this one parked. }
  FAwaiting := False;

  { THE SCOPE IS BOUND HERE, before dispatch, not only inside the terminal. A
    middleware that wants to resolve an auth guard from the container must see
    it — binding it in the terminal would mean middleware always runs with an
    empty scope. }
  Ctx := ACtx;
  Ctx.Scope := FRequestState.ScopeAt(ASlot);
  Ctx.Slot := ASlot;

  { THE RESPONSE MUST EXIST BEFORE MIDDLEWARE RUNS. A link that sets a header
    before calling next would otherwise hit an uninitialised header array — the
    symptom was 'TResponse: too many headers (0)' and an access violation. The
    Connection header is initialised here too: the framing is the dispatcher's
    decision, and a middleware that wants to override it can, because it runs
    after. }
  ResetArena;
  FResp.ReleaseBody;
  FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FRequestArena, 200);
  if AKeepAlive then
    FResp.SetHeader('Connection', 'keep-alive')
  else
    FResp.SetHeader('Connection', 'close');

  if Assigned(FDispatch) then
  begin
    FTerminalRan := False;
    Result := FDispatch(AReq, FResp, Ctx);
    { A SHORT-CIRCUIT: middleware answered without calling next, so nothing
      serialised the response. The dispatcher owns framing, so it builds it
      here — the same call every cascade branch makes. }
    if Result and (not FTerminalRan) then
      Result := SerialiseFResp(ASlot, ASink, AHttp, AKeepAlive);
  end
  else
    Result := DispatchTerminal(ASlot, ASink, AHttp, AReq, AKeepAlive, Ctx);
end;

function THttpDispatcher.DispatchAsLink(const AReq: TRequest;
  var AResp: TResponse; const ACtx: TRequestContext): Boolean;
begin
  { AResponse is the dispatcher's own FResp: the terminal writes into it
    directly. The parameter exists only to satisfy the chain's signature. }
  Result := DispatchTerminal(FLinkSlot, FLinkSink, FLinkHttp, AReq,
    FLinkKeepAlive, ACtx);
end;

function THttpDispatcher.DispatchTerminal(ASlot: Integer;
  const ASink: TResponseSink; AHttp: PConnHttp;
  const AReq: TRequest; AKeepAlive: Boolean;
  const ACtx: TRequestContext): Boolean;
var
  Status: Word;
  Body: string;
  Ctx: TRequestContext;
  RMatch: TRouteMatch;
begin
  { The cascade. Params and scope are per-request state the terminal owns;
    middleware receives the caller's context so a link can resolve a service
    before deciding whether the handler runs. }
  FTerminalRan := True;
  Ctx := ACtx;
  Result := True;
  if Assigned(FRouter) then
  begin
    { ROUTED DISPATCH. rsMatched is published the moment a pattern is selected,
      so an observer can measure match cost separately from handler cost. }
    RMatch := FRouter.Match(AReq);
    if RMatch.PathMatched then
      FRequestState.AdvanceStage(ASlot, rsMatched);

    { PRECEDENCE, in one place and stated once:

        1. A matched ROUTE ACTION wins. The route table is the app's declared
           intent; a catch-all context handler must not shadow it.
        2. A path that matched but not for this method is 405.
        3. Only an UNMATCHED path reaches the context handler — that is where a
           container-aware 404 or a catch-all page belongs. }
    if RMatch.PathMatched and Assigned(RMatch.Action) then
    begin
      Ctx.Scope := FRequestState.ScopeAt(ASlot);
      Ctx.Params := RMatch.Params;
      if not RMatch.Action(AReq, FResp, Ctx) then
      begin
        Result := False;
        Exit;
      end;
      if not SerialiseFResp(ASlot, ASink, AHttp, AKeepAlive) then
      begin
        Result := False;
        Exit;
      end;
    end
    else if RMatch.PathMatched then
    begin
      { 405, not 404: the path exists and the method does not. The Allow set
        comes from the terminal node, so the client is told what WOULD work. }
      Body := 'Method Not Allowed' + #10;
      if not BuildFixed(ASlot, ASink, AHttp, 405, Body, AKeepAlive) then
      begin
        Result := False;
        Exit;
      end;
    end
    else if Assigned(FContextHandler) then
    begin
      { Nothing matched. The context handler gets it with NO params, which is
        where a container-aware 404 or a catch-all page belongs. }
      Ctx.Scope := FRequestState.ScopeAt(ASlot);
      Ctx.Params.Count := 0;
      if not FContextHandler(AReq, FResp, Ctx) then
      begin
        Result := False;
        Exit;
      end;
      if not SerialiseFResp(ASlot, ASink, AHttp, AKeepAlive) then
      begin
        Result := False;
        Exit;
      end;
    end
    else
    begin
      Body := 'Not Found' + #10;
      if not BuildFixed(ASlot, ASink, AHttp, 404, Body, AKeepAlive) then
      begin
        Result := False;
        Exit;
      end;
    end;
  end
  else if Assigned(FContextHandler) then
  begin
    { ContextHandler WITHOUT a router. It must work here too: otherwise
      assigning it is a silent no-op that falls through to ResponseHandler,
      which is the same "setting silently absent" bug the cluster had with the
      router. Params stay empty because nothing matched.

      The response is re-initialised here as it always was — a middleware that
      ran before the terminal and set a header has that wiped in this branch.
      Preserved deliberately: it is the behaviour the middleware tests pin. }
    ResetArena;
    FResp.ReleaseBody;
    FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FRequestArena, 200);
    if AKeepAlive then
      FResp.SetHeader('Connection', 'keep-alive')
    else
      FResp.SetHeader('Connection', 'close');
    Ctx.Scope := FRequestState.ScopeAt(ASlot);
    Ctx.Params.Count := 0;
    if not FContextHandler(AReq, FResp, Ctx) then
    begin
      Result := False;
      Exit;
    end;
    if not SerialiseFResp(ASlot, ASink, AHttp, AKeepAlive) then
    begin
      Result := False;
      Exit;
    end;
  end
  else if Assigned(FResponseHandler) then
  begin
    { Initialised before dispatch; see Run. }
    if not FResponseHandler(AReq, FResp) then
    begin
      Result := False;
      Exit;
    end;
    if not SerialiseFResp(ASlot, ASink, AHttp, AKeepAlive) then
    begin
      Result := False;
      Exit;
    end;
  end
  else
  begin
    Status := 200;
    Body := '';
    if not FHandler(AReq, Status, Body) then
    begin
      Result := False;
      Exit;
    end;
    if not BuildFixed(ASlot, ASink, AHttp, Status, Body, AKeepAlive) then
    begin
      Result := False;
      Exit;
    end;
  end;
end;

end.
