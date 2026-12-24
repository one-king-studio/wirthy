unit Wirthy.DbPool.Test;
{ The bounded connection pool, driven on one thread with no lock and no socket.

  THE THREE THINGS IT MUST DO, and one it must NOT:
    - hand out a free connection, and take it back;
    - refuse when the bound is reached and no connection is free - a bounded
      pool must not queue without limit (the work pool's rule);
    - PARK a caller rather than refuse when the queue has room, and wake it
      when a connection comes back;
    - NOT lose a waiter when the connection that closed was itself queued. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, Wirthy.DbPool;

type
  TDbPoolTest = class(TTestCase)
  private
    FPool: TDbPool;
    FWakeLog: string;
    procedure OnWake(ASlot: Integer);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { ---- the simple cases ---- }
    procedure BorrowHandsOutAFreeConnection;
    procedure BorrowAllThenReturnMakesItAvailableAgain;
    procedure ReturnTwiceIsRefused;
    procedure BorrowingWithNoFreeConnectionParks;

    { ---- the bound ---- }
    procedure TheBoundRefusesWhenTheQueueIsFull;
    procedure TheRefusalCountIsKept;

    { ---- the wake ---- }
    procedure ReturnWakesTheFirstWaiter;
    procedure TakeParkedHandsBackTheConnection;
    procedure TakeParkedIsFalseWhenNothingWasAssigned;
    procedure WaitersAreWokenInArrivalOrder;

    { ---- a closed connection ---- }
    procedure ForgetSlotDropsAQueuedWaiter;
    procedure ForgetSlotIsANoOpForASlotThatIsNotQueued;

    { ---- invariants ---- }
    procedure TheTotalNumberOfConnectionsNeverChanges;
    procedure FreeCountAndInUseCountAddUp;
  end;

implementation

procedure TDbPoolTest.OnWake(ASlot: Integer);
begin
  if FWakeLog <> '' then
    FWakeLog := FWakeLog + ',';
  FWakeLog := FWakeLog + IntToStr(ASlot);
end;

procedure TDbPoolTest.SetUp;
var
  Cfg: TDbPoolConfig;
begin
  FWakeLog := '';
  Cfg.MaxConnections := 2;
  Cfg.MaxWaiters := 2;
  Cfg.Wake := OnWake;
  FPool := TDbPool.Create(Cfg);
end;

procedure TDbPoolTest.TearDown;
begin
  FPool.Free;
end;

procedure TDbPoolTest.BorrowHandsOutAFreeConnection;
var
  Conn: Integer;
begin
  AssertEquals('borrowed', Ord(poBorrowed),
    Ord(FPool.Borrow(1, Conn)));
  AssertTrue('a connection id', Conn >= 0);
end;

procedure TDbPoolTest.BorrowAllThenReturnMakesItAvailableAgain;
var
  A, B, C: Integer;
begin
  AssertEquals('first', Ord(poBorrowed), Ord(FPool.Borrow(1, A)));
  AssertEquals('second', Ord(poBorrowed), Ord(FPool.Borrow(2, B)));
  AssertTrue('different connections', A <> B);
  AssertEquals('none free', 0, FPool.FreeCount);

  FPool.Return(A);
  AssertEquals('one free again', 1, FPool.FreeCount);
  AssertEquals('and it can be borrowed', Ord(poBorrowed),
    Ord(FPool.Borrow(3, C)));
  AssertEquals('the same one came back', A, C);
end;

procedure TDbPoolTest.ReturnTwiceIsRefused;
var
  A, B, C: Integer;
begin
  { A double return would hand one connection to TWO BORROWERS. Counting the
    free list is not enough to catch it: FFreeCount is capped at the capacity,
    so a duplicated entry hides behind an unchanged count. The damage shows up
    at the next borrow, which is what this asserts. }
  FPool.Borrow(1, A);
  FPool.Return(A);
  FPool.Return(A);

  { Borrow both connections: they must be DIFFERENT. A duplicate in the free
    list hands the same connection out twice. }
  AssertEquals('first', Ord(poBorrowed), Ord(FPool.Borrow(1, B)));
  AssertEquals('second', Ord(poBorrowed), Ord(FPool.Borrow(2, C)));
  AssertTrue('two distinct connections, got ' + IntToStr(B) + ' and ' +
    IntToStr(C), B <> C);
  AssertEquals('and both are in use', 2, FPool.InUseCount);
end;

procedure TDbPoolTest.BorrowingWithNoFreeConnectionParks;
var
  A, B, C: Integer;
begin
  FPool.Borrow(1, A);
  FPool.Borrow(2, B);
  AssertEquals('the third call parks', Ord(poQueued), Ord(FPool.Borrow(3, C)));
  AssertEquals('one waiter', 1, FPool.WaiterCount);
end;

procedure TDbPoolTest.TheBoundRefusesWhenTheQueueIsFull;
var
  A, B, C, D: Integer;
begin
  { MaxConnections 2, MaxWaiters 2: two borrowers, two waiters, and the FIFTH
    caller is refused. Refusing is the point of a bound - queueing without
    limit is how a bounded pool becomes an unbounded one. }
  FPool.Borrow(1, A);
  FPool.Borrow(2, B);
  AssertEquals('waiter 1', Ord(poQueued), Ord(FPool.Borrow(3, C)));
  AssertEquals('waiter 2', Ord(poQueued), Ord(FPool.Borrow(4, D)));
  AssertEquals('the fifth is refused', Ord(poRefused), Ord(FPool.Borrow(5, A)));
end;

procedure TDbPoolTest.TheRefusalCountIsKept;
var
  A, B, C, D: Integer;
begin
  FPool.Borrow(1, A);
  FPool.Borrow(2, B);
  FPool.Borrow(3, C);
  FPool.Borrow(4, D);
  FPool.Borrow(5, A);
  FPool.Borrow(6, A);
  AssertEquals('two refusals', 2, FPool.Refusals);
end;

procedure TDbPoolTest.ReturnWakesTheFirstWaiter;
var
  A, B, C: Integer;
begin
  FPool.Borrow(1, A);
  FPool.Borrow(2, B);
  FPool.Borrow(3, C);
  AssertEquals('no wake yet', '', FWakeLog);
  FPool.Return(A);
  AssertEquals('the waiter was woken', '3', FWakeLog);
  AssertEquals('and the connection went to it, not the free list',
    0, FPool.FreeCount);
  AssertEquals('no waiters left', 0, FPool.WaiterCount);
end;

procedure TDbPoolTest.TakeParkedHandsBackTheConnection;
var
  A, B, C, Got: Integer;
begin
  FPool.Borrow(1, A);
  FPool.Borrow(2, B);
  FPool.Borrow(3, C);
  FPool.Return(A);
  AssertTrue('a parked connection is ready', FPool.TakeParked(3, Got));
  AssertEquals('and it is the one returned', A, Got);
end;

procedure TDbPoolTest.TakeParkedIsFalseWhenNothingWasAssigned;
var
  Got: Integer;
begin
  AssertFalse('nothing parked', FPool.TakeParked(7, Got));
end;

procedure TDbPoolTest.WaitersAreWokenInArrivalOrder;
var
  A, B, C, D: Integer;
begin
  FPool.Borrow(1, A);
  FPool.Borrow(2, B);
  FPool.Borrow(3, C);
  FPool.Borrow(4, D);
  FPool.Return(A);
  AssertEquals('first waiter woken', '3', FWakeLog);
  FPool.Return(B);
  AssertEquals('then the second', '3,4', FWakeLog);
end;

procedure TDbPoolTest.ForgetSlotDropsAQueuedWaiter;
var
  A, B, C, D: Integer;
begin
  { A connection that CLOSES while queued must not later be resumed: the slot
    may be recycled, and resuming it would answer a connection that never
    asked. }
  FPool.Borrow(1, A);
  FPool.Borrow(2, B);
  FPool.Borrow(3, C);
  FPool.Borrow(4, D);
  AssertEquals('two waiters', 2, FPool.WaiterCount);
  FPool.ForgetSlot(3);
  AssertEquals('one waiter left', 1, FPool.WaiterCount);
  FPool.Return(A);
  AssertEquals('slot 4 is woken, not the forgotten slot 3', '4', FWakeLog);
end;

procedure TDbPoolTest.ForgetSlotIsANoOpForASlotThatIsNotQueued;
var
  A: Integer;
begin
  FPool.Borrow(1, A);
  FPool.ForgetSlot(99);
  AssertEquals('nothing changed', 1, FPool.InUseCount);
end;

procedure TDbPoolTest.TheTotalNumberOfConnectionsNeverChanges;
var
  A, B, C: Integer;
  I: Integer;
begin
  { Connections are allocated with the pool and never on demand: a database
    connection is expensive, and "borrow opens a new one" is how a pool
    becomes a connection storm. }
  for I := 1 to 8 do
  begin
    FPool.Borrow(I, A);
    if A >= 0 then
      FPool.Return(A);
  end;
  FPool.Borrow(1, A);
  FPool.Borrow(2, B);
  FPool.Borrow(3, C);
  AssertEquals('never more than the bound', 2, FPool.InUseCount);
  AssertEquals('and the total is the bound', 2, FPool.Capacity);
end;

procedure TDbPoolTest.FreeCountAndInUseCountAddUp;
var
  A, B: Integer;
begin
  AssertEquals('all free at the start', 2, FPool.FreeCount);
  AssertEquals('none in use', 0, FPool.InUseCount);

  FPool.Borrow(1, A);
  AssertEquals('one free', 1, FPool.FreeCount);
  AssertEquals('one in use', 1, FPool.InUseCount);

  FPool.Borrow(2, B);
  AssertEquals('none free', 0, FPool.FreeCount);
  AssertEquals('two in use', 2, FPool.InUseCount);

  FPool.Return(A);
  AssertEquals('one free again', 1, FPool.FreeCount);
  AssertEquals('one in use again', 1, FPool.InUseCount);
end;

initialization
  RegisterTest(TDbPoolTest);
end.
