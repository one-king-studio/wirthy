unit Wirthy.QueueWorker;
{ The queue worker: one reactor, one store, one maker, one park host, one
  listener (docs/features/Queue/Queue_v1.DONE.md Phase 3).

  IT NEEDS NO HTTP TO EXIST. IClusterWorker is in src/cluster, BELOW queue - so
  a queue deployment clusters without depending on src/http. That is the whole
  reason the worker hook was lifted out of src/server before this library had
  any code at all.

  THE REAPER IS AN OnTurn HOOK, the same contract the cache's sweep has: a
  quiet queue still has jobs whose leases expired and retries whose due time
  has come, and nothing else would ever notice them. One bounded Reap per turn.

  NO SELF-BOUND LISTENER BY DEFAULT: the queue's store is one SQLite file, so
  a multi-worker deployment would need every worker to open the SAME file.
  WAL allows that (one writer, many readers) and the store's writer critical
  section is per-process - so for v1 a queue deployment is ONE worker per
  database file. Stated in the SPEC's concurrency decision and repeated here
  because it is the ceiling a reader will hit first. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.ClusterSupervisor, Wirthy.EventBus, Wirthy.EventIpc,
  Wirthy.NetReactorCore, Wirthy.QueueStore, Wirthy.QueueDriver, Wirthy.QueueHost;

type
  { A queue worker. }
  TQueueWorker = class(TInterfacedObject, IClusterWorker)
  private
    FStore: TQueueStore;
    FMaker: TQueueMaker;
    FCore: TReactorCore;
    FHost: TQueueHost;
    FPort: Integer;
    FStoreConfig: TQueueStoreConfig;
    FBus: IBus;
    FBoundPort: Integer;
    FBindHost: string;
    FDeadlineMs: Int64;
    FStopping: Boolean;
    FReapEveryTurn: Boolean;
    function OnTurn: Boolean;
    procedure OnExternal(AIndex: Integer);
    { A connection CLOSED: drop its waiter entry. A waiter for a recycled slot
      would resume a connection that never asked. }
    procedure OnClose(const AConn: PCoreConnection);
  public
    { APath is the SQLite file. Two workers on ONE file is a real deployment
      (the engine serializes the writers); two workers on two files are two
      independent queues. }
    constructor Create(APort: Integer; const APath: string;
      const AStoreConfig: TQueueStoreConfig);
    destructor Destroy; override;
    procedure AttachWorkerBus(ABus: TWorkerBus);
    procedure AttachLocalBus(ABus: IBus);
    function Listen: Boolean;
    function AdoptListener(AFd: Integer): Boolean;
    procedure Run;
    procedure Stop;
    property BoundPort: Integer read FBoundPort;
    { The park seam, exposed so a test can assert the wiring without a socket. }
    property ParkHost: TQueueHost read FHost;
    property DeadlineMs: Int64 read FDeadlineMs write FDeadlineMs;
    property Store: TQueueStore read FStore;
    property BindHost: string read FBindHost write FBindHost;
    { The reaper runs once per turn by default; a test that asserts an expired
      lease by moving an injected clock can turn it off to make the reap an
      explicit step. }
    property ReapEveryTurn: Boolean read FReapEveryTurn write FReapEveryTurn;
  end;

implementation

constructor TQueueWorker.Create(APort: Integer; const APath: string;
  const AStoreConfig: TQueueStoreConfig);
var
  DCfg: TQueueDriverConfig;
begin
  inherited Create;
  FPort := APort;
  FStoreConfig := AStoreConfig;
  FStore := TQueueStore.Create(APath, AStoreConfig);
  DCfg := DefaultQueueDriverConfig;
  FMaker := TQueueMaker.Create(DCfg);
  FCore := TReactorCore.Create(APort);
  { THE PARK SEAM, BEFORE the factory: the host attaches itself to FCore in its
    constructor, so every driver the core creates is handed it - and a driver
    that parks on a queue operation has something to park ON. }
  FHost := TQueueHost.Create(FCore, FStore);
  FCore.OnExternal := OnExternal;
  { LOOPBACK BY DEFAULT, the same rule the cache holds: v1 has no auth, so the
    bind address IS the control. }
  FBindHost := '127.0.0.1';
  FCore.Config.BindHost := FBindHost;
  FCore.Config.TcpNoDelay := True;
  FCore.Config.AcceptBacklog := 4096;
  FCore.ProtocolFactory := FMaker.MakeOne;
  FCore.OnTurn := OnTurn;
  FCore.OnClose := OnClose;
  FBoundPort := APort;
  FDeadlineMs := 0;
  FStopping := False;
  FReapEveryTurn := True;
  FBus := nil;
end;

destructor TQueueWorker.Destroy;
begin
  { The reactor owns the drivers; the host goes BEFORE the store (its pool is
    joined there), and the store outlives every driver. }
  FreeAndNil(FCore);
  FHost := nil;
  FreeAndNil(FMaker);
  FreeAndNil(FStore);
  inherited;
end;

procedure TQueueWorker.OnExternal(AIndex: Integer);
begin
  if (FHost <> nil) and (AIndex = FHost.WakeIndex) then
    FHost.Drain;
end;

function TQueueWorker.OnTurn: Boolean;
begin
  { THE REAPER, OFF THE REACTOR THREAD. It is a SQLite write, so it runs on the
    pool like every other store call - the rule docs/research/blocking-io.md
    states. SubmitReap refuses while one is already in flight, so a fast turn
    cannot queue reaps without limit. }
  if FReapEveryTurn and (FHost <> nil) then
    FHost.SubmitReap;
  { THE WAITER TIMEOUT SWEEP: a blocking pop whose deadline has passed is
    answered "nothing". A waiter holds no thread and does not poll, so this is
    the only thing that ends its wait. This one IS the loop's own work - it
    reads the registry and answers parked slots, touching no SQLite. }
  if FHost <> nil then
    FHost.ExpireWaiters;
  if (FDeadlineMs > 0) and (Int64(GetTickCount64) >= FDeadlineMs) then
    Exit(False);
  Result := not FStopping;
end;

procedure TQueueWorker.OnClose(const AConn: PCoreConnection);
begin
  { A waiter whose connection closed must not survive: the slot may be
    recycled, and resuming it would answer a connection that never asked. }
  if (FHost <> nil) and (AConn <> nil) then
    FHost.ForgetSlot(AConn^.Slot);
end;

procedure TQueueWorker.AttachWorkerBus(ABus: TWorkerBus);
begin
  { Stored and otherwise ignored in v1: no events are published. }
  FBus := ABus;
end;

procedure TQueueWorker.AttachLocalBus(ABus: IBus);
begin
  FBus := ABus;
end;

function TQueueWorker.Listen: Boolean;
begin
  Result := FCore.Listen;
  if Result then
    FBoundPort := FCore.BoundPort;
end;

function TQueueWorker.AdoptListener(AFd: Integer): Boolean;
begin
  Result := FCore.AdoptListener(AFd);
  if Result then
    FBoundPort := FCore.BoundPort;
end;

procedure TQueueWorker.Run;
begin
  FCore.Run;
end;

procedure TQueueWorker.Stop;
begin
  FStopping := True;
  FCore.Stop;
end;

end.
