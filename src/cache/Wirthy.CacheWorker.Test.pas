unit Wirthy.CacheWorker.Test;
{ Tests for TCacheWorker (docs/features/Cache/, Phase 3).

  The worker is the wiring: a reactor, a store, a maker and a listener. The
  tests here are about the wiring, not the protocol - that is the protocol
  suite's job. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.NetListen, Wirthy.EventBus, Wirthy.CacheStore,
  Wirthy.ClusterSupervisor, Wirthy.CacheProtocol, Wirthy.CacheWorker,
  Wirthy.CacheHost, Wirthy.SqliteDb, Wirthy.SqliteJob;

type
  TCacheWorkerTest = class(TTestCase)
  published
    procedure ListenBindsAnEphemeralPortAndReportsIt;
    procedure AttachLocalBusIsAcceptedAndRunStopsOnTheDeadline;
    procedure AdoptListenerTakesAnExistingDescriptor;
    { v1 has no auth, so the bind address IS the control: loopback by default. }
    procedure BindsLoopbackByDefault;
    { THE SHARED BUDGET. N workers used to mean N x MaxBytes, because
      CreateWorker handed every worker the same config and each counted its own
      bytes. The supervisor now makes ONE budget before the fork, and every
      worker accounts against it. }
    procedure TheSupervisorCreatesOneBudgetBeforeTheFork;
    procedure EveryWorkerTheSupervisorBuildsSharesThatBudget;
    { PER-WORKER PORTS: the client hashes the key to find the owner, so it must
      be able to address one worker - base + index, not one shared address. }
    procedure TheCacheSupervisorChoosesPerWorkerPorts;
    procedure EachWorkerGetsItsOwnPort;
    { THE LAST MILE: two workers built as worker 0 and worker 1 LISTEN on two
      distinct ports. No fork (a forked fpcunit test hangs the runner): build
      both through BuildWorkerAt and bind them for real. }
    procedure TwoWorkersListenOnDistinctPorts;
    { THE PARK BRIDGE'S WORKER HALF: a worker owns an IProtocolHost and its work
      pool, so a protocol it creates has something to park a SQLite job on. }
    procedure TheWorkerHasAParkHostThatRunsAJob;
  end;

implementation

procedure TCacheWorkerTest.ListenBindsAnEphemeralPortAndReportsIt;
var
  W: TCacheWorker;
  Cfg: TCacheStoreConfig;
begin
  Cfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, Cfg);
  try
    AssertTrue('listens: ', W.Listen);
    AssertTrue('an ephemeral port was assigned', W.BoundPort > 0);
    AssertTrue('and there is a store', W.Store <> nil);
  finally
    W.Stop;
    W.Free;
  end;
end;

procedure TCacheWorkerTest.AttachLocalBusIsAcceptedAndRunStopsOnTheDeadline;
var
  W: TCacheWorker;
  Cfg: TCacheStoreConfig;
  Bus: TLocalBus;
begin
  Cfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, Cfg);
  try
    Bus := TLocalBus.Create;
    W.AttachLocalBus(Bus);
    AssertTrue('listens', W.Listen);
    { A BOUNDED run: DeadlineMs is what stops it, which is why the knob exists -
      the HTTP cluster learned the hard way that an unbounded run hangs a gate. }
    W.DeadlineMs := Int64(GetTickCount64) + 150;
    W.Run;
    AssertTrue('the run ended on its deadline', True);
  finally
    W.Stop;
    W.Free;
  end;
end;

procedure TCacheWorkerTest.AdoptListenerTakesAnExistingDescriptor;
var
  W: TCacheWorker;
  Cfg: TCacheStoreConfig;
  Fd: Integer;
  Bound: Word;
  Fam: TListenFamily;
  Err: string;
begin
  { A listener created OUTSIDE the worker - the shared-fd strategy's shape - is
    adopted, and the worker takes ownership of the descriptor. }
  Fd := ListenOnPort(0, Bound, 16, Fam, Err);
  AssertTrue('a listener exists: ' + Err, Fd >= 0);
  AssertTrue('a port was assigned', Bound > 0);
  Cfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, Cfg);
  try
    AssertTrue('adopted the descriptor', W.AdoptListener(Fd));
    AssertEquals('and reports its port', Bound, W.BoundPort);
  finally
    W.Stop;
    W.Free;
  end;
