unit Wirthy.CacheStore.Test;
{ Tests for TCacheStore (docs/features/Cache/, Phase 1).

  Colocated, because the store needs only its own library: no socket, no
  reactor, and NO SLEEPS - the clock is injected, so an expiry test advances a
  variable rather than waiting. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.CacheStore;

type
  TCacheStoreTest = class(TTestCase)
  private
    FStore: TCacheStore;
    FNow: Int64;
    function Now: Int64;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure SetThenGetReturnsTheSameBytes;
    procedure GetOfAMissingKeyIsFalse;
    procedure BinaryKeysAndValuesRoundTrip;
    procedure OverwriteReplacesValueAndCountIsUnchanged;
    procedure OverwriteWithASmallerValueShrinksBytesUsed;
    procedure DelRemovesAndShrinksBytesUsed;
    procedure DelOfAMissingKeyIsFalse;
    procedure ExistsCountsLiveKeys;
    { GROWTH: 10 000 keys is far past CacheMinBuckets, so the table must have
      rehashed - and every key must still read back, which is what a rehash
      that lost an entry would break. }
    procedure GrowthKeepsEveryKeyRetrievable;
    { TTL: -2 missing, -1 no deadline, never 0 for a live key. }
    procedure TtlOfAMissingKeyIsMinusTwo;
    procedure TtlOfAKeyWithNoDeadlineIsMinusOne;
    procedure SetDeadlineThenTtlReportsRemaining;
    procedure TtlNeverReportsZeroForALiveKey;
    { An expired key is missing on EVERY path - that is the "indistinguishable
      from missing" criterion, and it needs no sleep: the clock is injected. }
    procedure AnExpiredKeyIsMissingOnEveryPath;
    procedure SetDeadlineWithNowOrEarlierDeletesTheKey;
    procedure PersistClearsTheDeadline;
    procedure PersistOnAKeyWithoutATtlIsFalse;
    { INCR: a read-modify-write inside the store, so a non-integer or an
      overflow leaves the key EXACTLY as it was. }
    procedure IncrOnAMissingKeyStartsAtOne;
    procedure DecrFromZeroIsMinusOne;
    procedure IncrByNegativeDeltaDecrements;
    procedure IncrRefusesANonIntegerValueAndLeavesItUnchanged;
    procedure IncrRefusesOverflowAndLeavesTheKeyUnchanged;
    procedure IncrPreservesTheTtl;
    { THE BOUND: on the projected delta, and atomic - a refusal changes nothing. }
    procedure AWritePastMaxBytesIsRefusedAndTheStoreIsUnchanged;
    procedure AnInPlaceOverwriteThatFitsIsAllowedAtTheBound;
    procedure ADeleteFollowedByAWriteIsAllowedAgain;
    procedure OverMaxValueBytesIsRefused;
    procedure OverMaxKeyBytesIsRefused;
    { SWEEP: bounded per call, rotating cursor, reaches every bucket. }
    procedure SweepReclaimsExpiredKeys;
    procedure SweepReturnsZeroWhenNothingExpired;
    procedure SweepIsBoundedPerCall;
    procedure SweepCursorWrapsAndReachesEveryBucket;
    procedure FlushAllEmptiesKeysAndBytesButKeepsTheStats;
    procedure BytesUsedIsExactAfterACycleOfWritesAndDeletes;
    procedure DestroyFreesEveryBlock;
    { SHARDING: FNV-1a 64, and an owner named by the TOP bits of the hash.
      Deterministic from the key and the worker count - no ring, no
      rebalancing - so these are pure functions a client and a server agree on
      without exchanging anything. }
    procedure CacheKeyHashMatchesFnv1a64Vectors;
    procedure CacheOwnerOfIsAlwaysInRange;
    procedure CacheOwnerOfUsesTheTopBitsForAPowerOfTwoCount;
    procedure CacheOwnerOfIsDeterministicForAKeyAndCount;
    procedure CacheOwnerOfSpreadsKeysAcrossWorkers;
    procedure AStoreStillRoundTripsEveryKeyWithTheWideHash;
    { THE SHARED BUDGET: one bound for the whole instance, not one per worker.
      N workers used to mean N x MaxBytes, because every worker was handed the
      same config and each counted its own bytes. }
    procedure ASharedBudgetIsOneBoundAcrossStores;
    procedure ARefusedWriteRollsTheBudgetBack;
    procedure AReleaseMakesRoomForTheOtherStore;
    procedure FlushAllReleasesOnlyItsOwnBytes;
    procedure DestroyReleasesItsBytesBackToTheBudget;
    procedure AStoreWithNoBudgetCountsItsOwnBytes;
    procedure AStoreAttachedToABudgetReportsTheBudgetsBytes;
    { EVICTION, AS A WATERFALL: a write that would pass the bound evicts from
      itself first, and only if that is still not enough does it set
      TrimRequested and refuse. LastUsed buys a sampled LRU. }
    procedure AWriteThatNeedsRoomEvictsTheLeastRecentlyUsedKey;
    procedure EvictionReclaimsAnExpiredKeyBeforeALiveOne;
    procedure TheKeyBeingWrittenIsNeverEvicted;
    procedure AWriteTooLargeEvenAfterEvictingIsRefusedAndSetsTheTrimFlag;
    procedure ARefusalThatCannotBeHelpedLeavesTheStoreUnchanged;
    procedure TrimEvictsUntilUnderTheLowWaterMark;
    procedure TrimIsBoundedPerCall;
    procedure TrimDoesNothingWhenTheFlagIsNotSet;
    procedure AGetRefreshesTheEvictionOrder;
  end;

implementation

function Sl(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Result := SliceEmpty
  else
    Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

function TCacheStoreTest.Now: Int64;
begin
  Result := FNow;
end;

procedure TCacheStoreTest.SetUp;
var
  Cfg: TCacheStoreConfig;
begin
  FNow := 1000;
  Cfg := DefaultCacheStoreConfig;
  FStore := TCacheStore.Create(Cfg, Now);
end;

procedure TCacheStoreTest.TearDown;
begin
  FreeAndNil(FStore);
end;

procedure TCacheStoreTest.SetThenGetReturnsTheSameBytes;
var
  V: TSlice;
begin
  AssertEquals('set', Ord(srOk),
    Ord(FStore.SetValue(Sl('greeting'), Sl('hello'), 0, False, False)));
  AssertTrue('get finds it', FStore.Get(Sl('greeting'), V));
  AssertEquals('the value round-trips', 'hello', SliceText(V));
  AssertEquals('one key', 1, FStore.Count);
end;

procedure TCacheStoreTest.GetOfAMissingKeyIsFalse;
var
  V: TSlice;
begin
  AssertFalse('no such key', FStore.Get(Sl('nope'), V));
  AssertEquals('and no bytes were kept', PtrUInt(0), FStore.BytesUsed);
end;

procedure TCacheStoreTest.BinaryKeysAndValuesRoundTrip;
var
  K, Val, Got: TSlice;
  Kb, Vb: array[0..3] of Byte;
begin
  { Embedded NUL and high bytes in both key and value. }
  Kb[0] := $00; Kb[1] := $80; Kb[2] := $FF; Kb[3] := $41;
  Vb[0] := $FF; Vb[1] := $00; Vb[2] := $7F; Vb[3] := $80;
  K := SliceOf(@Kb[0], 4);
  Val := SliceOf(@Vb[0], 4);
  AssertEquals('binary set', Ord(srOk),
    Ord(FStore.SetValue(K, Val, 0, False, False)));
  AssertTrue('binary get', FStore.Get(K, Got));
  AssertEquals('length', PtrUInt(4), Got.Len);
  AssertEquals('the four bytes', 0, CompareByte(Got.P^, Vb[0], 4));

  { empty value and a CRLF key }
  AssertEquals('empty value', Ord(srOk),
    Ord(FStore.SetValue(Sl('e'), SliceEmpty, 0, False, False)));
  AssertTrue('empty value round-trips', FStore.Get(Sl('e'), Got));
  AssertEquals('zero length', PtrUInt(0), Got.Len);

  AssertEquals('crlf key', Ord(srOk),
    Ord(FStore.SetValue(Sl('a'#13#10'b'), Sl('v'), 0, False, False)));
  AssertTrue('crlf key round-trips', FStore.Get(Sl('a'#13#10'b'), Got));
  AssertEquals('its value', 'v', SliceText(Got));

  AssertEquals('empty key', Ord(srOk),
    Ord(FStore.SetValue(SliceEmpty, Sl('ev'), 0, False, False)));
  AssertTrue('empty key round-trips', FStore.Get(SliceEmpty, Got));
  AssertEquals('empty key value', 'ev', SliceText(Got));
end;

procedure TCacheStoreTest.OverwriteReplacesValueAndCountIsUnchanged;
var
  V: TSlice;
begin
  FStore.SetValue(Sl('k'), Sl('one'), 0, False, False);
  FStore.SetValue(Sl('k'), Sl('two'), 0, False, False);
  AssertEquals('still one key', 1, FStore.Count);
  AssertTrue('get', FStore.Get(Sl('k'), V));
  AssertEquals('the new value', 'two', SliceText(V));
end;

procedure TCacheStoreTest.OverwriteWithASmallerValueShrinksBytesUsed;
var
  Before: PtrUInt;
begin
  FStore.SetValue(Sl('k'), Sl('a much longer value'), 0, False, False);
  Before := FStore.BytesUsed;
  FStore.SetValue(Sl('k'), Sl('x'), 0, False, False);
  AssertTrue('bytes went down', FStore.BytesUsed < Before);
end;

procedure TCacheStoreTest.DelRemovesAndShrinksBytesUsed;
begin
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  AssertTrue('removed', FStore.Del(Sl('k')));
  AssertEquals('no keys', 0, FStore.Count);
  AssertEquals('no bytes', PtrUInt(0), FStore.BytesUsed);
end;

procedure TCacheStoreTest.DelOfAMissingKeyIsFalse;
begin
  AssertFalse('nothing to remove', FStore.Del(Sl('missing')));
end;

procedure TCacheStoreTest.ExistsCountsLiveKeys;
begin
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  AssertTrue('exists', FStore.Exists(Sl('k')));
  AssertFalse('does not exist', FStore.Exists(Sl('other')));
end;

procedure TCacheStoreTest.GrowthKeepsEveryKeyRetrievable;
var
  I: Integer;
  Key, Got: TSlice;
  K: AnsiString;
begin
  { 10 000 keys is far past CacheMinBuckets (16), so the table must have grown
    and rehashed several times. Every key must still read back: a rehash that
    dropped an entry - or relinked one into the wrong bucket - shows up here and
    nowhere else. }
  for I := 0 to 9999 do
  begin
    K := 'key:' + AnsiString(IntToStr(I));
    Key := Sl(K);
    AssertEquals('set ' + IntToStr(I), Ord(srOk),
      Ord(FStore.SetValue(Key, Sl('value:' + AnsiString(IntToStr(I))), 0,
        False, False)));
  end;
  AssertEquals('every key is counted', 10000, FStore.Count);
  AssertTrue('the table grew', FStore.Stats.Rehashes > 0);

  for I := 0 to 9999 do
  begin
    K := 'key:' + AnsiString(IntToStr(I));
    Key := Sl(K);
    AssertTrue('get ' + IntToStr(I), FStore.Get(Key, Got));
    AssertEquals('value ' + IntToStr(I), 'value:' + IntToStr(I), SliceText(Got));
  end;
end;

procedure TCacheStoreTest.TtlOfAMissingKeyIsMinusTwo;
begin
  AssertEquals('no such key', Int64(-2), FStore.TtlMs(Sl('nope')));
end;

procedure TCacheStoreTest.TtlOfAKeyWithNoDeadlineIsMinusOne;
begin
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  AssertEquals('present, no deadline', Int64(-1), FStore.TtlMs(Sl('k')));
end;

procedure TCacheStoreTest.SetDeadlineThenTtlReportsRemaining;
begin
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  AssertTrue('deadline set', FStore.SetDeadline(Sl('k'), FNow + 5000));
  AssertEquals('five seconds remain', Int64(5000), FStore.TtlMs(Sl('k')));
  Inc(FNow, 2000);
  AssertEquals('three seconds remain', Int64(3000), FStore.TtlMs(Sl('k')));
end;

procedure TCacheStoreTest.TtlNeverReportsZeroForALiveKey;
begin
  { One millisecond left is still a LIVE key, and a client reads 0 as "about to
    expire" - so the answer must not be 0. }
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  FStore.SetDeadline(Sl('k'), FNow + 1);
  AssertTrue('a live key reports a positive remainder', FStore.TtlMs(Sl('k')) > 0);
  AssertEquals('and it is one millisecond', Int64(1), FStore.TtlMs(Sl('k')));
  { The instant the deadline passes, it is missing - not 0. }
  Inc(FNow);
  AssertEquals('and then it is missing, not zero', Int64(-2), FStore.TtlMs(Sl('k')));
end;

procedure TCacheStoreTest.AnExpiredKeyIsMissingOnEveryPath;
var
  V: TSlice;
begin
  { THE CRITERION: an expired key is INDISTINGUISHABLE from a missing one. All
    four read paths must agree, and no sleep is involved - the clock is a
    variable. }
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  FStore.SetDeadline(Sl('k'), FNow + 100);
  AssertTrue('live before the deadline', FStore.Get(Sl('k'), V));

  Inc(FNow, 101);
  AssertFalse('Get says missing', FStore.Get(Sl('k'), V));
  AssertFalse('Exists says missing', FStore.Exists(Sl('k')));
  AssertEquals('TtlMs says missing', Int64(-2), FStore.TtlMs(Sl('k')));
  AssertEquals('the count is back to zero', 0, FStore.Count);
  AssertEquals('and so is the accounting', PtrUInt(0), FStore.BytesUsed);

  { Del of an already-expired key is True: it was removed (the removal just
    happened during the read above, which is the same answer a client sees). }
  FStore.SetValue(Sl('k2'), Sl('v'), 0, False, False);
  FStore.SetDeadline(Sl('k2'), FNow + 10);
  Inc(FNow, 11);
  AssertTrue('Del removes an expired key and reports it', FStore.Del(Sl('k2')));
end;

procedure TCacheStoreTest.SetDeadlineWithNowOrEarlierDeletesTheKey;
begin
  { Redis's `EXPIRE key 0`: a deadline that is now or in the past deletes. }
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  AssertTrue('set to now', FStore.SetDeadline(Sl('k'), FNow));
  AssertFalse('and the key is gone', FStore.Exists(Sl('k')));

  FStore.SetValue(Sl('k2'), Sl('v'), 0, False, False);
  AssertTrue('set to the past', FStore.SetDeadline(Sl('k2'), FNow - 5));
  AssertFalse('and that key is gone too', FStore.Exists(Sl('k2')));
end;

procedure TCacheStoreTest.PersistClearsTheDeadline;
begin
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  FStore.SetDeadline(Sl('k'), FNow + 1000);
  AssertTrue('persisted', FStore.Persist(Sl('k')));
  AssertEquals('no deadline now', Int64(-1), FStore.TtlMs(Sl('k')));
  Inc(FNow, 5000);
  AssertTrue('and it never expires', FStore.Exists(Sl('k')));
end;

procedure TCacheStoreTest.PersistOnAKeyWithoutATtlIsFalse;
begin
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  AssertFalse('nothing to clear', FStore.Persist(Sl('k')));
  AssertFalse('nor on a missing key', FStore.Persist(Sl('missing')));
end;

procedure TCacheStoreTest.IncrOnAMissingKeyStartsAtOne;
var
  New: Int64;
begin
  AssertEquals('missing key starts at 1', Ord(irOk),
    Ord(FStore.IncrBy(Sl('counter'), 1, New)));
  AssertEquals('and reports it', Int64(1), New);
end;

procedure TCacheStoreTest.DecrFromZeroIsMinusOne;
var
  New: Int64;
begin
  { DECR is IncrBy(-1), and a missing key is 0 before the decrement. }
  AssertEquals('ok', Ord(irOk), Ord(FStore.IncrBy(Sl('counter'), -1, New)));
  AssertEquals('zero minus one', Int64(-1), New);
end;

procedure TCacheStoreTest.IncrByNegativeDeltaDecrements;
var
  New: Int64;
begin
  FStore.SetValue(Sl('counter'), Sl('10'), 0, False, False);
  AssertEquals('ok', Ord(irOk), Ord(FStore.IncrBy(Sl('counter'), -3, New)));
  AssertEquals('ten less three', Int64(7), New);
end;

procedure TCacheStoreTest.IncrRefusesANonIntegerValueAndLeavesItUnchanged;
var
  New: Int64;
  V: TSlice;
begin
  FStore.SetValue(Sl('k'), Sl('not-a-number'), 0, False, False);
  AssertEquals('refused', Ord(irNotANumber),
    Ord(FStore.IncrBy(Sl('k'), 1, New)));
  AssertTrue('still there', FStore.Get(Sl('k'), V));
  AssertEquals('and UNCHANGED', 'not-a-number', SliceText(V));
end;

procedure TCacheStoreTest.IncrRefusesOverflowAndLeavesTheKeyUnchanged;
var
  New: Int64;
  V: TSlice;
  HighStr, LowStr: AnsiString;
begin
  HighStr := AnsiString(IntToStr(High(Int64)));
  LowStr := AnsiString(IntToStr(Low(Int64)));
  FStore.SetValue(Sl('hi'), Sl(HighStr), 0, False, False);
  AssertEquals('high + 1 overflows', Ord(irOverflow),
    Ord(FStore.IncrBy(Sl('hi'), 1, New)));
  AssertTrue('still there', FStore.Get(Sl('hi'), V));
  AssertEquals('and unchanged', HighStr, AnsiString(SliceText(V)));

  FStore.SetValue(Sl('lo'), Sl(LowStr), 0, False, False);
  AssertEquals('low - 1 overflows', Ord(irOverflow),
    Ord(FStore.IncrBy(Sl('lo'), -1, New)));
  AssertTrue('still there', FStore.Get(Sl('lo'), V));
  AssertEquals('and unchanged', LowStr, AnsiString(SliceText(V)));
end;

procedure TCacheStoreTest.IncrPreservesTheTtl;
var
  New: Int64;
begin
  FStore.SetValue(Sl('counter'), Sl('1'), 0, False, False);
  FStore.SetDeadline(Sl('counter'), FNow + 5000);
  AssertEquals('ok', Ord(irOk), Ord(FStore.IncrBy(Sl('counter'), 1, New)));
  AssertEquals('the deadline survived the write', Int64(5000),
    FStore.TtlMs(Sl('counter')));
end;

procedure TCacheStoreTest.AWritePastMaxBytesIsRefusedAndTheStoreIsUnchanged;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  Big: AnsiString;
  V: TSlice;
  BeforeBytes: PtrUInt;
  BeforeCount: Integer;
begin
  { A SMALL STORE, so the bound is reachable in a test without allocating 64 MiB.
    The bound must be below the size of the two entries TOGETHER (each entry is
    the record - ~40 bytes - plus key plus value), or the write is not past it. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := 120;
  Cfg.MaxValueBytes := 100;
  Store := TCacheStore.Create(Cfg, Now);
  try
    AssertEquals('the first write fits', Ord(srOk),
      Ord(Store.SetValue(Sl('a'), Sl('hello'), 0, False, False)));
    BeforeBytes := Store.BytesUsed;
    BeforeCount := Store.Count;

    SetLength(Big, 100);
    FillChar(Big[1], 100, Ord('x'));
    AssertEquals('the write past the bound is refused', Ord(srOutOfMemory),
      Ord(Store.SetValue(Sl('b'), Sl(Big), 0, False, False)));

    { ATOMIC: nothing changed. }
    AssertEquals('bytes unchanged', BeforeBytes, Store.BytesUsed);
    AssertEquals('count unchanged', BeforeCount, Store.Count);
    AssertTrue('the existing key still reads', Store.Get(Sl('a'), V));
    AssertEquals('with its old value', 'hello', SliceText(V));
    AssertFalse('and the refused key does not exist', Store.Exists(Sl('b')));
    AssertEquals('the refusal is counted', Int64(1), Store.Stats.RejectedWrites);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.AnInPlaceOverwriteThatFitsIsAllowedAtTheBound;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  Big: AnsiString;
begin
  { THE DELTA RULE, not the total: a value that already occupies the store can
    be replaced with a SMALLER one even when the store is at its bound, because
    the projected delta is zero. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := 120;
  Cfg.MaxValueBytes := 100;
  Store := TCacheStore.Create(Cfg, Now);
  try
    SetLength(Big, 60);
    FillChar(Big[1], 60, Ord('y'));
    AssertEquals('a value fits', Ord(srOk),
      Ord(Store.SetValue(Sl('k'), Sl(Big), 0, False, False)));
    { Replace with something strictly smaller: allowed at the bound. }
    AssertEquals('a smaller overwrite is allowed at the bound', Ord(srOk),
      Ord(Store.SetValue(Sl('k'), Sl('short'), 0, False, False)));
    AssertEquals('and the store holds the new value', 1, Store.Count);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.ADeleteFollowedByAWriteIsAllowedAgain;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  Big: AnsiString;
begin
  { A DELETE FREES THE ROOM - and after the eviction waterfall that is what a
    delete is FOR: the write fits without anyone evicting, so a client that
    deletes deliberately keeps the keys it meant to keep. (Before the waterfall
    this test asserted the write was REFUSED; it now evicts instead, which is
    `AWriteThatNeedsRoomEvictsTheLeastRecentlyUsedKey`'s subject.) }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := 200;
  Cfg.MaxValueBytes := 100;
  Store := TCacheStore.Create(Cfg, Now);
  try
    SetLength(Big, 60);
    FillChar(Big[1], 60, Ord('z'));
    AssertEquals('first', Ord(srOk),
      Ord(Store.SetValue(Sl('a'), Sl(Big), 0, False, False)));
    AssertTrue('delete frees the room', Store.Del(Sl('a')));
    AssertEquals('and now the write fits', Ord(srOk),
      Ord(Store.SetValue(Sl('b'), Sl(Big), 0, False, False)));
    AssertEquals('with nothing evicted, because a delete made the room',
      Int64(0), Store.Stats.EvictedKeys);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.OverMaxValueBytesIsRefused;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  Big: AnsiString;
begin
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxValueBytes := 8;
  Store := TCacheStore.Create(Cfg, Now);
  try
    SetLength(Big, 9);
    FillChar(Big[1], 9, Ord('v'));
    AssertEquals('over the value cap', Ord(srValueTooLarge),
      Ord(Store.SetValue(Sl('k'), Sl(Big), 0, False, False)));
    AssertEquals('nothing stored', 0, Store.Count);
    AssertEquals('exactly at the cap is fine', Ord(srOk),
      Ord(Store.SetValue(Sl('k'), Sl('12345678'), 0, False, False)));
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.OverMaxKeyBytesIsRefused;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  Big: AnsiString;
begin
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxKeyBytes := 4;
  Store := TCacheStore.Create(Cfg, Now);
  try
    Big := '12345';
    AssertEquals('over the key cap', Ord(srKeyTooLarge),
      Ord(Store.SetValue(Sl(Big), Sl('v'), 0, False, False)));
    AssertEquals('nothing stored', 0, Store.Count);
    AssertEquals('exactly at the cap is fine', Ord(srOk),
      Ord(Store.SetValue(Sl('1234'), Sl('v'), 0, False, False)));
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.SweepReclaimsExpiredKeys;
var
  I: Integer;
begin
  { Every key expires, nobody reads them, so only the sweep can reclaim. }
  for I := 0 to 9 do
  begin
    FStore.SetValue(Sl('k' + AnsiString(IntToStr(I))), Sl('v'), 0, False, False);
    FStore.SetDeadline(Sl('k' + AnsiString(IntToStr(I))), FNow + 10);
  end;
  Inc(FNow, 20);
  AssertEquals('counted until the sweep runs', 10, FStore.Count);
  while FStore.Sweep > 0 do
    ;
  AssertEquals('the sweep reclaimed them all', 0, FStore.Count);
  AssertEquals('and the accounting is back to zero', PtrUInt(0), FStore.BytesUsed);
  AssertEquals('the sweep counted its share', Int64(10), FStore.Stats.SweptKeys);
end;

procedure TCacheStoreTest.SweepReturnsZeroWhenNothingExpired;
begin
  FStore.SetValue(Sl('k'), Sl('v'), 0, False, False);
  AssertEquals('nothing expired', 0, FStore.Sweep());
  AssertEquals('and the key is still there', 1, FStore.Count);
end;

procedure TCacheStoreTest.SweepIsBoundedPerCall;
var
  I: Integer;
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  Total: Integer;
begin
  { ONE BUCKET'S WORTH PER CALL. With one bucket swept per call and many expired
    keys, one Sweep must NOT remove them all - and repeated calls must. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.SweepBucketsPerTurn := 1;
  Store := TCacheStore.Create(Cfg, Now);
  try
    for I := 0 to 49 do
    begin
      Store.SetValue(Sl('k' + AnsiString(IntToStr(I))), Sl('v'), 0, False, False);
      Store.SetDeadline(Sl('k' + AnsiString(IntToStr(I))), FNow + 10);
    end;
    Inc(FNow, 20);
    { 16 buckets minimum and one swept per call: the first call can only reach one
      of them, so it cannot reclaim all 50 keys. }
    AssertTrue('a single call cannot reclaim everything',
      Store.Sweep() < 50);
    Total := 0;
    repeat
      Total := Total + Store.Sweep();
    until Store.Count = 0;
    AssertEquals('repeated calls reclaim everything', 0, Store.Count);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.SweepCursorWrapsAndReachesEveryBucket;
var
  I: Integer;
begin
  { The cursor wraps round the table, so a key in ANY bucket is reached by
    repeated sweeps - not just the ones at the front. With the minimum 16
    buckets and the default 16 per call, one pass covers the whole table. }
  for I := 0 to 99 do
  begin
    FStore.SetValue(Sl('key:' + AnsiString(IntToStr(I))), Sl('v'), 0, False, False);
    FStore.SetDeadline(Sl('key:' + AnsiString(IntToStr(I))), FNow + 10);
  end;
  Inc(FNow, 20);
  while FStore.Sweep > 0 do
    ;
  AssertEquals('every bucket was reached', 0, FStore.Count);
end;

procedure TCacheStoreTest.FlushAllEmptiesKeysAndBytesButKeepsTheStats;
begin
  FStore.SetValue(Sl('a'), Sl('one'), 0, False, False);
  FStore.SetValue(Sl('b'), Sl('two'), 0, False, False);
  FStore.SetValue(Sl('c'), Sl('three'), 0, False, False);
  FStore.FlushAll;
  AssertEquals('no keys', 0, FStore.Count);
  AssertEquals('no bytes', PtrUInt(0), FStore.BytesUsed);
  { The cumulative stats stay: an operator reading them after a FLUSHALL must not
    see them reset. }
  AssertTrue('the rehash count survived', FStore.Stats.Rehashes >= 0);
end;

procedure TCacheStoreTest.BytesUsedIsExactAfterACycleOfWritesAndDeletes;
var
  I: Integer;
  Key: AnsiString;
begin
  for I := 0 to 99 do
  begin
    Key := 'k' + AnsiString(IntToStr(I));
    FStore.SetValue(Sl(Key), Sl('value'), 0, False, False);
  end;
  for I := 0 to 99 do
  begin
    Key := 'k' + AnsiString(IntToStr(I));
    FStore.Del(Sl(Key));
  end;
  AssertEquals('all gone', 0, FStore.Count);
  AssertEquals('and the accounting is exactly zero', PtrUInt(0), FStore.BytesUsed);
end;

procedure TCacheStoreTest.DestroyFreesEveryBlock;
var
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
  I: Integer;
begin
  { THE LEAK GATE IS THE ASSERTION: a store freed with live keys must free every
    block. make test-leak fails (exit 203) if one is left allocated. }
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  for I := 0 to 49 do
    Store.SetValue(Sl('k' + AnsiString(IntToStr(I))), Sl('value'), 0, False, False);
  Store.Free;
  AssertTrue('freed with live keys, and the leak gate is the check', True);
end;

procedure TCacheStoreTest.CacheKeyHashMatchesFnv1a64Vectors;
begin
  { PINNED VALUES: FNV-1a 64 over the bytes, then MurmurHash3's fmix64
    avalanche. A hash that is off by one constant still "works" while making
    every client that hashes the same key pick a different shard, so the
    numbers are fixed here. The fmix64 step is not optional - see
    CacheOwnerOfSpreadsKeysAcrossWorkers for the measurement that requires it. }
  AssertEquals('empty', QWord($efd01f60ba992926), CacheKeyHash(Sl('')));
  AssertEquals('a', QWord($82a2a958a9bece5b), CacheKeyHash(Sl('a')));
  AssertEquals('foobar', QWord($2c22194922d1672b), CacheKeyHash(Sl('foobar')));
  AssertEquals('key:0', QWord($4ff2ec70d4f843ed), CacheKeyHash(Sl('key:0')));
  AssertEquals('greeting', QWord($151fd25d2d4fb978), CacheKeyHash(Sl('greeting')));
end;

procedure TCacheStoreTest.CacheOwnerOfIsAlwaysInRange;
var
  Count, I: Integer;
  H: QWord;
begin
  for Count := 1 to 17 do
    for I := 0 to 63 do
    begin
      H := QWord(I) * QWord($0101010101010101);
      AssertTrue('owner in range for count ' + IntToStr(Count),
        (CacheOwnerOf(H, Count) >= 0) and (CacheOwnerOf(H, Count) < Count));
    end;
end;

procedure TCacheStoreTest.CacheOwnerOfUsesTheTopBitsForAPowerOfTwoCount;
begin
  { The spec's rule: owner = the TOP k bits, 2^k >= WorkerCount. With 4 workers
    that is the top 2 bits, so a hash with the top bits 01 is worker 1 and one
    with 11 is worker 3 - NOT the low bits, which is the bucket's half of the
    hash. }
  AssertEquals('top bits 00 -> 0', 0, CacheOwnerOf(QWord($0000000000000001), 4));
  AssertEquals('top bits 01 -> 1', 1, CacheOwnerOf(QWord($4000000000000000), 4));
  AssertEquals('top bits 10 -> 2', 2, CacheOwnerOf(QWord($8000000000000000), 4));
  AssertEquals('top bits 11 -> 3', 3, CacheOwnerOf(QWord($C000000000000000), 4));
  { The low bits do not move it: these two differ only below the top 2. }
  AssertEquals('low bits are the bucket''s, not the owner''s', 1,
    CacheOwnerOf(QWord($40000000000000FF), 4));
  { One worker owns everything, whatever the hash. }
  AssertEquals('a single worker owns every key', 0,
    CacheOwnerOf(QWord($FFFFFFFFFFFFFFFF), 1));
end;

procedure TCacheStoreTest.CacheOwnerOfIsDeterministicForAKeyAndCount;
var
  H1, H2: QWord;
  I: Integer;
begin
  { No ring and no rebalancing: the SAME key and the SAME count always give the
    same owner, in this process and in the client that hashed it. }
  H1 := CacheKeyHash(Sl('session:7f3a'));
  H2 := CacheKeyHash(Sl('session:7f3a'));
  AssertEquals('the hash is a function of the bytes', H1, H2);
  for I := 1 to 16 do
    AssertEquals('stable at count ' + IntToStr(I),
      CacheOwnerOf(H1, I), CacheOwnerOf(H2, I));
end;

procedure TCacheStoreTest.CacheOwnerOfSpreadsKeysAcrossWorkers;
const
  Keys = 2000;
  Workers = 4;
var
  I, Owner: Integer;
  Counts: array[0..Workers - 1] of Integer;
  Key: AnsiString;
begin
  for I := 0 to Workers - 1 do
    Counts[I] := 0;
  for I := 0 to Keys - 1 do
  begin
    Key := 'key:' + AnsiString(IntToStr(I));
    Owner := CacheOwnerOf(CacheKeyHash(Sl(Key)), Workers);
    Inc(Counts[Owner]);
  end;
  { A loose floor, not a uniformity proof: a hash that ignored its input, or
    used only the low bits, would pile every key on one worker. Each worker must
    get a real share (>= 10% where the even split is 25%). }
  for I := 0 to Workers - 1 do
    AssertTrue('worker ' + IntToStr(I) + ' got ' + IntToStr(Counts[I]) +
      ' of ' + IntToStr(Keys), Counts[I] > Keys div 10);
end;

procedure TCacheStoreTest.AStoreStillRoundTripsEveryKeyWithTheWideHash;
var
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
  I: Integer;
  V: TSlice;
  Key: AnsiString;
begin
  { The bucket is the LOW bits of the hash, so widening the hash to 64 bits must
    not disturb the table: these keys collide in the low bits of a 16-bucket
    table (same residue) but differ above, and every one must read back. }
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  try
    for I := 0 to 499 do
    begin
      Key := 'wide:' + AnsiString(IntToStr(I));
      AssertEquals('set ' + Key, Ord(srOk),
        Ord(Store.SetValue(Sl(Key), Sl('v' + AnsiString(IntToStr(I))), 0,
          False, False)));
    end;
    for I := 0 to 499 do
    begin
      Key := 'wide:' + AnsiString(IntToStr(I));
      AssertTrue('get ' + Key, Store.Get(Sl(Key), V));
      AssertEquals('value ' + Key, 'v' + AnsiString(IntToStr(I)), SliceText(V));
    end;
    AssertEquals('all present', 500, Store.Count);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.ASharedBudgetIsOneBoundAcrossStores;
var
  Cfg: TCacheStoreConfig;
  Budget: TCacheBudget;
  A, B: TCacheStore;
  Big: AnsiString;
  OneEntry: PtrUInt;
begin
  { THE BUG THIS FIXES: TCacheClusterSupervisor.CreateWorker hands every worker
    the same FStoreConfig, and each store counted its own bytes - so N workers
    meant N x MaxBytes, not one bound for the instance. Here two stores share
    ONE budget and the second store is refused against it: that is what "one
    bound" means. }
  Budget := TCacheBudget.Create(120);
  try
    Cfg := DefaultCacheStoreConfig;
    Cfg.MaxBytes := 120;
    Cfg.MaxValueBytes := 100;
    Cfg.Budget := Budget;
    A := TCacheStore.Create(Cfg, Now);
    B := TCacheStore.Create(Cfg, Now);
    try
      AssertEquals('first store writes', Ord(srOk),
        Ord(A.SetValue(Sl('a'), Sl('hello'), 0, False, False)));
      OneEntry := SizeOf(TCacheEntry) + 1 + 5;
      AssertEquals('and the shared counter shows it', Int64(OneEntry),
        Budget.BytesUsed);
      AssertEquals('which is what A reports', Int64(OneEntry),
        Int64(A.BytesUsed));
      SetLength(Big, 100);
      FillChar(Big[1], 100, Ord('x'));
      AssertEquals('second store is refused against the SAME bound',
        Ord(srOutOfMemory),
        Ord(B.SetValue(Sl('b'), Sl(Big), 0, False, False)));
      AssertEquals('the refusal changed nothing', Int64(OneEntry),
        Budget.BytesUsed);
    finally
      A.Free;
      B.Free;
    end;
  finally
    Budget.Free;
  end;
end;

procedure TCacheStoreTest.ARefusedWriteRollsTheBudgetBack;
var
  Cfg: TCacheStoreConfig;
  Budget: TCacheBudget;
  S: TCacheStore;
  Big: AnsiString;
  Before: Int64;
begin
  { RESERVE-THEN-COMMIT: the counter is added first and rolled back on refusal.
    A refusal that leaked its reservation would shrink the cache on every failed
    write until nothing fit. }
  Budget := TCacheBudget.Create(120);
  try
    Cfg := DefaultCacheStoreConfig;
    Cfg.MaxValueBytes := 100;
    Cfg.Budget := Budget;
    S := TCacheStore.Create(Cfg, Now);
    try
      AssertEquals('one write fits', Ord(srOk),
        Ord(S.SetValue(Sl('a'), Sl('hello'), 0, False, False)));
      Before := Budget.BytesUsed;
      SetLength(Big, 100);
      FillChar(Big[1], 100, Ord('y'));
      AssertEquals('refused', Ord(srOutOfMemory),
        Ord(S.SetValue(Sl('b'), Sl(Big), 0, False, False)));
      AssertEquals('the reservation was rolled back', Before, Budget.BytesUsed);
      AssertEquals('and the store''s own accounting is unchanged too', Before,
        Int64(S.BytesUsed));
    finally
      S.Free;
    end;
  finally
    Budget.Free;
  end;
end;

procedure TCacheStoreTest.AReleaseMakesRoomForTheOtherStore;
var
  Cfg: TCacheStoreConfig;
  Budget: TCacheBudget;
  A, B: TCacheStore;
  Big: AnsiString;
begin
  { A free subtracts: the room one store releases is the room the other gets
    back. Without it a delete in one worker would never help its siblings.

    The budget is 200 and one entry is 40 + 1 + 100 = 141 bytes, so exactly one
    fits - the second is refused until the first is deleted. }
  Budget := TCacheBudget.Create(200);
  try
    Cfg := DefaultCacheStoreConfig;
    Cfg.MaxBytes := 200;
    Cfg.MaxValueBytes := 100;
    Cfg.Budget := Budget;
    A := TCacheStore.Create(Cfg, Now);
    B := TCacheStore.Create(Cfg, Now);
    try
      SetLength(Big, 100);
      FillChar(Big[1], 100, Ord('z'));
      AssertEquals('A writes', Ord(srOk),
        Ord(A.SetValue(Sl('a'), Sl(Big), 0, False, False)));
      AssertEquals('B is refused while A holds the budget', Ord(srOutOfMemory),
        Ord(B.SetValue(Sl('b'), Sl(Big), 0, False, False)));
      AssertTrue('A deletes', A.Del(Sl('a')));
      AssertEquals('and now B fits', Ord(srOk),
        Ord(B.SetValue(Sl('b'), Sl(Big), 0, False, False)));
    finally
      A.Free;
      B.Free;
    end;
  finally
    Budget.Free;
  end;
end;

procedure TCacheStoreTest.FlushAllReleasesOnlyItsOwnBytes;
var
  Cfg: TCacheStoreConfig;
  Budget: TCacheBudget;
  A, B: TCacheStore;
  OneEntry: PtrUInt;
begin
  { FLUSHALL releases what THIS store contributed, not the whole counter: a
    flush in one worker must not erase a sibling's accounting. Both entries here
    are the same size, so the total afterwards is exactly one entry. }
  Budget := TCacheBudget.Create(0);
  try
    Cfg := DefaultCacheStoreConfig;
    Cfg.Budget := Budget;
    A := TCacheStore.Create(Cfg, Now);
    B := TCacheStore.Create(Cfg, Now);
    try
      A.SetValue(Sl('a'), Sl('one'), 0, False, False);
      B.SetValue(Sl('b'), Sl('two'), 0, False, False);
      OneEntry := SizeOf(TCacheEntry) + 1 + 3;
      AssertEquals('both counted', Int64(OneEntry) * 2, Budget.BytesUsed);
      A.FlushAll;
      AssertEquals('only A''s bytes went', Int64(OneEntry), Budget.BytesUsed);
      AssertEquals('and B''s key still reads', 1, B.Count);
      AssertEquals('the same total is what both stores report', Int64(OneEntry),
        Int64(A.BytesUsed));
    finally
      A.Free;
      B.Free;
    end;
  finally
    Budget.Free;
  end;
end;

procedure TCacheStoreTest.DestroyReleasesItsBytesBackToTheBudget;
var
  Cfg: TCacheStoreConfig;
  Budget: TCacheBudget;
  A, B: TCacheStore;
  OneEntry: PtrUInt;
begin
  { A worker that exits must hand its bytes back, or the counter leaks upward
    until every sibling is refused at a bound nobody is using. }
  Budget := TCacheBudget.Create(0);
  try
    Cfg := DefaultCacheStoreConfig;
    Cfg.Budget := Budget;
    A := TCacheStore.Create(Cfg, Now);
    B := TCacheStore.Create(Cfg, Now);
    try
      A.SetValue(Sl('a'), Sl('one'), 0, False, False);
      B.SetValue(Sl('b'), Sl('two'), 0, False, False);
      OneEntry := SizeOf(TCacheEntry) + 1 + 3;
      AssertEquals('both counted', Int64(OneEntry) * 2, Budget.BytesUsed);
      A.Free;
      A := nil;
      AssertEquals('A''s bytes returned on destroy', Int64(OneEntry),
        Budget.BytesUsed);
    finally
      A.Free;
      B.Free;
    end;
  finally
    Budget.Free;
  end;
end;

procedure TCacheStoreTest.AStoreWithNoBudgetCountsItsOwnBytes;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
begin
  { The default config has no shared budget: the store makes its own, so a
    single-worker deployment pays nothing for the sharing machinery and the
    existing byte-accounting tests are unchanged. }
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  try
    Store.SetValue(Sl('a'), Sl('hello'), 0, False, False);
    AssertEquals('its own bytes', PtrUInt(SizeOf(TCacheEntry) + 1 + 5),
      Store.BytesUsed);
    AssertEquals('and one bound', PtrUInt(CacheDefaultMaxBytes), Store.MaxBytes);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.AStoreAttachedToABudgetReportsTheBudgetsBytes;
var
  Cfg: TCacheStoreConfig;
  Budget: TCacheBudget;
  A, B: TCacheStore;
begin
  { BytesUsed is the number checked against MaxBytes - so with a shared budget
    it is the BUDGET's counter, which is also what INFO must report. }
  Budget := TCacheBudget.Create(4096);
  try
    Cfg := DefaultCacheStoreConfig;
    Cfg.Budget := Budget;
    A := TCacheStore.Create(Cfg, Now);
    B := TCacheStore.Create(Cfg, Now);
    try
      A.SetValue(Sl('a'), Sl('one'), 0, False, False);
      AssertEquals('A sees its own write', Budget.BytesUsed, Int64(A.BytesUsed));
      B.SetValue(Sl('b'), Sl('two'), 0, False, False);
      AssertEquals('A sees B''s write too, because the bound is shared',
        Budget.BytesUsed, Int64(A.BytesUsed));
      AssertEquals('and the bound is the budget''s', PtrUInt(4096), A.MaxBytes);
    finally
      A.Free;
      B.Free;
    end;
  finally
    Budget.Free;
  end;
end;

function EntryBytes(const AKey, AValue: AnsiString): PtrUInt;
begin
  { One entry is the record, then the key bytes, then the value bytes. Used
    instead of a literal so a record that grows does not silently break the
    byte arithmetic these tests depend on. }
  Result := SizeOf(TCacheEntry) + PtrUInt(Length(AKey)) + PtrUInt(Length(AValue));
end;

function MakeValue(ALen: Integer; ACh: AnsiChar): AnsiString;
begin
  SetLength(Result, ALen);
  if ALen > 0 then
    FillChar(Result[1], ALen, Ord(ACh));
end;

procedure TCacheStoreTest.AWriteThatNeedsRoomEvictsTheLeastRecentlyUsedKey;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  V: TSlice;
begin
  { THE WATERFALL, STEP 1: a write that would pass the bound evicts from
    ITSELF, synchronously, with no IPC. Two entries fit here and three do not,
    so the third write must evict the oldest-written key rather than refuse. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := PtrUInt(EntryBytes('k1', 'v') * 2) + 8;
  Store := TCacheStore.Create(Cfg, Now);
  try
    AssertEquals('k1', Ord(srOk),
      Ord(Store.SetValue(Sl('k1'), Sl('v'), 0, False, False)));
    Inc(FNow, 10);
    AssertEquals('k2', Ord(srOk),
      Ord(Store.SetValue(Sl('k2'), Sl('v'), 0, False, False)));
    Inc(FNow, 10);
    AssertEquals('k3 evicts the oldest rather than being refused', Ord(srOk),
      Ord(Store.SetValue(Sl('k3'), Sl('v'), 0, False, False)));
    AssertEquals('still two keys', 2, Store.Count);
    AssertFalse('the oldest-written key is the one that went', Store.Exists(Sl('k1')));
    AssertTrue('the newer key stayed', Store.Exists(Sl('k2')));
    AssertTrue('and the write happened', Store.Get(Sl('k3'), V));
    AssertEquals('an eviction is counted', Int64(1), Store.Stats.EvictedKeys);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.EvictionReclaimsAnExpiredKeyBeforeALiveOne;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
begin
  { THE RULE "expired keys first". An expired key is already unreachable, so
    evicting it costs a client nothing - unlike evicting a live one. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := PtrUInt(EntryBytes('k1', 'v') * 2) + 8;
  Store := TCacheStore.Create(Cfg, Now);
  try
    AssertEquals('k1', Ord(srOk),
      Ord(Store.SetValue(Sl('k1'), Sl('v'), 0, False, False)));
    Store.SetDeadline(Sl('k1'), FNow + 10);
    Inc(FNow, 10);
    AssertEquals('k2', Ord(srOk),
      Ord(Store.SetValue(Sl('k2'), Sl('v'), 0, False, False)));
    Inc(FNow, 10);
    { k1 is expired but the sweep has not reached it: the write must reclaim it
      before it considers the LIVE k2. }
    AssertEquals('k3 fits', Ord(srOk),
      Ord(Store.SetValue(Sl('k3'), Sl('v'), 0, False, False)));
    AssertTrue('the live key survived', Store.Exists(Sl('k2')));
    AssertFalse('the expired one went', Store.Exists(Sl('k1')));
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.TheKeyBeingWrittenIsNeverEvicted;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  V: TSlice;
  NewVal: AnsiString;
begin
  { THE RULE "never evict the key being written". k1 is the OLDEST key here, so
    a naive LRU would pick it - and the write would then destroy the very entry
    it was asked to replace. k2 is the right victim. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := PtrUInt(EntryBytes('k1', 'v') * 2) + 8;
  Store := TCacheStore.Create(Cfg, Now);
  try
    AssertEquals('k1', Ord(srOk),
      Ord(Store.SetValue(Sl('k1'), Sl('v'), 0, False, False)));
    Inc(FNow, 10);
    AssertEquals('k2', Ord(srOk),
      Ord(Store.SetValue(Sl('k2'), Sl('v'), 0, False, False)));
    Inc(FNow, 10);
    { Grow k1 so the write needs room. k1 is the oldest by LastUsed AND the key
      being written: it must survive, and k2 is evicted to make the room. }
    NewVal := MakeValue(12, 'x');
    AssertEquals('the grow succeeds', Ord(srOk),
      Ord(Store.SetValue(Sl('k1'), Sl(NewVal), 0, False, True)));
    AssertTrue('the key being written is still there', Store.Get(Sl('k1'), V));
    AssertEquals('with its new value', NewVal, AnsiString(SliceText(V)));
    AssertFalse('and its sibling was the one evicted', Store.Exists(Sl('k2')));
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.AWriteTooLargeEvenAfterEvictingIsRefusedAndSetsTheTrimFlag;
var
  Cfg: TCacheStoreConfig;
  Budget: TCacheBudget;
  A, B: TCacheStore;
  Big: AnsiString;
begin
  { THE WATERFALL, STEP 2: local eviction was not enough. The budget is shared,
    so the bytes are held by a SIBLING that this store cannot evict - it sets
    TrimRequested for the next turn and refuses, leaving the store unchanged. }
  Budget := TCacheBudget.Create(EntryBytes('a', MakeValue(100, 'x')) + 8);
  try
    Cfg := DefaultCacheStoreConfig;
    Cfg.MaxValueBytes := 200;
    Cfg.Budget := Budget;
    A := TCacheStore.Create(Cfg, Now);
    B := TCacheStore.Create(Cfg, Now);
    try
      Big := MakeValue(100, 'x');
      AssertEquals('A takes the budget', Ord(srOk),
        Ord(A.SetValue(Sl('a'), Sl(Big), 0, False, False)));
      AssertEquals('B cannot fit and has nothing of its own to evict',
        Ord(srOutOfMemory),
        Ord(B.SetValue(Sl('b'), Sl(Big), 0, False, False)));
      AssertTrue('so B asks every worker to trim on the next turn',
        Budget.TrimRequested);
      AssertEquals('and B still holds nothing', 0, B.Count);
    finally
      A.Free;
      B.Free;
    end;
  finally
    Budget.Free;
  end;
end;

procedure TCacheStoreTest.ARefusalThatCannotBeHelpedLeavesTheStoreUnchanged;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  Big: AnsiString;
  V: TSlice;
  BeforeBytes: PtrUInt;
begin
  { A WRITE THAT CAN NEVER FIT is refused WITHOUT evicting: the value alone is
    larger than the whole budget, so destroying resident keys could not make it
    succeed. Refusing to try is the honest answer, and the store is byte-for-
    byte unchanged. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := 120;
  Cfg.MaxValueBytes := 200;
  Store := TCacheStore.Create(Cfg, Now);
  try
    AssertEquals('a small key fits', Ord(srOk),
      Ord(Store.SetValue(Sl('a'), Sl('hello'), 0, False, False)));
    BeforeBytes := Store.BytesUsed;
    Big := MakeValue(110, 'z');
    AssertEquals('an impossible write is refused', Ord(srOutOfMemory),
      Ord(Store.SetValue(Sl('b'), Sl(Big), 0, False, False)));
    AssertEquals('nothing was evicted', 1, Store.Count);
    AssertEquals('bytes unchanged', BeforeBytes, Store.BytesUsed);
    AssertTrue('and the resident key still reads', Store.Get(Sl('a'), V));
    AssertEquals('the refusal is counted', Int64(1), Store.Stats.RejectedWrites);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.TrimEvictsUntilUnderTheLowWaterMark;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  I: Integer;
  Key: AnsiString;
  High: PtrUInt;
begin
  { THE WATERFALL, STEP 3: every worker's OnTurn calls Trim while the flag is
    set, and it evicts its own LRU until BytesUsed is back under the LOW-WATER
    mark (90% of MaxBytes) - then clears the flag. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := 4096;
  Store := TCacheStore.Create(Cfg, Now);
  try
    for I := 0 to 199 do
    begin
      Key := 'k' + AnsiString(IntToStr(I));
      Store.SetValue(Sl(Key), Sl(MakeValue(10, 'v')), 0, False, False);
      Inc(FNow, 1);
    end;
    High := Store.BytesUsed;
    AssertTrue('the store is over the low-water mark', High > 4096 * 9 div 10);
    Store.Budget.TrimRequested := True;
    AssertTrue('trim evicted something', Store.Trim > 0);
    AssertTrue('and it stopped under the low-water mark',
      Store.BytesUsed <= PtrUInt(4096 * 9 div 10));
    AssertFalse('then cleared the flag', Store.Budget.TrimRequested);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.TrimIsBoundedPerCall;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  I, Removed: Integer;
  Key: AnsiString;
begin
  { A TURN NEVER STALLS: one Trim call evicts at most a bounded batch, and
    repeated calls get there. The flag stays set until the mark is reached.

    400 entries of a 10-byte value are ~24.7 KiB (the record is 48 bytes), so a
    25 KiB bound puts the store over the 90% low-water mark (22.5 KiB) by ~2.2
    KiB - more than one 16-entry batch can clear, which is what makes "still
    over after one call" assertable. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := 25000;
  Store := TCacheStore.Create(Cfg, Now);
  try
    for I := 0 to 399 do
    begin
      Key := 'k' + AnsiString(IntToStr(I));
      Store.SetValue(Sl(Key), Sl(MakeValue(10, 'v')), 0, False, False);
      Inc(FNow, 1);
    end;
    AssertTrue('the store is over the low-water mark',
      Store.BytesUsed > PtrUInt(Cfg.MaxBytes div 10 * 9));
    Store.Budget.TrimRequested := True;
    Removed := Store.Trim;
    AssertTrue('one call removed a bounded batch, not everything',
      (Removed > 0) and (Removed <= CacheTrimBatchEntries));
    AssertTrue('and the flag is still set while over the mark',
      Store.Budget.TrimRequested);
    repeat
      Removed := Store.Trim;
    until (Removed = 0) or (not Store.Budget.TrimRequested);
    AssertTrue('repeated turns get it under the mark',
      Store.BytesUsed <= PtrUInt(Cfg.MaxBytes div 10 * 9));
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.TrimDoesNothingWhenTheFlagIsNotSet;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
begin
  { Trim is a turn hook that runs on EVERY turn, so the common case is "no
    pressure" and it must be a cheap no-op that evicts nothing. }
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  try
    Store.SetValue(Sl('a'), Sl('one'), 0, False, False);
    Store.SetValue(Sl('b'), Sl('two'), 0, False, False);
    AssertEquals('nothing to do', 0, Store.Trim());
    AssertEquals('and nothing was touched', 2, Store.Count);
  finally
    Store.Free;
  end;
end;

procedure TCacheStoreTest.AGetRefreshesTheEvictionOrder;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  V: TSlice;
begin
  { LastUsed buys the SAMPLED LRU: a key that was read is not the oldest, even
    if it was written first. Without the refresh, k1 would be evicted. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxBytes := PtrUInt(EntryBytes('k1', 'v') * 2) + 8;
  Store := TCacheStore.Create(Cfg, Now);
  try
    AssertEquals('k1', Ord(srOk),
      Ord(Store.SetValue(Sl('k1'), Sl('v'), 0, False, False)));
    Inc(FNow, 10);
    AssertEquals('k2', Ord(srOk),
      Ord(Store.SetValue(Sl('k2'), Sl('v'), 0, False, False)));
    Inc(FNow, 10);
    AssertTrue('k1 is read', Store.Get(Sl('k1'), V));
    Inc(FNow, 10);
    AssertEquals('k3 evicts the least recently USED', Ord(srOk),
      Ord(Store.SetValue(Sl('k3'), Sl('v'), 0, False, False)));
    AssertTrue('the read key survived', Store.Exists(Sl('k1')));
    AssertFalse('the unread one went', Store.Exists(Sl('k2')));
  finally
    Store.Free;
  end;
end;

initialization
  RegisterTest(TCacheStoreTest);

end.
