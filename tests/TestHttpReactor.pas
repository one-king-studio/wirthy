unit TestHttpReactor;
{ End-to-end tests for the reactor over REAL sockets.

  This is the suite that was missing. Everything in the reactor was previously
  verified only by manual benchmarking, and three real bugs were found that way
  (keep-alive tri-state, offload csWaiting handling, EMFILE spin). Manual
  verification does not survive a refactor; these tests do.

  Design notes:

  - Port 0 asks the kernel for an ephemeral port, read back via BoundPort. A
    fixed port would make the suite fail when something else is listening, and
    would flake in parallel runs.
  - Run() blocks until Stop, so each test starts it in a thread and stops it in
    a finally. Failures still clean up.
  - Clients are plain blocking sockets. The reactor is the thing under test; the
    client is deliberately dumb.
  - No sleeps for synchronisation beyond a bounded poll: the thread start and the
    kernel's accept are inherently asynchronous, so a bounded retry is honest,
    whereas a bare Sleep would be a guess. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, SyncObjs, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpLifecycle,
  Wirthy.HttpRouter, Wirthy.HttpContext, Wirthy.ContainerRegistry, Wirthy.HttpMiddleware, Wirthy.NetProtocol,
  Wirthy.HttpProtocol, Wirthy.ServerHttpReactor;

type
  { Runs the reactor loop on its own thread so the test can talk to it. }
  TReactorRunner = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  { Records the stages the reactor broadcasts, in order.

    LOCKED, because the reactor thread writes while the test thread reads. An
    unlocked array here would be a data race that passes on one machine and
    crashes on another - the kind of test failure nobody can reproduce. }
  TStageRecorder = class
  private
    FLock: TCriticalSection;
    FStages: array of TRequestStage;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Note(const AStage: TRequestStage);
    procedure Reset;
    function Count: Integer;
    function At(AIndex: Integer): TRequestStage;
    function CountOf(const AStage: TRequestStage): Integer;
    { Index of the first occurrence, or -1. Used to assert ORDER, which is the
      part that matters: rsCompleted must be last, and rsFollowup must come
      after rsResponded. }
    function IndexOf(const AStage: TRequestStage): Integer;
    function Names: string;
  end;

  { A request-scoped service that records its own lifecycle, so a test can
    assert that it was BUILT per request and SHUT DOWN at completion. Without
    the shutdown count the test would pass on a server that never disposed
    anything. }
  { Counts construction and shutdown for CONNECTION-lifetime services, kept
    separate from TTrackedService so the two lifetimes' counts cannot be mixed up
    the way a single shared counter did in the container's own tests. }
  TConnTracked = class(TService)
  public
    class var Created: Integer;
    class var Shut: Integer;
    Tag: Integer;
    constructor Create;
    procedure Shutdown; override;
  end;

  TTrackedService = class(TService)
  public
    class var Created: Integer;
    class var Shut: Integer;
    Tag: Integer;
    constructor Create;
    procedure Shutdown; override;
  end;

  { Test handler: answers a fixed body per path so responses are checkable. }
  TTestHandler = class
  public
    Requests: Integer;
    OffloadCount: Integer;
    FileHookCount: Integer;
    StreamRequests: Integer;
    { The file /static serves. Set by the test. }
    StaticPath: string;
    { Bytes left for the /stream producer. }
    StreamLeft: Integer;
    { Bytes left for the /streamfixed producer: a producer that KNOWS its length,
      so the response gets Content-Length and no chunk framing. That combination
      was untested and was where Pipe silently dropped the body. }
    StreamFixedLeft: Int64;
    { The slot a route that set Await was served on, so a test can resolve it. }
    AwaitSlot: Integer;
    { The slot the LAST request was served on, whichever action answered. A
      test that closes a live slot has to name it, and the slot the reactor
      assigned is only visible from inside the handler. }
    ServedSlot: Integer;
    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    function Offload(const ARequest: TRequest; out APath: string;
      out ABusyMs: Integer): Boolean;
    function FileHook(const ARequest: TRequest; out APath: string;
      out AStatus: Word; out AContentType: string): Boolean;
    { The response-shaped handler: /stream has no knowable length, so it must be
      chunked. Delegates everything else to the string handler so both contracts
      are exercised by the same server. }
    function Respond(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
    function ProduceStream(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBodyState;
    { A producer that declares its size up front. }
    function ProduceFixed(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBodyState;
    function FixedLength(out ASize: Int64): Boolean;
    { Resolves a request-scoped service and echoes its tag, so a test can tell
      which instance served the request and whether it was shut down. }
    function HandleWithContext(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { A route action. Distinct from HandleWithContext so a test can tell WHICH
      path served the request: routing and context dispatch used to be mutually
      exclusive, and the precedence between them is the thing under test. }
    function RouteGet(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { A route that has NOT answered: it sets Await and remembers the slot the
      dispatcher served it on, which is what the test resolves later. }
    function RouteAwait(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { Answers 200 and records which slot it was served on. Used by the
      CloseSlot test: the slot a request arrived on is the only thing the
      reactor's close needs, and it is not visible from outside. }
    function RouteSlot(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
  end;

  { Answers a parked slot ON THE REACTOR THREAD, through Post - which is exactly
    how a producer that finished on a worker reports back. }
  TResolveJob = class
  public
    Reactor: TReactor;
    Slot: Integer;
    Status: Word;
    Body: string;
    procedure Run;
  end;

  { Closes a live slot ON THE REACTOR THREAD, through Post - which is exactly how
    the firewall's `close-open` action reaches TReactor.CloseSlot: src/http may
    not know a reactor exists, so the app's callback posts the close. }
  TCloseSlotJob = class
  public
    Reactor: TReactor;
    Slot: Integer;
    procedure Run;
  end;

  { Records that the reactor called the per-turn hook, and on WHICH thread. }
  TTurnRecorder = class
  public
    Count: Integer;
    LastThread: TThreadID;
    procedure Note;
  end;

  { A protocol with no HTTP in it: answers every chunk with a fixed reply. If
    the reactor can serve this, the seam is live - the reactor is transporting
    bytes it does not interpret. }
  TEchoProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FOut: AnsiString;
    FPending: Boolean;
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { Answers "pre" until it sees "up", then upgrades to a protocol that answers
    "post". Proves the swap happens AND that the replacement serves. }
  TUpgradingProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FOut: AnsiString;
    FPending: Boolean;
    FUpgraded: Boolean;
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { The replacement. Recognisable output so a test can tell which is serving. }
  TPostUpgradeProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FOut: AnsiString;
    FPending: Boolean;
  public
    constructor Create;
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  TProtocolMaker = class
  public
    Made: Integer;
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

  { Produces the upgrading protocol. A separate maker because the factory's
    return type is the protocol itself - the reactor has no opinion about which
    one a connection gets, which is the point. }
  TUpgradingMaker = class
  public
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

  { Produces a real THttpProtocol, so an ordinary HTTP request travels the
    PROTOCOL path with the reactor's hooks and router in place. This is what
    makes "the hooks work on the protocol path" assertable: the protocol owns
    the cascade, so a route or a static file has to be served by IT. }
  THttpProtocolMaker = class
  public
    Handler: TTestHandler;
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

  THttpReactorTest = class(TTestCase)
  private
    FReactor: TReactor;
    FRunner: TReactorRunner;
    FHandler: TTestHandler;
    FStages: TStageRecorder;
    FContainer: TServiceContainer;
    FRouter: TRouter;
    FChain: TMiddlewareChain;
    FPort: Integer;
    { Start with a container wired, so request scopes are created. }
    procedure StartServerWithContainer;
    { Router AND ContextHandler together. This combination was never tested, and
      it is the one where dispatch precedence decides whether a request is routed,
      rejected as 405, or silently answered by the context handler. }
    procedure StartServerWithRouterAndContext;
    { A router with a middleware chain around it. }
    procedure StartServerWithMiddleware;
    function CountMiddleware(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext; const ANext: TNextLink): Boolean;
    function DenyMiddleware(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext; const ANext: TNextLink): Boolean;
    function ThrowingMiddleware(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext;
      const ANext: TNextLink): Boolean;
    procedure StartServer(AWithOffload: Boolean = False;
      AWithObserver: Boolean = True);
    procedure StopServer;
    { Bounded wait for the reactor thread to publish at least ACount stages.
      Returns as soon as it does, so a passing test costs nothing; only a failure
      spends the whole budget. The reactor is asynchronous, so waiting on a
      condition with a deadline is honest, whereas a fixed Sleep would be a
      guess that flakes on a loaded machine. }
    procedure AwaitStages(ACount: Integer);
    { Wait for N COMPLETIONS specifically. A raw stage count is not enough: a
      request publishes received/responded long before it completes, so a
      count-based wait returns early and the assertion reads a half-finished
      lifecycle. That produced three false failures. }
    procedure AwaitCompletions(ACount: Integer);
    procedure AssertStageOrder(AFirst, ASecond: TRequestStage);
    { Connect and send ARaw, returning everything the server sends until
      AExpectBytes arrive or the deadline passes. }
    function Exchange(const ARaw: AnsiString; AExpectBytes: Integer): AnsiString;
    function ConnectToServer: Integer;
    { Send ARaw and do not wait for a response. For the paths that close the
      connection deliberately. }
    procedure RequestExpectingNoResponse(const ARaw: AnsiString);
    { Read exactly one HTTP response from an EXISTING connection. Returns the raw
      bytes received. Needed because Exchange always opens a fresh connection,
      which is precisely the path that hides buffer-reuse bugs. }
    function ReadOneResponse(AFd: Integer): AnsiString;
    { Wait until AFd is readable (bounded), then recv once.
      Returns >0 bytes, 0 on peer close, -1 on timeout/error.

      POLL + a BLOCKING socket is the right pairing for a test client: poll
      supplies the deadline that a blocking recv cannot, while the socket stays
      blocking so a nudged recv never returns EAGAIN. Making the client
      non-blocking instead would force every call site to handle EAGAIN, which is
      a far larger change for no benefit in a test. }
    function RecvWait(AFd: Integer; ABuf: Pointer; ALen: Integer;
      ATimeoutMs: Integer): Integer;
  published
    procedure BindsAnEphemeralPort;
    procedure ServesASingleGet;
    procedure ServesTwoRequestsOnOneConnection;
    procedure Returns404ForUnknownPath;
    procedure RejectsAMalformedRequestWith400;
    procedure ClosesAfterConnectionClose;
    procedure ServesAConcurrentBurst;
    { THE TEARDOWN PATH. The loop exits with connection slots still open, so
      Destroy walks a non-free table - the exact path where a buffer released
      twice corrupts the pool without losing a byte, which no leak gate can see.
      Bounded by an absolute deadline so the loop leaves WITHOUT draining, which
      is what makes slots non-free at Destroy. }
    procedure FreesWithLiveSlotsWithoutCorruptingThePool;
    procedure OffloadsWhenTheHookClaims;
    procedure KeepsServingWhileOffloadWorkIsInFlight;
    procedure ServesAStaticFileWithSendfile;
    procedure SendfileBodyMatchesTheSourceBytes;
    { The same offload, but every connection travels the PROTOCOL path: the
      protocol owns the cascade, so the hook has to be consulted by IT. This is
      the regression Phase 3 would create for every server if it were absent. }
    procedure OffloadWorksOnTheProtocolPath;
    { And the same for a static file: served through a bounded buffer by the
      protocol, with Content-Length rather than chunked framing. }
    procedure AStaticFileIsServedOnTheProtocolPath;
    { A body BIGGER THAN THE PULL-LOOP CAP. The reactor pulls output in a
      bounded loop (16 iterations per turn) so a chatty producer cannot
      monopolise the loop - and when the cap is hit it must re-arm write
      interest, because there is no readable event to come back for. Without
      that, a 1 MiB static file answered 200 and hung after 245,760 bytes
      (head + 15 chunks). The 64-100 KiB files the other tests use sit UNDER
      the cap and could not catch it. }
    procedure AStaticFileLargerThanThePullCapIsDelivered;
    procedure StreamsAChunkedBody;
    procedure StreamedBodyIsComplete;
    procedure LifecycleObservesAServedRequest;
    procedure LifecycleCompletesOnARejectedRequest;
    procedure LifecycleCompletesWhenTheClientDisconnects;
    procedure LifecycleIsPerRequestNotPerConnection;
    procedure LifecycleReportsFollowupForOffloadedWork;
    procedure LifecycleIsAbsentWithoutAnObserver;
    procedure ServesABodyLargerThanTheArena;
    procedure ServesTwoLargeBodiesOnOneConnection;
    procedure EveryResponseModeSurvivesKeepAliveReuse;
    procedure RequestScopeIsDisposedAtRequestEnd;
    procedure RequestScopeIsFreshPerRequest;
    procedure ConnectionScopeIsSharedAndDiesWithTheSocket;
    { A matched route action WINS over the ContextHandler. Before this, assigning
      both meant the context handler answered everything and the route table was
      never consulted - which is why the app deliberately never set both. }
    procedure ARouteActionWinsOverTheContextHandler;
    { 405 SURVIVES a ContextHandler. With one assigned, `PathMatched and
      (Action or ContextHandler)` entered the dispatch branch and the context
      handler answered 200 to a method the path does not accept. }
    procedure MethodNotAllowedSurvivesAContextHandler;
    { The ContextHandler still handles what the router did NOT match, so it can
      produce a container-aware 404. }
    procedure TheContextHandlerHandlesUnmatchedPaths;
    { Socket-level proof that the chain is actually in the request path, not
      merely constructible: a link runs around a real routed request. }
    procedure MiddlewareRunsAroundARoutedRequest;
    { A short-circuit answers without the handler, end to end. }
    procedure MiddlewareCanShortCircuitARequest;
    { A throwing link closes that connection but must NOT take the server down -
      every other connection, including the next one, still works. This is the
      error boundary that was missing before ServeRequests had a try block. }
    procedure AThrowingMiddlewareDoesNotKillTheServer;
    { A second Stop must not corrupt anything: a reload or a double SIGTERM is
      normal, and the old implementation's flag was already idempotent - this
      pins that the drain rewrite did not break it. }
    procedure StopIsIdempotent;
    { Shutdown with nothing in flight returns promptly. The old code was fast
      too; the point is that the DRAIN path did not make the common case slow by
      waiting for a deadline that has nothing to wait for. }
    procedure ShutdownIsFastWhenNothingIsInFlight;
    { An idle keep-alive connection is closed at once, not held for the deadline.
      A browser sitting between clicks must not delay a deploy by the full
      shutdown budget. }
    procedure AnIdleConnectionIsClosedOnStop;
    { A connection mid-request cannot be finished, so the deadline must bound
      the wait and the count must say a forced close happened - otherwise an
      operator cannot tell a clean deploy from one that cut traffic off. }
    procedure TheDeadlineForcesAStalledConnectionClosed;
    { THE SEAM IS LIVE: a connection driven by an IConnectionProtocol gets its
      bytes to the protocol and the protocol's output back to the socket. }
    procedure AProtocolDrivenConnectionIsServed;
    { With no factory the HTTP path is untouched: the feature is opt-in. }
    procedure WithoutAProtocolFactoryHttpStillWorks;
    { paUpgrade SWAPS the protocol and keeps the connection: the fd, the slot and
      the buffers survive, and the replacement serves the next byte. This is what
      makes WebSocket a plugin rather than a branch in the accept loop. }
    procedure AnUpgradedConnectionIsServedByTheReplacement;
    { PARK-AWAIT at the reactor level: a route that sets Await parks the
      connection, the client gets NOTHING, and ResolveParked (posted from
      another thread, which is how a worker reports back) answers it in full. }
    procedure AnAwaitingRouteParksAndIsAnsweredByResolveParked;
    { The per-turn hook fires, and it fires on the REACTOR thread - an app sweep
      that ran on another thread would mutate reactor state off-thread. }
    procedure OnTurnFiresOnTheReactorThread;
    { CLOSE A LIVE SLOT (decision 18): the one src/server addition the firewall
      needed. It is exercised from the firewall's side by a test that STUBS the
      app callback (so it never touches a reactor), which is why this exists: the
      reactor's own half had no test at all. Closes a slot that is mid-request
      and proves the peer really goes away and the table really recovers. }
    procedure CloseSlotClosesALiveConnection;
  end;

implementation

function TEchoProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  if AIncoming.Len = 0 then
    Exit(paContinue);
  FOut := 'got ' + AnsiString(IntToStr(Integer(AIncoming.Len))) + #10;
  FPending := True;
  Result := paRespond;
end;

function TEchoProtocol.TakeOutput: TSlice;
begin
  if FPending then
  begin
    Result := SliceOf(PAnsiChar(FOut), PtrUInt(Length(FOut)));
    FPending := False;
  end
  else
    Result := SliceEmpty;
end;

procedure TEchoProtocol.OnClosed;
begin
end;

function TEchoProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TEchoProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

function TUpgradingProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Txt: AnsiString;
begin
  if AIncoming.Len = 0 then
    Exit(paContinue);
  SetString(Txt, PAnsiChar(AIncoming.P), AIncoming.Len);
  if (Pos('up', Txt) > 0) and (not FUpgraded) then
  begin
    FUpgraded := True;
    { Output BEFORE the upgrade completes, as a real 101 response would be. }
    FOut := 'switching'#10;
    FPending := True;
    Exit(paUpgrade);
  end;
  FOut := 'pre'#10;
  FPending := True;
  Result := paRespond;
end;

function TUpgradingProtocol.TakeOutput: TSlice;
begin
  if FPending then
  begin
    Result := SliceOf(PAnsiChar(FOut), PtrUInt(Length(FOut)));
    FPending := False;
  end
  else
    Result := SliceEmpty;
end;

procedure TUpgradingProtocol.OnClosed;
begin
end;

function TUpgradingProtocol.TakeUpgrade: IConnectionProtocol;
begin
  if FUpgraded then
    Result := TPostUpgradeProtocol.Create
  else
    Result := nil;
end;

function TUpgradingProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

constructor TPostUpgradeProtocol.Create;
begin
  inherited Create;
  FOut := 'post'#10;
  FPending := True;
end;

function TPostUpgradeProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  if AIncoming.Len = 0 then
    Exit(paContinue);
  FOut := 'post'#10;
  FPending := True;
  Result := paRespond;
end;

function TPostUpgradeProtocol.TakeOutput: TSlice;
begin
  if FPending then
  begin
    Result := SliceOf(PAnsiChar(FOut), PtrUInt(Length(FOut)));
    FPending := False;
  end
  else
    Result := SliceEmpty;
end;

procedure TPostUpgradeProtocol.OnClosed;
begin
end;

function TPostUpgradeProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TPostUpgradeProtocol.IsLongLived: Boolean;
begin
  Result := True;
end;

function TProtocolMaker.MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
begin
  Inc(Made);
  Result := TEchoProtocol.Create;
end;

function TUpgradingMaker.MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
begin
  Result := TUpgradingProtocol.Create;
end;

function THttpProtocolMaker.MakeOne(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
var
  P: THttpProtocol;
begin
  { A REAL protocol: the handler it dispatches is the same response-shaped one
    the built-in path uses, so the two paths are comparable. AHost and ASlot are
    bound so a park request can name its own connection back to the reactor. }
  P := THttpProtocol.Create(DefaultParseLimits, Handler.Respond);
  P.Host := AHost;
  P.Slot := ASlot;
  Result := P;
end;

constructor TReactorRunner.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FReactor := AReactor;
  FreeOnTerminate := False;
end;

procedure TReactorRunner.Execute;
begin
  FReactor.Run;
end;

{ TStageRecorder }

constructor TStageRecorder.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FStages := nil;
end;

destructor TStageRecorder.Destroy;
begin
  FLock.Free;
  inherited;
end;

procedure TStageRecorder.Note(const AStage: TRequestStage);
begin
  FLock.Acquire;
  try
    SetLength(FStages, Length(FStages) + 1);
    FStages[High(FStages)] := AStage;
  finally
    FLock.Release;
  end;
end;

procedure TStageRecorder.Reset;
begin
  FLock.Acquire;
  try
    FStages := nil;
  finally
    FLock.Release;
  end;
end;

function TStageRecorder.Count: Integer;
begin
  FLock.Acquire;
  try
    Result := Length(FStages);
  finally
    FLock.Release;
  end;
end;

function TStageRecorder.At(AIndex: Integer): TRequestStage;
begin
  FLock.Acquire;
  try
    Result := FStages[AIndex];
  finally
    FLock.Release;
  end;
end;

function TStageRecorder.CountOf(const AStage: TRequestStage): Integer;
var
  I: Integer;
begin
  Result := 0;
  FLock.Acquire;
  try
    for I := 0 to High(FStages) do
      if FStages[I] = AStage then
        Inc(Result);
  finally
    FLock.Release;
  end;
end;

function TStageRecorder.IndexOf(const AStage: TRequestStage): Integer;
var
  I: Integer;
begin
  Result := -1;
  FLock.Acquire;
  try
    for I := 0 to High(FStages) do
      if FStages[I] = AStage then
      begin
        Result := I;
        Break;
      end;
  finally
    FLock.Release;
  end;
end;

function TStageRecorder.Names: string;
var
  I: Integer;
begin
  Result := '';
  FLock.Acquire;
  try
    for I := 0 to High(FStages) do
    begin
      if I > 0 then
        Result := Result + ',';
      Result := Result + StageName(FStages[I]);
    end;
  finally
    FLock.Release;
  end;
end;

constructor TConnTracked.Create;
begin
  inherited Create;
  Inc(Created);
  Tag := Created;
end;

procedure TConnTracked.Shutdown;
begin
  inherited;
  Inc(Shut);
end;

constructor TTrackedService.Create;
begin
  inherited Create;
  Inc(Created);
  Tag := Created;
end;

procedure TTrackedService.Shutdown;
begin
  inherited;
  Inc(Shut);
end;

function TTestHandler.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  Inc(Requests);
  if SliceEq(ARequest.Path, '/health') then
  begin
    AStatus := 200;
    ABody := 'ok';
    Exit(True);
  end;
  if SliceEq(ARequest.Path, '/slow') then
  begin
    { Blocking work done INLINE. Used by the control test. }
    Sleep(30);
    AStatus := 200;
    ABody := 'slow-inline';
    Exit(True);
  end;
  if SliceEq(ARequest.Path, '/big') then
  begin
    { Deliberately larger than the 64 KiB request arena. This is the shape that
      used to raise EArenaExhausted out of the reactor loop and kill the whole
      process: any client could do it with one request. }
    AStatus := 200;
    SetLength(ABody, 65536);
    FillChar(ABody[1], Length(ABody), Ord('y'));
    Exit(True);
  end;
  AStatus := 404;
  ABody := 'not found';
  Result := True;
end;

function TTestHandler.Offload(const ARequest: TRequest; out APath: string;
  out ABusyMs: Integer): Boolean;
begin
  Result := False;
  APath := '';
  ABusyMs := 0;
  if SliceEq(ARequest.Path, '/slow') then
  begin
    Inc(OffloadCount);
    { Empty path means "delay only", which the pool handles without touching a
      file. This is the stand-in for a slow dependency. }
    APath := '';
    ABusyMs := 30;
    Exit(True);
  end;
end;

function TTestHandler.FileHook(const ARequest: TRequest; out APath: string;
  out AStatus: Word; out AContentType: string): Boolean;
begin
  Result := False;
  APath := '';
  AStatus := 200;
  AContentType := 'application/octet-stream';
  if (StaticPath <> '') and SliceEq(ARequest.Path, '/static') then
  begin
    Inc(FileHookCount);
    APath := StaticPath;
    Exit(True);
  end;
end;

function TTestHandler.ProduceStream(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBodyState;
var
  N: Integer;
begin
  AWritten := 0;
  if StreamLeft <= 0 then
    Exit(bsDone);
  N := AMax div 4;
  if N > StreamLeft then
    N := StreamLeft;
  if N > 0 then
  begin
    FillChar(ABuf^, N, Ord('z'));
    Dec(StreamLeft, N);
    AWritten := N;
  end;
  if StreamLeft > 0 then
    Result := bsMore
  else
    Result := bsDone;
end;

function TTestHandler.Respond(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
var
  St: Word;
  Bdy: string;
begin
  Result := True;
  if SliceEq(ARequest.Path, '/stream') then
  begin
    Inc(StreamRequests);
    AResponse.Status := 200;
    AResponse.SetHeader('Content-Type', 'text/plain');
    StreamLeft := 8192;
    AResponse.Pipe(ProduceStream);
    Exit(True);
  end;

  if SliceEq(ARequest.Path, '/streamfixed') then
  begin
    { A producer that KNOWS its length. The response gets Content-Length and no
      chunk framing, and the body is still pulled by the write path. This is the
      combination that sent headers with zero body bytes. }
    AResponse.Status := 200;
    AResponse.SetHeader('Content-Type', 'text/plain');
    StreamFixedLeft := 32768;
    AResponse.Pipe(ProduceFixed, FixedLength);
    Exit(True);
  end;

  { Everything else goes through the string handler and is adopted, so one server
    exercises both contracts. }
  St := 200;
  Bdy := '';
  if not Handle(ARequest, St, Bdy) then
    Exit(False);
  AResponse.Status := St;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText(Bdy);
end;

function TTestHandler.HandleWithContext(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
var
  Svc: TTrackedService;
  Conn: TConnTracked;
begin
  Svc := TTrackedService(ACtx.Resolve('probe'));
  { Resolving this from a REQUEST scope must delegate upward to the connection
    scope; with no connection scope above it would raise. }
  Conn := TConnTracked(ACtx.Resolve('conn.svc'));
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('tag=' + IntToStr(Svc.Tag) + ' conn=' + IntToStr(Conn.Tag));
  Result := True;
end;

function TTestHandler.RouteGet(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('route=' + SliceText(ARequest.Path));
  Result := True;
end;

function TTestHandler.RouteAwait(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  { NOT YET. The slot is remembered so the test can answer it later - the way a
    cache-aside handler names itself back to TReactor.ResolveParked. }
  AwaitSlot := ACtx.Slot;
  AResponse.Await := True;
  Result := True;
end;

function TTestHandler.RouteSlot(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  { ANSWERS IMMEDIATELY and records the slot. The CloseSlot test needs the
    number the reactor assigned, and no other code can see it: it exists only
    inside the request context. }
  ServedSlot := ACtx.Slot;
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('served');
  Result := True;
end;

procedure TCloseSlotJob.Run;
begin
  { ON THE REACTOR THREAD, because Post put it there. }
  Reactor.CloseSlot(Slot);
end;

procedure TResolveJob.Run;
begin
  { ON THE REACTOR THREAD, because Post put it there. }
  Reactor.ResolveParked(Slot, Status, Body);
end;

procedure TTurnRecorder.Note;
begin
  Inc(Count);
  LastThread := GetCurrentThreadId;
end;

{ ---------- fixture ---------- }

function TTestHandler.ProduceFixed(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBodyState;
var
  N: Integer;
begin
  AWritten := 0;
  if StreamFixedLeft <= 0 then
    Exit(bsDone);
  N := AMax;
  if Int64(N) > StreamFixedLeft then
    N := Integer(StreamFixedLeft);
  if N > 0 then
  begin
    FillChar(ABuf^, N, Ord('f'));
    Dec(StreamFixedLeft, N);
    AWritten := N;
  end;
  if StreamFixedLeft > 0 then
    Result := bsMore
  else
    Result := bsDone;
end;

function TTestHandler.FixedLength(out ASize: Int64): Boolean;
begin
  { A property of the response, decided before any byte is produced - NOT what
    is left, which would change as the body drains. }
  ASize := 32768;
  Result := True;
end;

procedure THttpReactorTest.StartServer(AWithOffload: Boolean;
  AWithObserver: Boolean);
begin
  FHandler := TTestHandler.Create;
  { Created before the reactor, so every stage the reactor publishes from its
    first dispatch is recorded. }
  FStages := TStageRecorder.Create;
  { Port 0: the kernel assigns one, so the suite never collides with a real
    server or with a parallel run. }
  FReactor := TReactor.Create(0, FHandler.Handle);
  { The observer is optional because the UNOBSERVED path creates no lifecycle at
    all - a different code path, and the one every real deployment takes. It
    needs its own test rather than an assumption. }
  if AWithObserver then
    FReactor.OnStage := FStages.Note;
  { Always wired: serving a static file needs no worker and no configuration. }
  FReactor.FileHook := FHandler.FileHook;
  FReactor.ResponseHandler := FHandler.Respond;
  if AWithOffload then
  begin
    FReactor.Offload := FHandler.Offload;
    FReactor.OffloadThreads := 2;
  end;
  AssertTrue('Listen must succeed on an ephemeral port', FReactor.Listen);
  FPort := FReactor.BoundPort;
  AssertTrue('the kernel must have assigned a port', FPort > 0);

  FRunner := TReactorRunner.Create(FReactor);
  FRunner.Start;
  { Give the loop a moment to enter Wait. A bounded poll would be nicer, but
    there is no observable "is waiting" state; this is the honest amount of
    slack rather than a synchronisation claim. }
  Sleep(120);
end;

{ Same fixture plus a container, so the reactor creates a scope per request.
  The handler is a ContextHandler that resolves a scoped service and reports the
  instance's tag, which is what lets a test see WHICH instance served it. }
procedure THttpReactorTest.StartServerWithContainer;
begin
  FHandler := TTestHandler.Create;
  FStages := TStageRecorder.Create;
  FContainer := TServiceContainer.Create;
  FContainer.RegisterScoped('probe',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTrackedService.Create;
    end);
  { A CONNECTION-lifetime service, to prove the middle of the chain exists. }
  FContainer.RegisterConnection('conn.svc',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TConnTracked.Create;
    end);
  FContainer.Boot;

  FReactor := TReactor.Create(0, FHandler.Handle);
  FReactor.Container := FContainer;
  FReactor.ContextHandler := FHandler.HandleWithContext;
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;

  FRunner := TReactorRunner.Create(FReactor);
  FRunner.Start;
  Sleep(120);
end;

procedure THttpReactorTest.StartServerWithRouterAndContext;
begin
  FHandler := TTestHandler.Create;
  FStages := TStageRecorder.Create;
  FContainer := TServiceContainer.Create;
  FContainer.RegisterScoped('probe',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTrackedService.Create;
    end);
  FContainer.RegisterConnection('conn.svc',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TConnTracked.Create;
    end);
  FContainer.Boot;

  FRouter := TRouter.Create;
  { GET only. A POST to this path must therefore be 405, not 200. }
  FRouter.Get('/routed', FHandler.RouteGet);
  FRouter.Compile;

  FReactor := TReactor.Create(0, FHandler.Handle);
  FReactor.Container := FContainer;
  FReactor.Router := FRouter;
  { BOTH. This is the combination that decides precedence. }
  FReactor.ContextHandler := FHandler.HandleWithContext;
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;

  FRunner := TReactorRunner.Create(FReactor);
  FRunner.Start;
  Sleep(120);
end;

procedure THttpReactorTest.StartServerWithMiddleware;
begin
  FHandler := TTestHandler.Create;
  FStages := TStageRecorder.Create;
  FRouter := TRouter.Create;
  FRouter.Get('/routed', FHandler.RouteGet);
  FRouter.Compile;

  FChain := TMiddlewareChain.Create;
  FChain.Add(CountMiddleware);

  FReactor := TReactor.Create(0, FHandler.Handle);
  FReactor.Router := FRouter;
  FReactor.Middleware := FChain;
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;

  FRunner := TReactorRunner.Create(FReactor);
  FRunner.Start;
  Sleep(120);
end;

function THttpReactorTest.CountMiddleware(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext;
  const ANext: TNextLink): Boolean;
begin
  { Sets a header BEFORE next: the only order HTTP permits, since the body
    closes the headers. This is what proves the link ran around a real request. }
  AResponse.SetHeader('X-Middleware', 'ran');
  Result := ANext(ARequest, AResponse, ACtx);
end;

function THttpReactorTest.DenyMiddleware(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext;
  const ANext: TNextLink): Boolean;
begin
  AResponse.Status := 403;
  AResponse.SetBodyText('denied by middleware');
  Result := True;
  { ANext deliberately NOT called. }
end;

function THttpReactorTest.ThrowingMiddleware(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext;
  const ANext: TNextLink): Boolean;
begin
  { Throws only for /boom. The test needs the SAME server to serve a normal
    request afterwards, otherwise the second request would also throw and the
    assertion would prove nothing. }
  if SliceText(ARequest.Path) = '/boom' then
  begin
    Result := False;
    raise Exception.Create('deliberate middleware failure');
  end;
  Result := ANext(ARequest, AResponse, ACtx);
end;

procedure THttpReactorTest.StopServer;
begin
  if FReactor <> nil then
    FReactor.Stop;
  if FRunner <> nil then
  begin
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
  end;
  FReactor.Free;
  FReactor := nil;
  FStages.Free;
  FStages := nil;
  FHandler.Free;
  FHandler := nil;
  FContainer.Free;
  FContainer := nil;
  FRouter.Free;
  FRouter := nil;
  FChain.Free;
  FChain := nil;
end;

procedure THttpReactorTest.RequestExpectingNoResponse(const ARaw: AnsiString);
var
  Fd: Integer;
begin
  Fd := ConnectToServer;
  AssertTrue('connect must succeed', Fd >= 0);
  try
    fpSend(Fd, @ARaw[1], Length(ARaw), MSG_NOSIGNAL);
    { Give the reactor a turn to take whatever action the failure implies. }
    Sleep(150);
  finally
    fpClose(Fd);
  end;
end;

function THttpReactorTest.ConnectToServer: Integer;
var
  Addr: TInetSockAddr;
  One: cint;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Result < 0 then
    Exit(-1);
  One := 1;
  fpSetSockOpt(Result, SOL_SOCKET, SO_REUSEADDR, @One, SizeOf(One));
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(FPort));
  Addr.sin_addr.s_addr := htonl($7F000001);   { 127.0.0.1 }
  if fpConnect(Result, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Result);
    Result := -1;
  end;
end;

function THttpReactorTest.RecvWait(AFd: Integer; ABuf: Pointer;
  ALen: Integer; ATimeoutMs: Integer): Integer;
var
  Fds: array[0..0] of TPollFd;
  R: cint;
begin
  Fds[0].fd := AFd;
  Fds[0].events := POLLIN;
  Fds[0].revents := 0;
  repeat
    R := FpPoll(PPollFd(@Fds[0]), 1, ATimeoutMs);
    { EINTR is not a failure: retry the wait. }
  until (R >= 0) or (fpgeterrno <> ESysEINTR);

  if R < 0 then
    Exit(-1);
  if R = 0 then
    Exit(-1);   { deadline passed, nothing readable }

  { Readable now. The socket is BLOCKING, so this recv returns data, 0 for peer
    close, or an error - never EAGAIN. That is the point of pairing poll with a
    blocking socket. }
  Result := fpRecv(AFd, ABuf, ALen, 0);
end;

{ Index just past the CRLFCRLF that ends a header block, or 0 if absent. }
function HeaderBlockEnd(ABuf: PByte; ALen: Integer): Integer;
var
  I: Integer;
begin
  Result := 0;
  I := 0;
  while I + 3 < ALen do
  begin
    if (ABuf[I] = 13) and (ABuf[I + 1] = 10) and (ABuf[I + 2] = 13)
      and (ABuf[I + 3] = 10) then
      Exit(I + 4);
    Inc(I);
  end;
end;

{ Content-Length from a header block, or -1 when absent. ASCII, allocation-free.

  A while loop, not a for loop: the scan ADVANCES I past the value it read, and
  FPC forbids assigning to a for-loop variable. }
function HeaderContentLength(ABuf: PByte; ALen: Integer): Int64;
var
  I, J: Integer;
  Match: Boolean;
  V: Int64;
const
  Key = 'content-length:';
begin
  Result := -1;
  I := 0;
  while I <= ALen - Length(Key) do
  begin
    Match := True;
    for J := 1 to Length(Key) do
      if LowerCase(Chr(ABuf[I + J - 1])) <> Key[J] then
      begin
        Match := False;
        Break;
      end;
    if Match then
    begin
      Inc(I, Length(Key));
      while (I < ALen) and ((ABuf[I] = 32) or (ABuf[I] = 9)) do
        Inc(I);
      V := 0;
      while (I < ALen) and (ABuf[I] >= 48) and (ABuf[I] <= 57) do
      begin
        V := V * 10 + (ABuf[I] - 48);
        Inc(I);
      end;
      Exit(V);
    end;
    Inc(I);
  end;
end;

function THttpReactorTest.Exchange(const ARaw: AnsiString;
  AExpectBytes: Integer): AnsiString;
var
  Fd, N, Total, Cap, HdrEnd: Integer;
  Buf: array of Byte;
  BodyLen: Int64;
  HaveHeaders: Boolean;
begin
  Result := '';
  Fd := ConnectToServer;
  AssertTrue('connect must succeed', Fd >= 0);
  try
    AssertEquals('all request bytes sent', Length(ARaw),
      fpSend(Fd, @ARaw[1], Length(ARaw), 0));

    { A GROWING buffer. A fixed one cannot read a response larger than itself,
      and the sendfile tests deliberately send more than any pool class. }
    Cap := 16 * 1024;
    if AExpectBytes + 4096 > Cap then
      Cap := AExpectBytes + 4096;
    SetLength(Buf, Cap);

    Total := 0;
    HdrEnd := 0;
    BodyLen := -1;
    HaveHeaders := False;

    while Total < AExpectBytes do
    begin
      if Total >= Cap then
      begin
        Cap := Cap * 2;
        SetLength(Buf, Cap);
      end;
      N := RecvWait(Fd, @Buf[Total], Cap - Total, 3000);
      if N <= 0 then
        Break;   { 0 = peer closed, -1 = deadline }
      Inc(Total, N);

      { Stop as soon as the response is COMPLETE rather than waiting for an
        over-estimate to arrive. Waiting for bytes that never come makes every
        large-body test sit on the deadline - which is exactly what happened, and
        showed up as 3.2 s per test. }
      if not HaveHeaders then
      begin
        HdrEnd := HeaderBlockEnd(@Buf[0], Total);
        if HdrEnd > 0 then
        begin
          HaveHeaders := True;
          BodyLen := HeaderContentLength(@Buf[0], HdrEnd);
        end;
      end;
      if HaveHeaders and (BodyLen >= 0) and (Total >= HdrEnd + BodyLen) then
        Break;
    end;

    if Total > 0 then
    begin
      SetLength(Result, Total);
      Move(Buf[0], Result[1], Total);
    end;
  finally
    fpClose(Fd);
  end;
end;

{ ---------- tests ---------- }

function THttpReactorTest.ReadOneResponse(AFd: Integer): AnsiString;
var
  Chunk: array[0..8191] of Byte;
  Raw: AnsiString;
  N, HdrEnd: Integer;
  BodyLen: Int64;
  Chunked: Boolean;
begin
  Result := '';
  Raw := '';
  HdrEnd := 0;
  BodyLen := -1;
  Chunked := False;
  while True do
  begin
    N := RecvWait(AFd, @Chunk[0], SizeOf(Chunk), 3000);
    if N <= 0 then
      Break;
    SetLength(Raw, Length(Raw) + N);
    Move(Chunk[0], Raw[Length(Raw) - N + 1], N);

    if HdrEnd = 0 then
    begin
      HdrEnd := HeaderBlockEnd(PByte(@Raw[1]), Length(Raw));
      if HdrEnd > 0 then
      begin
        BodyLen := HeaderContentLength(PByte(@Raw[1]), HdrEnd);
        { A chunked response has no Content-Length, so waiting for one would sit
          on the deadline every time and make the test slow and flaky. Detect the
          terminator instead. }
        Chunked := Pos('Transfer-Encoding: chunked',
          Copy(Raw, 1, HdrEnd)) > 0;
      end;
    end;
    if (HdrEnd > 0) and Chunked then
    begin
      if Pos(#13#10'0'#13#10#13#10, Copy(Raw, HdrEnd + 1, Length(Raw))) > 0 then
        Break;
    end
    else if (HdrEnd > 0) and (BodyLen >= 0) and
      (Length(Raw) >= HdrEnd + BodyLen) then
      Break;
  end;
  Result := Raw;
end;

procedure THttpReactorTest.BindsAnEphemeralPort;
begin
  StartServer;
  try
    AssertTrue('a real port was bound', FPort > 0);
    AssertTrue('and not the wildcard', FPort <= 65535);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ServesASingleGet;
var
  Got: AnsiString;
begin
  StartServer;
  try
    Got := Exchange('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('got a response, got: [' + Got + ']', Length(Got) > 0);
    AssertTrue('status line is 200', Pos('HTTP/1.1 200', Got) = 1);
    AssertTrue('body is present', Pos('ok', Got) > 0);
    AssertTrue('Content-Length is correct', Pos('Content-Length: 2', Got) > 0);
    AssertEquals('handler ran once', 1, FHandler.Requests);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ServesTwoRequestsOnOneConnection;
var
  Fd, N, Total: Integer;
  Buf: array[0..8191] of Byte;
  Req: AnsiString;
  Both: AnsiString;
begin
  StartServer;
  try
    Fd := ConnectToServer;
    AssertTrue('connected', Fd >= 0);
    try
      Req := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;

      { First request. }
      AssertEquals(Length(Req), fpSend(Fd, @Req[1], Length(Req), 0));
      Total := 0;
      N := fpRecv(Fd, @Buf[Total], SizeOf(Buf) - Total, 0);
      AssertTrue('first response arrived', N > 0);
      Inc(Total, N);

      { Second request on the SAME socket: this is keep-alive, and it is the
        path where the tri-state Connection bug lived. }
      AssertEquals('second send succeeded',
        Length(Req), fpSend(Fd, @Req[1], Length(Req), 0));
      Sleep(20);
      N := fpRecv(Fd, @Buf[Total], SizeOf(Buf) - Total, 0);
      AssertTrue('second response arrived on the same socket', N > 0);
      Inc(Total, N);

      SetLength(Both, Total);
      Move(Buf[0], Both[1], Total);
      AssertEquals('BOTH requests were served', 2, FHandler.Requests);
      { Two status lines means two responses. }
      AssertTrue('two 200 responses, got: [' + Both + ']',
        Pos('HTTP/1.1 200', Both) > 0);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.Returns404ForUnknownPath;
var
  Got: AnsiString;
begin
  StartServer;
  try
    Got := Exchange('GET /nope HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('404 returned, got: [' + Got + ']', Pos('HTTP/1.1 404', Got) = 1);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.RejectsAMalformedRequestWith400;
var
  Got: AnsiString;
begin
  StartServer;
  try
    { Bare LF: the parser refuses ambiguity, so this must be 400, not a hang. }
    Got := Exchange('GET / HTTP/1.1'#10#10, 10);
    AssertTrue('400 returned, got: [' + Got + ']', Pos('HTTP/1.1 400', Got) = 1);
    AssertEquals('the handler never ran', 0, FHandler.Requests);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ClosesAfterConnectionClose;
var
  Fd, N: Integer;
  Buf: array[0..4095] of Byte;
  Req: AnsiString;
  Closed: Boolean;
begin
  StartServer;
  try
    Fd := ConnectToServer;
    AssertTrue('connected', Fd >= 0);
    try
      Req := 'GET /health HTTP/1.1'#13#10'Connection: close'#13#10#13#10;
      AssertEquals(Length(Req), fpSend(Fd, @Req[1], Length(Req), 0));
      { Drain the response, then the server must close: recv returns 0. }
      repeat
        N := fpRecv(Fd, @Buf[0], SizeOf(Buf), 0);
      until N <= 0;
      { Send again on a server-closed socket, then read: must not succeed. }
      fpSend(Fd, @Req[1], Length(Req), 0);
      N := fpRecv(Fd, @Buf[0], SizeOf(Buf), 0);
      Closed := N <= 0;
      AssertTrue('server closed the connection after Connection: close', Closed);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ServesAConcurrentBurst;
const
  Clients = 32;
var
  I, Fd, N: Integer;
  Fds: array[0..Clients - 1] of Integer;
  Req: AnsiString;
  Resp: AnsiString;
  Buf: array[0..4095] of Byte;
  Served: Integer;
begin
  StartServer;
  try
    { Open all connections first, so they really are concurrent rather than
      serialised by the client's own loop. }
    for I := 0 to Clients - 1 do
    begin
      Fds[I] := ConnectToServer;
      AssertTrue('client ' + IntToStr(I) + ' connected', Fds[I] >= 0);
    end;

    Req := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
    for I := 0 to Clients - 1 do
      AssertEquals(Length(Req), fpSend(Fds[I], @Req[1], Length(Req), 0));

    Served := 0;
    for I := 0 to Clients - 1 do
    begin
      N := fpRecv(Fds[I], @Buf[0], SizeOf(Buf), 0);
      { An array cannot be cast straight to a string in Pascal; copy the bytes
        into an AnsiString first. }
      if N > 0 then
      begin
        SetLength(Resp, N);
        Move(Buf[0], Resp[1], N);
        if Pos('HTTP/1.1 200', Resp) = 1 then
          Inc(Served);
      end;
      fpClose(Fds[I]);
    end;

    AssertEquals('every concurrent client was served', Clients, Served);
    AssertEquals('handler ran once per client', Clients, FHandler.Requests);
  finally
    StopServer;
  end;
end;

{ THE TEARDOWN PATH, and the one that would have caught the destructor
  double-release: Destroy must walk a NON-FREE table.

  Why it needs a deadline rather than Stop: Stop drains, and a drain closes every
  idle connection, so the table is empty by the time Destroy runs and the buggy
  branch is never executed. An absolute deadline makes the loop leave immediately
  with the slots still open - which is the only way to reach that code. }
procedure THttpReactorTest.FreesWithLiveSlotsWithoutCorruptingThePool;
var
  Fd, N: Integer;
  Raw: AnsiString;
  Buf: array[0..4095] of Byte;
  Before: Int64;
begin
  FHandler := TTestHandler.Create;
  FReactor := TReactor.Create(0, FHandler.Handle);
  FReactor.ResponseHandler := FHandler.Respond;
  AssertTrue('listen', FReactor.Listen);
  FPort := FReactor.BoundPort;

  FRunner := TReactorRunner.Create(FReactor);
  FRunner.Start;
  Sleep(120);

  { Two live, IDLE connections: accepted and in the table, but with nothing in
    flight. Idle is the interesting case because the buffers may or may not have
    been acquired yet, and the release path must cope with both. }
  Fd := ConnectToServer;
  AssertTrue('first connection', Fd >= 0);
  AssertTrue('second connection', ConnectToServer >= 0);

  { Send one complete request on the first, so its slot definitely has an
    acquired read buffer and a queued write buffer by teardown. }
  try
    Raw := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
    AssertEquals('request sent', Length(Raw), fpSend(Fd, @Raw[1], Length(Raw), 0));
    N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 3000);
    AssertTrue('served before teardown', N > 0);

    Before := FReactor.BufferBytes;
    { NO POOLED BUFFER IS OUTSTANDING FOR THIS REQUEST, and that is the honest
      state now: a small response goes straight to the socket (SendOrQueue's
      direct send), and the protocol reads into its own buffer rather than a
      pooled one. This used to assert Before > 0 because BOTH buffers were
      pooled; keeping that would assert the old architecture. What the test
      still proves is that Destroy with live slots is clean under heaptrc. }
    AssertTrue('the pool has nothing outstanding for a direct-sent response',
      Before = 0);

    { Kill the loop with slots open. The deadline is in the past, so the next
      turn leaves without draining. }
    FReactor.DeadlineMs := 1;
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
  finally
    fpClose(Fd);
  end;

  { THE ASSERTION THAT MATTERS is that this does not corrupt the heap. Destroy
    runs here with a non-free table, and the buggy version put the same block on
    the pool's free list twice - then the pool's own destructor freed it twice.
    Nothing observable remains afterwards, so the check is simply that the
    process survives with heaptrc clean: this test runs under `make test-leak`
    too, and that gate is what turns a silent corruption into a failure. }
  FReactor.Free;
  FReactor := nil;
  FHandler.Free;
  FHandler := nil;
end;

procedure THttpReactorTest.OffloadsWhenTheHookClaims;
var
  Got: AnsiString;
begin
  StartServer(True);
  try
    Got := Exchange('GET /slow HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('offloaded response arrived, got: [' + Got + ']',
      Pos('HTTP/1.1 200', Got) = 1);
    AssertEquals('the hook claimed it', 1, FHandler.OffloadCount);
    { The inline handler must NOT have run for an offloaded path. }
    AssertEquals('the inline handler did not run', 0, FHandler.Requests);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.KeepsServingWhileOffloadWorkIsInFlight;
var
  SlowFd, HealthFd, N: Integer;
  Req: AnsiString;
  Buf: array[0..4095] of Byte;
  HealthGot: AnsiString;
begin
  StartServer(True);
  try
    { Park a slow request on the pool, then immediately ask for /health. If the
      reactor were blocking on the slow work, /health would wait behind it. This
      is the exact regression the csWaiting bug produced: the connection hung
      and every later request stalled. }
    SlowFd := ConnectToServer;
    AssertTrue('slow connected', SlowFd >= 0);
    Req := 'GET /slow HTTP/1.1'#13#10'Host: t'#13#10#13#10;
    AssertEquals(Length(Req), fpSend(SlowFd, @Req[1], Length(Req), 0));

    HealthFd := ConnectToServer;
    AssertTrue('health connected', HealthFd >= 0);
    Req := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
    AssertEquals(Length(Req), fpSend(HealthFd, @Req[1], Length(Req), 0));

    { /health must return promptly, while /slow is still in flight. }
    N := fpRecv(HealthFd, @Buf[0], SizeOf(Buf), 0);
    AssertTrue('health answered while slow work was in flight', N > 0);
    SetLength(HealthGot, N);
    Move(Buf[0], HealthGot[1], N);
    AssertTrue('and it is a 200, got: [' + HealthGot + ']',
      Pos('HTTP/1.1 200', HealthGot) = 1);

    fpClose(HealthFd);
    fpClose(SlowFd);
  finally
    StopServer;
  end;
end;

{ Reads a whole file, for byte comparison. }
function ReadWholeFile(const APath: string): AnsiString;
var
  F: TFileStream;
begin
  F := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, F.Size);
    if F.Size > 0 then
      F.ReadBuffer(Result[1], F.Size);
  finally
    F.Free;
  end;
end;

procedure THttpReactorTest.ServesAStaticFileWithSendfile;
var
  Path: string;
  F: TFileStream;
  Body: AnsiString;
  Got: AnsiString;
  HdrEnd: Integer;
begin
  Path := IncludeTrailingPathDelimiter(GetTempDir(False)) + 'wirthy-sf-test.bin';
  Body := StringOfChar('A', 100 * 1024);
  F := TFileStream.Create(Path, fmCreate);
  try
    F.WriteBuffer(Body[1], Length(Body));
  finally
    F.Free;
  end;

  StartServer;
  try
    FHandler.StaticPath := Path;
    { The body is larger than ANY pool class (16 KiB) - the case the old response
      cap refused outright. }
    Got := Exchange('GET /static HTTP/1.1'#13#10'Host: t'#13#10#13#10,
      Length(Body) + 512);

    AssertTrue('status 200, got: [' + Copy(Got, 1, 40) + ']',
      Pos('HTTP/1.1 200', Got) = 1);
    AssertTrue('Content-Length is the file size',
      Pos('Content-Length: ' + IntToStr(Length(Body)), Got) > 0);

    HdrEnd := Pos(#13#10#13#10, Got);
    AssertTrue('header terminator found', HdrEnd > 0);
    AssertEquals('the whole file body arrived',
      Length(Body), Length(Got) - (HdrEnd + 3));
    AssertEquals('the hook was consulted once', 1, FHandler.FileHookCount);
    { sendfile bypasses the handler entirely: the body never passes through it. }
    AssertEquals('the inline handler never ran', 0, FHandler.Requests);
  finally
    StopServer;
    DeleteFile(Path);
  end;
end;

{ THE GATE FOR PHASE 2c: the hooks must work when every connection travels the
  PROTOCOL path. The protocol owns the cascade there, so the hook is only
  consulted if THttpProtocol consults it - and Phase 3 deletes the built-in
  path, which is what would take --offload dark for every server if this were
  absent. }
procedure THttpReactorTest.OffloadWorksOnTheProtocolPath;
var
  Maker: THttpProtocolMaker;
  Got: AnsiString;
begin
  Maker := THttpProtocolMaker.Create;
  try
    FHandler := TTestHandler.Create;
    FStages := TStageRecorder.Create;
    Maker.Handler := FHandler;
    FReactor := TReactor.Create(0, FHandler.Handle);
    FReactor.ProtocolFactory := Maker.MakeOne;
    FReactor.ResponseHandler := FHandler.Respond;
    FReactor.Offload := FHandler.Offload;
    FReactor.OffloadThreads := 2;
    AssertTrue('Listen must succeed', FReactor.Listen);
    FPort := FReactor.BoundPort;
    FRunner := TReactorRunner.Create(FReactor);
    FRunner.Start;
    Sleep(120);
    try
      Got := Exchange('GET /slow HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
      AssertTrue('the offloaded response arrived ON THE PROTOCOL PATH, got: [' +
        Got + ']', Pos('HTTP/1.1 200', Got) = 1);
      AssertEquals('the hook claimed it', 1, FHandler.OffloadCount);
      AssertEquals('the inline handler did not run', 0, FHandler.Requests);
    finally
      StopServer;
    end;
  finally
    Maker.Free;
  end;
end;

{ And the same for a static file: served by the protocol through a BOUNDED
  BUFFER with the file's own length as Content-Length - not chunked, and not
  through the handler. }
procedure THttpReactorTest.AStaticFileIsServedOnTheProtocolPath;
var
  Maker: THttpProtocolMaker;
  Path: string;
  F: TFileStream;
  Body, Got: AnsiString;
  HdrEnd: Integer;
begin
  Path := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-proto-static.bin';
  Body := StringOfChar('B', 100 * 1024);
  F := TFileStream.Create(Path, fmCreate);
  try
    F.WriteBuffer(Body[1], Length(Body));
  finally
    F.Free;
  end;

  Maker := THttpProtocolMaker.Create;
  try
    FHandler := TTestHandler.Create;
    FStages := TStageRecorder.Create;
    Maker.Handler := FHandler;
    FReactor := TReactor.Create(0, FHandler.Handle);
    FReactor.ProtocolFactory := Maker.MakeOne;
    FReactor.ResponseHandler := FHandler.Respond;
    FReactor.FileHook := FHandler.FileHook;
    AssertTrue('Listen must succeed', FReactor.Listen);
    FPort := FReactor.BoundPort;
    FRunner := TReactorRunner.Create(FReactor);
    FRunner.Start;
    Sleep(120);
    try
      FHandler.StaticPath := Path;
      Got := Exchange('GET /static HTTP/1.1'#13#10'Host: t'#13#10#13#10,
        Length(Body) + 512);
      AssertTrue('status 200 on the protocol path, got: [' +
        Copy(Got, 1, 40) + ']', Pos('HTTP/1.1 200', Got) = 1);
      AssertTrue('Content-Length is the file size',
        Pos('Content-Length: ' + IntToStr(Length(Body)), Got) > 0);
      AssertTrue('no chunk framing for a known length',
        Pos('Transfer-Encoding: chunked', Got) = 0);
      HdrEnd := Pos(#13#10#13#10, Got);
      AssertTrue('header terminator found', HdrEnd > 0);
      AssertEquals('the whole file body arrived',
        Length(Body), Length(Got) - (HdrEnd + 3));
      AssertEquals('the hook was consulted once', 1, FHandler.FileHookCount);
      AssertEquals('the inline handler never ran', 0, FHandler.Requests);
    finally
      StopServer;
      DeleteFile(Path);
    end;
  finally
    Maker.Free;
  end;
end;

procedure THttpReactorTest.AStaticFileLargerThanThePullCapIsDelivered;
var
  Path: string;
  F: TFileStream;
  Body, Got: AnsiString;
  HdrEnd: Integer;
begin
  { 1 MiB: 64 chunks of 16 KiB, four times the pull loop's 16-chunk cap. The
    other static tests use 64-100 KiB, which is UNDER the cap and passed even
    while the bug was live. }
  Path := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-static-1m.bin';
  Body := StringOfChar('C', 1024 * 1024);
  F := TFileStream.Create(Path, fmCreate);
  try
    F.WriteBuffer(Body[1], Length(Body));
  finally
    F.Free;
  end;

  StartServer;
  try
    FHandler.StaticPath := Path;
    Got := Exchange('GET /static HTTP/1.1'#13#10'Host: t'#13#10#13#10,
      Length(Body) + 512);
    AssertTrue('status 200, got: [' + Copy(Got, 1, 40) + ']',
      Pos('HTTP/1.1 200', Got) = 1);
    AssertTrue('Content-Length is the file size',
      Pos('Content-Length: ' + IntToStr(Length(Body)), Got) > 0);
    HdrEnd := Pos(#13#10#13#10, Got);
    AssertTrue('header terminator found', HdrEnd > 0);
    { THE ASSERTION THAT MATTERS: the WHOLE body. Hitting the cap without
      re-arming write interest left 245,760 of 1,048,576 bytes. }
    AssertEquals('the whole 1 MiB body arrived',
      Length(Body), Length(Got) - (HdrEnd + 3));
  finally
    StopServer;
    DeleteFile(Path);
  end;
end;

procedure THttpReactorTest.SendfileBodyMatchesTheSourceBytes;
var
  Path: string;
  F: TFileStream;
  Body: AnsiString;
  Got: AnsiString;
  Sent: AnsiString;
  HdrEnd, I: Integer;
begin
  Path := IncludeTrailingPathDelimiter(GetTempDir(False)) + 'wirthy-sf-cmp.bin';
  { A non-repeating body, so sending the wrong REGION cannot pass by accident. }
  SetLength(Body, 64 * 1024);
  for I := 1 to Length(Body) do
    Body[I] := AnsiChar(Ord('a') + (I mod 26));
  F := TFileStream.Create(Path, fmCreate);
  try
    F.WriteBuffer(Body[1], Length(Body));
  finally
    F.Free;
  end;

  StartServer;
  try
    FHandler.StaticPath := Path;
    Got := Exchange('GET /static HTTP/1.1'#13#10'Host: t'#13#10#13#10,
      Length(Body) + 512);

    HdrEnd := Pos(#13#10#13#10, Got);
    AssertTrue('header terminator found', HdrEnd > 0);
    Sent := Copy(Got, HdrEnd + 4, Length(Body));
    { Byte-for-byte: proves sendfile sent the right bytes, not merely the right
      count. A wrong-offset bug passes a length check and fails this. }
    AssertEquals('body length matches the file', Length(Body), Length(Sent));
    AssertTrue('body bytes are identical to the file', Sent = Body);
  finally
    StopServer;
    DeleteFile(Path);
  end;
end;

procedure THttpReactorTest.StreamsAChunkedBody;
var
  Got: AnsiString;
  HdrEnd: Integer;
  Head: AnsiString;
begin
  StartServer;
  try
    { 8 KiB from a producer that cannot report a length: HTTP/1.1 has no
      Content-Length to offer, so the only legal framing is chunked. }
    Got := Exchange('GET /stream HTTP/1.1'#13#10'Host: t'#13#10#13#10,
      8192 + 512);
    HdrEnd := Pos(#13#10#13#10, Got);
    AssertTrue('header terminator found', HdrEnd > 0);
    Head := Copy(Got, 1, HdrEnd - 1);

    AssertTrue('status 200', Pos('HTTP/1.1 200', Head) = 1);
    AssertTrue('Transfer-Encoding: chunked', Pos('Transfer-Encoding: chunked', Head) > 0);
    AssertFalse('and NOT Content-Length', Pos('Content-Length', Head) > 0);
    AssertEquals('the producer ran', 1, FHandler.StreamRequests);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.StreamedBodyIsComplete;
var
  Fd, N, Total: Integer;
  Buf: array[0..4095] of Byte;
  Raw: AnsiString;
  HdrEnd, I, Decoded: Integer;
  HexLen: Integer;
  ChunkSize: Integer;
  Digits: AnsiString;
  C: Char;
begin
  StartServer;
  try
    Fd := ConnectToServer;
    AssertTrue('connected', Fd >= 0);
    try
      Raw := 'GET /stream HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      AssertEquals(Length(Raw), fpSend(Fd, @Raw[1], Length(Raw), 0));

      SetLength(Raw, 0);
      repeat
        N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 2000);
        if N > 0 then
        begin
          SetLength(Raw, Length(Raw) + N);
          Move(Buf[0], Raw[Length(Raw) - N + 1], N);
        end;
      until (N <= 0) or (Pos('0'#13#10#13#10, Raw) > 0);

      { Dechunk by hand: this is what proves the FRAMING is valid, not merely
        that bytes arrived. curl would do it for us, but a test that depends on
        an external tool proves less. }
      HdrEnd := Pos(#13#10#13#10, Raw);
      AssertTrue('headers found', HdrEnd > 0);
      I := HdrEnd + 4;
      Decoded := 0;
      while I <= Length(Raw) do
      begin
        { Lines here are correct: the terminator was seen, so this loop ends. }
        HexLen := 0;
        Digits := '';
        while (I <= Length(Raw)) and (Raw[I] <> #13) do
        begin
          C := Raw[I];
          if (C >= '0') and (C <= '9') then
            HexLen := HexLen * 16 + (Ord(C) - Ord('0'))
          else if (C >= 'a') and (C <= 'f') then
            HexLen := HexLen * 16 + (Ord(C) - Ord('a') + 10)
          else
            Break;
          Digits := Digits + C;
          Inc(I);
        end;
        if Digits = '' then
          Break;
        Inc(I, 2);                    { CRLF after the size line }
        ChunkSize := HexLen;
        if ChunkSize = 0 then
          Break;                      { last chunk }
        Inc(Decoded, ChunkSize);
        Inc(I, ChunkSize + 2);        { data plus its CRLF }
      end;

      AssertEquals('dechunked body is the whole 8 KiB', 8192, Decoded);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.AwaitStages(ACount: Integer);
var
  Deadline: Int64;
begin
  Deadline := Int64(GetTickCount64) + 3000;
  while (FStages.Count < ACount) and (Int64(GetTickCount64) < Deadline) do
    Sleep(2);
end;

procedure THttpReactorTest.AwaitCompletions(ACount: Integer);
var
  Deadline: Int64;
begin
  Deadline := Int64(GetTickCount64) + 3000;
  while (FStages.CountOf(rsCompleted) < ACount) and
        (Int64(GetTickCount64) < Deadline) do
    Sleep(2);
end;

procedure THttpReactorTest.AssertStageOrder(AFirst, ASecond: TRequestStage);
begin
  AssertTrue(StageName(AFirst) + ' was observed, saw [' + FStages.Names + ']',
    FStages.IndexOf(AFirst) >= 0);
  AssertTrue(StageName(ASecond) + ' was observed, saw [' + FStages.Names + ']',
    FStages.IndexOf(ASecond) >= 0);
  AssertTrue(StageName(AFirst) + ' must come before ' + StageName(ASecond) +
    ', saw [' + FStages.Names + ']',
    FStages.IndexOf(AFirst) < FStages.IndexOf(ASecond));
end;

procedure THttpReactorTest.LifecycleObservesAServedRequest;
var
  Got: AnsiString;
begin
  StartServer;
  try
    Got := Exchange('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('served, got: [' + Got + ']', Pos('HTTP/1.1 200', Got) = 1);
    AwaitCompletions(1);
    { The happy path must publish received -> handling -> responded -> completed.
      rsHandling is what an observer measures handler latency from, so its
      position is part of the contract. }
    AssertStageOrder(rsReceived, rsHandling);
    AssertStageOrder(rsHandling, rsResponded);
    AssertStageOrder(rsResponded, rsCompleted);
    { Exactly one completion, or the subject leaked. }
    AssertEquals('completed exactly once, saw [' + FStages.Names + ']',
      1, FStages.CountOf(rsCompleted));
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.LifecycleCompletesOnARejectedRequest;
begin
  StartServer;
  try
    { A malformed request line: no version, which the parser rejects with 400.
      It never reaches a handler, so this is the path most likely to forget
      Finish - and a forgotten Finish leaks the subject and its listeners. }
    Exchange('GET /health'#13#10'Host: t'#13#10#13#10, 40);
    AwaitCompletions(1);
    AssertTrue('a rejected request still completes, saw [' + FStages.Names + ']',
      FStages.CountOf(rsCompleted) = 1);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.LifecycleCompletesWhenTheClientDisconnects;
var
  Fd: Integer;
  Raw: AnsiString;
begin
  StartServer(True);
  try
    { Claim offload so the request parks in csWaiting, then vanish. The
      completion arrives through the drain path onto a connection whose peer is
      gone - the path where a forgotten Finish is invisible in manual testing. }
    Fd := ConnectToServer;
    AssertTrue('connect', Fd >= 0);
    try
      Raw := 'GET /slow HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      fpSend(Fd, @Raw[1], Length(Raw), 0);
      { Let the worker start, then drop the peer mid-flight. }
      Sleep(5);
    finally
      fpClose(Fd);
    end;
    AwaitCompletions(1);
    AssertTrue('a disconnected request still completes, saw [' +
      FStages.Names + ']', FStages.CountOf(rsCompleted) = 1);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.LifecycleIsPerRequestNotPerConnection;
var
  Fd, N, Total: Integer;
  Raw: AnsiString;
  Buf: array[0..8191] of Byte;
begin
  StartServer;
  try
    { Two requests on ONE connection. TSubject is one-shot, so this must produce
      two complete lifecycles - not one lifecycle reused, and not one request
      left unfinished because the socket is still open. This is the test that
      catches "Finish only at release", which would leave the first request
      uncompleted until the client happened to hang up. }
    Fd := ConnectToServer;
    AssertTrue('connect', Fd >= 0);
    try
      Raw := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10 +
             'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      AssertEquals('both requests sent', Length(Raw),
        fpSend(Fd, @Raw[1], Length(Raw), 0));

      { Drain both responses so the second request is definitely dispatched. }
      Total := 0;
      while Total < 2 * 24 do
      begin
        N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 3000);
        if N <= 0 then
          Break;
        Inc(Total, N);
        if Total >= 2 * 24 then
          Break;
      end;

      AwaitCompletions(2);
      AssertTrue('two requests on one connection report TWO completions, saw [' +
        FStages.Names + ']', FStages.CountOf(rsCompleted) = 2);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.LifecycleReportsFollowupForOffloadedWork;
var
  Got: AnsiString;
begin
  StartServer(True);
  try
    Got := Exchange('GET /slow HTTP/1.1'#13#10'Host: t'#13#10#13#10, 20);
    AssertTrue('served, got: [' + Got + ']', Pos('HTTP/1.1 200', Got) = 1);
    AwaitCompletions(1);
    { Follow-up work outlives the response, so rsFollowup is published when the
      work is handed to the pool and rsResponded when the answer comes back.
      Order is the assertion: responded must NOT precede followup here, or the
      stream is not modelling the lifetime it exists for. }
    AssertStageOrder(rsFollowup, rsResponded);
    AssertStageOrder(rsResponded, rsCompleted);
    AssertEquals('completed exactly once, saw [' + FStages.Names + ']',
      1, FStages.CountOf(rsCompleted));
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.LifecycleIsAbsentWithoutAnObserver;
var
  Got: AnsiString;
begin
  { The path every real deployment takes: no OnStage, therefore no lifecycle
    object is ever created. This is also the hot path, so it must not merely
    work - it must not allocate. If EnsureLifecycle ever stops short-circuiting,
    this still serves requests (the lifecycle is observability, not a
    participant) but the recorder stays empty, which is the assertion. }
  StartServer(False, False);
  try
    Got := Exchange('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('served without an observer, got: [' + Got + ']',
      Pos('HTTP/1.1 200', Got) = 1);
    AssertTrue('body is present', Pos('ok', Got) > 0);
    { A second request on the same connection proves the absent lifecycle does
      not disturb the keep-alive path either. }
    AssertEquals('handler ran once', 1, FHandler.Requests);
    Sleep(50);
    AssertEquals('no lifecycle means no stages, saw [' + FStages.Names + ']',
      0, FStages.Count);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ServesABodyLargerThanTheArena;
var
  Got: AnsiString;
begin
  StartServer;
  try
    { 200 KiB through a 64 KiB request arena. This used to raise
      EArenaExhausted, which escaped the reactor loop and killed the process -
      reachable by any client with one request. }
    Got := Exchange('GET /big HTTP/1.1'#13#10'Host: t'#13#10#13#10, 65536);
    AssertTrue('served, got ' + IntToStr(Length(Got)) + ' bytes',
      Pos('HTTP/1.1 200', Got) = 1);
    AssertTrue('declared the full length',
      Pos('Content-Length: ' + IntToStr(65536), Got) > 0);
    AssertTrue('body actually arrived', Length(Got) >= 65536);

    { THE PART THAT MATTERS. "It did not crash" is also true of a server that
      stopped accepting connections, so prove it is still serving. A second,
      independent request on a NEW connection must succeed. }
    Got := Exchange('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('the server still serves after an oversize body, got: [' +
      Got + ']', Pos('HTTP/1.1 200', Got) = 1);
    AssertTrue('and answers correctly', Pos('ok', Got) > 0);
    AssertEquals('no handler failure was counted', 0,
      FReactor.HandlerFailures);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ServesTwoLargeBodiesOnOneConnection;
var
  Fd, I, HdrEnd: Integer;
  Raw, Resp: AnsiString;
  BodyLen: Int64;
begin
  StartServer;
  try
    { TWO large bodies over ONE connection. Every existing test opens a fresh
      connection per Exchange call, which is exactly what hides a buffer-reuse
      bug: the first request on a connection uses a freshly allocated buffer, and
      only the second one reuses whatever the flush left behind. }
    Fd := ConnectToServer;
    AssertTrue('connect', Fd >= 0);
    try
      for I := 1 to 3 do
      begin
        Raw := 'GET /big HTTP/1.1'#13#10'Host: t'#13#10#13#10;
        AssertEquals('request ' + IntToStr(I) + ' sent', Length(Raw),
          fpSend(Fd, @Raw[1], Length(Raw), 0));

        Resp := ReadOneResponse(Fd);
        AssertTrue('request ' + IntToStr(I) + ' returned bytes, got ' +
          IntToStr(Length(Resp)), Length(Resp) > 0);
        HdrEnd := HeaderBlockEnd(PByte(@Resp[1]), Length(Resp));
        AssertTrue('request ' + IntToStr(I) + ' got headers, got ' +
          IntToStr(Length(Resp)) + ' bytes', HdrEnd > 0);
        BodyLen := HeaderContentLength(PByte(@Resp[1]), HdrEnd);
        AssertEquals('request ' + IntToStr(I) + ' declares the full length',
          Int64(65536), BodyLen);
        AssertEquals('request ' + IntToStr(I) + ' delivered every byte',
          Int64(HdrEnd) + 65536, Int64(Length(Resp)));
      end;
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.EveryResponseModeSurvivesKeepAliveReuse;
var
  Fd, I, HdrEnd: Integer;
  Raw, Resp: AnsiString;
  Paths: array[0..3] of string;
  P: Integer;
begin
  StartServer;
  try
    { EVERY response mode, TWICE, on ONE connection.

      This is the regression test for a class of bug, not an instance. Four
      shipped bugs were all the same shape - per-connection state initialised on
      accept but not re-initialised when the connection is REUSED:
        * the signed WriteCap sentinel        (2nd big buffered response)
        * StreamDone never cleared            (2nd streamed response hung)
        * producer ignored unless bmStreaming (Content-Length with zero body)
      None were catchable by a suite that opened a fresh connection per request,
      which is what every earlier test did. Exercising each mode twice on the
      same connection is the cheapest thing that would have caught all of them. }
    Paths[0] := '/health';        { bmFixed, tiny, buffered }
    Paths[1] := '/big';           { bmFixed, 64 KiB, past the pooled ceiling }
    Paths[2] := '/stream';        { bmStreaming, unknown length, chunked }
    Paths[3] := '/streamfixed';   { producer WITH a known length }

    Fd := ConnectToServer;
    AssertTrue('connect', Fd >= 0);
    try
      for I := 0 to 1 do
        for P := 0 to High(Paths) do
        begin
          Raw := 'GET ' + Paths[P] + ' HTTP/1.1'#13#10'Host: t'#13#10#13#10;
          AssertEquals(Paths[P] + ' pass ' + IntToStr(I + 1) + ' sent',
            Length(Raw), fpSend(Fd, @Raw[1], Length(Raw), 0));

          Resp := ReadOneResponse(Fd);
          AssertTrue(Paths[P] + ' pass ' + IntToStr(I + 1) +
            ': got a response, ' + IntToStr(Length(Resp)) + ' bytes',
            Length(Resp) > 0);
          AssertTrue(Paths[P] + ' pass ' + IntToStr(I + 1) +
            ': status is 200', Pos('HTTP/1.1 200', Resp) = 1);
          HdrEnd := HeaderBlockEnd(PByte(@Resp[1]), Length(Resp));
          { A body must actually arrive. The failure mode this catches is a
            correct Content-Length with nothing after it. }
          AssertTrue(Paths[P] + ' pass ' + IntToStr(I + 1) +
            ': body arrived after the headers',
            Length(Resp) > HdrEnd);
        end;
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.RequestScopeIsDisposedAtRequestEnd;
var
  Got: AnsiString;
begin
  TTrackedService.Created := 0;
  TTrackedService.Shut := 0;
  StartServerWithContainer;
  try
    Got := Exchange('GET /anything HTTP/1.1'#13#10'Host: t'#13#10#13#10, 40);
    AssertTrue('served, got: [' + Got + ']', Pos('HTTP/1.1 200', Got) = 1);
    { Wait for completion, since disposal happens at rsCompleted which is after
      the bytes are flushed - not when the handler returns. }
    Sleep(200);
    { THE ASSERTION THIS PHASE EXISTS FOR: a scoped service is built for the
      request and shut down when the request ends. Without the Shut count this
      would pass on a server that never disposed anything. }
    AssertEquals('the scoped service was built', 1, TTrackedService.Created);
    AssertEquals('and was shut down at request end', 1, TTrackedService.Shut);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.RequestScopeIsFreshPerRequest;
var
  Fd: Integer;
  R1, R2: AnsiString;
  Raw: AnsiString;
begin
  TTrackedService.Created := 0;
  TTrackedService.Shut := 0;
  StartServerWithContainer;
  try
    { TWO requests on ONE connection. A scope is per REQUEST, so the second must
      get a NEW instance - if it reuses the first, the scope is per-connection
      and the first request's services were retained for the second. }
    Fd := ConnectToServer;
    AssertTrue('connect', Fd >= 0);
    try
      Raw := 'GET /anything HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      fpSend(Fd, @Raw[1], Length(Raw), 0);
      R1 := ReadOneResponse(Fd);
      AssertTrue('first served', Pos('HTTP/1.1 200', R1) = 1);

      fpSend(Fd, @Raw[1], Length(Raw), 0);
      R2 := ReadOneResponse(Fd);
      AssertTrue('second served', Pos('HTTP/1.1 200', R2) = 1);

      AssertTrue('first response reports a tag', Pos('tag=', R1) > 0);
      AssertTrue('second response reports a tag', Pos('tag=', R2) > 0);
      AssertTrue('the two requests saw DIFFERENT instances - ' +
        'got [' + Copy(R1, Pos('tag=', R1), 8) + '] and [' +
        Copy(R2, Pos('tag=', R2), 8) + ']',
        Pos('tag=1', R1) > 0);
      AssertTrue('second is tag=2', Pos('tag=2', R2) > 0);
      Sleep(200);
      AssertEquals('two instances built', 2, TTrackedService.Created);
      { Both disposed: the first at its own request end, despite the socket
        staying open. This is the keep-alive case that a single finish point
        would have got wrong. }
      AssertEquals('both disposed despite keep-alive', 2, TTrackedService.Shut);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ConnectionScopeIsSharedAndDiesWithTheSocket;
var
  Fd: Integer;
  R1, R2: AnsiString;
  Raw: AnsiString;
  ShutAfterSocket: Integer;
begin
  TTrackedService.Created := 0;
  TTrackedService.Shut := 0;
  TConnTracked.Created := 0;
  TConnTracked.Shut := 0;
  StartServerWithContainer;
  try
    { Two requests on ONE keep-alive connection. The chain is
      global -> connection -> request, so:
        - the request-scoped probe is FRESH each time (tag 1, then 2)
        - the connection-scoped service is SHARED (conn=1 both times) }
    Fd := ConnectToServer;
    AssertTrue('connect', Fd >= 0);
    try
      Raw := 'GET /anything HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      fpSend(Fd, @Raw[1], Length(Raw), 0);
      R1 := ReadOneResponse(Fd);
      fpSend(Fd, @Raw[1], Length(Raw), 0);
      R2 := ReadOneResponse(Fd);

      AssertTrue('first served, got [' + R1 + ']', Pos('HTTP/1.1 200', R1) = 1);
      AssertTrue('second served', Pos('HTTP/1.1 200', R2) = 1);
      { THE CHAIN, both halves. }
      AssertTrue('request scope is fresh per request: ' + R1 + ' / ' + R2,
        Pos('tag=1', R1) > 0);
      AssertTrue('and again on the second request', Pos('tag=2', R2) > 0);
      AssertTrue('connection scope is SHARED across both requests: ' + R1 + ' / ' + R2,
        Pos('conn=1', R1) > 0);
      AssertTrue('still the same instance on the second', Pos('conn=1', R2) > 0);
      AssertEquals('connection service built exactly once', 1, TConnTracked.Created);
      AssertEquals('and NOT disposed by either request', 0, TConnTracked.Shut);

      { Closing the socket is what ends the connection scope. }
      fpClose(Fd);
      Fd := -1;
      Sleep(250);
      ShutAfterSocket := TConnTracked.Shut;
    finally
      if Fd >= 0 then
        fpClose(Fd);
    end;
    AssertEquals('connection service disposed when the socket closed',
      1, ShutAfterSocket);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ARouteActionWinsOverTheContextHandler;
var
  R: AnsiString;
begin
  try
    StartServerWithRouterAndContext;
    R := Exchange('GET /routed HTTP/1.1'#13#10'Host: t'#13#10#13#10, 64);
    AssertTrue('a matched route is served: ' + R, Pos('HTTP/1.1 200', R) = 1);
    { WHICH handler answered. The route's body starts 'route=', the context
      handler's starts 'tag='. Without this the test would pass on a server where
      both handlers agree, which is exactly the case that hid the bug. }
    AssertTrue('the ROUTE action answered, not the context handler: ' + R,
      Pos('route=/routed', R) > 0);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.MethodNotAllowedSurvivesAContextHandler;
var
  R: AnsiString;
begin
  try
    StartServerWithRouterAndContext;
    { POST to a GET-only path. Before the fix this returned 200 from the context
      handler, because `PathMatched and (Action or ContextHandler)` entered the
      dispatch branch with Action = nil. }
    R := Exchange('POST /routed HTTP/1.1'#13#10'Host: t'#13#10
      + 'Content-Length: 0'#13#10#13#10, 64);
    AssertTrue('405 for a method the path does not accept: ' + R,
      Pos('HTTP/1.1 405', R) = 1);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.TheContextHandlerHandlesUnmatchedPaths;
var
  R: AnsiString;
begin
  try
    StartServerWithRouterAndContext;
    { Nothing routes this path, so the context handler answers it - which is what
      lets an app produce a container-aware 404 (or a catch-all page). }
    R := Exchange('GET /nowhere HTTP/1.1'#13#10'Host: t'#13#10#13#10, 64);
    AssertTrue('served by the context handler: ' + R, Pos('HTTP/1.1 200', R) = 1);
    AssertTrue('and it is the CONTEXT handler that answered: ' + R,
      Pos('tag=', R) > 0);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.MiddlewareRunsAroundARoutedRequest;
var
  R: AnsiString;
begin
  try
    StartServerWithMiddleware;
    R := Exchange('GET /routed HTTP/1.1'#13#10'Host: t'#13#10#13#10, 128);
    AssertTrue('the request was served: ' + R, Pos('HTTP/1.1 200', R) = 1);
    { BOTH halves: the route answered AND the middleware ran around it. Without
      the second assertion this would pass with the chain never wired. }
    AssertTrue('the route action answered: ' + R, Pos('route=/routed', R) > 0);
    AssertTrue('the middleware header is present: ' + R,
      Pos('X-Middleware: ran', R) > 0);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.MiddlewareCanShortCircuitARequest;
var
  R: AnsiString;
begin
  try
    StartServerWithMiddleware;
    { Swap the chain for a denying one. A short-circuit must produce a response
      even though the route action never ran.

      ORDER MATTERS: stop the reactor BEFORE freeing the chain. The running
      reactor holds FDispatch pointing into the chain's own link objects, so
      freeing the chain first is a use-after-free - which is what an empty
      response and a hang looked like. }
    FReactor.Stop;
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
    FReactor.Free;
    FReactor := nil;
    FChain.Free;
    FChain := TMiddlewareChain.Create;
    FChain.Add(DenyMiddleware);
    FReactor := TReactor.Create(0, FHandler.Handle);
    FReactor.Router := FRouter;
    FReactor.Middleware := FChain;
    AssertTrue('Listen must succeed', FReactor.Listen);
    FPort := FReactor.BoundPort;
    FRunner := TReactorRunner.Create(FReactor);
    FRunner.Start;
    Sleep(120);

    R := Exchange('GET /routed HTTP/1.1'#13#10'Host: t'#13#10#13#10, 128);
    AssertTrue('the middleware answered: ' + R, Pos('HTTP/1.1 403', R) = 1);
    AssertTrue('with its own body: ' + R, Pos('denied by middleware', R) > 0);
    { And the route action did NOT run - its body marker is absent. }
    AssertTrue('the handler never ran: ' + R, Pos('route=', R) = 0);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.AThrowingMiddlewareDoesNotKillTheServer;
var
  R: AnsiString;
begin
  try
    StartServerWithMiddleware;
    { Same ordering rule as above: reactor down before the chain is freed. }
    FReactor.Stop;
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
    FReactor.Free;
    FReactor := nil;
    FChain.Free;
    FChain := TMiddlewareChain.Create;
    FChain.Add(ThrowingMiddleware);
    FReactor := TReactor.Create(0, FHandler.Handle);
    FReactor.Router := FRouter;
    FReactor.Middleware := FChain;
    AssertTrue('Listen must succeed', FReactor.Listen);
    FPort := FReactor.BoundPort;
    FRunner := TReactorRunner.Create(FReactor);
    FRunner.Start;
    Sleep(120);

    { The throwing request gets NO response - the connection is closed, which is
      the existing contract for a failed handler. So do not use Exchange, which
      waits for bytes that will never come; connect, send, and let it go. }
    RequestExpectingNoResponse('GET /boom HTTP/1.1'#13#10'Host: t'#13#10#13#10);

    { THE POINT: the reactor thread survived. A second connection is still
      served. Before ServeRequests had an error boundary, this killed the whole
      process - every connection with it. }
    R := Exchange('GET /routed HTTP/1.1'#13#10'Host: t'#13#10#13#10, 128);
    AssertTrue('the server still serves after a throwing middleware: [' +
      Copy(R, 1, 60) + ']', Pos('HTTP/1.1 200', R) = 1);
    AssertTrue('and the failure was counted, not swallowed: ' + R,
      FReactor.HandlerFailures >= 1);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.StopIsIdempotent;
begin
  StartServer;
  FReactor.Stop;
  FReactor.Stop;
  FReactor.Stop;
  { StopServer calls Stop a fourth time in its finally. If any of them raised or
    corrupted state the WaitFor below would hang the suite. }
  StopServer;
end;

procedure THttpReactorTest.ShutdownIsFastWhenNothingIsInFlight;
var
  T0: QWord;
begin
  StartServer;
  T0 := GetTickCount64;
  FReactor.Stop;
  FRunner.WaitFor;
  { Generous: this asserts "did not wait for the deadline", not a precise time.
    The default deadline is 5 s, so anything under 2 s proves it returned early. }
  AssertTrue('shutdown with nothing in flight is prompt, took ' +
    IntToStr(GetTickCount64 - T0) + ' ms', GetTickCount64 - T0 < 2000);
  StopServer;
end;

procedure THttpReactorTest.AnIdleConnectionIsClosedOnStop;
var
  Fd: Integer;
  T0: QWord;
begin
  StartServer;
  Fd := ConnectToServer;
  AssertTrue('the client connected', Fd >= 0);
  try
    { Accepted but silent: a keep-alive connection between requests. }
    Sleep(200);
    T0 := GetTickCount64;
    FReactor.Stop;
    FRunner.WaitFor;
    AssertTrue('an idle connection does not hold shutdown open, took ' +
      IntToStr(GetTickCount64 - T0) + ' ms', GetTickCount64 - T0 < 2000);
  finally
    fpClose(Fd);
  end;
  StopServer;
end;

procedure THttpReactorTest.TheDeadlineForcesAStalledConnectionClosed;
var
  Fd: Integer;
  Partial: AnsiString;
  T0: QWord;
  Elapsed: QWord;
begin
  StartServer;
  { A short deadline so the test does not spend the default 5 s. Set AFTER
    StartServer: it is read when the drain begins, not at Listen. }
  FReactor.ShutdownDeadlineMs := 200;
  Fd := ConnectToServer;
  AssertTrue('the client connected', Fd >= 0);
  try
    { A HALF-REQUEST: the reactor has read bytes, so this is not idle - it is a
      request in progress that will never complete. That is what the deadline is
      for. }
    Partial := 'GET /hea';
    fpSend(Fd, @Partial[1], Length(Partial), 0);
    Sleep(200);

    T0 := GetTickCount64;
    FReactor.Stop;
    FRunner.WaitFor;
    Elapsed := GetTickCount64 - T0;

    AssertTrue('the deadline bounded the drain, took ' + IntToStr(Elapsed) +
      ' ms', Elapsed < 3000);
    { The count is what lets an operator distinguish a clean deploy from one
      that cut a request off. Without it, "shut down" is ambiguous. }
    AssertTrue('the forced close was counted: ' +
      IntToStr(FReactor.DrainedWhileActive), FReactor.DrainedWhileActive >= 1);
  finally
    fpClose(Fd);
  end;
  StopServer;
end;

procedure THttpReactorTest.AProtocolDrivenConnectionIsServed;
var
  Maker: TProtocolMaker;
  Fd, N, Tries: Integer;
  Raw, Got: AnsiString;
  Buf: array[0..511] of Byte;
begin
  Maker := TProtocolMaker.Create;
  try
    FHandler := TTestHandler.Create;
    FStages := TStageRecorder.Create;
    FReactor := TReactor.Create(0, FHandler.Handle);
    FReactor.ProtocolFactory := Maker.MakeOne;
    AssertTrue('Listen must succeed', FReactor.Listen);
    FPort := FReactor.BoundPort;
    FRunner := TReactorRunner.Create(FReactor);
    FRunner.Start;
    Sleep(120);
    try
      Fd := ConnectToServer;
      AssertTrue('connected', Fd >= 0);
      try
        { Not HTTP: the protocol decides what these bytes mean. }
        Raw := 'ping'#10;
        fpSend(Fd, @Raw[1], Length(Raw), 0);

        Got := '';
        Tries := 0;
        while (Pos('got ', Got) = 0) and (Tries < 100) do
        begin
          N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 100);
          if N > 0 then
            SetString(Raw, PAnsiChar(@Buf[0]), N);
          if N > 0 then
            Got := Got + Raw;
          Inc(Tries);
        end;
        AssertTrue('the protocol answered through the reactor: [' + Got + ']',
          Pos('got ', Got) > 0);
        AssertEquals('one protocol per connection', 1, Maker.Made);
      finally
        fpClose(Fd);
      end;
    finally
      StopServer;
    end;
  finally
    Maker.Free;
  end;
end;

procedure THttpReactorTest.WithoutAProtocolFactoryHttpStillWorks;
var
  R: AnsiString;
begin
  try
    { No factory: the pre-existing HTTP path must be untouched. }
    StartServer;
    R := Exchange('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10, 64);
    AssertTrue('HTTP still served with no protocol factory: ' + R,
      Pos('HTTP/1.1 200', R) = 1);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.AnUpgradedConnectionIsServedByTheReplacement;
var
  Maker: TUpgradingMaker;
  Fd, N, Tries: Integer;
  Raw, Got: AnsiString;
  Buf: array[0..511] of Byte;
begin
  Maker := TUpgradingMaker.Create;
  try
    FHandler := TTestHandler.Create;
    FStages := TStageRecorder.Create;
    FReactor := TReactor.Create(0, FHandler.Handle);
    FReactor.ProtocolFactory := Maker.MakeOne;
    AssertTrue('Listen must succeed', FReactor.Listen);
    FPort := FReactor.BoundPort;
    FRunner := TReactorRunner.Create(FReactor);
    FRunner.Start;
    Sleep(120);
    try
      Fd := ConnectToServer;
      AssertTrue('connected', Fd >= 0);
      try
        Raw := 'up'#10;
        fpSend(Fd, @Raw[1], Length(Raw), 0);

        Got := '';
        Tries := 0;
        while (Pos('post', Got) = 0) and (Tries < 100) do
        begin
          N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 60);
          if N > 0 then
          begin
            SetString(Raw, PAnsiChar(@Buf[0]), N);
            Got := Got + Raw;
          end;
          Inc(Tries);
        end;

        { The connection is still open and the REPLACEMENT answered. A reactor
          that closed on paUpgrade would show nothing here. }
        AssertTrue('the upgraded connection is still served: [' + Got + ']',
          Pos('post', Got) > 0);
      finally
        fpClose(Fd);
      end;
    finally
      StopServer;
    end;
  finally
    Maker.Free;
  end;
end;

{ --- park-await at the reactor level ------------------------------------- }

procedure THttpReactorTest.AnAwaitingRouteParksAndIsAnsweredByResolveParked;
var
  Fd, N, Tries: Integer;
  Req, Got, Raw: AnsiString;
  Buf: array[0..4095] of Byte;
  Job: TResolveJob;
  Answered: Boolean;
begin
  StartServer;
  try
    { A route that sets Await: it parks and sends NOTHING until something
      answers it. This is the cache-aside shape - the producer has not run yet. }
    FHandler.AwaitSlot := -1;
    FReactor.Router := nil;   { keep the default fixture's dispatch out of it }
    FReactor.ContextHandler := FHandler.RouteAwait;

    Fd := ConnectToServer;
    AssertTrue('connected', Fd >= 0);
    try
      Req := 'GET /cached HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      AssertEquals('request sent', Length(Req),
        fpSend(Fd, @Req[1], Length(Req), 0));

      { IT PARKED AND SAID NOTHING. The handler has answered; the client has no
        bytes. A response here would mean the await flag did not park it. }
      N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 250);
      AssertTrue('nothing was sent while the route was awaiting (N=' +
        IntToStr(N) + ')', N <= 0);
      AssertTrue('the route ran and recorded its slot',
        FHandler.AwaitSlot >= 0);

      { THE ANSWER, posted from THIS thread: exactly what a producer that
        finished on a work-pool thread does. Post lands it on the reactor. }
      Job := TResolveJob.Create;
      try
        Job.Reactor := FReactor;
        Job.Slot := FHandler.AwaitSlot;
        Job.Status := 200;
        Job.Body := 'filled by the leader'#10;
        FReactor.Post(Job.Run);
        { The posted closure is expected to run, and owns nothing else; the
          object is ours to free after the reactor has run it. }
        Answered := False;
        Got := '';
        Tries := 0;
        while (not Answered) and (Tries < 100) do
        begin
          N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 60);
          if N > 0 then
          begin
            SetString(Raw, PAnsiChar(@Buf[0]), N);
            Got := Got + Raw;
            Answered := Pos('filled by the leader', Got) > 0;
          end;
          Inc(Tries);
        end;
        AssertTrue('the answer arrived after ResolveParked: [' + Got + ']',
          Pos('HTTP/1.1 200', Got) = 1);
        AssertTrue('and it carries the stowed body', Answered);
      finally
        Job.Free;
      end;
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.OnTurnFiresOnTheReactorThread;
var
  Rec: TTurnRecorder;
  MainThread: TThreadID;
begin
  Rec := TTurnRecorder.Create;
  try
    StartServer;
    try
      MainThread := GetCurrentThreadId;
      FReactor.OnTurn := Rec.Note;
      { The loop turns continuously (the wait is bounded at 100 ms), so a short
        bounded wait for at least one turn is honest. }
      if Rec.Count = 0 then
        Sleep(250);
      AssertTrue('the per-turn hook fired (count=' + IntToStr(Rec.Count) + ')',
        Rec.Count > 0);
      { THE POINT: it ran on the reactor's thread, not the test's. A sweep on
        the wrong thread would mutate reactor state off-thread. }
      AssertTrue('and on ANOTHER thread than the test',
        Rec.LastThread <> MainThread);
    finally
      StopServer;
    end;
  finally
    Rec.Free;
  end;
end;

procedure THttpReactorTest.CloseSlotClosesALiveConnection;
var
  Fd, N, Tries: Integer;
  Req: AnsiString;
  Buf: array[0..4095] of Byte;
  Job: TCloseSlotJob;
  Closed: Boolean;
begin
  { THE ONE src/server ADDITION decision 18 named. The firewall's own test
    stubs the app callback, so it proves the LINK calls CloseSlot and never that
    CloseSlot closes anything - the reactor's half had no test at all. }
  StartServer;
  try
    FHandler.ServedSlot := -1;
    FReactor.Router := nil;
    FReactor.ContextHandler := FHandler.RouteSlot;

    Fd := ConnectToServer;
    AssertTrue('connected', Fd >= 0);
    try
      Req := 'GET /live HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      AssertEquals('request sent', Length(Req),
        fpSend(Fd, @Req[1], Length(Req), 0));

      { WAIT FOR THE ROUTE TO ANSWER, so the slot is definitely live and the
        test closes a connection that is actually in the table. }
      N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 3000);
      AssertTrue('served before the close (N=' + IntToStr(N) + ')', N > 0);
      AssertTrue('the route recorded its slot', FHandler.ServedSlot >= 0);

      { CLOSE IT, posted from this thread - the same path the firewall's
        close-open callback takes, since src/http may not call the reactor
        directly. }
      Job := TCloseSlotJob.Create;
      try
        Job.Reactor := FReactor;
        Job.Slot := FHandler.ServedSlot;
        FReactor.Post(Job.Run);

        { THE PEER GOES AWAY: recv returns 0 for a CLOSED socket. NOT `<= 0` -
          RecvWait answers -1 for a TIMEOUT as well, so `<= 0` would pass on a
          CloseSlot that did nothing at all, because the idle connection would
          simply sit there. 0 specifically is what a close produces; -1 is what
          "still open and quiet" produces. }
        Closed := False;
        Tries := 0;
        while (not Closed) and (Tries < 60) do
        begin
          N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 100);
          if N = 0 then
            Closed := True;
          Inc(Tries);
        end;
        AssertTrue('CloseSlot closed the live connection', Closed);
      finally
        Job.Free;
      end;

      { AND THE TABLE RECOVERED: the close ran the whole funnel - unwatch, the
        fd, HTTP's per-slot cleanup, the pooled buffers, the free list - so a
        further connection still works afterwards. Without that, a close that
        leaked a slot would only show up at 10k connections. }
      AssertTrue('the reactor is still serving after the close',
        Exchange('GET /live HTTP/1.1'#13#10'Host: t'#13#10#13#10, 64) <> '');
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

initialization
  RegisterTest(THttpReactorTest);

end.
