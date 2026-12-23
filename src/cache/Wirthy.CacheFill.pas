unit Wirthy.CacheFill;
{ The cache's fill gate: one caller produces a missing value, every other
  caller for that key waits for it.

  REACTOR-THREAD ONLY, like the store it serves. No lock, no critical section,
  no thread: waiting is a PARKED CONNECTION the gate records by slot, not a
  blocked thread. The gate holds keys, never values - the leader writes the
  value into TCacheStore and then reports the fill complete, and a waiter
  reads it from the store like any other reader.

  THE SHAPE IS THE QUEUE'S WAITER REGISTRY (src/queue/Wirthy.QueueHost.pas):
  a per-key list of (slot, absolute deadline), a wake that fires on the
  reactor thread in the same turn the completion lands, a per-turn expiry
  sweep and a ForgetSlot for a connection that closed. The unit is COPIED in
  structure and NOT used: src/queue sits above src/cache (wirthy.mk), so this
  library cannot depend on it.

  SCOPE: per process. One worker per key means one gate per worker, so N
  workers can fill one key N times. That is the existing sharding model
  (Cache_v1.SPEC decision 7), not a new limitation.

  See docs/features/Cache_Fill/CacheFill_v1.SPEC.md. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.CacheStore;

const
  { How long a fill may stay open before its waiters are released. 500 ms is
    generous for an in-process cache-aside fill - it is a backstop for a
    producer that hung, not the normal path. Overridden by the config. }
  CacheFillDefaultDeadlineMs = 500;
  { Open fills. An array, linearly scanned (SPEC decision 12: the HIT path
    never calls the gate, and open fills are few). }
  CacheFillMaxFills = 256;

type
  { The decision BeginFill returns.

    cfLeader   this caller produces the value; complete or fail the fill
    cfWaiter   a fill is in flight; the caller PARKS the slot and waits
    cfRefused  the fill table is full; the caller refuses the request. It
               must NOT start a second producer. }
  TCacheFillRole = (cfLeader, cfWaiter, cfRefused);

  { How a waiter was resolved.

    foFilled   the value is in the store; read it
    foFailed   the leader's producer failed, or gave up on the fill
    foExpired  the waiter's or the fill's deadline passed first }
  TCacheFillOutcome = (foFilled, foFailed, foExpired);

  { Invoked on the reactor thread for ONE resolved waiter, exactly once.

    AKey is the gate's own copy of the key and is valid only for the duration
    of the call. The VALUE is not passed: it is in the store, and the waiter
    reads it from there (SPEC decision 4).

    The gate is already consistent when this fires, so the handler MAY call
    back into the gate - but it must not free the gate. }
  TCacheFillWake = procedure(ASlot: Integer; AOutcome: TCacheFillOutcome;
    const AKey: TSlice) of object;

  TCacheFillConfig = record
    { Absolute-deadline budget for a fill and, by default, for its waiters.
      <= 0 means CacheFillDefaultDeadlineMs. }
    DeadlineMs: Int64;
    { Open fills. < 1 means CacheFillMaxFills. }
    MaxFills: Integer;
    { The host's resume. NIL makes the gate pure bookkeeping: every transition
      still happens, no connection is resumed. That is what the unit tests
      drive, and what a consumer that polls the gate wants. }
    Wake: TCacheFillWake;
  end;

  TCacheFillStats = record
    FillsStarted: Int64;
    FillsCompleted: Int64;      { Complete found a fill - with or without waiters }
    FillsFailed: Int64;         { Fail found a fill }
    FillsExpired: Int64;        { the fill's own deadline passed }
    WaitersJoined: Int64;
    WaitersAnswered: Int64;     { foFilled + foFailed, by Complete/Fail }
    WaitersExpired: Int64;
    WaitersAbandoned: Int64;    { the connection closed first }
    Refusals: Int64;            { cfRefused: the table was full }
  end;

  { One coalesced caller: the connection to resume and its own deadline. The
    deadline is ABSOLUTE on this gate's clock, and is what the sweep compares -
    so a waiter that joined late does not inherit a longer wait. }
  TCacheFillWaiter = record
    Slot: Integer;
    DeadlineMs: Int64;
  end;

  { ONE OPEN FILL. Its key is an OWNED COPY: a caller's slice points into a
    connection buffer that dies with the connection, and this entry outlives
    the call that made it (SPEC decision 5). }
  TCacheFillEntry = record
    Key: AnsiString;
    DeadlineMs: Int64;
    Waiters: array of TCacheFillWaiter;
    WaiterCount: Integer;
  end;

  TCacheFill = class
  private
    { The open fills, an array scanned linearly (SPEC decision 12). Only
      entries [0..FCount-1] are live; the rest are Default'd so a removed key
      string is released rather than held for the process's life. }
    FEntries: array of TCacheFillEntry;
    FCount: Integer;
    FMaxFills: Integer;
    FDeadlineMs: Int64;
    FWake: TCacheFillWake;
    FClock: TCacheClockMs;
    FStats: TCacheFillStats;
    function NowMs: Int64;
    { The index of AKey's open fill, or -1. }
    function FindFill(const AKey: TSlice): Integer;
    { Append a waiter to FEntries[AIndex]. }
    procedure AddWaiter(AIndex, ASlot: Integer; ADeadlineMs: Int64);
    { Remove the waiter at AIndex/APosition, keeping arrival order. }
    procedure RemoveWaiterAt(AIndex, APosition: Integer);
    { Drop one entry, keeping the array dense and releasing its key. }
    procedure RemoveEntry(AIndex: Integer);
    { Close a fill because its OWN deadline passed: answer every waiter
      foExpired and remove the entry. The single place FillsExpired moves. }
    procedure ExpireFill(AIndex: Integer);
    { Fire the wake for one resolved waiter, if a wake was configured. The key
      is the gate's own copy and is valid for the duration of the call. }
    procedure FireWake(ASlot: Integer; AOutcome: TCacheFillOutcome;
      const AKey: AnsiString);
  public
    { AClock nil means GetTickCount64, as the store does. }
    constructor Create(const AConfig: TCacheFillConfig;
      AClock: TCacheClockMs = nil);
    destructor Destroy; override;

    { THE DECISION. AKey is copied. ASlot is the connection to park and is used
      only for cfWaiter; pass -1 when there is no slot (a background filler).
      ADeadlineMs is absolute on this gate's clock; <= 0 means the config's
      budget from now.

      Lazy expiry: if AKey's fill has already passed its deadline, that fill is
      expired first - answering its waiters - and the caller is then decided
      afresh, as the leader (SPEC decision 7). }
    function BeginFill(const AKey: TSlice; ASlot: Integer;
      ADeadlineMs: Int64): TCacheFillRole;

    { The leader put the value in the store. Answer every waiter with foFilled
      and close the fill. Returns how many waiters were answered; 0 when there
      was no fill for the key (a leader that gave up, or a duplicate call). }
    function Complete(const AKey: TSlice): Integer;

    { The leader could not produce a value. Answer every waiter with foFailed
      and close the fill, so the next caller starts a fresh one. Nothing is
      stored (SPEC decision 9). Returns how many waiters were answered. }
    function Fail(const AKey: TSlice): Integer;

    { A waiter's connection closed. Remove that waiter (every registration of
      the slot - a slot waits on one fill at a time, so that is one). False
      when ASlot was not waiting on any fill, which is the normal case for a
      close. The fill itself is unaffected (SPEC decision 11). }
    function Abandon(ASlot: Integer): Boolean;

    { THE TURN SWEEP, the same contract as the store's TTL sweep. Answers every
      waiter whose own deadline has passed, and closes every fill whose
      deadline has passed (answering its remaining waiters). Returns how many
      waiters it answered. }
    function Expire: Integer;

    { Read-only checks, for tests and for an operator's INFO. }
    function InFlight(const AKey: TSlice): Boolean;
    function WaiterCount(const AKey: TSlice): Integer;
    function OpenFills: Integer;
    property Stats: TCacheFillStats read FStats;
  end;

implementation

function CopyKey(const AKey: TSlice): AnsiString;
begin
  Result := '';
  if AKey.Len = 0 then
    Exit;
  SetLength(Result, AKey.Len);
  Move(AKey.P^, Result[1], AKey.Len);
end;

function KeysEqual(const AStored: AnsiString; const AKey: TSlice): Boolean;
begin
  Result := PtrUInt(Length(AStored)) = AKey.Len;
  if Result and (AKey.Len > 0) then
    Result := CompareByte(AStored[1], AKey.P^, AKey.Len) = 0;
end;

{ --- construction ---------------------------------------------------------- }

constructor TCacheFill.Create(const AConfig: TCacheFillConfig;
  AClock: TCacheClockMs);
begin
  inherited Create;
  FMaxFills := AConfig.MaxFills;
  if FMaxFills < 1 then
    FMaxFills := CacheFillMaxFills;
  FDeadlineMs := AConfig.DeadlineMs;
  if FDeadlineMs <= 0 then
    FDeadlineMs := CacheFillDefaultDeadlineMs;
  FWake := AConfig.Wake;
  FClock := AClock;
  FCount := 0;
  { The array is allocated ONCE at its bound and entries are Default'd as they
    are removed, so a fill never reallocates the table and a removed key string
    is released rather than held for the process's life. }
  SetLength(FEntries, FMaxFills);
end;

destructor TCacheFill.Destroy;
var
  I: Integer;
begin
  { Release every key copy and every waiter list before the array goes. }
  for I := 0 to FCount - 1 do
    FEntries[I] := Default(TCacheFillEntry);
  SetLength(FEntries, 0);
  inherited Destroy;
end;

function TCacheFill.NowMs: Int64;
begin
  if Assigned(FClock) then
    Result := FClock()
  else
    Result := Int64(GetTickCount64);
end;

{ --- the table ------------------------------------------------------------- }

function TCacheFill.FindFill(const AKey: TSlice): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to FCount - 1 do
    if KeysEqual(FEntries[I].Key, AKey) then
    begin
      Result := I;
      Exit;
    end;
end;

procedure TCacheFill.AddWaiter(AIndex, ASlot: Integer; ADeadlineMs: Int64);
var
  N: Integer;
begin
  N := FEntries[AIndex].WaiterCount;
  if N >= Length(FEntries[AIndex].Waiters) then
    SetLength(FEntries[AIndex].Waiters, N + 4);
  FEntries[AIndex].Waiters[N].Slot := ASlot;
  FEntries[AIndex].Waiters[N].DeadlineMs := ADeadlineMs;
  FEntries[AIndex].WaiterCount := N + 1;
end;

procedure TCacheFill.RemoveWaiterAt(AIndex, APosition: Integer);
var
  I, N: Integer;
begin
  N := FEntries[AIndex].WaiterCount;
  for I := APosition to N - 2 do
    FEntries[AIndex].Waiters[I] := FEntries[AIndex].Waiters[I + 1];
  FEntries[AIndex].Waiters[N - 1] := Default(TCacheFillWaiter);
  FEntries[AIndex].WaiterCount := N - 1;
end;

procedure TCacheFill.RemoveEntry(AIndex: Integer);
var
  I: Integer;
begin
  { ASSIGN, never FillChar or Move: the entry holds a string and a dynamic
    array, and a bitwise copy of either would double free (fpc-gotchas.md). }
  FEntries[AIndex] := Default(TCacheFillEntry);
  for I := AIndex to FCount - 2 do
    FEntries[I] := FEntries[I + 1];
  FEntries[FCount - 1] := Default(TCacheFillEntry);
  Dec(FCount);
end;

procedure TCacheFill.FireWake(ASlot: Integer; AOutcome: TCacheFillOutcome;
  const AKey: AnsiString);
begin
  if not Assigned(FWake) then
    Exit;
  { The key is the gate's OWN copy, already detached from the entry, so a
    handler that re-enters the gate cannot invalidate the slice it was given. }
  if Length(AKey) = 0 then
    FWake(ASlot, AOutcome, SliceEmpty)
  else
    FWake(ASlot, AOutcome, SliceOf(@AKey[1], PtrUInt(Length(AKey))));
end;

procedure TCacheFill.ExpireFill(AIndex: Integer);
var
  Slots: array of Integer;
  K: AnsiString;
  I, N: Integer;
begin
  K := FEntries[AIndex].Key;
  N := FEntries[AIndex].WaiterCount;
  SetLength(Slots, N);
  for I := 0 to N - 1 do
    Slots[I] := FEntries[AIndex].Waiters[I].Slot;
  { THE FILL IS CLOSED BEFORE ANY WAKE FIRES, so a handler that re-enters sees
    a consistent table and cannot be answered twice. }
  Inc(FStats.FillsExpired);
  Inc(FStats.WaitersExpired, N);
  RemoveEntry(AIndex);
  for I := 0 to N - 1 do
    FireWake(Slots[I], foExpired, K);
end;

{ --- the decision ---------------------------------------------------------- }

function TCacheFill.BeginFill(const AKey: TSlice; ASlot: Integer;
  ADeadlineMs: Int64): TCacheFillRole;
var
  I: Integer;
  Deadline, Now: Int64;
begin
  Now := NowMs;
  Deadline := ADeadlineMs;
  if Deadline <= 0 then
    Deadline := Now + FDeadlineMs;

  I := FindFill(AKey);
  { LAZY EXPIRY: an overdue fill is expired on the way in, so a caller is never
    joined to a fill whose leader has stopped answering. The caller is then
    decided afresh - and is the leader. }
  if (I >= 0) and (FEntries[I].DeadlineMs <= Now) then
  begin
    ExpireFill(I);
    I := FindFill(AKey);
  end;

  if I >= 0 then
  begin
    { A FILL IS IN FLIGHT: this caller waits. Checked BEFORE the bound, because
      a full table is not a refusal for a key already being filled - refusing
      that would be the stampede the gate exists to prevent. }
    AddWaiter(I, ASlot, Deadline);
    Inc(FStats.WaitersJoined);
    Exit(cfWaiter);
  end;

  if FCount >= FMaxFills then
  begin
    { Refused, state unchanged: the caller refuses the request rather than
      becoming an N-th producer. }
    Inc(FStats.Refusals);
    Exit(cfRefused);
  end;

  Inc(FCount);
  FEntries[FCount - 1] := Default(TCacheFillEntry);
  FEntries[FCount - 1].Key := CopyKey(AKey);
  FEntries[FCount - 1].DeadlineMs := Deadline;
  Inc(FStats.FillsStarted);
  Result := cfLeader;
end;

{ --- completing and failing ------------------------------------------------ }

function TCacheFill.Complete(const AKey: TSlice): Integer;
var
  Slots: array of Integer;
  K: AnsiString;
  I, N, Pos: Integer;
begin
  Result := 0;
  Pos := FindFill(AKey);
  if Pos < 0 then
    Exit;
  K := FEntries[Pos].Key;
  N := FEntries[Pos].WaiterCount;
  SetLength(Slots, N);
  for I := 0 to N - 1 do
    Slots[I] := FEntries[Pos].Waiters[I].Slot;
  { CONSISTENT BEFORE ANY WAKE: the entry is removed first, so a handler that
    re-enters the gate sees no fill for this key and gets a no-op from a second
    Complete rather than a double answer. }
  Inc(FStats.FillsCompleted);
  Inc(FStats.WaitersAnswered, N);
  RemoveEntry(Pos);
  for I := 0 to N - 1 do
    FireWake(Slots[I], foFilled, K);
  Result := N;
end;

function TCacheFill.Fail(const AKey: TSlice): Integer;
var
  Slots: array of Integer;
  K: AnsiString;
  I, N, Pos: Integer;
begin
  Result := 0;
  Pos := FindFill(AKey);
  if Pos < 0 then
    Exit;
  K := FEntries[Pos].Key;
  N := FEntries[Pos].WaiterCount;
  SetLength(Slots, N);
  for I := 0 to N - 1 do
    Slots[I] := FEntries[Pos].Waiters[I].Slot;
  Inc(FStats.FillsFailed);
  Inc(FStats.WaitersAnswered, N);
  RemoveEntry(Pos);
  for I := 0 to N - 1 do
    FireWake(Slots[I], foFailed, K);
  Result := N;
end;

{ --- a waiter leaving ------------------------------------------------------ }

function TCacheFill.Abandon(ASlot: Integer): Boolean;
var
  I, J: Integer;
  Removed: Integer;
begin
  Result := False;
  Removed := 0;
  I := 0;
  { A waiter is identified by its slot and nothing else, and a slot waits on
    one fill at a time - so this scans the open fills' lists, which is bounded
    by the fill count and only runs when a connection closes. }
  while I < FCount do
  begin
    J := 0;
    while J < FEntries[I].WaiterCount do
    begin
      if FEntries[I].Waiters[J].Slot = ASlot then
      begin
        RemoveWaiterAt(I, J);
        Inc(Removed);
        Inc(FStats.WaitersAbandoned);
        { A DROPPED WAITER IS NOT WOKEN. Its connection is already gone, and a
          recycled slot would be answered for a connection that never asked.
          The gate's contract is one answer per waiter - and the answer for
          this one is "the connection closed", which the prose of the SPEC
          states as an abandonment rather than an outcome. }
        Continue;
      end;
      Inc(J);
    end;
    Inc(I);
  end;
  Result := Removed > 0;
end;

{ --- the sweep ------------------------------------------------------------- }

function TCacheFill.Expire: Integer;
var
  Slots: array of Integer;
  Keys: array of AnsiString;
  N, Answered: Integer;
  I, J: Integer;
  Now: Int64;
  K: AnsiString;

  procedure AddPending(ASlot: Integer; const AKey: AnsiString);
  begin
    if N >= Length(Slots) then
    begin
      SetLength(Slots, N + 8);
      SetLength(Keys, N + 8);
    end;
    Slots[N] := ASlot;
    Keys[N] := AKey;
    Inc(N);
  end;

begin
  Result := 0;
  Answered := 0;
  N := 0;
  Now := NowMs;
  I := 0;
  while I < FCount do
  begin
    if FEntries[I].DeadlineMs <= Now then
    begin
      { THE FILL'S OWN DEADLINE: its remaining waiters are answered and the
        entry goes. ExpireFill fires the wakes itself, and it is the only place
        a fill's expiry is counted. }
      Result := Result + FEntries[I].WaiterCount;
      ExpireFill(I);
      Continue;
    end;

    { The fill is still live. Its WAITERS may not be: each has its own
      deadline, so a late joiner does not get the leader's whole budget. }
    J := 0;
    while J < FEntries[I].WaiterCount do
    begin
      if FEntries[I].Waiters[J].DeadlineMs <= Now then
      begin
        K := FEntries[I].Key;
        AddPending(FEntries[I].Waiters[J].Slot, K);
        RemoveWaiterAt(I, J);
        Inc(FStats.WaitersExpired);
        Inc(Answered);
        Continue;
      end;
      Inc(J);
    end;
    Inc(I);
  end;

  { Wake AFTER the table is settled: a handler that re-enters would otherwise
    see the array being shifted underneath the sweep. }
  for I := 0 to N - 1 do
    FireWake(Slots[I], foExpired, Keys[I]);
  Result := Result + Answered;
end;

{ --- introspection --------------------------------------------------------- }

function TCacheFill.InFlight(const AKey: TSlice): Boolean;
begin
  Result := FindFill(AKey) >= 0;
end;

function TCacheFill.WaiterCount(const AKey: TSlice): Integer;
var
  I: Integer;
begin
  I := FindFill(AKey);
  if I < 0 then
    Result := 0
  else
    Result := FEntries[I].WaiterCount;
end;

function TCacheFill.OpenFills: Integer;
begin
  Result := FCount;
end;

end.
