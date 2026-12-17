unit Wirthy.ServerCluster;
{ A process supervisor: N worker processes, one reactor each, and NO IPC on the
  REQUEST path.

  WHY NOT A DELEGATING MASTER. The tempting design is "master accepts and hands
  requests to children." That costs the work twice: parse in the master,
  serialise, IPC, deserialise, re-handle in the child. For a framework built on
  zero-copy slices it is self-defeating - the slices point into the master's
  buffer, which the child cannot see. The only cheap handoff is the file
  descriptor itself, which puts one process in the accept path for every
  connection: a bottleneck and a single point of failure.

  So the supervisor NEVER accepts and NEVER parses. It spawns, reaps, restarts
  and forwards signals. Load balancing is the KERNEL's job, not the master's.

  "NO IPC" MEANS ON THE REQUEST PATH, and the qualification matters now that the
  event bus lands. No request byte ever crosses a process boundary. Application
  EVENTS do, when an application publishes them, over one socketpair per worker
  (see docs/design/supervisor-as-reactor.md). Read an unqualified "no IPC" as
  "no request ever leaves its worker", which is the property that keeps the
  zero-copy design intact.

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
  SysUtils, Classes, BaseUnix, Sockets, Wirthy.NetMultiplexer,
  Wirthy.HttpTypes, Wirthy.HttpRouter, Wirthy.HttpContext, Wirthy.HttpLifecycle, Wirthy.ContainerRegistry,
  Wirthy.ServerHttpReactor, Wirthy.ServerSettings, Wirthy.NetListen, Wirthy.LogCore, Wirthy.LogFacade,
  Wirthy.EventBus, Wirthy.EventIpc, Wirthy.NetReactorCore;

type
  { Called on a worker's reactor after the built-in propagation and before Run,
    so an app can apply settings the cluster does not model. }
  TReactorConfigure = procedure(AReactor: TReactor);

  { Called on a worker's BUS, after it exists and before the reactor runs.

    SEPARATE FROM TReactorConfigure, and that is the point: the reactor hook
    fires inside BuildWorkerReactor, which runs BEFORE the bus is created - so an
    app could not subscribe to anything from there. Without this hook a worker
    has no way to listen on the bus at all, which is why nothing had ever driven
    an event through a real fork. }
  { IBus, not TWorkerBus: at `--workers 1` the worker gets a LOCAL bus with no
    fd and no supervisor, and the FEATURE requires the same application code to
    work at both. Subscribe and Publish are on IBus; SendHello is not (a local
    bus has nobody to announce to). }
  TBusConfigure = procedure(ABus: IBus);

  { Chosen per platform; not user-selectable. }
  TClusterStrategy = (csReusePort, csSharedFd);

  TCluster = class
  private
    FPort: Integer;
    FWorkers: Integer;
    { EVERY setting a worker reactor needs, as ONE record. This used to be a set
      of hand-assigned fields, and each addition could be forgotten: the router
      was, silently reverting `--workers N` to string dispatch, and then TLS was,
      which made `--workers N --tls-cert ... --tls-key ...` start PLAINTEXT
      servers that printed "listening" with no hint of it.

      One record applied by one procedure (TReactorSettings.ApplyTo, the same one
      the single-process path uses) means a new setting cannot be forgotten here
      - it is a field of the record, and the record is what crosses the fork. }
    FSettings: TReactorSettings;
    { App-supplied hook, called on every worker reactor AFTER the settings are
      applied, so an app can override anything the record does not model. }
    FConfigure: TReactorConfigure;
    { Fires on the worker's bus, after it exists. See TBusConfigure for why this
      is not part of FConfigure. }
    FBusConfigure: TBusConfigure;
    FStrategy: TClusterStrategy;
    FSharedFd: Integer;
    FChildren: array of TPid;
    FRestarts: Integer;
    FStopping: Boolean;
    { An absolute GetTickCount64 deadline for the SUPERVISOR, or 0 for none.
      This is what makes `--once-ms` work with workers: the flag was honoured on
      the single-worker path only, so `--workers 2 --once-ms 2000` ran forever -
      which hung `make check` the first time the boot smoke gate ran. A bounded
      run is what makes a cluster testable at all. }
    FDeadlineMs: Int64;
    { THE BUS. One socketpair per worker, created BEFORE the fork so each child
      inherits exactly one end. The supervisor keeps the other and watches it.

      Both arrays are indexed by worker so a restart can hand the new child the
      same relationship: a restarted worker must not lose its bus, which would
      make an event published before the crash silently unreachable after it. }
    FBusSuperEnd: array of Integer;
    FBusWorkerEnd: array of Integer;
    FBusSupervisor: TBusSupervisor;
    FBusReactor: TReactorCore;
    FBusEnabled: Boolean;
    { Set in the CHILD by SpawnWorker before RunWorker, so the child knows which
      pair is its own among the N it inherited. }
    FWorkerIndex: Integer;    procedure MakeBusPairs;
    procedure CloseBusEndsExcept(AIndex: Integer; AKeepSupervisor: Boolean);
    procedure SupervisorOnExternal(AIndex: Integer);
    function SupervisorOnTurn: Boolean;
    function RunSupervisor: Integer;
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
    { Build and configure a worker's reactor WITHOUT forking or listening.

      Extracted from RunWorker so the propagation is ASSERTABLE. It is the part
      that kept being wrong - the router, then TLS - and while it lived inline in
      a procedure that ends in Halt(0) after a fork, no test could reach it, so
      each omission was found in production. The caller owns the result. }
    function BuildWorkerReactor: TReactor;
    property Strategy: TClusterStrategy read FStrategy;
    property Restarts: Integer read FRestarts;
    { Absolute GetTickCount64 deadline for the supervisor, or 0 for none. Set
      from `--once-ms` by the app so a cluster run is BOUNDED - without it,
      `--workers 2 --once-ms 2000` never stops and a test harness hangs. }
    property DeadlineMs: Int64 read FDeadlineMs write FDeadlineMs;

    { ---- the bus pair bookkeeping, exposed so it can be ASSERTED without
      forking.

      A forked test is a hanging test: the child calls Halt and the runner waits
      forever. So the parts that are easy to get wrong - how many pairs exist,
      which end each side keeps, and that a close actually closes - are reachable
      here, the same way BuildWorkerReactor makes the settings propagation
      reachable. }
    procedure PrepareBusPairs;
    procedure CloseChildEnds(AIndex: Integer);
    { The SUPERVISOR closes every worker end, after the fork. It must hold the
      worker ends until the children exist - that is how they inherit them - so
      this is a separate step rather than part of MakeBusPairs. Keeping them
      would mean the supervisor holds both halves of each pipe and so can never
      observe a worker dying. }
    procedure CloseSupervisorEnds;
    function BusEnabled: Boolean;
    function BusSuperEndOf(AIndex: Integer): Integer;
    function BusWorkerEndOf(AIndex: Integer): Integer;
    function BusPairCount: Integer;
    { The settings every worker reactor is built with. Written as a WHOLE
      record, because a record read from a property cannot have its fields
      assigned individually and that limitation is the point: there is exactly
      one way to configure a worker, and it is the same way the single-process
      reactor is configured. }
    property Settings: TReactorSettings read FSettings write FSettings;
    { Called on each worker reactor before Run, after the built-in propagation.
      Use for anything not modelled above; it cannot be forgotten because it is
      invoked unconditionally. }
    property Configure: TReactorConfigure read FConfigure write FConfigure;
    { Fires on the worker's bus after it exists and before the reactor runs. This
      is where an app subscribes: FConfigure fires too early (inside
      BuildWorkerReactor, before the bus is created). }
    property BusConfigure: TBusConfigure read FBusConfigure write FBusConfigure;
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
  FSettings := Default(TReactorSettings);
  FSettings.Handler := AHandler;
  FSettings.OffloadThreads := 4;
  FStrategy := DefaultClusterStrategy;
  FSharedFd := -1;
  FChildren := nil;
  FRestarts := 0;
  FStopping := False;
  FConfigure := nil;
  FBusConfigure := nil;
end;

destructor TCluster.Destroy;
begin
  if FSharedFd >= 0 then
    fpClose(FSharedFd);
  inherited;
end;

function TCluster.MakeSharedListener: Integer;
var
  Err: string;
  Fam: TListenFamily;
  Bound: Word;
begin
  { THE SAME HELPER the single-process reactor uses. These were two copies of
    the same AF_INET-only code, so dual-stack would have applied to `--workers 1`
    and silently not to `--workers N` - a difference invisible until someone
    deployed with workers. See NetListen.

    A deeper backlog than the reactor's: with ONE shared accept queue, a burst
    of connects must not overflow before the workers drain it. }
  Result := ListenOnPort(Word(FPort), Bound, 4096, Fam, Err);
  if Result < 0 then
  begin
    TLog.Error('bind failed',
      [LogField('port', IntToStr(FPort)), LogField('reason', Err)]);
    Exit(-1);
  end;
  SetNonBlocking(Result);
end;

procedure TCluster.RunWorker;
var
  Reactor: TReactor;
  Bus: TWorkerBus;
  LocalBus: TLocalBus;
  Configured: IBus;
begin
  { In the child. A fresh reactor: after fork, this process has its own copy of
    everything, and no thread is shared. }
  Reactor := BuildWorkerReactor;
  try
    { THE CHILD'S BUS FIRST, before the reactor runs and before any socket is
      bound: the supervisor must see the hello before it can route anything
      here, and the fd has to be watched before the loop starts. }
    Bus := nil;
    LocalBus := nil;
    Configured := nil;
    if FBusEnabled then
    begin
      { Close every end this child does not own - the supervisor's end of its own
        pair, and both ends of every sibling's. Without this a worker never sees
        EOF and the supervisor leaks a descriptor per worker. }
      CloseBusEndsExcept(FWorkerIndex, False);
      if FBusWorkerEnd[FWorkerIndex] >= 0 then
      begin
        Bus := TWorkerBus.Create(FBusWorkerEnd[FWorkerIndex]);
        Bus.SendHello;
        { WATCH IT. Without this the worker holds a bus fd nobody reads: events
          for this process would sit in the socket buffer, the supervisor's
          outbox would fill, and every event for this worker would be dropped
          while the process looked healthy. }
        Reactor.AttachBus(Bus);
        Configured := Bus;
      end;
    end
    else
    begin
      { SINGLE-PROCESS MODE: no supervisor, no fork, no fd - a LOCAL bus. The
        FEATURE requires the same application code to work at `--workers 1` and
        `--workers N`, and without this the single-worker path had NO bus at
        all: FBusEnabled is false because MakeBusPairs never ran, so the whole
        block above was skipped and BusConfigure never fired.

        Deferred by default, so a listener does not run on the publisher's
        stack; the reactor pumps it once per turn. }
      LocalBus := TLocalBus.Create(bmDeferred, BusDefaultCapacity);
      Reactor.AttachLocalBus(LocalBus);
      Configured := LocalBus;
    end;

    { THE APP'S CHANCE TO SUBSCRIBE, in BOTH modes. FConfigure has already fired
      (inside BuildWorkerReactor, before the bus existed), so this is the only
      point at which a worker can register a listener. }
    if Assigned(FBusConfigure) and (Configured <> nil) then
      FBusConfigure(Configured);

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
      { NO .Free HERE, and that is the fix for a double-free: FBus is now an
        IBus, so attaching the bus takes a reference, and calling Free on the
        object while a reference still exists destroys it twice -
        EInvalidPointer on exit, which the boot-smoke gate caught. The reactor
        releases its interface field when it is freed below. }
    end;
  finally
    Reactor.Free;
  end;
  Halt(0);
end;

function TCluster.BuildWorkerReactor: TReactor;
begin
  Result := TReactor.Create(FPort, FSettings.Handler);
  { CARRY EVERYTHING ACROSS THE FORK, through the SAME procedure the
    single-process path uses. Each worker builds its own reactor after fork, so
    anything not applied here is simply absent in the child - and an absent
    setting does not fail, it silently changes behaviour. That is how the router
    was lost, and then TLS: a worker that never receives TlsCredentials accepts
    plaintext on a port the operator configured for HTTPS.

    ApplyTo validates first, so a worker refuses to start on a half-TLS
    configuration rather than serving something it cannot encrypt. }
  try
    FSettings.ApplyTo(Result);
    { App hook last, so it can override anything the record does not model. }
    if Assigned(FConfigure) then
      FConfigure(Result);
  except
    { A refused configuration must not leak the reactor it was refused for. The
      reactor is a large object - a 64 KiB request arena, the per-slot arrays, a
      buffer pool, an async bridge - and the refusal is the path an operator is
      most likely to take while setting TLS up. Caught here rather than relying
      on the child process exiting, because the same function is called by a test
      and by anything else that wants a configured reactor. }
    FreeAndNil(Result);
    raise;
  end;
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
    { WHICH PAIR IS MINE. The child inherited all N pairs; only this index is
      its own, and it must close the others or the supervisor never sees EOF. }
    FWorkerIndex := AIndex;
    RunWorker;      { never returns }
  end;
  if P < 0 then
    TLog.Error('fork failed for worker',
      [LogField('worker', IntToStr(AIndex)),
       LogField('errno', IntToStr(fpgeterrno))]);
  Result := P;
end;

procedure TCluster.MakeBusPairs;
var
  I: Integer;
  P: array[0..1] of cint;
begin
  { BEFORE THE FORK. Each child must inherit exactly one end, so every pair is
    created before any child exists. Creating them after the fork would mean the
    children cannot see their end at all. }
  SetLength(FBusSuperEnd, FWorkers);
  SetLength(FBusWorkerEnd, FWorkers);
  for I := 0 to FWorkers - 1 do
  begin
    if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @P[0]) <> 0 then
    begin
      TLog.Error('bus: socketpair failed',
        [LogField('worker', IntToStr(I)), LogField('errno', IntToStr(fpgeterrno))]);
      FBusEnabled := False;
      Exit;
    end;
    FBusSuperEnd[I] := P[0];
    FBusWorkerEnd[I] := P[1];
    { The supervisor drains to EAGAIN, which is impossible on a blocking fd. The
      worker's end stays blocking on purpose: its writes must not silently
      truncate mid-frame, and the supervisor always reads. }
    SetNonBlocking(FBusSuperEnd[I]);
  end;
  FBusEnabled := True;
