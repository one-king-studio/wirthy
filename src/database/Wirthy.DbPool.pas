unit Wirthy.DbPool;
{ The bounded database connection pool: borrow, use, return - or park and be
  woken. Reactor-thread only, no lock, no thread.

  WHY THIS IS NOT A LOCKING POOL. Every caller is on the reactor thread, so a
  borrow/return pair is a handful of array writes with nothing to synchronize.
  A critical section here would be a lock the reactor never contends and a
  thread it never owns - the same rule `TCacheStore` and `TCacheFill` follow
  (Cache SPEC decision 7).

  THE BOUND REFUSES. `MaxConnections` connections are ALLOCATED WITH THE POOL
  and never on demand: a database connection is expensive, and "borrow opens a
  new one" is how a pool becomes a connection storm. `MaxWaiters` bounds the
  queue; a borrow with no free connection and a full queue answers `poRefused`.
  Queueing without limit is how a bounded pool becomes an unbounded one.

  WAITING IS A PARKED SLOT, NOT A BLOCKED THREAD. A borrow that cannot be
  served immediately records the caller's slot and answers `poQueued`; the
  caller parks its connection (the reactor's `ccWaiting`). A `Return` hands the
  connection to the FIRST waiter and fires the wake on the reactor thread, in
  the same turn - no eventfd, no cross-thread race.

  A CLOSED CONNECTION IS FORGOTTEN. `ForgetSlot` drops a queued waiter when
  its connection closes: the slot may be recycled, and a wake for a recycled
  slot would answer a connection that never asked (the queue's `ForgetSlot`
  rule, `src/queue/Wirthy.QueueHost.pas`).

  See docs/features/Database_Wire_Protocols/ (Phase 4). }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

const
  { Sized for a reactor thread talking to one database. 8 connections is enough
    for a pool of concurrent queries without holding 8 server backends per
    worker process; the operator overrides it.
    The ceiling and the upgrade path, as the ladder requires: the pool is a
    linear scan of 8 integers, O(8) per borrow - it would need a deployment
    with a pool in the hundreds before that scan mattered, and the upgrade is
    a free-list stack (the `TWirthyDb` shape), with the API unchanged. }
  DbPoolDefaultMaxConnections = 8;
  DbPoolDefaultMaxWaiters = 64;

type
  { What a borrow did.

    poBorrowed  AConnection is a free connection
    poQueued    no connection was free; the caller's slot is recorded and the
                caller PARKS, to be woken (AConnection is -1)
    poRefused   the queue is full; the caller must refuse the request }
  TDbPoolOutcome = (poBorrowed, poQueued, poRefused);

  { ONE WAITER: the slot to wake. Absolute order is arrival order, and the
    first waiter is the one a Return answers. }
  TDbPoolWaiter = record
    Slot: Integer;
  end;

  { Invoked on the reactor thread for the one waiter a Return just served.
    The pool is already consistent when this fires, so the handler may call
    back in - including TakeParked. }
  TDbPoolWake = procedure(ASlot: Integer) of object;

  TDbPoolConfig = record
    { Connections allocated at Create. < 1 means the default. }
    MaxConnections: Integer;
    { Slots that may wait. < 0 means the default; 0 means "never queue". }
    MaxWaiters: Integer;
    { The wake. NIL makes the pool pure bookkeeping: every transition still
      happens, nothing is resumed. That is what the unit tests drive. }
    Wake: TDbPoolWake;
  end;

  TDbPool = class
  private
    FConnections: Integer;
    FInUse: array of Boolean;
    FFreeSlots: array of Integer;
    FFreeCount: Integer;
    FInUseCount: Integer;
    FWaiters: array of TDbPoolWaiter;
    FWaicount: Integer;
    FMaxWaiters: Integer;
    FWake: TDbPoolWake;
    FRefusals: Int64;
    { The connection id currently handed to a waiting slot, until TakeParked
      collects it. -1 when that slot has nothing. }
    FParkedConn: array of Integer;
    function IsValid(AConn: Integer): Boolean;
  public
    constructor Create(const AConfig: TDbPoolConfig);
    destructor Destroy; override;

    { Borrow a connection for ASlot.

      poBorrowed: AConnection is a connection id, to be Returned later.
      poQueued:   the slot is recorded; the caller parks and later calls
                  TakeParked(ASlot) after the wake.
      poRefused:  the queue is full. The caller must refuse the request. }
    function Borrow(ASlot: Integer; out AConnection: Integer): TDbPoolOutcome;

    { Return a connection. A double return is IGNORED (it would otherwise hand
      one connection to two borrowers). The first waiter is served, if any. }
    procedure Return(AConnection: Integer);

    { The connection a wake handed to ASlot, if any. False when that slot has
      nothing - including a slot that was never woken. }
    function TakeParked(ASlot: Integer; out AConnection: Integer): Boolean;

    { A connection CLOSED while its slot was queued: drop the waiter. A slot
      that is not queued is a no-op. }
    procedure ForgetSlot(ASlot: Integer);

    { Read-only counters for an operator and for the tests. }
    property FreeCount: Integer read FFreeCount;
    property InUseCount: Integer read FInUseCount;
    property WaiterCount: Integer read FWaicount;
    property Capacity: Integer read FConnections;
    property Refusals: Int64 read FRefusals;
  end;

implementation

constructor TDbPool.Create(const AConfig: TDbPoolConfig);
var
  I: Integer;
begin
  inherited Create;
  if AConfig.MaxConnections < 1 then
    FConnections := DbPoolDefaultMaxConnections
  else
    FConnections := AConfig.MaxConnections;
  if AConfig.MaxWaiters < 0 then
    FMaxWaiters := DbPoolDefaultMaxWaiters
  else
    FMaxWaiters := AConfig.MaxWaiters;
  FWake := AConfig.Wake;
  FRefusals := 0;
  FInUseCount := 0;
  FWaicount := 0;

  { ALL CONNECTIONS ARE ALLOCATED HERE. A pool never opens on demand: a
    database connection is expensive, and an on-demand pool is a connection
    storm under load. The connection ids are 0..FConnections-1 - the caller's
    connection object is not this unit's business. }
  SetLength(FInUse, FConnections);
  SetLength(FParkedConn, 1);
  SetLength(FParkedConn, 0);
  SetLength(FFreeSlots, FConnections);
  for I := 0 to FConnections - 1 do
  begin
    FInUse[I] := False;
    FFreeSlots[I] := I;
  end;
  FFreeCount := FConnections;
end;

destructor TDbPool.Destroy;
begin
  SetLength(FInUse, 0);
  SetLength(FFreeSlots, 0);
  SetLength(FWaiters, 0);
  SetLength(FParkedConn, 0);
  inherited Destroy;
end;

function TDbPool.IsValid(AConn: Integer): Boolean;
begin
  Result := (AConn >= 0) and (AConn < FConnections);
end;

function TDbPool.Borrow(ASlot: Integer; out AConnection: Integer): TDbPoolOutcome;
var
  Conn: Integer;
begin
  AConnection := -1;

  if FFreeCount > 0 then
  begin
    { LIFO: the most recently returned connection is the warmest. }
    Dec(FFreeCount);
    Conn := FFreeSlots[FFreeCount];
    FInUse[Conn] := True;
    Inc(FInUseCount);
    AConnection := Conn;
    Exit(poBorrowed);
  end;

  { No free connection. Queue if there is room - and REFUSE if there is not:
    queueing without limit is how a bounded pool stops being bounded. }
  if FWaicount >= FMaxWaiters then
  begin
    Inc(FRefusals);
    Exit(poRefused);
  end;

  SetLength(FWaiters, FWaicount + 1);
  FWaiters[FWaicount].Slot := ASlot;
  Inc(FWaicount);
  { The parked connection is handed over by Return, not here; TakeParked only
    reports what was handed over. }
  Result := poQueued;
end;

procedure TDbPool.Return(AConnection: Integer);
var
  I: Integer;
  Slot: Integer;
begin
  if (not IsValid(AConnection)) or (not FInUse[AConnection]) then
  begin
    { A DOUBLE RETURN or an id the pool never handed out. Ignoring it keeps
      the invariant that a connection is in at most one place. }
    Exit;
  end;
  FInUse[AConnection] := False;
  Dec(FInUseCount);

  if FWaicount > 0 then
  begin
    { HAND IT TO THE FIRST WAITER, not the free list: a waiter has been
      waiting, and putting the connection back would need a second wake. }
    Slot := FWaiters[0].Slot;
    for I := 1 to FWaicount - 1 do
      FWaiters[I - 1] := FWaiters[I];
    Dec(FWaicount);
    SetLength(FWaiters, FWaicount);

    FInUse[AConnection] := True;
    Inc(FInUseCount);
    { Remember the connection for that slot until TakeParked collects it. }
    if Slot >= Length(FParkedConn) then
      SetLength(FParkedConn, Slot + 1);
    FParkedConn[Slot] := AConnection + 1;   { 0 means "nothing" }
    if Assigned(FWake) then
      FWake(Slot);
    Exit;
  end;

  { No waiter: it goes back to the free list. }
  if FFreeCount < FConnections then
  begin
    FFreeSlots[FFreeCount] := AConnection;
    Inc(FFreeCount);
  end;
end;

function TDbPool.TakeParked(ASlot: Integer; out AConnection: Integer): Boolean;
begin
  AConnection := -1;
  if (ASlot < 0) or (ASlot >= Length(FParkedConn)) then
    Exit(False);
  if FParkedConn[ASlot] = 0 then
    Exit(False);
  AConnection := FParkedConn[ASlot] - 1;
  FParkedConn[ASlot] := 0;
  Result := True;
end;

procedure TDbPool.ForgetSlot(ASlot: Integer);
var
  I, J: Integer;
begin
  { A connection CLOSED while its slot was queued must not be woken later: the
    slot may be recycled, and a wake for a recycled slot would answer a
    connection that never asked. }
  for I := 0 to FWaicount - 1 do
    if FWaiters[I].Slot = ASlot then
    begin
      for J := I + 1 to FWaicount - 1 do
        FWaiters[J - 1] := FWaiters[J];
      Dec(FWaicount);
      SetLength(FWaiters, FWaicount);
      Exit;
    end;
end;

end.
