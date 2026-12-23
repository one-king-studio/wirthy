unit Wirthy.QueueStore.Test;
{ Tests for TQueueStore - the queue's job log
  (docs/features/Queue/Queue_v1.DONE.md Phase 1).

  REAL SQLITE ON A TEMP FILE, an INJECTED clock: the lease, the visibility
  timeout and the retry due time are all about time, and a test that slept
  would be slow and flaky. NO SOCKET, NO REACTOR - the store is the state
  machine, and every guarantee in the SPEC is a test here. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.QueueStore;

type
  TQueueStoreTest = class(TTestCase)
  private
    FPath: string;
    FNow: Int64;
    FStore: TQueueStore;
    function Now: Int64;
    function Cfg: TQueueStoreConfig;
    function Job(const APayload: AnsiString; ADueAt: Int64 = 0): TQueueJob;
    procedure Reopen;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure PushThenPopReturnsTheJob;
    procedure PopOnAnEmptyQueueIsEmpty;
    procedure FifoOrderWithinAQueue;
    { THE VISIBILITY TIMEOUT: an unacked job is redelivered. }
    procedure AnUnackedJobReturnsAfterItsLeaseExpires;
    procedure AckRemovesTheJob;
    procedure NackWithADueTimeDelaysTheJob;
    procedure MaxAttemptsDeadLettersTheJob;
    { DURABILITY: what survives a close and reopen, and what does not. }
    procedure ReopenKeepsUnackedJobsAndForgetsAckedOnes;
    { THE BOUND: a queue that grows without limit is an OOM. }
    procedure MaxPendingRefusesRatherThanGrowing;
    { A payload is BYTES: an embedded NUL must survive the round trip. }
    procedure APayloadWithNulBytesRoundTrips;
    { Queues are separate: a job pushed to one is not popped by another. }
    procedure QueuesAreIndependent;
    { A job pushed with a future due time is not poppable until it is due. }
    procedure AJobWithAFutureDueTimeIsNotPoppableUntilThen;
    { WAL IS READ BACK, NEVER ASSUMED. The cache's database has this test and
      the queue did not: a queue that silently fell back to journal_mode=delete
      would pass every other test here. }
    procedure TheDatabaseIsInWalMode;
    { THE SCHEMA IS PINNED: at the version this build expects, with the indexes
      the hot statements need. A migration that silently did not run is a
      failure here rather than a slow queue in production. }
    procedure TheSchemaIsAtTheExpectedVersion;
    { THE PENDING COUNTER IS O(1) AND ACCURATE: it is maintained by every
      transition rather than counted, so its transitions are asserted - push,
      ack, dead-letter, reap, and a reopen that seeds it from the table. }
    procedure ThePendingCountFollowsEveryTransition;
    procedure AReopenedStoreSeedsItsPendingCountFromTheTable;
  end;

implementation

function TQueueStoreTest.Now: Int64;
begin
  Result := FNow;
end;

function TQueueStoreTest.Cfg: TQueueStoreConfig;
begin
  Result := DefaultQueueStoreConfig;
  { A SHORT LEASE for the tests: the visibility timeout is asserted by moving
    the injected clock, not by waiting. }
  Result.VisibilityMs := 100;
  Result.MaxAttempts := 3;
end;

function TQueueStoreTest.Job(const APayload: AnsiString;
  ADueAt: Int64): TQueueJob;
begin
  Result := Default(TQueueJob);
  Result.Queue := 'default';
  Result.Payload := APayload;
  Result.Headers := '{"kind":"test"}';
  Result.DueAtMs := ADueAt;
end;

procedure TQueueStoreTest.SetUp;
begin
  FNow := 1000;
  FPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-queue-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  FStore := TQueueStore.Create(FPath, Cfg, Now);
end;

procedure TQueueStoreTest.TearDown;
begin
  FreeAndNil(FStore);
  if FPath <> '' then
  begin
    DeleteFile(FPath);
    DeleteFile(FPath + '-wal');
    DeleteFile(FPath + '-shm');
  end;
  FPath := '';
end;

procedure TQueueStoreTest.Reopen;
begin
  FreeAndNil(FStore);
  FStore := TQueueStore.Create(FPath, Cfg, Now);
end;

procedure TQueueStoreTest.PushThenPopReturnsTheJob;
var
  Id: Int64;
  Got: TQueueJob;
begin
  AssertEquals('pushed', Ord(qrOk),
    Ord(FStore.Push(Job('payload'), Id)));
  AssertTrue('an id was assigned', Id > 0);
  AssertEquals('popped', Ord(qrOk), Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('the same job', Id, Got.Id);
  AssertEquals('the payload', 'payload', Got.Payload);
  AssertEquals('the headers', '{"kind":"test"}', Got.Headers);
  AssertEquals('and the attempt count moved', 1, Got.Attempts);
end;

procedure TQueueStoreTest.PopOnAnEmptyQueueIsEmpty;
var
  Got: TQueueJob;
begin
  AssertEquals('nothing to pop', Ord(qrEmpty),
    Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('and the job record is empty', Int64(0), Got.Id);
end;

procedure TQueueStoreTest.FifoOrderWithinAQueue;
var
  A, B, C: Int64;
  Got: TQueueJob;
begin
  FStore.Push(Job('first'), A);
  FStore.Push(Job('second'), B);
  FStore.Push(Job('third'), C);
  { FIFO PER QUEUE: the order is the id order. }
  AssertEquals('first out', Ord(qrOk), Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('first', 'first', Got.Payload);
  FStore.Pop('default', 0, Got);
  AssertEquals('second', 'second', Got.Payload);
  FStore.Pop('default', 0, Got);
  AssertEquals('third', 'third', Got.Payload);
end;

procedure TQueueStoreTest.AnUnackedJobReturnsAfterItsLeaseExpires;
var
  Id: Int64;
  Got: TQueueJob;
begin
  FStore.Push(Job('work'), Id);
  AssertEquals('leased', Ord(qrOk), Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('nothing else to pop while the lease is live', Ord(qrEmpty),
    Ord(FStore.Pop('default', 0, Got)));

  { THE VISIBILITY TIMEOUT: the consumer that leased it never acked, so the
    job must come back. }
  Inc(FNow, 100);
  AssertEquals('the reaper returns it', 1, FStore.Reap);
  AssertEquals('and it can be popped again', Ord(qrOk),
    Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('the same job', Id, Got.Id);
  AssertEquals('with the attempt count moved', 2, Got.Attempts);
end;

procedure TQueueStoreTest.AckRemovesTheJob;
var
  Id: Int64;
  Got: TQueueJob;
  State: TQueueState;
  Attempts: Integer;
  Due: Int64;
begin
  FStore.Push(Job('work'), Id);
  FStore.Pop('default', 0, Got);
  AssertEquals('acked', Ord(qrOk), Ord(FStore.Ack(Id)));
  { ACKED WORK IS GONE, not marked: that is what makes a reopen forget it. }
  AssertFalse('the row is gone', FStore.StateOf(Id, State, Attempts, Due));
  AssertEquals('and nothing is left to pop', Ord(qrEmpty),
    Ord(FStore.Pop('default', 0, Got)));
  { A second ack of a gone job is not an error, it is "nothing there". }
  AssertEquals('acking a gone job answers empty', Ord(qrEmpty),
    Ord(FStore.Ack(Id)));
end;

procedure TQueueStoreTest.NackWithADueTimeDelaysTheJob;
var
  Id: Int64;
  Got: TQueueJob;
  State: TQueueState;
  Attempts: Integer;
  Due: Int64;
begin
  FStore.Push(Job('work'), Id);
  FStore.Pop('default', 0, Got);
  { NACK WITH A DUE TIME: delayed, not ready - a retry becomes visible when it
    is due. }
  AssertEquals('nacked', Ord(qrOk), Ord(FStore.Nack(Id, FNow + 500)));
  AssertTrue('the row is there', FStore.StateOf(Id, State, Attempts, Due));
  AssertEquals('delayed', Ord(qsDelayed), Ord(State));
  AssertEquals('due later', FNow + 500, Due);
  AssertEquals('not poppable yet', Ord(qrEmpty),
    Ord(FStore.Pop('default', 0, Got)));

  Inc(FNow, 500);
  AssertEquals('the reaper promotes it', 1, FStore.Reap);
  AssertEquals('and it can be popped', Ord(qrOk),
    Ord(FStore.Pop('default', 0, Got)));
end;

procedure TQueueStoreTest.MaxAttemptsDeadLettersTheJob;
var
  Id: Int64;
  Got: TQueueJob;
  State: TQueueState;
  Attempts: Integer;
  Due: Int64;
  I: Integer;
begin
  FStore.Push(Job('poison'), Id);
  { EVERY DELIVERY FAILS. After MaxAttempts (3) the job is dead-lettered and
    never retried again - one poison job must not loop forever.

    THE THIRD NACK IS THE ONE THAT DEAD-LETTERS IT and answers qrDead, which
    is what tells the caller this was the last attempt. }
  for I := 1 to 2 do
  begin
    AssertEquals('popped', Ord(qrOk), Ord(FStore.Pop('default', 0, Got)));
    AssertEquals('attempt ' + IntToStr(I), I, Got.Attempts);
    AssertEquals('nacked, still retryable', Ord(qrOk),
      Ord(FStore.Nack(Id, 0)));
  end;
  AssertEquals('popped for the last time', Ord(qrOk),
    Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('the third attempt', 3, Got.Attempts);
  AssertEquals('the third nack dead-letters it', Ord(qrDead),
    Ord(FStore.Nack(Id, 0)));

  AssertTrue('the row is there', FStore.StateOf(Id, State, Attempts, Due));
  AssertEquals('dead-lettered', Ord(qsDead), Ord(State));
  AssertEquals('not poppable any more', Ord(qrEmpty),
    Ord(FStore.Pop('default', 0, Got)));
  { AND THE REAPER DOES NOT RESURRECT IT. }
  Inc(FNow, 10000);
  AssertEquals('the reaper leaves it dead', 0, FStore.Reap);
end;

procedure TQueueStoreTest.ReopenKeepsUnackedJobsAndForgetsAckedOnes;
var
  KeepId, AckId: Int64;
  Got: TQueueJob;
  State: TQueueState;
  Attempts: Integer;
  Due: Int64;
begin
  FStore.Push(Job('unacked'), KeepId);
  FStore.Push(Job('acked'), AckId);
  { POP BOTH, so each is leased, then ACK THE SECOND ONLY. That is the pair
    the reopen assertion needs: one job out on a lease, one finished. }
  AssertEquals('popped the first', Ord(qrOk),
    Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('and it is the unacked one', KeepId, Got.Id);
  AssertEquals('popped the second', Ord(qrOk),
    Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('and it is the acked one', AckId, Got.Id);
  AssertEquals('acked', Ord(qrOk), Ord(FStore.Ack(Got.Id)));

  { CLOSE AND REOPEN: the unacked job is still there, the acked one is gone.
    This is the durability guarantee - losing a queued job is data loss. }
  Reopen;

  AssertTrue('the unacked job survived', FStore.StateOf(KeepId, State,
    Attempts, Due));
  AssertFalse('the acked job did not', FStore.StateOf(AckId, State, Attempts,
    Due));
  { IT IS STILL LEASED AFTER THE REOPEN, so it comes back through the reaper
    rather than being handed to a second consumer while its lease is live. }
  AssertEquals('nothing to pop while the lease is live', Ord(qrEmpty),
    Ord(FStore.Pop('default', 0, Got)));
  Inc(FNow, 100);
  AssertEquals('the reaper returns it', 1, FStore.Reap);
  AssertEquals('and it pops again', Ord(qrOk),
    Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('with its payload', 'unacked', Got.Payload);
end;

procedure TQueueStoreTest.MaxPendingRefusesRatherThanGrowing;
var
  C: TQueueStoreConfig;
  Store: TQueueStore;
  Id: Int64;
  I: Integer;
  Got: TQueueJob;
begin
  C := Cfg;
  C.MaxPending := 2;
  FreeAndNil(FStore);
  FStore := TQueueStore.Create(FPath, C, Now);
  AssertEquals('first', Ord(qrOk), Ord(FStore.Push(Job('a'), Id)));
  AssertEquals('second', Ord(qrOk), Ord(FStore.Push(Job('b'), Id)));
  { THE BOUND REFUSES: an unbounded queue turns a slow consumer into an OOM. }
  AssertEquals('the third is refused', Ord(qrFull),
    Ord(FStore.Push(Job('c'), Id)));
  AssertEquals('and the queue still has two', 2, FStore.Count);
  { AN ACKED JOB FREES A PLACE. }
  FStore.Pop('default', 0, Got);
  FStore.Ack(Got.Id);
  AssertEquals('room again', Ord(qrOk), Ord(FStore.Push(Job('c'), Id)));
end;

procedure TQueueStoreTest.APayloadWithNulBytesRoundTrips;
var
  Payload: AnsiString;
  Id: Int64;
  Got: TQueueJob;
begin
  { A PAYLOAD IS BYTES (SPEC decision 2's spirit): a text binding would stop at
    the NUL and silently shorten the job. }
  Payload := 'a'#0'b'#0#0'c';
  FStore.Push(Job(Payload), Id);
  AssertEquals('popped', Ord(qrOk), Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('every byte came back', Payload, Got.Payload);
  AssertEquals('including the length', 6, Length(Got.Payload));
end;

procedure TQueueStoreTest.QueuesAreIndependent;
var
  A: TQueueJob;
  Got: TQueueJob;
begin
  A := Job('for-a');
  A.Queue := 'alpha';
  FStore.Push(A);
  { A job pushed to one queue is not popped by another: each queue is its own
    FIFO. }
  AssertEquals('beta has nothing', Ord(qrEmpty),
    Ord(FStore.Pop('beta', 0, Got)));
  AssertEquals('alpha does', Ord(qrOk), Ord(FStore.Pop('alpha', 0, Got)));
  AssertEquals('with its payload', 'for-a', Got.Payload);
end;

procedure TQueueStoreTest.AJobWithAFutureDueTimeIsNotPoppableUntilThen;
var
  Id: Int64;
  Got: TQueueJob;
  State: TQueueState;
  Attempts: Integer;
  Due: Int64;
begin
  { A job pushed with a due time in the future is DELAYED, not ready - the
    producer's scheduled work must not be delivered early. }
  FStore.Push(Job('later', FNow + 1000), Id);
  AssertTrue('the row is there', FStore.StateOf(Id, State, Attempts, Due));
  AssertEquals('delayed', Ord(qsDelayed), Ord(State));
  AssertEquals('not poppable yet', Ord(qrEmpty),
    Ord(FStore.Pop('default', 0, Got)));

  Inc(FNow, 1000);
  AssertEquals('the reaper promotes it when it is due', 1, FStore.Reap);
  AssertEquals('and now it pops', Ord(qrOk),
    Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('with its payload', 'later', Got.Payload);
end;

procedure TQueueStoreTest.TheDatabaseIsInWalMode;
begin
  { READ BACK, never assumed. SQLite can silently refuse WAL - it needs a write
    lock and cannot be set inside a transaction - so "we asked for WAL" is not
    the same as WAL, which is why the cache's database reads it back too. }
  AssertEquals('the journal mode is wal', 'wal', LowerCase(FStore.JournalMode));
end;

procedure TQueueStoreTest.TheSchemaIsAtTheExpectedVersion;
begin
  { THE SCHEMA IS PINNED, so a migration that silently did not run is a
    failure here rather than a slow queue in production. v3 is the reaper
    indexes - without them the per-turn Reap full-scans the table three times
    while holding the writer lock (measured: PUSH 1.8k -> 11.1k with them). }
  AssertEquals('at the version this build expects', Int64(QueueSchemaVersion),
    FStore.SchemaVersion);
  AssertEquals('which is 3', Int64(3), FStore.SchemaVersion);
end;

procedure TQueueStoreTest.ThePendingCountFollowsEveryTransition;
var
  Id: Int64;
  Got: TQueueJob;
  Arg: Integer;
begin
  { THE PENDING COUNT IS A FIELD NOW: every transition maintains it. A missed
    one drifts silently - Count would be wrong and MaxPending would refuse at
    the wrong moment - so each transition is asserted. }
  AssertEquals('an empty queue', 0, FStore.Count);

  FStore.Push(Job('a'), Id);
  AssertEquals('a push is pending', 1, FStore.Count);
  FStore.Push(Job('b'), Id);
  AssertEquals('two', 2, FStore.Count);

  { A LEASE IS STILL PENDING: the job is out with a consumer, not finished. }
  AssertEquals('leased', Ord(qrOk), Ord(FStore.Pop('default', 0, Got)));
  AssertEquals('a leased job is still pending', 2, FStore.Count);

  { AN ACK IS NOT: the row is deleted. }
  AssertEquals('acked', Ord(qrOk), Ord(FStore.Ack(Got.Id)));
  AssertEquals('an acked job is no longer pending', 1, FStore.Count);

  { A NACK THAT DEAD-LETTERS IS NOT EITHER - the row stays, but it will never
    be delivered again. ATTEMPTS MOVE ON POP, NOT ON NACK, so each delivery is
    a pop followed by a nack; the third nack is the one that reaches
    MaxAttempts (3). }
  Id := 0;
  for Arg := 1 to 3 do
  begin
    AssertEquals('delivered', Ord(qrOk), Ord(FStore.Pop('default', 0, Got)));
    if Arg < 3 then
      AssertEquals('nacked, still retryable', Ord(qrOk),
        Ord(FStore.Nack(Got.Id, 0)))
    else
      AssertEquals('the third nack dead-letters it', Ord(qrDead),
        Ord(FStore.Nack(Got.Id, 0)));
  end;
  AssertEquals('a dead letter is not pending', 0, FStore.Count);

  { AND A SECOND NACK ON AN ALREADY-DEAD ROW MUST NOT DRIFT THE COUNTER: it
    was not pending before, so it is not decremented again. }
  AssertEquals('stays dead', Ord(qrDead), Ord(FStore.Nack(Got.Id, 0)));
  AssertEquals('and the counter did not drift', 0, FStore.Count);
end;

procedure TQueueStoreTest.AReopenedStoreSeedsItsPendingCountFromTheTable;
var
  Id: Int64;
  Got: TQueueJob;
begin
  { THE ONE TIME A COUNT IS RUN: at open, to seed the field. A reopened store
    must agree with what is in the table - pending rows, not acked ones. }
  FStore.Push(Job('keep'), Id);
  FStore.Push(Job('ack'), Id);
  FStore.Pop('default', 0, Got);
  FStore.Ack(Got.Id);
  AssertEquals('one pending before the close', 1, FStore.Count);

  Reopen;

  AssertEquals('and one pending after the reopen', 1, FStore.Count);
  { THE COUNTER STILL MOVES AFTER A REOPEN: the seeding is not the end of it. }
  FStore.Push(Job('another'), Id);
  AssertEquals('a push after the reopen', 2, FStore.Count);
  FStore.Pop('default', 0, Got);
  FStore.Ack(Got.Id);
  AssertEquals('and an ack after it', 1, FStore.Count);
end;

initialization
  RegisterTest(TQueueStoreTest);

end.
