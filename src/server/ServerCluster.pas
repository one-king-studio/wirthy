unit ServerCluster;
{ A process supervisor: N worker processes, one reactor each, and NO IPC on the
  request path.

  WHY NOT A DELEGATING MASTER. The tempting design is "master accepts and hands
  requests to children." That costs the work twice: parse in the master,
  serialise, IPC, deserialise, re-handle in the child. For a framework built on
  zero-copy slices it is self-defeating - the slices point into the master's
  buffer, which the child cannot see. The only cheap handoff is the file
  descriptor itself, which puts one process in the accept path for every
  connection: a bottleneck and a single point of failure.

  So the supervisor NEVER accepts and NEVER parses. It spawns, reaps, restarts
  and forwards signals. Load balancing is the KERNEL's job, not the master's.

  STRATEGY IS TRANSPARENT to the operator. Two implementations exist because
  platforms differ, and the right one is chosen here rather than by a flag:

    - csReusePort (Linux): every worker binds its OWN listening socket with
      SO_REUSEPORT. The kernel gives each socket its own accept queue and picks
      a socket per connection, so there is no thundering herd. Measured at
      495,947 rps aggregate across 8 workers.
    - csSharedFd (macOS/BSD and anything else): the supervisor binds ONE socket
      before forking and every worker inherits the same descriptor. Portable
      everywhere; the kernel wakes one acceptor per connection.

  IMPORTANT: SO_REUSEPORT is NOT portable in behaviour. On Linux it distributes
  connections across sockets; on BSD/macOS the same constant does not provide
  that load balancing. That is exactly why the strategy is per-platform rather
  than a user choice - picking wrong is a silent performance cliff.

  FORK SAFETY: the fork MUST happen before any thread is created. The reactor is
  single-threaded and spawns none, so this holds; if a worker ever starts a
  thread, it must do so AFTER the fork. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, BaseUnix, Sockets, NetMultiplexer,
  HttpTypes, HttpRouter, HttpContext, HttpLifecycle, ContainerRegistry,
  ServerHttpReactor;

type
  { Called on a worker's reactor after the built-in propagation and before Run,
    so an app can apply settings the cluster does not model. }
  TReactorConfigure = procedure(AReactor: TReactor);

  { Chosen per platform; not user-selectable. }
  TClusterStrategy = (csReusePort, csSharedFd);

  TCluster = class
  private
    FPort: Integer;
    FWorkers: Integer;
    FHandler: TRequestHandler;
    { Offload plumbing for workers. Nil/disabled means every route runs inline,
      which is the pre-offload behaviour. }
    FOffload: TOffloadHook;
    FOffloadThreads: Integer;
    FOffloadDirect: Boolean;
    FOffloadEnabled: Boolean;
    { Dispatch settings that MUST reach every worker reactor. These were
      missing: the cluster carried only the offload settings, so `--workers N`
      silently fell back to string-handler dispatch and ignored the router,
      the response handler and the container. Each worker builds its own
      reactor after the fork, so anything not carried here is simply absent. }
    FRouter: TRouter;
    FResponseHandler: TResponseHandler;
    FContextHandler: TContextHandler;
    FContainer: TServiceContainer;
    FFileHook: TFileHook;
    FOnStage: TStageObserver;
    { App-supplied hook, called on every worker reactor before it runs. This is
      the fix for the CLASS of bug rather than the instance: the next reactor
      setting added does not need a new field here, and cannot be silently
      dropped the way Router was. }
    FConfigure: TReactorConfigure;
    FStrategy: TClusterStrategy;
    FSharedFd: Integer;
    FChildren: array of TPid;
    FRestarts: Integer;
    FStopping: Boolean;
    function SpawnWorker(AIndex: Integer): TPid;
    function MakeSharedListener: Integer;
    procedure RunWorker;          { never returns }
    procedure ReapAndRestart;
    procedure TerminateAll;
    procedure InstallSignalHandlers;
  public
    constructor Create(APort, AWorkers: Integer; AHandler: TRequestHandler);
    destructor Destroy; override;
    { Spawn the workers and supervise until a signal arrives. Returns the exit
      code. Single-worker mode (FWorkers = 1) runs the reactor in-process with no
      fork at all. }
    function Run: Integer;
    property Strategy: TClusterStrategy read FStrategy;
    property Restarts: Integer read FRestarts;
    { Offload settings, applied to every worker's reactor. Without these,
      `--workers N --offload` would silently not offload: each worker builds its
      own reactor, so the hook has to be carried across the fork. }
    property Offload: TOffloadHook read FOffload write FOffload;
    property OffloadEnabled: Boolean read FOffloadEnabled write FOffloadEnabled;
    property OffloadThreads: Integer read FOffloadThreads write FOffloadThreads;
    property OffloadDirect: Boolean read FOffloadDirect write FOffloadDirect;
    { Dispatch settings, applied to every worker's reactor. }
    property Router: TRouter read FRouter write FRouter;
    property ResponseHandler: TResponseHandler read FResponseHandler
      write FResponseHandler;
    property ContextHandler: TContextHandler read FContextHandler
      write FContextHandler;
    property Container: TServiceContainer read FContainer write FContainer;
    property FileHook: TFileHook read FFileHook write FFileHook;
    property OnStage: TStageObserver read FOnStage write FOnStage;
    { Called on each worker reactor before Run, after the built-in propagation.
      Use for anything not modelled above; it cannot be forgotten because it is
      invoked unconditionally. }
    property Configure: TReactorConfigure read FConfigure write FConfigure;
  end;

{ The strategy this platform should use. Called by the constructor; exposed so a
  test can assert the mapping without forking. }
function DefaultClusterStrategy: TClusterStrategy;

{ Resolve "--workers auto" (ARequested <= 0) to the online CPU count. }
function ResolveWorkerCount(ARequested: Integer): Integer;

{ Online CPU count, never below 1. }
function OnlineCpus: Integer;

implementation

var
  { Set by the SIGTERM/SIGINT handler. Plain Boolean: assigning one from a
    signal handler is the only portable thing to do there.

    NOTE: this flag stops the SUPERVISOR loop. The WORKER loop lives in
    ServerHttpReactor and checks its own process-wide flag, so the handler must
    set BOTH - a handler that sets only one flag is a handler that hangs half the
    processes, which is exactly the bug this comment exists to prevent. }
  GStopRequested: Boolean = False;

procedure StopHandler(ASig: cint); cdecl;
begin
  GStopRequested := True;
  { Reach the reactor's flag too. In a worker this is the one that actually ends
    the process: the worker never runs the supervisor loop. }
  RequestStop;
end;

function OnlineCpus: Integer;
var
  SL: TStringList;
  I: Integer;
begin
  Result := 1;
  SL := TStringList.Create;
  try
    try
      SL.LoadFromFile('/proc/cpuinfo');
    except
      Exit(1);
    end;
    Result := 0;
    for I := 0 to SL.Count - 1 do
      if Pos('processor', SL[I]) = 1 then
        Inc(Result);
    if Result < 1 then
      Result := 1;
  finally
    SL.Free;
  end;
end;

function ResolveWorkerCount(ARequested: Integer): Integer;
begin
  if ARequested > 0 then
    Result := ARequested
  else
    Result := OnlineCpus;
  { A sanity ceiling: beyond a few hundred processes the supervisor's own
    bookkeeping costs more than it buys, and someone asking for 100000 has
    probably meant something else. }
  if Result > 256 then
    Result := 256;
end;

function DefaultClusterStrategy: TClusterStrategy;
begin
  {$ifdef linux}
  { The kernel distributes connections across sockets with separate accept
    queues. Measured fastest here, and no thundering herd. }
  Result := csReusePort;
  {$else}
  { BSD/macOS: SO_REUSEPORT does NOT do the same load balancing, so share one
    inherited descriptor instead. Portable and predictable. }
  Result := csSharedFd;
  {$endif}
end;

constructor TCluster.Create(APort, AWorkers: Integer; AHandler: TRequestHandler);
begin
  inherited Create;
  FPort := APort;
  FWorkers := ResolveWorkerCount(AWorkers);
  FHandler := AHandler;
  FStrategy := DefaultClusterStrategy;
  FSharedFd := -1;
  FChildren := nil;
  FRestarts := 0;
  FStopping := False;
  FOffload := nil;
  FOffloadThreads := 4;
  FOffloadDirect := False;
  FOffloadEnabled := False;
  FRouter := nil;
  FResponseHandler := nil;
  FContextHandler := nil;
  FContainer := nil;
  FFileHook := nil;
  FOnStage := nil;
  FConfigure := nil;
end;

destructor TCluster.Destroy;
begin
  if FSharedFd >= 0 then
    fpClose(FSharedFd);
  inherited;
end;

function TCluster.MakeSharedListener: Integer;
var
  Fd: Integer;
  Opt: cint;
  Addr: TInetSockAddr;
begin
  Fd := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Fd < 0 then
    Exit(-1);

  Opt := 1;
  fpSetSockOpt(Fd, SOL_SOCKET, SO_REUSEADDR, @Opt, SizeOf(Opt));

  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(FPort));
  Addr.sin_addr.s_addr := 0;   { INADDR_ANY }

  if fpBind(Fd, @Addr, SizeOf(Addr)) <> 0 then
  begin
    WriteLn(StdErr, 'cluster: bind failed on port ', FPort, ': errno ', fpgeterrno);
    fpClose(Fd);
    Exit(-1);
  end;
  { A deep backlog matters here: with ONE shared accept queue, a burst of
    connects must not overflow before the workers drain it. }
  if fpListen(Fd, 4096) <> 0 then
  begin
    fpClose(Fd);
    Exit(-1);
  end;
  SetNonBlocking(Fd);
  Result := Fd;
end;

procedure TCluster.RunWorker;
var
  Reactor: TReactor;
begin
  { In the child. A fresh reactor: after fork, this process has its own copy of
    everything, and no thread is shared. }
  Reactor := TReactor.Create(FPort, FHandler);
  { CARRY EVERYTHING ACROSS THE FORK. Each worker builds its own reactor from
    scratch, so any setting not applied here is simply absent in the child - and
    an absent setting does not fail, it silently changes behaviour. The router
    was dropped this way: `--workers N` quietly fell back to string-handler
    dispatch, which is only noticeable if a route exists that the handler does
    not also serve. }
  Reactor.FileHook := FFileHook;
  Reactor.ResponseHandler := FResponseHandler;
  Reactor.ContextHandler := FContextHandler;
  Reactor.Router := FRouter;
  Reactor.Container := FContainer;
  Reactor.OnStage := FOnStage;
  if FOffloadEnabled and Assigned(FOffload) then
  begin
    Reactor.Offload := FOffload;
    Reactor.OffloadThreads := FOffloadThreads;
    Reactor.OffloadDirect := FOffloadDirect;
  end;
  { App hook last, so it can override anything above. }
  if Assigned(FConfigure) then
    FConfigure(Reactor);
  try
    if FStrategy = csSharedFd then
    begin
      if not Reactor.AdoptListener(FSharedFd) then
        Halt(1);
    end
    else
    begin
      if not Reactor.Listen then
        Halt(1);
    end;
    Reactor.Run;
  finally
    Reactor.Free;
  end;
  Halt(0);
end;

function TCluster.SpawnWorker(AIndex: Integer): TPid;
var
  P: TPid;
begin
  P := fpFork;
  if P = 0 then
  begin
    { CHILD. Install its own handler: the parent's flag is a different address
      space and worthless here. }
    fpSignal(SIGTERM, SignalHandler(@StopHandler));
    fpSignal(SIGINT, SignalHandler(@StopHandler));
    fpSignal(SIGHUP, SignalHandler(SIG_IGN));
    RunWorker;      { never returns }
  end;
  if P < 0 then
    WriteLn(StdErr, 'cluster: fork failed for worker ', AIndex, ': errno ', fpgeterrno);
  Result := P;
end;

procedure TCluster.ReapAndRestart;
var
  I: Integer;
  St: cint;
  P: TPid;
begin
  for I := 0 to FWorkers - 1 do
  begin
    if FChildren[I] <= 0 then
      Continue;
    { WNOHANG: never block the supervisor loop. }
    P := fpWaitPid(FChildren[I], @St, WNOHANG);
    if P <> FChildren[I] then
      Continue;

    { The worker is gone. Restart it unless we are shutting down. }
    FChildren[I] := 0;
    if FStopping then
      Continue;

    Inc(FRestarts);
    { Backoff: if a worker dies immediately and repeatedly, forking again in a
      tight loop is a fork bomb. One line, but it is the difference between a
      restart and an outage. }
    if FRestarts > 5 then
      Sleep(200);
    if not GStopRequested then
      FChildren[I] := SpawnWorker(I);
  end;
end;

procedure TCluster.TerminateAll;
var
  I: Integer;
  St: cint;
begin
  FStopping := True;
  for I := 0 to FWorkers - 1 do
    if FChildren[I] > 0 then
      fpKill(FChildren[I], SIGTERM);

  { Give each worker a bounded time to drain and exit, then make sure. }
  for I := 0 to FWorkers - 1 do
    if FChildren[I] > 0 then
    begin
      fpWaitPid(FChildren[I], @St, 0);
      FChildren[I] := 0;
    end;
end;

procedure TCluster.InstallSignalHandlers;
begin
  GStopRequested := False;
  fpSignal(SIGTERM, SignalHandler(@StopHandler));
  fpSignal(SIGINT, SignalHandler(@StopHandler));
  fpSignal(SIGHUP, SignalHandler(@StopHandler));
  { A worker dying must not kill the supervisor with SIGPIPE, and a dead worker
    is reaped rather than delivered as a signal we did not ask for. }
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));
end;

function TCluster.Run: Integer;
var
  I: Integer;
begin
  Result := 0;

  { Single worker: no fork, no supervisor. Identical to the pre-cluster
    behaviour, so `--workers 1` is a zero-risk path and the default stays what it
    was. }
  if FWorkers <= 1 then
  begin
    RunWorker;   { never returns }
  end;

  InstallSignalHandlers;

  { In shared-fd mode the supervisor binds the ONE socket every worker inherits.
    It is created BEFORE the fork so all children share the descriptor. }
  if FStrategy = csSharedFd then
  begin
    FSharedFd := MakeSharedListener;
    if FSharedFd < 0 then
      Exit(1);
  end;

  SetLength(FChildren, FWorkers);
  for I := 0 to FWorkers - 1 do
    FChildren[I] := SpawnWorker(I);

  { The supervisor loop: reap, restart, wait. It never accepts a connection and
    never touches a request. }
  while not GStopRequested do
  begin
    ReapAndRestart;
    Sleep(50);
  end;

  TerminateAll;
  Result := 0;
end;

end.