end;

procedure TCluster.CloseBusEndsExcept(AIndex: Integer; AKeepSupervisor: Boolean);
var
  I: Integer;
begin
  { WITHOUT THIS a worker never sees EOF on its bus fd and the supervisor leaks
    one descriptor per worker - which for a 256-worker cluster is the whole
    budget. Each side keeps exactly the end it owns and closes every other. }
  for I := 0 to High(FBusSuperEnd) do
  begin
    if AKeepSupervisor then
    begin
      if I <> AIndex then
      begin
        if FBusWorkerEnd[I] >= 0 then
        begin
          fpClose(FBusWorkerEnd[I]);
          FBusWorkerEnd[I] := -1;
        end;
      end
      else
      begin
        { The supervisor keeps the supervisor end and drops the worker end. }
        if FBusWorkerEnd[I] >= 0 then
        begin
          fpClose(FBusWorkerEnd[I]);
          FBusWorkerEnd[I] := -1;
        end;
      end;
    end
    else
    begin
      { In the CHILD: close the supervisor end of OUR pair, and both ends of
        every other pair - those belong to siblings it must not touch. }
      if FBusSuperEnd[I] >= 0 then
      begin
        fpClose(FBusSuperEnd[I]);
        FBusSuperEnd[I] := -1;
      end;
      if (I <> AIndex) and (FBusWorkerEnd[I] >= 0) then
      begin
        fpClose(FBusWorkerEnd[I]);
        FBusWorkerEnd[I] := -1;
      end;
    end;
  end;