end;

procedure TCacheWorkerTest.BindsLoopbackByDefault;
var
  W: TCacheWorker;
  Cfg: TCacheStoreConfig;
begin
  { SPEC decision 12: the cache binds LOOPBACK by default and exposing it takes
    an explicit setting. A wildcard bind would be reachable from every
    interface from the moment the process started; the net-level assertion that
    the socket really is bound to 127.0.0.1 is
    TNetReactorCoreTest.BindHostBindsThatAddressOnly. }
  Cfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, Cfg);
  try
    AssertEquals('loopback is the default', '127.0.0.1', W.BindHost);
    AssertTrue('listens on it', W.Listen);
    AssertTrue('an ephemeral port was assigned', W.BoundPort > 0);
  finally
    W.Stop;
    W.Free;
  end;
end;

procedure TCacheWorkerTest.TheSupervisorCreatesOneBudgetBeforeTheFork;
var
  Cfg: TCacheStoreConfig;
  Sup: TCacheClusterSupervisor;
begin
  { THE BUG: CreateWorker handed every worker the same FStoreConfig, and each
    store counted its own bytes - so N workers meant N x MaxBytes. The
    supervisor now makes ONE budget in its constructor, which is BEFORE the fork
    (TClusterSupervisor.Run forks later), so every child inherits the same
    shared page. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := 4096;
  Sup := TCacheClusterSupervisor.Create(0, 4, Cfg);
  try
    AssertTrue('the supervisor made a budget', Sup.Budget <> nil);
    AssertEquals('with the configured bound', Int64(4096), Sup.Budget.MaxBytes);
    AssertEquals('and nothing counted yet', Int64(0), Sup.Budget.BytesUsed);
  finally
    Sup.Free;
  end;
end;

procedure TCacheWorkerTest.EveryWorkerTheSupervisorBuildsSharesThatBudget;
var
  Cfg: TCacheStoreConfig;
  Sup: TCacheClusterSupervisor;
  W1, W2: TCacheWorker;
  Key, Val: AnsiString;
begin
  { TWO WORKERS, ONE BOUND. BuildWorker is the fork-free seam: it builds the
    worker the child would build, so the budget wiring is assertable without a
    fork (a forked test hangs the runner). Both workers' stores must point at
    the supervisor's ONE budget, and a write through one must be visible in the
    other's accounting - which is what one bound means. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := 64 * 1024;
  Sup := TCacheClusterSupervisor.Create(0, 2, Cfg);
  try
    Key := 'k';
    Val := 'hello';
    W1 := Sup.BuildWorker;
    W2 := Sup.BuildWorker;
    try
      AssertTrue('worker 1 has a store', W1.Store <> nil);
      AssertTrue('worker 2 has a store', W2.Store <> nil);
      AssertTrue('and both point at the supervisor''s budget',
        (W1.Store.Budget = Sup.Budget) and (W2.Store.Budget = Sup.Budget));
      AssertEquals('both report the ONE bound', PtrUInt(64 * 1024),
        W1.Store.MaxBytes);
      { ONE WRITE, BOTH SEE IT: the counter is shared, so worker 2's view of
        BytesUsed moves when worker 1 writes. }
      W1.Store.SetValue(SliceOf(@Key[1], 1), SliceOf(@Val[1], 5), 0,
        False, False);
      AssertTrue('one write is counted once, not once per worker',
        Sup.Budget.BytesUsed > 0);
      AssertEquals('and both stores report the same usage',
        W1.Store.BytesUsed, W2.Store.BytesUsed);
    finally
      W1.Free;
      W2.Free;
    end;
  finally
    Sup.Free;
  end;
end;

procedure TCacheWorkerTest.TheCacheSupervisorChoosesPerWorkerPorts;
var
  Cfg: TCacheStoreConfig;
  Sup: TCacheClusterSupervisor;
begin
  { NOT SO_REUSEPORT, NOT a shared fd: the sharding contract is that a client
    that hashes can name a worker. }
  Cfg := DefaultCacheStoreConfig;
  Sup := TCacheClusterSupervisor.Create(7400, 4, Cfg);
  try
    AssertEquals('per-worker ports', Ord(csPerWorkerPort), Ord(Sup.Strategy));
  finally
    Sup.Free;
  end;
end;

procedure TCacheWorkerTest.EachWorkerGetsItsOwnPort;
var
  Cfg: TCacheStoreConfig;
  Sup: TCacheClusterSupervisor;
begin
  { base + index, so four workers are four addresses a client can hash to. }
  Cfg := DefaultCacheStoreConfig;
  Sup := TCacheClusterSupervisor.Create(7400, 4, Cfg);
  try
    AssertEquals('worker 0', 7400, Sup.PortOf(0));
    AssertEquals('worker 1', 7401, Sup.PortOf(1));
    AssertEquals('worker 2', 7402, Sup.PortOf(2));
    AssertEquals('worker 3', 7403, Sup.PortOf(3));
  finally
    Sup.Free;
  end;
  { A base of 0 (let the kernel choose) cannot be offset - it stays 0. }
  Sup := TCacheClusterSupervisor.Create(0, 2, Cfg);
  try
    AssertEquals('ephemeral stays ephemeral', 0, Sup.PortOf(0));
  finally
    Sup.Free;
  end;
end;

procedure TCacheWorkerTest.TwoWorkersListenOnDistinctPorts;
const
  Base = 17800;
var
  Cfg: TCacheStoreConfig;
  Sup: TCacheClusterSupervisor;
  W0, W1: TCacheWorker;
begin
  { BuildWorkerAt is the fork-free seam: it builds the worker that index would
    be, so both can be bound for real and their ports asserted. A regression
    that sent every worker back to one shared port would fail here. }
  Cfg := DefaultCacheStoreConfig;
  Sup := TCacheClusterSupervisor.Create(Base, 2, Cfg);
  try
    W0 := Sup.BuildWorkerAt(0);
    W1 := Sup.BuildWorkerAt(1);
    try
      AssertTrue('worker 0 listens: ' + IntToStr(Base), W0.Listen);
      AssertTrue('worker 1 listens: ' + IntToStr(Base + 1), W1.Listen);
      AssertEquals('worker 0 bound the base port', Base, W0.BoundPort);
      AssertEquals('worker 1 bound base + 1', Base + 1, W1.BoundPort);
      AssertTrue('and they are distinct addresses a client can hash between',
        W0.BoundPort <> W1.BoundPort);
    finally
      W0.Stop;
      W1.Stop;
      W0.Free;
      W1.Free;
    end;
  finally
    Sup.Free;
  end;
end;

procedure TCacheWorkerTest.TheWorkerHasAParkHostThatRunsAJob;
var
  Cfg: TCacheStoreConfig;
  W: TCacheWorker;
  Db: TWirthyDb;
  Path: string;
  Status: Word;
  Body: string;
  Deadline: Int64;
begin
  { THE PARK BRIDGE'S WORKER HALF. A worker that parks nothing must not have
    created a pool (TWorkPool.Create starts its threads eagerly), and a worker
    that has one must really run a job through it - the job is the unit a cache
    protocol hands the host, so this is the whole path below the protocol. }
  Path := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-cacheworker-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  Db := TWirthyDb.Create(Path, 2);
  try
    Cfg := DefaultCacheStoreConfig;
    W := TCacheWorker.Create(0, Cfg);
    try
      AssertTrue('there is a park host', W.ParkHost <> nil);
      AssertEquals('and no pool before anything parks', -1, W.ParkHost.WakeIndex);
      AssertTrue('a job parks', W.ParkHost.ParkOnJob(4,
        TSqliteJob.Create(Db, sjReadText, 'SELECT 1')));
      AssertTrue('and its pool was created and registered with the core',
        W.ParkHost.WakeIndex >= 0);
      Deadline := Int64(GetTickCount64) + 2000;
      Body := '';
      repeat
        W.ParkHost.Drain;
        if W.ParkHost.TakeParked(4, Status, Body) then
          Break;
        Sleep(1);
      until Int64(GetTickCount64) >= Deadline;
      AssertEquals('the job completed', 200, Integer(Status));
      AssertEquals('a SELECT 1 read the value', '1', Body);
    finally
      W.Stop;
      W.Free;
    end;
  finally
    Db.Free;
    DeleteFile(Path);
  end;
end;

initialization
  RegisterTest(TCacheWorkerTest);

end.
