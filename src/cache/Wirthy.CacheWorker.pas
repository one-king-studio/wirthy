unit Wirthy.CacheWorker;
{ The cache worker: one reactor, one store, one maker, one listener
  (docs/features/Cache/).

  IT NEEDS NO HTTP TO EXIST. IClusterWorker is in src/cluster (index 8), BELOW
  cache - so a cache deployment clusters without depending on src/http. That is
  the whole point of the feature and the reason the worker hook was lifted out of
  src/server first.

  THE SWEEP IS AN OnTurn HOOK. The reactor waits up to 100 ms per turn, so a
  quiet server still reclaims expired keys: the store's bounded rotating sweep
  runs once per turn, which is what makes an unread expired key disappear. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.ClusterSupervisor, Wirthy.EventBus, Wirthy.EventIpc,
  Wirthy.NetReactorCore, Wirthy.CacheStore, Wirthy.CacheProtocol,
  Wirthy.CacheHost;

type
  { A cache worker. }
  TCacheWorker = class(TInterfacedObject, IClusterWorker)
  private
    FStore: TCacheStore;
    FMaker: TCacheMaker;
    FCore: TReactorCore;
    FPort: Integer;
    FStoreConfig: TCacheStoreConfig;
    { THE PARK SEAM. The worker's IProtocolHost - a work pool plus the slot
      table an outcome is stowed in. It attaches itself to FCore in its
      constructor, so every protocol the core creates is handed it. }
    FHost: TCacheHost;
    { The bus, and NOTHING TO DO WITH IT: a cache worker publishes no events in
      v1. Stored because the supervisor's contract says a worker that holds a
      bus fd nobody reads will silently drop every event for it - a later
      keyspace-notification feature has somewhere to attach. }
    FBus: IBus;
    FBoundPort: Integer;
    FBindHost: string;
    FDeadlineMs: Int64;
    FStopping: Boolean;
    function OnTurn: Boolean;
    { A registered external fd became ready. There is one: the work pool's
      wake fd, which the core dispatches by index so a job's completion
      arrives as ordinary readiness on the reactor thread. }
    procedure OnExternal(AIndex: Integer);
  public
    constructor Create(APort: Integer; const AStoreConfig: TCacheStoreConfig);
    destructor Destroy; override;
    procedure AttachWorkerBus(ABus: TWorkerBus);
    procedure AttachLocalBus(ABus: IBus);
    function Listen: Boolean;
    function AdoptListener(AFd: Integer): Boolean;
    procedure Run;
    procedure Stop;
    property BoundPort: Integer read FBoundPort;
    { The park seam the worker supplies to every protocol it creates. Exposed so
      a test can assert the wiring without a socket. }
    property ParkHost: TCacheHost read FHost;
    { An absolute GetTickCount64 deadline, the same knob TClusterSupervisor has
      and for the same reason: an unbounded run hangs the gate. }
    property DeadlineMs: Int64 read FDeadlineMs write FDeadlineMs;
    property Store: TCacheStore read FStore;
    { WHICH ADDRESS THE LISTENER BINDS. Loopback by default - v1 has no auth, so
      the bind address IS the control (SPEC decision 12). Set it to '' to expose
      the cache on every interface, deliberately. }
    property BindHost: string read FBindHost write FBindHost;
  end;

  { The supervisor that builds one. CreateWorker is the seam; this override is
    the whole of a cache deployment's clustering. }
  TCacheClusterSupervisor = class(TClusterSupervisor)
  private
    FStoreConfig: TCacheStoreConfig;
    { ONE BUDGET FOR THE WHOLE INSTANCE, created in the constructor - which is
      BEFORE the fork, and that is load-bearing: a budget created in the child
      would be a different block in every worker, which is the N x MaxBytes bug
      this exists to fix. }
    FBudget: TCacheBudget;
    { True when THIS supervisor made the budget (so it frees it); false when the
      config supplied it and the caller owns it. }
    FOwnsBudget: Boolean;
  public
    constructor Create(APort, AWorkers: Integer; const AStoreConfig: TCacheStoreConfig);
    destructor Destroy; override;
    { THE SEAM, exposed so the budget wiring can be ASSERTED without forking: a
      forked test hangs the runner (see TClusterSupervisor's own note). }
    function BuildWorker: TCacheWorker;
    { Build the worker that would be index AIndex, so a test can bind two of
      them without forking and assert they listen on distinct ports. }
    function BuildWorkerAt(AIndex: Integer): TCacheWorker;
    { The port worker AIndex binds: base + index when a base port was given. }
    function PortOf(AIndex: Integer): Integer;
    property Budget: TCacheBudget read FBudget;
  protected
    { PER-WORKER PORTS. The cache is sharded by key: the client hashes with
      CacheKeyHash/CacheOwnerOf and must be able to reach the OWNER, so each
      worker binds base + its index. SO_REUSEPORT would give one address and
      the kernel's choice - a client could not pick a worker. }
    function ChooseStrategy: TClusterStrategy; override;
    function CreateWorker: IClusterWorker; override;
  end;

implementation

constructor TCacheWorker.Create(APort: Integer;
  const AStoreConfig: TCacheStoreConfig);
var
  PCfg: TCacheProtocolConfig;
begin
  inherited Create;
  FPort := APort;
  FStoreConfig := AStoreConfig;
  FStore := TCacheStore.Create(AStoreConfig);
  PCfg := DefaultCacheProtocolConfig(FStore);
  FMaker := TCacheMaker.Create(FStore, PCfg);
  FCore := TReactorCore.Create(APort);
  { THE PARK SEAM, BEFORE the factory: the host attaches itself to FCore in its
    constructor, so every TCacheProtocol the core creates is handed it - and a
    protocol that parks on a SQLite job has something to park ON. The work pool
    inside it is created on first park, so a memory-mode worker pays nothing. }
  FHost := TCacheHost.Create(FCore);
  FCore.OnExternal := OnExternal;
  { LOOPBACK BY DEFAULT. v1 has no authentication, so the bind address is the
    control: a cache that came up on every interface by default would be
    exposed to the network from the moment it started. Exposing it takes an
    explicit BindHost := ''. }
  FBindHost := '127.0.0.1';
  FCore.Config.BindHost := FBindHost;
  { WITHOUT Nagle DISABLED a small reply waits for the peer's delayed ACK: the
    HTTP reactor measured 1,220 rps and 41 ms per request without it, and a
    cache reply is far smaller than an HTTP header. }
  FCore.Config.TcpNoDelay := True;
  FCore.Config.AcceptBacklog := 4096;
  { THE SEAM: every connection is a TCacheProtocol. }
  FCore.ProtocolFactory := FMaker.MakeOne;
  FCore.OnTurn := OnTurn;
  FBoundPort := APort;
  FDeadlineMs := 0;
  FStopping := False;
  FBus := nil;
end;

destructor TCacheWorker.Destroy;
begin
  { The reactor owns the protocols; the worker owns the reactor and the store,
    and the store outlives every protocol - so the order is reactor, host,
    maker, store. The host goes AFTER the reactor: the core still holds a
    counted reference to it, and the host's pool is joined there. }
  FreeAndNil(FCore);
  FHost := nil;
  FreeAndNil(FMaker);
  FreeAndNil(FStore);
  inherited;
end;

procedure TCacheWorker.OnExternal(AIndex: Integer);
begin
  { THE POOL'S WAKE FD. The host created the pool lazily, so its index is -1
    until the first park - and an index the host never registered is not one
    we should drain for. }
  if (FHost <> nil) and (AIndex = FHost.WakeIndex) then
    FHost.Drain;
end;

function TCacheWorker.OnTurn: Boolean;
begin
  { The sweep: bounded per call (SweepBucketsPerTurn buckets from a rotating
    cursor), so a turn never stalls. }
  if FStore <> nil then
    FStore.Sweep;
  { THE WATERFALL'S THIRD STEP: when a write could not fit even after evicting
    locally, it raised the shared TrimRequested flag and refused. Every worker's
    turn sees that flag and trims its OWN sampled LRU until the counter is back
    under the low-water mark. One flag read when nobody is over budget. }
  if FStore <> nil then
    FStore.Trim;
  { The bounded-run deadline, the same knob the HTTP cluster has. }
  if (FDeadlineMs > 0) and (Int64(GetTickCount64) >= FDeadlineMs) then
    Exit(False);
  Result := not FStopping;
end;

procedure TCacheWorker.AttachWorkerBus(ABus: TWorkerBus);
begin
  { Stored and otherwise ignored in v1: no events are published. }
  FBus := ABus;
end;

procedure TCacheWorker.AttachLocalBus(ABus: IBus);
begin
  FBus := ABus;
end;

function TCacheWorker.Listen: Boolean;
begin
  Result := FCore.Listen;
  if Result then
    FBoundPort := FCore.BoundPort;
end;

function TCacheWorker.AdoptListener(AFd: Integer): Boolean;
begin
  Result := FCore.AdoptListener(AFd);
  if Result then
    FBoundPort := FCore.BoundPort;
end;

procedure TCacheWorker.Run;
begin
  FCore.Run;
end;

procedure TCacheWorker.Stop;
begin
  FStopping := True;
  FCore.Stop;
end;

constructor TCacheClusterSupervisor.Create(APort, AWorkers: Integer;
  const AStoreConfig: TCacheStoreConfig);
var
  MaxB: Int64;
begin
  inherited Create(APort, AWorkers);
  FStoreConfig := AStoreConfig;
  { ONE BUDGET, MADE HERE AND NOT IN THE CHILD. The constructor runs before
    TClusterSupervisor.Run forks, so every child inherits the SAME shared page -
    which is what makes one MaxBytes mean one bound for the whole instance
    instead of N x MaxBytes, the bug this replaces.

    A deployment that already made a budget keeps it: the config wins, so a test
    or an embedding application can drive the counter directly. }
  if AStoreConfig.Budget <> nil then
  begin
    FBudget := AStoreConfig.Budget;
    FOwnsBudget := False;
    Exit;
  end;
  MaxB := Int64(AStoreConfig.MaxBytes);
  if MaxB <= 0 then
    MaxB := CacheDefaultMaxBytes;
  FBudget := TCacheBudget.Create(MaxB);
  FOwnsBudget := True;
  FStoreConfig.Budget := FBudget;
end;

destructor TCacheClusterSupervisor.Destroy;
begin
  { The budget outlives every worker and is freed by the supervisor that made
    it. A budget the config supplied belongs to whoever supplied it. }
  if FOwnsBudget then
    FreeAndNil(FBudget);
  inherited;
end;

function TCacheClusterSupervisor.ChooseStrategy: TClusterStrategy;
begin
  { ALWAYS per-worker ports, on every platform: the sharding contract is that a
    client that hashes can name a worker. csReusePort and csSharedFd both mean
    "one address, the kernel picks" - which is the wrong model for a sharded
    cache. }
  Result := csPerWorkerPort;
end;

function TCacheClusterSupervisor.PortOf(AIndex: Integer): Integer;
begin
  { base + index. A port of 0 means "let the kernel choose" and cannot be
    offset, so a 0 stays 0 for the single-worker case; every other base gets a
    distinct port per worker. }
  if FPort <= 0 then
    Result := FPort
  else
    Result := FPort + AIndex;
end;

function TCacheClusterSupervisor.BuildWorker: TCacheWorker;
begin
  Result := BuildWorkerAt(WorkerIndex);
end;

function TCacheClusterSupervisor.BuildWorkerAt(AIndex: Integer): TCacheWorker;
begin
  { THE PORT IS PER WORKER (PortOf), so worker AIndex binds its own address.
    Exposed so a test can build worker 0 and worker 1 and see them LISTEN on
    two different ports without forking - a forked fpcunit test hangs the
    runner (see TestBusCluster). }
  Result := TCacheWorker.Create(PortOf(AIndex), FStoreConfig);
end;

function TCacheClusterSupervisor.CreateWorker: IClusterWorker;
begin
  Result := BuildWorker;
end;

end.
