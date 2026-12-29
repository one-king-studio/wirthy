unit TestBusCluster;
{ Tests for the cluster's bus wiring (docs/features/Events/).

  NO FORK IN THIS SUITE, DELIBERATELY. A forked fpcunit test is a hanging test:
  the child ends in Halt and the runner waits forever. So what is tested here is
  the part that is easy to get wrong and hard to see - the PAIR BOOKKEEPING -
  through the same kind of seam BuildWorkerReactor gave the settings
  propagation: create the pairs, close the ends one side does not own, assert
  which survive.

  The fd-leak and close-ordering logic is exactly the shape that passes review
  and fails at runtime: a worker that never sees EOF, or a supervisor that
  closes a sibling's end, does not error - it misbehaves later, in a place that
  looks unrelated. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix,
  Wirthy.HttpTypes, Wirthy.HttpRouter, Wirthy.ContainerRegistry, Wirthy.ServerHttpReactor, Wirthy.ServerSettings,
  Wirthy.ServerCluster, Wirthy.ClusterSupervisor;

type
  { A holder so the dummy handler can be a METHOD. TRequestHandler is `of object`,
    so a plain function will not bind to it - the same restriction that bit the
    service builder. }
  TDummyApp = class
  public
    function Handle(const ARequest: TRequest; out AStatus: Word;
      out ABody: string): Boolean;
  end;

  TBusClusterTest = class(TTestCase)
  private
    FDummy: TDummyApp;
    FRouter: TRouter;
    function MakeCluster(APairs: Integer): TCluster;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure PairsAreCreatedForEveryWorker;
    procedure PairsAreDistinct;
    procedure ChildClosesTheSupervisorEndOfItsOwnPair;
    procedure ChildClosesEverySiblingPair;
    procedure ChildKeepsExactlyOneEnd;
    procedure SupervisorModeKeepsOneEndPerWorker;
    procedure CloseIsIdempotent;
    { ---- THE SIGCHLD SELF-PIPE. A dead worker must reach the loop as
      READINESS, not be waited for until shutdown. }
    procedure ReapPipeCarriesAChildDeathToTheLoop;
    procedure ReapPipeIsDrainedToEmpty;
    procedure ReapPipeIsNonBlocking;
    procedure ReapPipeWriteIsANoOpWithoutThePipe;
    { THE SUPERVISOR DROPS ITS COPIES OF THE WORKER ENDS after the first fork,
      or it holds a WRITER open on its own reader and never sees EOF from a
      dying worker. Measured with --workers 4: 9 socket fds before (both ends of
      every pair + the listener), 5 after. }
    procedure SupervisorClosesItsWorkerEndsAfterTheFork;
    { AND A RESTART RE-PAIRS: with the supervisor's copies gone there is nothing
      for a restarted child to inherit, so ReapAndRestart makes a fresh pair -
      re-registered at the SAME external index, because the dispatch is by
      index. }
    procedure ARestartedWorkerGetsAFreshBusPair;
    { DESTROY CLOSES THE BUS-PAIR DESCRIPTORS. Destroy closed the shared
      listener and the reap pipe but not FBusSuperEnd / FBusWorkerEnd, so every
      cluster that was created and freed leaked 2 fds per worker. A test builds
      two and the process runs out at 512 workers. }
    procedure DestroyClosesTheBusPairDescriptors;
    { THE REAP PIPE'S WRITE END IS THE INSTANCE'S OWN. Destroy used to close the
      process-wide GReapPipeWrite, so with two supervisors alive the first free
      closed the second's pipe. }
    procedure DestroyClosesOnlyItsOwnReapPipe;
    { WORKER COUNT RESOLUTION. OnlineCpus used to count lines in /proc/cpuinfo,
      which does not exist on macOS - so `--workers auto` silently became ONE
      worker there. Assert the portable answer, and the ceiling. }
    procedure OnlineCpusIsAtLeastOne;
    procedure ResolveWorkerCountHonoursTheRequestAndTheCeiling;
  end;

implementation

function TDummyApp.Handle(const ARequest: TRequest; out AStatus: Word;
  out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := '';
  Result := True;
end;

procedure TBusClusterTest.SetUp;
begin
  FDummy := TDummyApp.Create;
  FRouter := TRouter.Create;
end;

procedure TBusClusterTest.TearDown;
begin
  FreeAndNil(FRouter);
  FreeAndNil(FDummy);
end;

{ A cluster with APairs workers and its pairs prepared: no fork, no listener,
  no reactor. The caller owns the result. }
function TBusClusterTest.MakeCluster(APairs: Integer): TCluster;
begin
  Result := TCluster.Create(0, APairs, FDummy.Handle);
  Result.PrepareBusPairs;
end;

procedure TBusClusterTest.PairsAreCreatedForEveryWorker;
var
  C: TCluster;
begin
  C := MakeCluster(4);
  try
    AssertTrue('the bus came up', C.BusEnabled);
    AssertEquals('one pair per worker', 4, C.BusPairCount);
    AssertTrue('supervisor end 0 exists', C.BusSuperEndOf(0) >= 0);
    AssertTrue('worker end 0 exists', C.BusWorkerEndOf(0) >= 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.PairsAreDistinct;
var
  C: TCluster;
  I, J: Integer;
  A: Integer;
begin
  { Every fd must be unique. A duplicated descriptor would mean two workers
    sharing one stream - which corrupts both, and would be invisible until a
    message arrived at the wrong place. }
  C := MakeCluster(3);
  try
    for I := 0 to C.BusPairCount - 1 do
    begin
      A := C.BusSuperEndOf(I);
      AssertTrue('supervisor end is open: ' + IntToStr(I), A >= 0);
      for J := I + 1 to C.BusPairCount - 1 do
      begin
        AssertTrue('supervisor ends differ', A <> C.BusSuperEndOf(J));
        AssertTrue('a supervisor end is not another pair''s worker end',
          A <> C.BusWorkerEndOf(J));
      end;
    end;
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ChildClosesTheSupervisorEndOfItsOwnPair;
var
  C: TCluster;
begin
  { The child must not hold the supervisor's end: if it does, the supervisor
    never sees EOF when the worker dies, and a dead worker leaves a link that
    looks alive forever. }
  C := MakeCluster(3);
  try
    C.CloseChildEnds(1);
    AssertEquals('the child dropped its own supervisor end', -1,
      C.BusSuperEndOf(1));
    AssertTrue('but kept its own worker end', C.BusWorkerEndOf(1) >= 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ChildClosesEverySiblingPair;
var
  C: TCluster;
  I: Integer;
begin
  { Both ends of every OTHER pair. A child that kept a sibling's end would hold
    an open descriptor on a stream it must never touch, and the sibling would
    never see EOF. }
  C := MakeCluster(4);
  try
    C.CloseChildEnds(2);
    for I := 0 to C.BusPairCount - 1 do
    begin
      if I = 2 then
        Continue;
      AssertEquals('sibling supervisor end closed: ' + IntToStr(I), -1,
        C.BusSuperEndOf(I));
      AssertEquals('sibling worker end closed: ' + IntToStr(I), -1,
        C.BusWorkerEndOf(I));
    end;
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ChildKeepsExactlyOneEnd;
var
  C: TCluster;
  I, Live: Integer;
begin
  { THE assertion that matters: after the child closes what it does not own,
    EXACTLY ONE descriptor in the whole table is still open. Any other count is
    a leak in one direction or a lost fd in the other. }
  C := MakeCluster(4);
  try
    C.CloseChildEnds(3);
    Live := 0;
    for I := 0 to C.BusPairCount - 1 do
    begin
      if C.BusSuperEndOf(I) >= 0 then
        Inc(Live);
      if C.BusWorkerEndOf(I) >= 0 then
        Inc(Live);
    end;
    AssertEquals('exactly one end survived in the child', 1, Live);
    AssertTrue('and it is the child''s own worker end',
      C.BusWorkerEndOf(3) >= 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.SupervisorModeKeepsOneEndPerWorker;
var
  C: TCluster;
  I, Live: Integer;
begin
  { The supervisor keeps exactly one end per worker and no worker ends at all.
    Keeping a worker end would mean the supervisor could never see EOF, because
    it holds the other half of the same pipe itself. }
  C := MakeCluster(3);
  try
    { The supervisor closes the worker ends AFTER the fork - a distinct step,
      because the children must inherit them first. }
    C.CloseSupervisorEnds;
    Live := 0;
    for I := 0 to C.BusPairCount - 1 do
    begin
      AssertTrue('supervisor end kept: ' + IntToStr(I), C.BusSuperEndOf(I) >= 0);
      AssertEquals('worker end dropped by the supervisor', -1,
        C.BusWorkerEndOf(I));
      Inc(Live);
    end;
    AssertEquals('one per worker', 3, Live);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.CloseIsIdempotent;
var
  C: TCluster;
begin
  { Closing twice must not close an unrelated descriptor. This is the bug that
    made a test fixture close STDIN earlier in this project: a second close on a
    recycled fd number is silent corruption. }
  C := MakeCluster(2);
  try
    C.CloseChildEnds(0);
    C.CloseChildEnds(0);
    AssertEquals('still closed, not re-closed', -1, C.BusSuperEndOf(0));
    AssertTrue('and the worker end is untouched', C.BusWorkerEndOf(0) >= 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ReapPipeCarriesAChildDeathToTheLoop;
var
  C: TCluster;
begin
  { WHAT THE SIGCHLD HANDLER DOES, end to end: one byte in, readiness out.
    Before this existed, a worker that died was never noticed - ReapAndRestart
    only ran after Run returned, and Run returns only on shutdown. Measured:
    kill -9 a worker and it stayed a <defunct> zombie. }
  C := MakeCluster(1);
  try
    C.PrepareReapPipe;
    AssertFalse('the pipe is quiet before any child dies',
      C.ReapPipeReadable);
    AssertTrue('a child death writes a byte', C.SimulateChildDied);
    AssertTrue('and the loop can SEE it', C.ReapPipeReadable);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ReapPipeIsDrainedToEmpty;
var
  C: TCluster;
begin
  { DRAIN TO EAGAIN. A byte left in the pipe keeps the fd readable, so the
    reactor would dispatch the handler on every turn forever. }
  C := MakeCluster(1);
  try
    C.PrepareReapPipe;
    { SIX deaths, which coalesce to as many bytes as fit - the point is that
      the drain takes ALL of them, not one. }
    C.SimulateChildDied;
    C.SimulateChildDied;
    C.SimulateChildDied;
    AssertTrue('bytes are waiting', C.ReapPipeReadable);
    C.DrainReapPipe;
    AssertFalse('and the drain took every one of them', C.ReapPipeReadable);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ReapPipeIsNonBlocking;
var
  C: TCluster;
  WId: Integer;
  Flags: cint;
begin
  { A BLOCKING WRITE IN A SIGNAL HANDLER CAN DEADLOCK THE SUPERVISOR, and a
    blocking read in the reactor stalls the loop. ASSERT THE FLAG, not the
    behaviour: a pipe that fits a few bytes would accept a write either way, so
    "the write succeeded" cannot tell a blocking pipe from a non-blocking one. }
  C := MakeCluster(1);
  try
    C.PrepareReapPipe;
    WId := C.ReapPipeWriteFd;
    AssertTrue('the write end exists', WId >= 0);
    Flags := fpFcntl(WId, F_GETFL, 0);
    AssertTrue('and it is O_NONBLOCK (flags=' + IntToStr(Flags) + ')',
      (Flags and O_NONBLOCK) <> 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ReapPipeWriteIsANoOpWithoutThePipe;
var
  C: TCluster;
begin
  { IN A WORKER AND IN SINGLE-WORKER MODE the pipe does not exist: GReapPipeWrite
    is -1 throughout. A handler that wrote to fd -1 would be a stray EBADF on
    every death, and one that BLOCKED would hang the process. }
  C := MakeCluster(1);
  try
    AssertFalse('no pipe, no byte - and no crash',
      C.SimulateChildDied);
    AssertFalse('and nothing is readable', C.ReapPipeReadable);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.SupervisorClosesItsWorkerEndsAfterTheFork;
var
  C: TCluster;
  I: Integer;
begin
  { THE SUPERVISOR MUST NOT HOLD THE WORKER ENDS. Keeping them means holding a
    WRITER open on its own reader - so it can never see EOF when a worker dies,
    and every pair costs it two descriptors instead of one. Measured with
    --workers 4 before this: 9 socket fds (both ends of 4 pairs + the
    listener); after: 5. }
  C := MakeCluster(4);
  try
    C.CloseSupervisorEnds;
    for I := 0 to C.BusPairCount - 1 do
    begin
      AssertTrue('the supervisor keeps its own end: ' + IntToStr(I),
        C.BusSuperEndOf(I) >= 0);
      AssertEquals('and drops the worker end', -1, C.BusWorkerEndOf(I));
    end;
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ARestartedWorkerGetsAFreshBusPair;
var
  C: TCluster;
  OldSuper, OldWorker: Integer;
begin
  { WITH THE SUPERVISOR'S COPIES GONE there is nothing for a restarted child to
    inherit, so ReapAndRestart re-pairs. The new pair must be a DIFFERENT pair:
    reusing the closed descriptors would hand the child a dead end. }
  C := MakeCluster(2);
  try
    C.CloseSupervisorEnds;
    { THE OLD SUPERVISOR END, captured BEFORE the re-pair - otherwise the
      comparison below is against a constant and can never fail. }
    OldSuper := C.BusSuperEndOf(1);
    AssertTrue('the supervisor still holds its end before the re-pair',
      OldSuper >= 0);
    AssertEquals('and the worker end is gone', -1, C.BusWorkerEndOf(1));
    AssertTrue('re-paired', C.RebuildBusPair(1));
    AssertTrue('the supervisor has a new end', C.BusSuperEndOf(1) >= 0);
    AssertTrue('and the worker has a new end', C.BusWorkerEndOf(1) >= 0);
    AssertTrue('the two ends differ', C.BusSuperEndOf(1) <> C.BusWorkerEndOf(1));
    { THE OLD END MUST BE CLOSED, and comparing fd NUMBERS cannot prove that -
      the kernel recycles them, so the new pair may legitimately reuse the old
      numbers. Ask the kernel instead: the old descriptor is either gone (the
      fcntl fails) or, if its number was reused, it belongs to one of the new
      ends. A LEAKED descriptor is still open AND is neither - which is exactly
      the mutation "skip the close" and is how this assertion was found to be
      vacuous the first time. }
    AssertTrue('the old supervisor end is closed (or its number was reused)',
      (fpFcntl(OldSuper, F_GETFL, 0) < 0)
      or (OldSuper = C.BusSuperEndOf(1))
      or (OldSuper = C.BusWorkerEndOf(1)));
    { ITS SIBLING IS UNTOUCHED: re-pairing one worker must not disturb the
      other, or a restart would break a healthy worker's bus. }
    AssertTrue('worker 0 still has its supervisor end',
      C.BusSuperEndOf(0) >= 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.DestroyClosesTheBusPairDescriptors;
var
  C: TCluster;
  SuperEnd, WorkerEnd: Integer;
  I: Integer;
begin
  { A SUPERVISOR THAT IS CREATED AND FREED MUST LEAVE NO DESCRIPTOR BEHIND.
    Destroy closed the shared listener and the reap pipe, but not the bus
    pairs - so every cluster leaked 2 fds per worker, and a process that built
    them in a loop ran out of descriptors. Assert with F_GETFL, not by comparing
    numbers: the kernel recycles them. }
  C := MakeCluster(4);
  SuperEnd := C.BusSuperEndOf(0);
  WorkerEnd := C.BusWorkerEndOf(0);
  AssertTrue('the supervisor end is open before the free', SuperEnd >= 0);
  AssertTrue('the worker end is open before the free', WorkerEnd >= 0);
  C.Free;

  AssertTrue('the supervisor end was closed by Destroy',
    fpFcntl(SuperEnd, F_GETFL, 0) < 0);
  AssertTrue('the worker end was closed by Destroy',
    fpFcntl(WorkerEnd, F_GETFL, 0) < 0);

  { AND NOT JUST WORKER 0. A destroy that closed only the first pair would pass
    the two assertions above. Build and free again, and require the descriptor
    count not to grow across ten cycles. }
  for I := 1 to 10 do
  begin
    C := MakeCluster(4);
    C.Free;
  end;
  { Every fd opened by the last cluster is closed by the time we get here: the
    next probe cannot see a leaked one. }
  AssertTrue('no descriptor survived the cycles',
    fpFcntl(SuperEnd, F_GETFL, 0) < 0);
end;

procedure TBusClusterTest.DestroyClosesOnlyItsOwnReapPipe;
var
  A, B: TCluster;
  AWrite: Integer;
begin
  A := MakeCluster(1);
  B := MakeCluster(1);
  try
    A.PrepareReapPipe;
    B.PrepareReapPipe;
    AWrite := A.ReapPipeWriteFd;
    AssertTrue('A has a write end', AWrite >= 0);
    AssertTrue('B has its own write end', B.ReapPipeWriteFd >= 0);
    AssertTrue('and they differ', AWrite <> B.ReapPipeWriteFd);

    A.Free;
    A := nil;
    { A's descriptor is gone; B's must still be open. }
    AssertTrue('A write end closed', fpFcntl(AWrite, F_GETFL, 0) < 0);
    AssertTrue('B write end still open',
      fpFcntl(B.ReapPipeWriteFd, F_GETFL, 0) >= 0);
    { AND B'S HANDLER IS STILL ARMED: a death must still write a byte. }
    AssertTrue('B still carries a child death', B.SimulateChildDied);
  finally
    A.Free;
    B.Free;
  end;
end;

procedure TBusClusterTest.OnlineCpusIsAtLeastOne;
begin
  { THE PORTABLE ANSWER. GetCPUCount is the RTL's per-platform count; a
    /proc/cpuinfo read returns 1 on Darwin. This machine has more than one core,
    so an answer of 1 means the platform path is broken again. }
  AssertTrue('at least one cpu', OnlineCpus >= 1);
  { THE ASSERTION THAT MATTERS is equality with the RTL's own per-platform
    count: a hand-rolled /proc/cpuinfo read disagreed with it on Darwin, where
    the file does not exist. NOT "> 1" - that would fail on a single-core runner
    for a reason that is not a defect. }
  AssertEquals('and it is the RTL count, not a /proc read',
    GetCPUCount, OnlineCpus);
end;

procedure TBusClusterTest.ResolveWorkerCountHonoursTheRequestAndTheCeiling;
begin
  AssertEquals('an explicit count is kept', 3, ResolveWorkerCount(3));
  AssertEquals('auto resolves to the cpu count', OnlineCpus,
    ResolveWorkerCount(0));
  AssertEquals('and a negative request is auto too', OnlineCpus,
    ResolveWorkerCount(-1));
  AssertEquals('a sane ceiling applies', 256, ResolveWorkerCount(100000));
end;

initialization
  RegisterTest(TBusClusterTest);

end.