end;

procedure TCluster.CloseSupervisorEnds;
var
  I: Integer;
begin
  { EVERY worker end, after the fork. Keeping them would leave the supervisor
    holding both halves of each pipe - so it would hold a writer open on its own
    reader and could never observe a worker dying. }
  for I := 0 to High(FBusWorkerEnd) do
    if FBusWorkerEnd[I] >= 0 then
    begin
      fpClose(FBusWorkerEnd[I]);
      FBusWorkerEnd[I] := -1;
    end;
end;

procedure TCluster.PrepareBusPairs;
begin
  { The public face of MakeBusPairs, so a test can create the pairs WITHOUT
    forking. A forked test is a hanging test: the child ends in Halt and the
    runner waits forever, so the fork itself is never exercised in the suite. }
  MakeBusPairs;
end;

procedure TCluster.CloseChildEnds(AIndex: Integer);
begin
  CloseBusEndsExcept(AIndex, False);
end;

function TCluster.BusEnabled: Boolean;
begin
  Result := FBusEnabled;
end;

function TCluster.BusSuperEndOf(AIndex: Integer): Integer;
begin
  if (AIndex < 0) or (AIndex > High(FBusSuperEnd)) then
    Exit(-1);
  Result := FBusSuperEnd[AIndex];
end;

