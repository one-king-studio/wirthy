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
  Wirthy.NetReactorCore, Wirthy.CacheStore, Wirthy.CacheProtocol;

type
  { A cache worker. }
  TCacheWorker = class(TInterfacedObject, IClusterWorker)
  private
    FStore: TCacheStore;
    FMaker: TCacheMaker;
    FCore: TReactorCore;
    FPort: Integer;
    FStoreConfig: TCacheStoreConfig;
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
  public
    constructor Create(APort, AWorkers: Integer; const AStoreConfig: TCacheStoreConfig);
  protected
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
    and the store outlives every protocol - so the order is reactor, maker,
    store. }
  FreeAndNil(FCore);
  FreeAndNil(FMaker);
  FreeAndNil(FStore);
  inherited;
end;

function TCacheWorker.OnTurn: Boolean;
begin
  { The sweep: bounded per call (SweepBucketsPerTurn buckets from a rotating
    cursor), so a turn never stalls. }
  if FStore <> nil then
    FStore.Sweep;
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
begin
  inherited Create(APort, AWorkers);
  FStoreConfig := AStoreConfig;
end;

function TCacheClusterSupervisor.CreateWorker: IClusterWorker;
begin
  Result := TCacheWorker.Create(FPort, FStoreConfig);
end;

end.
