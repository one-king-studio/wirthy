unit Wirthy.QueueHost.Test;
{ Tests for TQueueHost — the queue's park host and its WAITER REGISTRY.

  REAL SQLITE ON A TEMP FILE, an INJECTED clock, NO SOCKET: Drain is public and
  the store's clock is a parameter, so a waiter's deadline is tested by moving
  time rather than by sleeping.

  THESE ARE THE TESTS THE WAITER REGISTRY DID NOT HAVE when it landed. A
  registry entry that is never expired and one that is never forgotten are both
  silent failures: the first leaves a connection parked for ever, the second
  resumes a connection that never asked - because its slot was recycled. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.NetProtocol, Wirthy.NetReactorCore, Wirthy.QueueSeam, Wirthy.QueueStore,
  Wirthy.QueueHost;

type
  TQueueHostTest = class(TTestCase)
  private
    FPath: string;
    FNow: Int64;
    FCore: TReactorCore;
    FStore: TQueueStore;
    FHost: TQueueHost;
    function Now: Int64;
    function Cfg: TQueueStoreConfig;
    function BlockPop(const AQueue: string; ATimeoutMs: Int64): TQueueOp;
    function PushOp(const AQueue, APayload: string): TQueueOp;
    { Park a blocking pop on ASlot and pump until it has reached the registry:
      the one-shot pop runs on the pool and Drain turns its empty outcome into
      a waiter entry. }
    function ParkUntilWaiting(ASlot: Integer; ATimeoutMs: Int64): Boolean;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { THE REGISTRY ITSELF: a blocking pop on an empty queue registers a waiter
      and holds NO pool thread. }
    procedure AnEmptyBlockingPopBecomesAWaiter;
    { THE TIMEOUT HALF: a waiter whose deadline has passed is answered
      QueueOpEmpty by the turn sweep. }
    procedure ExpireWaitersAnswersAWaitingSlotWithEmpty;
    procedure AWaiterWithoutADeadlineNeverExpires;
    { THE OTHER HALF: a push wakes the first waiter for its queue. }
    procedure APushWakesTheFirstWaiterOfItsQueue;
    { FIFO: two waiters for one queue, the FIRST one pushed gets the job. }
    procedure PushWakesWaitersInArrivalOrder;
    { A WAITER FOR ANOTHER QUEUE IS NOT WOKEN by a push to this one. }
    procedure APushDoesNotWakeAQueueThatWasNotPushed;
    { THE RECYCLED-SLOT GUARD: a connection that closed must leave the
      registry, or a later resume lands on a connection that never asked. }
    procedure ForgetSlotDropsAWaiter;
  end;

implementation

function TQueueHostTest.Now: Int64;
begin
  Result := FNow;
end;

function TQueueHostTest.Cfg: TQueueStoreConfig;
begin
  Result := DefaultQueueStoreConfig;
  Result.VisibilityMs := 100;
  Result.MaxAttempts := 3;
end;

function TQueueHostTest.BlockPop(const AQueue: string;
  ATimeoutMs: Int64): TQueueOp;
begin
  Result := Default(TQueueOp);
  Result.Kind := qoBlockPop;
  Result.Queue := AQueue;
  Result.TimeoutMs := ATimeoutMs;
end;

function TQueueHostTest.PushOp(const AQueue, APayload: string): TQueueOp;
begin
  Result := Default(TQueueOp);
  Result.Kind := qoPush;
  Result.Queue := AQueue;
  Result.Payload := APayload;
end;

function TQueueHostTest.ParkUntilWaiting(ASlot: Integer;
  ATimeoutMs: Int64): Boolean;
var
  Deadline: Int64;
  Want: Integer;
begin
  { WAIT FOR THIS SLOT'S ENTRY, NOT FOR "any waiter": with one already
    registered, `WaiterCount > 0` is true before this slot has even reached the
    registry - which is how the FIFO test saw one waiter where it should have
    seen two. }
  Result := False;
  Want := FHost.WaiterCount + 1;
  if not FHost.ParkOnQueueOp(ASlot, BlockPop('q', ATimeoutMs)) then
    Exit;
  Deadline := Int64(GetTickCount64) + 2000;
  repeat
    FHost.Drain;
    if FHost.WaiterCount >= Want then
      Exit(True);
    Sleep(1);
  until Int64(GetTickCount64) >= Deadline;
end;

procedure TQueueHostTest.SetUp;
begin
  FNow := 1000;
  FPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-queuehost-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  FCore := TReactorCore.Create(0);
  FStore := TQueueStore.Create(FPath, Cfg, Now);
  FHost := TQueueHost.Create(FCore, FStore);
end;

procedure TQueueHostTest.TearDown;
begin
  { The host first: the core holds a reference, and the pool's threads are
    joined there. The STORE outlives the host - the host does not own it. }
  FHost := nil;
  FreeAndNil(FCore);
  FreeAndNil(FStore);
  if FPath <> '' then
  begin
    DeleteFile(FPath);
    DeleteFile(FPath + '-wal');
    DeleteFile(FPath + '-shm');
  end;
  FPath := '';
end;

procedure TQueueHostTest.AnEmptyBlockingPopBecomesAWaiter;
var
  Status: Word;
  Body: string;
begin
  { NO JOB IN THE QUEUE: the one-shot pop reports Empty and Drain turns the
    slot into a waiter entry. The pool thread is released at that moment - the
    wait itself holds nothing. }
  AssertTrue('the slot became a waiter', ParkUntilWaiting(7, 5000));
  AssertEquals('exactly one waiter', 1, FHost.WaiterCount);
  { AND THE SLOT IS NOT ANSWERED YET: the driver is still parked, waiting for
    paPark to become a reply. }
  AssertFalse('the slot is still parked, not answered',
    FHost.TakeParked(7, Status, Body));
end;

procedure TQueueHostTest.ExpireWaitersAnswersAWaitingSlotWithEmpty;
var
  Status: Word;
  Body: string;
begin
  AssertTrue('waiting', ParkUntilWaiting(3, 500));
  { THE DEADLINE HAS NOT PASSED: nothing to expire. }
  AssertEquals('nothing expired yet', 0, FHost.ExpireWaiters);

  Inc(FNow, 500);
  { THE TIMEOUT HALF: the sweep answers the waiter and takes it out of the
    registry. A waiter nobody expires would hold a connection for ever. }
  AssertEquals('one waiter expired', 1, FHost.ExpireWaiters);
  AssertEquals('and the registry is empty', 0, FHost.WaiterCount);
  AssertTrue('the slot was answered', FHost.TakeParked(3, Status, Body));
  AssertEquals('with "nothing arrived"', Integer(QueueOpEmpty), Integer(Status));

  { A SECOND SWEEP DOES NOTHING: the entry is gone, so it cannot be answered
    twice. }
  AssertEquals('no double answer', 0, FHost.ExpireWaiters);
end;

procedure TQueueHostTest.AWaiterWithoutADeadlineNeverExpires;
begin
  { A BPOP WITH NO TIMEOUT: the caller asked to wait until a job comes, so a
    deadline of 0 must NOT be read as "expired at once". }
  AssertTrue('waiting', ParkUntilWaiting(4, 0));
  Inc(FNow, 1000000);
  AssertEquals('nothing expires', 0, FHost.ExpireWaiters);
  AssertEquals('the waiter is still there', 1, FHost.WaiterCount);
end;

procedure TQueueHostTest.APushWakesTheFirstWaiterOfItsQueue;
var
  Status: Word;
  Body: string;
  Deadline: Int64;
  Got: Boolean;
begin
  AssertTrue('waiting', ParkUntilWaiting(9, 5000));
  { A PUSH LANDS: its own outcome is drained on the reactor thread, and Drain
    hands the waiter a pop job. }
  AssertTrue('the push was accepted', FHost.ParkOnQueueOp(1, PushOp('q', 'work')));

  Deadline := Int64(GetTickCount64) + 2000;
  Got := False;
  repeat
    FHost.Drain;
    if FHost.TakeParked(9, Status, Body) then
    begin
      Got := True;
      Break;
    end;
    Sleep(1);
  until Int64(GetTickCount64) >= Deadline;

  AssertTrue('the waiter was woken and answered', Got);
  AssertEquals('with a job, not empty', Integer(QueueOpOk), Integer(Status));
  AssertTrue('carrying the payload: ' + Body, Pos('work', Body) > 0);
  AssertEquals('and the registry is empty', 0, FHost.WaiterCount);
end;

procedure TQueueHostTest.PushWakesWaitersInArrivalOrder;
var
  Status: Word;
  Body: string;
  Deadline: Int64;
  Got: Boolean;
begin
  { TWO WAITERS FOR ONE QUEUE, IN ARRIVAL ORDER. }
  AssertTrue('first waiting', ParkUntilWaiting(20, 5000));
  AssertTrue('second waiting', ParkUntilWaiting(21, 5000));
  AssertEquals('two waiters', 2, FHost.WaiterCount);

  { ONE PUSH WAKES EXACTLY ONE - the first arrival. The woken waiter gets a
    fresh pop job, whose outcome lands on a later drain, so pump until the
    ANSWER arrives rather than until the registry count drops. }
  AssertTrue('push', FHost.ParkOnQueueOp(1, PushOp('q', 'first-job')));
  Deadline := Int64(GetTickCount64) + 2000;
  Got := False;
  repeat
    FHost.Drain;
    if FHost.TakeParked(20, Status, Body) then
    begin
      Got := True;
      Break;
    end;
    Sleep(1);
  until Int64(GetTickCount64) >= Deadline;

  AssertTrue('the first waiter got the job', Got);
  AssertEquals('with the job', Integer(QueueOpOk), Integer(Status));
  AssertEquals('and the second waiter is untouched', 1, FHost.WaiterCount);
  AssertFalse('the second waiter was NOT answered',
    FHost.TakeParked(21, Status, Body));
end;

procedure TQueueHostTest.APushDoesNotWakeAQueueThatWasNotPushed;
var
  Status: Word;
  Body: string;
begin
  AssertTrue('waiting on q', ParkUntilWaiting(30, 5000));
  { A PUSH TO A DIFFERENT QUEUE: the waiter is for 'q', so it is not woken. }
  AssertTrue('push to other', FHost.ParkOnQueueOp(1, PushOp('other', 'x')));
  FHost.Drain;
  Sleep(150);
  FHost.Drain;
  AssertEquals('the waiter is still waiting', 1, FHost.WaiterCount);
  AssertFalse('and it was not answered', FHost.TakeParked(30, Status, Body));
end;

procedure TQueueHostTest.ForgetSlotDropsAWaiter;
begin
  { A CONNECTION CLOSED WHILE WAITING. Its slot may be recycled, so the entry
    must go - a waiter for a recycled slot would resume a connection that never
    asked for it. }
  AssertTrue('waiting', ParkUntilWaiting(40, 5000));
  AssertEquals('one waiter', 1, FHost.WaiterCount);
  FHost.ForgetSlot(40);
  AssertEquals('and the entry is gone', 0, FHost.WaiterCount);
  { A FORGET FOR A SLOT THAT IS NOT WAITING IS HARMLESS. }
  FHost.ForgetSlot(999);
  AssertEquals('still empty', 0, FHost.WaiterCount);
end;

initialization
  RegisterTest(TQueueHostTest);

end.
