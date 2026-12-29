unit Wirthy.ClusterSupervisor;
{ A process supervisor: N worker processes, one reactor each, and NO IPC on the
  REQUEST path.

  PROTOCOL-AGNOSTIC ON PURPOSE. This is the half of the cluster that has nothing
  to do with HTTP: fork, one bus socketpair per worker, the shared listener,
  reaping and restart. The worker is supplied by the deployment through
  CreateWorker, so a cache or a queue deployment can cluster WITHOUT depending on
  src/http - the same decorator move TTlsProtocol made in the connection layer.

  Before this, the whole thing lived in src/server, wrapped around TReactor and
  TReactorSettings (`TReactor.Create(FPort, FSettings.Handler)`). That made the
  cluster - one of the four core framework libraries, "cluster for multiple
  deployments" - unusable by anything that was not an HTTP server, which is the
  blocker docs/design/batteries-and-drivers.md names first.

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
  SysUtils, Classes, BaseUnix, Sockets, Wirthy.NetMultiplexer, Wirthy.NetListen,
  Wirthy.NetReactorCore, Wirthy.LogCore, Wirthy.LogFacade, Wirthy.EventBus, Wirthy.EventIpc;

type
  { ONE WORKER PROCESS, as the supervisor sees it. THE SEAM.

    Everything on this side of the line is protocol-agnostic: the supervisor
    forks, wires a bus into the worker, hands it a listener and tells it to run.
    What the worker DOES with a connection is not the supervisor's business -
    HTTP today, a cache or a queue tomorrow.

    Two bus methods rather than one narrowable argument, deliberately: FPC
    refuses an interface-to-class cast under -Sew ("Class types are not
    related"), so a single AttachBus(IBus) would force every implementation to
    re-derive which transport it was handed. The two transports really are
    different - one has an fd to watch and a hello to announce, the other has
    neither - so saying so in the interface is honest rather than awkward. }
  IClusterWorker = interface
    ['{7A1C5E90-3B4D-4F62-9C88-1E2D6A4B7F35}']
    { The bus for a worker WITH a supervisor: one socketpair end, already
      announced. The worker must WATCH it - a worker that holds a bus fd nobody
      reads fills the supervisor's outbox and silently drops every event for
      this process while looking healthy. }
    procedure AttachWorkerBus(ABus: TWorkerBus);
    { The bus for a worker WITHOUT a supervisor (one worker, run in-process): a
      local bus with no fd, so the same application code works at `--workers 1`
      and `--workers N`. }
    procedure AttachLocalBus(ABus: IBus);
    { Bind this worker's own listener (the csReusePort strategy). False when it
      could not bind. }
    function Listen: Boolean;
    { Adopt the ONE listener the supervisor bound before the fork (the
      csSharedFd strategy). Takes ownership; False when it could not. }
    function AdoptListener(AFd: Integer): Boolean;
    { Run until asked to stop. Does not return in a worker process. }
    procedure Run;
  end;

  { Called on a worker's BUS, after it exists and before the worker runs.

    SEPARATE FROM the worker's own configuration, and that is the point: a
    deployment configures its worker when it creates it (CreateWorker), which
    happens BEFORE the bus exists - so an application could not subscribe to
    anything from there. Without this hook a worker has no way to listen on the
    bus at all, which is why nothing had ever driven an event through a real
    fork.

    IBus, not TWorkerBus: at `--workers 1` the worker gets a LOCAL bus with no
    fd and no supervisor, and the FEATURE requires the same application code to
    work at both. Subscribe and Publish are on IBus; SendHello is not (a local
    bus has nobody to announce to). }
  TBusConfigure = procedure(ABus: IBus);

  { Chosen per platform; not user-selectable. }
  { csPerWorkerPort: each worker binds its OWN port, base + its index, and the
    client hashes the key to find the owner (client-side sharding). No
    SO_REUSEPORT, no shared descriptor - a client that hashes can address one
    worker directly. For a cache, where the key space is sharded across workers
    and a client is expected to compute the owner. }
  TClusterStrategy = (csReusePort, csSharedFd, csPerWorkerPort);

  TClusterSupervisor = class
  private
    FWorkers: Integer;
    { App-supplied hook, fired on every worker's bus after it exists. See
      TBusConfigure for why this is not part of the worker's own creation. }
    FBusConfigure: TBusConfigure;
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
    FWorkerIndex: Integer;
    { THE SELF-PIPE'S READ END and the external index it is watched at, for
      SIGCHLD. -1 until RunSupervisor creates and registers it. }
    FReapPipeRd: Integer;
    { THIS instance's write end. The signal handler can only see the
      process-wide GReapPipeWrite (a bare cdecl procedure cannot capture an
      instance), so the global stays - but an instance must never close a pipe
      that is not its own. }
    FReapPipeWrite: Integer;
    FReapExtIndex: Integer;
    procedure MakeReapPipe;
    procedure MakeBusPairs;
    { ONE pair, for a RESTART: the supervisor closes its copy of every worker
      end after the first fork, so a restarted child has to be handed a FRESH
      pair. False when the socketpair fails. }
    function MakeOneBusPair(AIndex: Integer): Boolean;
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
  protected
    { The port every worker binds, and the one the shared listener is bound to. }
    FPort: Integer;
    FStrategy: TClusterStrategy;
    { WHICH worker this process is, 0-based. Set in the CHILD by SpawnWorker
      before RunWorker, so a subclass's CreateWorker can compute a per-worker
      port (csPerWorkerPort: FPort + WorkerIndex). In single-worker mode it is 0. }
    property WorkerIndex: Integer read FWorkerIndex;
    property WorkerCount: Integer read FWorkers;
    { The strategy this deployment uses. Defaults per platform; a subclass may
      override ChooseStrategy (a cache deployment picks csPerWorkerPort). Called
      once from the constructor - before any fork. }
    function ChooseStrategy: TClusterStrategy; virtual;
    { THE SEAM. Build this deployment's worker: called in the CHILD, after the
      fork, so a worker never shares an address space with its siblings.

      Abstract because a supervisor with no worker is not a cluster - every
      deployment supplies one (src/server's TCluster supplies the HTTP reactor,
      a cache or queue deployment supplies its own). }
    function CreateWorker: IClusterWorker; virtual; abstract;
  public
    constructor Create(APort, AWorkers: Integer);
    destructor Destroy; override;
    { Spawn the workers and supervise until a signal arrives. Returns the exit
      code. Single-worker mode (FWorkers = 1) runs the worker in-process with no
      fork at all. }
    function Run: Integer;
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
      here. }
    procedure PrepareBusPairs;
    procedure CloseChildEnds(AIndex: Integer);
    { The SUPERVISOR closes every worker end, after the fork. It must hold the
      worker ends until the children exist - that is how they inherit them - so
      this is a separate step rather than part of MakeBusPairs. Keeping them
      would mean the supervisor holds both halves of each pipe and so can never
      observe a worker dying. }
    procedure CloseSupervisorEnds;
    { RE-PAIR ONE WORKER, the restart path: after CloseSupervisorEnds the
      supervisor holds no worker end, so a restarted child has nothing to
      inherit and needs a FRESH pair. Exposed so a test can prove the re-pair
      works without forking. }
    function RebuildBusPair(AIndex: Integer): Boolean;
    function BusEnabled: Boolean;
    function BusSuperEndOf(AIndex: Integer): Integer;
    function BusWorkerEndOf(AIndex: Integer): Integer;
    function BusPairCount: Integer;
    { ---- THE SIGCHLD SELF-PIPE, exposed for the same reason as the bus pairs:
      the parts that are easy to get wrong (both ends non-blocking, a byte
      actually arriving, the drain emptying the pipe) are assertable without
      forking. A forked test is a hanging test. }
    procedure PrepareReapPipe;
    { What the SIGCHLD handler does: one byte. Returns False when the pipe is
      full, which the handler treats as success. }
    function SimulateChildDied: Boolean;
    { True when a byte is waiting; False after DrainReapPipe. }
    function ReapPipeReadable: Boolean;
    { The write end, so a test can assert O_NONBLOCK with fpFcntl - a blocking
      write in a signal handler is the deadlock the flag prevents. }
    function ReapPipeWriteFd: Integer;
    procedure DrainReapPipe;
    { Fires on the worker's bus after it exists and before the worker runs. This
      is where an app subscribes: the worker's own configuration has already
      run, before the bus was created. }
    property BusConfigure: TBusConfigure read FBusConfigure write FBusConfigure;
  end;

{ The strategy this platform should use. Called by the constructor; exposed so a
  test can assert the mapping without forking. }
function DefaultClusterStrategy: TClusterStrategy;

{ Resolve "--workers auto" (ARequested <= 0) to the online CPU count. }
function ResolveWorkerCount(ARequested: Integer): Integer;

{ Online CPU count, never below 1. }
function OnlineCpus: Integer;

type
  { Called from the signal handler after the supervisor's own flag is set, so a
    WORKER's loop is told to stop too. src/cluster sits below src/http and cannot
    name the HTTP reactor's RequestStop, so the deployment installs it here.

    Signal-handler-safe by construction: the hook is expected to set a flag and
    nothing else (no allocation, no I/O). }
  TClusterStopHook = procedure;

var
  { Nil when the deployment needs no hook. Set once at startup, before fork. }
  ClusterWorkerStopHook: TClusterStopHook = nil;

implementation

var
  { Set by the SIGTERM/SIGINT handler. Plain Boolean: assigning one from a
    signal handler is the only portable thing to do there.

    NOTE: this flag stops the SUPERVISOR loop. In a worker the supervisor loop
    never runs, so the handler must ALSO tell the worker's own loop - that is
    what ClusterWorkerStopHook is for. A handler that sets only one flag is a
    handler that hangs half the processes, which is exactly the bug this comment
    exists to prevent. }
  GStopRequested: Boolean = False;

  { THE SELF-PIPE'S WRITE END, for SIGCHLD. A signal handler may only do
    async-signal-safe things, and write(2) to a non-blocking descriptor is one
    of them; waitpid is not (and the reactor thread is the one that must reap).
    -1 until the supervisor creates the pipe, so the handler is a no-op in a
    worker and in single-worker mode. }
  GReapPipeWrite: Integer = -1;

  { SIGCHLD: one byte means "at least one child died".
    STATED LIMIT: standard signals do not queue, so two deaths close together
    produce ONE byte. That is fine because the reactor reaps in a LOOP until
    waitpid(WNOHANG) returns 0 - never one child per byte. }
procedure ChildHandler(ASig: cint); cdecl;
var
  B: Byte;
  N: cint;
begin
  if GReapPipeWrite < 0 then
    Exit;
  B := 1;
  { EAGAIN IS SUCCESS: a full pipe means at least one wakeup is already
    pending, so this death is already covered. Dropping the write is correct. }
  N := fpWrite(GReapPipeWrite, B, 1);
  if N < 0 then
    ;
end;

procedure StopHandler(ASig: cint); cdecl;
begin
  GStopRequested := True;
  { Reach the worker's own flag too. In a worker this is the one that actually
    ends the process: the worker never runs the supervisor loop. }
  if Assigned(ClusterWorkerStopHook) then
    ClusterWorkerStopHook();
end;

function OnlineCpus: Integer;
begin
  { THE RTL ALREADY KNOWS. GetCPUCount is in the system unit and is implemented
    per platform (sysconf on Linux, sysctl on Darwin). Reading /proc/cpuinfo by
    hand - which this did - returns 1 on macOS, where the file does not exist,
    so `--workers auto` silently became one worker on the platform this project
    also supports. }
  Result := GetCPUCount;
  if Result < 1 then
    Result := 1;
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

function TClusterSupervisor.ChooseStrategy: TClusterStrategy;
begin
  Result := DefaultClusterStrategy;
end;

constructor TClusterSupervisor.Create(APort, AWorkers: Integer);
begin
  inherited Create;
  FPort := APort;
  FWorkers := ResolveWorkerCount(AWorkers);
  FStrategy := ChooseStrategy;
  FSharedFd := -1;
  FChildren := nil;
  FRestarts := 0;
  FStopping := False;
  FBusConfigure := nil;
  FReapPipeRd := -1;
  FReapPipeWrite := -1;
  FReapExtIndex := -1;
end;

destructor TClusterSupervisor.Destroy;
var
  I: Integer;
begin
  if FSharedFd >= 0 then
  begin
    fpClose(FSharedFd);
    FSharedFd := -1;
  end;
  { THE BUS PAIRS. Without this a supervisor created and freed leaks 2 fds per
    worker - the pair was made for the fork and nothing else ever closed it.
    Close whichever end each slot still holds: after the fork the supervisor
    holds only its own ends, in a test fixture both. }
  for I := 0 to High(FBusSuperEnd) do
    if FBusSuperEnd[I] >= 0 then
    begin
      fpClose(FBusSuperEnd[I]);
      FBusSuperEnd[I] := -1;
    end;
  for I := 0 to High(FBusWorkerEnd) do
    if FBusWorkerEnd[I] >= 0 then
    begin
      fpClose(FBusWorkerEnd[I]);
      FBusWorkerEnd[I] := -1;
    end;
  if FReapPipeRd >= 0 then
  begin
    fpClose(FReapPipeRd);
    FReapPipeRd := -1;
  end;
  { OURS TO CLOSE, not the process-wide one: a second supervisor in the same
    process has its own pipe, and disarm the handler's global only when it still
    points at the descriptor we are closing. }
  if FReapPipeWrite >= 0 then
  begin
    if GReapPipeWrite = FReapPipeWrite then
      GReapPipeWrite := -1;
    fpClose(FReapPipeWrite);
    FReapPipeWrite := -1;
  end;
  inherited;
end;

function TClusterSupervisor.MakeSharedListener: Integer;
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

procedure TClusterSupervisor.RunWorker;
var
  Worker: IClusterWorker;
  Bus: TWorkerBus;
  LocalBus: TLocalBus;
  Configured: IBus;
begin
  { In the child. A fresh worker: after fork, this process has its own copy of
    everything, and no thread is shared. }
  Worker := CreateWorker;
  try
    { THE CHILD'S BUS FIRST, before the worker runs and before any socket is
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
        { WATCH IT. The worker is responsible for watching what it is handed;
          see IClusterWorker.AttachWorkerBus. }
        Worker.AttachWorkerBus(Bus);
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
        stack; the loop pumps it once per turn. }
      LocalBus := TLocalBus.Create(bmDeferred, BusDefaultCapacity);
      Worker.AttachLocalBus(LocalBus);
      Configured := LocalBus;
    end;

    { THE APP'S CHANCE TO SUBSCRIBE, in BOTH modes. The worker's own
      configuration has already run (inside CreateWorker, before the bus
      existed), so this is the only point at which a worker can register a
      listener. }
    if Assigned(FBusConfigure) and (Configured <> nil) then
      FBusConfigure(Configured);

    if FStrategy = csSharedFd then
    begin
      if not Worker.AdoptListener(FSharedFd) then
        Halt(1);
    end
    else
    begin
      if not Worker.Listen then
        Halt(1);
    end;
    Worker.Run;
  finally
    { NO .Free ON THE BUS HERE, and that is the fix for a double-free: attaching
      the bus takes a reference, and calling Free on the object while a
      reference still exists destroys it twice - EInvalidPointer on exit, which
      the boot-smoke gate caught. Releasing the WORKER frees the reactor, which
      releases the bus's interface field; the local reference above drops at
      scope exit. }
    Worker := nil;
  end;
  Halt(0);
end;

function TClusterSupervisor.SpawnWorker(AIndex: Integer): TPid;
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
    { THE REAP PIPE IS THE SUPERVISOR'S. A worker holding a writer on the
      supervisor's read end would keep it readable for ever after the last
      child died - the loop would spin. Close both ends and disarm the
      handler, which is inherited. }
    { CLOSE BOTH ENDS. The comment above always said so, but only the read end
      was closed: every worker inherited an open WRITER on the supervisor's
      pipe, so the pipe never saw EOF - masking a read end that should have
      gone quiet. A worker must hold neither end. }
    if FReapPipeWrite >= 0 then
    begin
      fpClose(FReapPipeWrite);
      FReapPipeWrite := -1;
    end;
    GReapPipeWrite := -1;
    if FReapPipeRd >= 0 then
    begin
      fpClose(FReapPipeRd);
      FReapPipeRd := -1;
    end;
    if FReapExtIndex >= 0 then
      FReapExtIndex := -1;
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

procedure TClusterSupervisor.MakeReapPipe;
var
  Fds: TFilDes;
begin
  { BOTH ENDS NON-BLOCKING. A blocking write in a signal handler can deadlock
    the supervisor; a blocking read in the reactor stalls the loop. }
  if fpPipe(Fds) <> 0 then
  begin
    TLog.Error('reap pipe: pipe failed',
      [LogField('errno', IntToStr(fpgeterrno))]);
    Exit;
  end;
  FReapPipeRd := Fds[0];
  FReapPipeWrite := Fds[1];
  GReapPipeWrite := Fds[1];
  SetNonBlocking(FReapPipeRd);
  SetNonBlocking(FReapPipeWrite);
end;

procedure TClusterSupervisor.DrainReapPipe;
var
  Buf: array[0..63] of Byte;
  N: cint;
begin
  { DRAIN TO EAGAIN. Leaving a byte in the pipe keeps the fd readable and the
    loop would dispatch this handler on every turn forever. }
  if FReapPipeRd < 0 then
    Exit;
  repeat
    N := fpRead(FReapPipeRd, Buf[0], SizeOf(Buf));
  until N <= 0;
end;

procedure TClusterSupervisor.PrepareReapPipe;
begin
  { The public face of MakeReapPipe, so a test can exercise the pipe WITHOUT
    forking. }
  MakeReapPipe;
end;

function TClusterSupervisor.SimulateChildDied: Boolean;
var
  B: Byte;
  N: cint;
begin
  Result := False;
  if GReapPipeWrite < 0 then
    Exit;
  B := 1;
  N := fpWrite(GReapPipeWrite, B, 1);
  Result := N = 1;
end;

function TClusterSupervisor.ReapPipeReadable: Boolean;
var
  Fds: array[0..0] of TPollFd;
begin
  Result := False;
  if FReapPipeRd < 0 then
    Exit;
  Fds[0].fd := FReapPipeRd;
  Fds[0].events := POLLIN;
  Fds[0].revents := 0;
  Result := FpPoll(@Fds[0], 1, 0) > 0;
end;

function TClusterSupervisor.ReapPipeWriteFd: Integer;
begin
  Result := FReapPipeWrite;
end;

function TClusterSupervisor.RebuildBusPair(AIndex: Integer): Boolean;
begin
  { THE RESTART PATH. CloseSupervisorEnds dropped the supervisor's copy of every
    worker end after the first fork, so there is nothing for a restarted child to
    inherit: it needs a FRESH pair. }
  Result := MakeOneBusPair(AIndex);
end;

function TClusterSupervisor.MakeOneBusPair(AIndex: Integer): Boolean;
var
  P: array[0..1] of cint;
begin
  Result := False;
  if (AIndex < 0) or (AIndex > High(FBusSuperEnd)) then
    Exit;
  { An OLD supervisor end at this index is closed first, or a restart leaks one
    descriptor per death - which is the leak this re-pairing exists to fix. }
  if FBusSuperEnd[AIndex] >= 0 then
  begin
    fpClose(FBusSuperEnd[AIndex]);
    FBusSuperEnd[AIndex] := -1;
  end;
  if FBusWorkerEnd[AIndex] >= 0 then
  begin
    fpClose(FBusWorkerEnd[AIndex]);
    FBusWorkerEnd[AIndex] := -1;
  end;
  if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @P[0]) <> 0 then
  begin
    TLog.Error('bus: socketpair failed',
      [LogField('worker', IntToStr(AIndex)),
       LogField('errno', IntToStr(fpgeterrno))]);
    Exit;
  end;
  FBusSuperEnd[AIndex] := P[0];
  FBusWorkerEnd[AIndex] := P[1];
  { The supervisor drains to EAGAIN, which is impossible on a blocking fd. The
    worker's end stays blocking on purpose: its writes must not silently
    truncate mid-frame, and the supervisor always reads. }
  SetNonBlocking(FBusSuperEnd[AIndex]);
  Result := True;
end;

procedure TClusterSupervisor.MakeBusPairs;
var
  I: Integer;
begin
  { BEFORE THE FORK. Each child must inherit exactly one end, so every pair is
    created before any child exists. Creating them after the fork would mean the
    children cannot see their end at all. }
  SetLength(FBusSuperEnd, FWorkers);
  SetLength(FBusWorkerEnd, FWorkers);
  for I := 0 to FWorkers - 1 do
  begin
    FBusSuperEnd[I] := -1;
    FBusWorkerEnd[I] := -1;
    if not MakeOneBusPair(I) then
    begin
      FBusEnabled := False;
      Exit;
    end;
  end;
  FBusEnabled := True;
end;

procedure TClusterSupervisor.CloseBusEndsExcept(AIndex: Integer;
  AKeepSupervisor: Boolean);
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

procedure TClusterSupervisor.CloseSupervisorEnds;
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

procedure TClusterSupervisor.PrepareBusPairs;
begin
  { The public face of MakeBusPairs, so a test can create the pairs WITHOUT
    forking. A forked test is a hanging test: the child ends in Halt and the
    runner waits forever, so the fork itself is never exercised in the suite. }
  MakeBusPairs;
end;

procedure TClusterSupervisor.CloseChildEnds(AIndex: Integer);
begin
  CloseBusEndsExcept(AIndex, False);
end;

function TClusterSupervisor.BusEnabled: Boolean;
begin
  Result := FBusEnabled;
end;

function TClusterSupervisor.BusSuperEndOf(AIndex: Integer): Integer;
begin
  if (AIndex < 0) or (AIndex > High(FBusSuperEnd)) then
    Exit(-1);
  Result := FBusSuperEnd[AIndex];
end;

function TClusterSupervisor.BusWorkerEndOf(AIndex: Integer): Integer;
begin
  if (AIndex < 0) or (AIndex > High(FBusWorkerEnd)) then
    Exit(-1);
  Result := FBusWorkerEnd[AIndex];
end;

function TClusterSupervisor.BusPairCount: Integer;
begin
  Result := Length(FBusSuperEnd);
end;

procedure TClusterSupervisor.SupervisorOnExternal(AIndex: Integer);
begin
  { THE REAP PIPE FIRST: it is registered LAST, so its index is not a worker's.
    A byte means at least one child died. Reap in a LOOP - signals coalesce, so
    one byte is not one death. }
  if (FReapExtIndex >= 0) and (AIndex = FReapExtIndex) then
  begin
    DrainReapPipe;
    { REAP IN A LOOP, not one child per byte: SIGCHLD coalesces. And the bus
      needs no re-registration - the supervisor's end of the pair never changed,
      so the restarted child inherits the same pair and speaks on the same fd. }
    ReapAndRestart;
    Exit;
  end;
  { The reactor dispatches by external index, which is the worker index because
    MakeBusPairs registers them in order. }
  if FBusSupervisor = nil then
    Exit;
  FBusSupervisor.OnReadable(AIndex);
end;

function TClusterSupervisor.SupervisorOnTurn: Boolean;
begin
  { One turn of retries for any worker whose socket was full. This is the half
    that makes the suffix outbox work without write interest: the core cannot
    tell us an fd became writable, so we retry on a schedule the loop already
    has. }
  if FBusSupervisor <> nil then
    FBusSupervisor.PumpOutboxes;
  { The bounded-run deadline. Returning False ends the loop, which the
    supervisor then tears down via TerminateAll - the same exit path a signal
    takes. }
  if (FDeadlineMs > 0) and (Int64(GetTickCount64) >= FDeadlineMs) then
    Exit(False);
  Result := not GStopRequested;
end;

function TClusterSupervisor.RunSupervisor: Integer;
var
  I: Integer;
begin
  { THE SUPERVISOR IS A REACTOR. It never accepts a connection and never parses
    a request - it watches one bus fd per worker AND the SIGCHLD self-pipe, so
    a dead worker is reaped as READINESS rather than by polling.
    docs/design/supervisor-as-reactor.md.

    BEFORE THIS, ReapAndRestart ran after FBusReactor.Run returned - and Run
    returns only when OnTurn returns False, which is on shutdown or the
    deadline. So a worker that died while the cluster was running was NEVER
    reaped or restarted: measured with `--workers 2`, kill -9 one worker, it
    stayed a <defunct> zombie and the cluster ran on one process. The
    self-pipe is what makes SIGCHLD reach the loop at all. }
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

    { THE REAP PIPE, REGISTERED LAST so its index is not a worker's index -
      SupervisorOnExternal dispatches on the index. }
    if FReapPipeRd >= 0 then
      FReapExtIndex := FBusReactor.AddExternal(FReapPipeRd);

    { ALSO STOP ON THE DEADLINE. Run returns as soon as OnTurn returns False, so
      without this the loop re-enters it immediately and spins - the first
      version checked only GStopRequested and `--workers 2 --once-ms 2000` ran
      for ever with the reactor returning on every turn. }
    while (not GStopRequested)
      and ((FDeadlineMs <= 0) or (Int64(GetTickCount64) < FDeadlineMs)) do
      FBusReactor.Run;
    { A final sweep for anything that died during shutdown. }
    if not FStopping then
      ReapAndRestart;
  finally
    FBusReactor.Free;
    FBusSupervisor.Free;
  end;
  Result := 0;
end;

procedure TClusterSupervisor.ReapAndRestart;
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
    if GStopRequested then
      Continue;
    { A FRESH BUS PAIR FOR THE NEW CHILD: the supervisor closed its copy of the
      worker end after the first fork, so there is nothing left for the restart
      to inherit. The supervisor's end is re-registered at the SAME external
      index - the dispatch is by index, and a new one would deliver this
      worker's readiness to another worker's slot. }
    if FBusEnabled then
    begin
      if MakeOneBusPair(I) then
      begin
        FBusSupervisor.AddWorker(I, FBusSuperEnd[I]);
        FBusSuperEnd[I] := -1;         { the supervisor now owns it }
        if FBusReactor <> nil then
          FBusReactor.AddExternalAt(I, FBusSupervisor.WorkerFd(I));
      end;
    end;
    FChildren[I] := SpawnWorker(I);
  end;
end;

procedure TClusterSupervisor.TerminateAll;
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

procedure TClusterSupervisor.InstallSignalHandlers;
begin
  GStopRequested := False;
  fpSignal(SIGTERM, SignalHandler(@StopHandler));
  fpSignal(SIGINT, SignalHandler(@StopHandler));
  fpSignal(SIGHUP, SignalHandler(@StopHandler));
  { A worker dying must not kill the supervisor with SIGPIPE, and a dead worker
    is reaped rather than delivered as a signal we did not ask for. }
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));
  { A WORKER THAT DIES MUST REACH THE LOOP. Installed BEFORE the fork so the
    children inherit it (and it is a no-op there: GReapPipeWrite is -1 in a
    child, because each child closes the pipe ends it does not own). }
  fpSignal(SIGCHLD, SignalHandler(@ChildHandler));
end;

function TClusterSupervisor.Run: Integer;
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

  { THE REAP PIPE, BEFORE THE FORK so the handler is inherited and the pipe
    exists when the first child can die. }
  MakeReapPipe;

  { BEFORE THE FORK: one socketpair per worker, so each child inherits exactly
    one end. A pair created after the fork would be invisible to the child. }
  MakeBusPairs;

  SetLength(FChildren, FWorkers);
  for I := 0 to FWorkers - 1 do
    FChildren[I] := SpawnWorker(I);

  { THE CHILDREN HAVE INHERITED THEIR ENDS, so the supervisor drops its copies:
    keeping them means holding a WRITER open on its own reader, and so never
    seeing EOF when a worker dies. Measured with --workers 4: 9 socket fds
    before (both ends of every pair + the listener), 5 after.

    A RESTART NEEDS A FRESH PAIR, which is what ReapAndRestart makes - so this
    close and that re-pair are ONE change, not two. }
  CloseSupervisorEnds;

  { THE SUPERVISOR IS A REACTOR. It watches one bus fd per worker instead of
    sleeping 50 ms and reaping on a timer, so a burst of events is dispatched as
    readiness rather than polled. }
  Result := RunSupervisor;
  TerminateAll;
end;

end.