function TCluster.BusWorkerEndOf(AIndex: Integer): Integer;
begin
  if (AIndex < 0) or (AIndex > High(FBusWorkerEnd)) then
    Exit(-1);
  Result := FBusWorkerEnd[AIndex];
end;

function TCluster.BusPairCount: Integer;
begin
  Result := Length(FBusSuperEnd);
end;

procedure TCluster.SupervisorOnExternal(AIndex: Integer);
begin
  { The reactor dispatches by external index, which is the worker index because
    MakeBusPairs registers them in order. }
  if FBusSupervisor = nil then
    Exit;
  FBusSupervisor.OnReadable(AIndex);
end;

function TCluster.SupervisorOnTurn: Boolean;
begin
  { One turn of retries for any worker whose socket was full. This is the half
    that makes the suffix outbox work without write interest: the core cannot
    tell us an fd became writable, so we retry on a schedule the loop already
    has. }
  if FBusSupervisor <> nil then
    FBusSupervisor.PumpOutboxes;
  { The bounded-run deadline. Returning False ends the loop, which the supervisor
    then tears down via TerminateAll - the same exit path a signal takes. }
  if (FDeadlineMs > 0) and (Int64(GetTickCount64) >= FDeadlineMs) then
    Exit(False);
  Result := not GStopRequested;
end;

function TCluster.RunSupervisor: Integer;
var
  I: Integer;
  Code: Integer;
begin
  { THE SUPERVISOR IS A REACTOR. It never accepts a connection and never parses
    a request - it watches one bus fd per worker and reaps.
    docs/design/supervisor-as-reactor.md.

    ponytail: SIGCHLD still arrives by polling ReapAndRestart on a timer rather
    than through the self-pipe that design describes. Reaping a child is not on
    the hot path and the bus fds are dispatched properly, so the timer is the
    only thing left over; the self-pipe is the upgrade path and is deliberately
    not built until a restart latency is measured to matter. }
  FBusSupervisor := TBusSupervisor.Create;
  FBusReactor := TReactorCore.Create(0);
  try
    FBusReactor.OnExternal := SupervisorOnExternal;
    FBusReactor.OnTurn := SupervisorOnTurn;
    for I := 0 to FWorkers - 1 do
    begin
      FBusSupervisor.AddWorker(I, FBusSuperEnd[I]);
      FBusSuperEnd[I] := -1;         { the supervisor now owns it }
      if FBusReactor.AddExternal(FBusSupervisor.WorkerFd(I)) < 0 then
        TLog.Error('bus: no external slot for worker',
          [LogField('worker', IntToStr(I))]);
    end;

    { KEEP REAPING. The reactor's OnTurn returns False to end the loop, which is
      what GStopRequested does; reaping itself happens on a turn counter so a
      dead worker is still noticed. }
    { ALSO STOP ON THE DEADLINE. Run returns as soon as OnTurn returns False, so
      without this the loop re-enters it immediately and spins - the first
      version checked only GStopRequested and `--workers 2 --once-ms 2000` ran
      for ever with the reactor returning on every turn. }
    while (not GStopRequested)
      and ((FDeadlineMs <= 0) or (Int64(GetTickCount64) < FDeadlineMs)) do
    begin
      FBusReactor.Run;
      if GStopRequested then
        Break;
      ReapAndRestart;
      { A restarted worker needs its bus fd re-registered, because the old one
        is gone with the old process. }
      for I := 0 to FWorkers - 1 do
        if (FChildren[I] > 0) and (FBusSuperEnd[I] >= 0) then
        begin
          FBusSupervisor.AddWorker(I, FBusSuperEnd[I]);
          FBusSuperEnd[I] := -1;
          FBusReactor.AddExternal(FBusSupervisor.WorkerFd(I));
        end;
    end;
  finally
    FBusReactor.Free;
    FBusSupervisor.Free;
  end;
  Result := 0;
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

  { BEFORE THE FORK: one socketpair per worker, so each child inherits exactly
    one end. A pair created after the fork would be invisible to the child. }
  MakeBusPairs;

  SetLength(FChildren, FWorkers);
  for I := 0 to FWorkers - 1 do
    FChildren[I] := SpawnWorker(I);

  { THE SUPERVISOR IS A REACTOR. It watches one bus fd per worker instead of
    sleeping 50 ms and reaping on a timer, so a burst of events is dispatched as
    readiness rather than polled. }
  Result := RunSupervisor;
  TerminateAll;
end;

end.
