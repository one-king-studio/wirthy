unit Wirthy.CacheDisk.Test;
{ Tests for TCacheDisk — the cache's DISK mode over SQLite.

  REAL SQLITE ON A TEMP FILE, an INJECTED clock: the point of the disk store is
  that the engine holds the data and the TTL semantics match the memory store,
  so both are exercised against the real thing, and expiry without a sleep. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.SqliteDb, Wirthy.CacheStore, Wirthy.CacheDisk;

type
  TCacheDiskTest = class(TTestCase)
  private
    FPath: string;
    FDb: TWirthyDb;
    FCache: TCacheDisk;
    FNow: Int64;
    function Now: Int64;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure SetThenGetByBytesRoundTrips;
    procedure GetOfAMissingKeyIsFalse;
    procedure BinaryKeyValueRoundTrip;
    procedure ExpiredKeyIsMissingWithoutWaiting;
    procedure TtlOfAMissingKeyIsMinusTwoAndNoTtlIsMinusOne;
    procedure TtlCountsDownWithTheClock;
    procedure DelRemovesAndReportsWhetherARowWent;
    procedure ExistsCountsLiveKeys;
    { DBSIZE AND FLUSHALL ON THE DISK TIER, routed from the protocol. }
    procedure CountIsOfLiveKeysOnly;
    procedure FlushAllRemovesEveryRowAndReportsHowMany;
    procedure FlushAllOfAnEmptyCacheReportsZero;
    { THE TTL WRITE, with the memory store's semantics. }
    procedure SetDeadlineSetsATtlOnALiveKey;
    procedure SetDeadlineInThePastDeletesAndReportsTrue;
    procedure SetDeadlineOfAMissingKeyIsFalse;
    procedure PersistClearsATtlAndReportsWhetherOneWasThere;
    procedure PersistOfAMissingKeyIsFalse;
    { THE ATOMIC COUNTER: INCR/DECR, with the memory store's rules. }
    procedure IncrStartsFromZeroOnAMissingKey;
    procedure IncrAddsToAnExistingValueAndPreservesTheTtl;
    procedure IncrOfANonIntegerIsRefusedAndLeavesTheKey;
    procedure IncrOverflowIsRefusedAndLeavesTheKey;
    procedure IncrOnAnExpiredKeyStartsFromZero;
  end;

implementation

function Sl(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Result := SliceEmpty
  else
    Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

function TCacheDiskTest.Now: Int64;
begin
  Result := FNow;
end;

procedure TCacheDiskTest.SetUp;
begin
  FNow := 1000;
  FPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-cachedisk-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  FDb := TWirthyDb.Create(FPath, 2);
  FCache := TCacheDisk.CreateOn(FDb, Now);
end;

procedure TCacheDiskTest.TearDown;
begin
  FreeAndNil(FCache);
  FreeAndNil(FDb);
  if FPath <> '' then
    DeleteFile(FPath);
end;

procedure TCacheDiskTest.SetThenGetByBytesRoundTrips;
var
  V: AnsiString;
begin
  FCache.SetValue(Sl('greeting'), 'hello', 0);
  AssertTrue('the key is found', FCache.Get(Sl('greeting'), V));
  AssertEquals('with its bytes', 'hello', V);
end;

procedure TCacheDiskTest.GetOfAMissingKeyIsFalse;
var
  V: AnsiString;
begin
  AssertFalse('no such key', FCache.Get(Sl('nope'), V));
end;

procedure TCacheDiskTest.BinaryKeyValueRoundTrip;
var
  K, Val, Got: AnsiString;
begin
  { Bytes, not text: an embedded NUL must survive (SPEC decision 2). }
  K := 'k' + #0 + '1';
  Val := 'v' + #0 + '2';
  FCache.SetValue(Sl(K), Val, 0);
  AssertTrue('the binary key is found', FCache.Get(Sl(K), Got));
  AssertEquals('and the NUL survived', Val, Got);
end;

procedure TCacheDiskTest.ExpiredKeyIsMissingWithoutWaiting;
var
  V: AnsiString;
begin
  FCache.SetValue(Sl('k'), 'v', FNow + 10);
  AssertTrue('before the deadline it is there', FCache.Get(Sl('k'), V));
  Inc(FNow, 10);
  AssertFalse('at the deadline it is missing', FCache.Get(Sl('k'), V));
end;

procedure TCacheDiskTest.TtlOfAMissingKeyIsMinusTwoAndNoTtlIsMinusOne;
begin
  AssertEquals('missing is -2', Int64(-2), FCache.TtlMs(Sl('nope')));
  FCache.SetValue(Sl('k'), 'v', 0);
  AssertEquals('no deadline is -1', Int64(-1), FCache.TtlMs(Sl('k')));
end;

procedure TCacheDiskTest.TtlCountsDownWithTheClock;
begin
  FCache.SetValue(Sl('k'), 'v', FNow + 100);
  Inc(FNow, 40);
  AssertEquals('60 ms left', Int64(60), FCache.TtlMs(Sl('k')));
  Inc(FNow, 60);
  AssertEquals('past the deadline is -2', Int64(-2), FCache.TtlMs(Sl('k')));
end;

procedure TCacheDiskTest.DelRemovesAndReportsWhetherARowWent;
begin
  FCache.SetValue(Sl('k'), 'v', 0);
  AssertTrue('the first delete removed a row', FCache.Del(Sl('k')));
  AssertFalse('the second removed nothing', FCache.Del(Sl('k')));
end;

procedure TCacheDiskTest.ExistsCountsLiveKeys;
var
  V: AnsiString;
begin
  FCache.SetValue(Sl('k'), 'v', FNow + 5);
  AssertTrue('live', FCache.Exists(Sl('k')));
  Inc(FNow, 5);
  AssertFalse('expired is not live', FCache.Exists(Sl('k')));
  AssertFalse('and the value is gone too', FCache.Get(Sl('k'), V));
end;

procedure TCacheDiskTest.CountIsOfLiveKeysOnly;
begin
  { EXPIRED ROWS ARE NOT KEYS. The memory store counts live entries, so
    counting rows would report a cache larger than it is - a divergence a
    client would only discover by comparing DBSIZE with what it can read. }
  AssertEquals('an empty cache', Int64(0), FCache.Count);
  FCache.SetValue(Sl('a'), '1', 0);
  FCache.SetValue(Sl('b'), '2', 0);
  AssertEquals('two live keys', Int64(2), FCache.Count);
  FCache.SetValue(Sl('c'), '3', FNow + 50);
  AssertEquals('three', Int64(3), FCache.Count);
  Inc(FNow, 50);
  AssertEquals('the expired one is not counted', Int64(2), FCache.Count);
end;

procedure TCacheDiskTest.FlushAllRemovesEveryRowAndReportsHowMany;
var
  V: AnsiString;
begin
  FCache.SetValue(Sl('a'), '1', 0);
  FCache.SetValue(Sl('b'), '2', 0);
  AssertEquals('two rows went', Int64(2), FCache.FlushAll);
  AssertEquals('and the cache is empty', Int64(0), FCache.Count);
  AssertFalse('a key is really gone', FCache.Get(Sl('a'), V));
end;

procedure TCacheDiskTest.FlushAllOfAnEmptyCacheReportsZero;
begin
  AssertEquals('nothing to remove', Int64(0), FCache.FlushAll);
end;

procedure TCacheDiskTest.SetDeadlineSetsATtlOnALiveKey;
var
  V: AnsiString;
begin
  FCache.SetValue(Sl('k'), 'v', 0);
  AssertTrue('a deadline was set', FCache.SetDeadline(Sl('k'), FNow + 500));
  AssertEquals('and the TTL reads it back', Int64(500), FCache.TtlMs(Sl('k')));
  AssertTrue('the value is still there', FCache.Get(Sl('k'), V));
end;

procedure TCacheDiskTest.SetDeadlineInThePastDeletesAndReportsTrue;
var
  V: AnsiString;
begin
  { Redis's `EXPIRE key 0`: a deadline at or before now DELETES the key and
    reports success. }
  FCache.SetValue(Sl('k'), 'v', 0);
  AssertTrue('it reports success', FCache.SetDeadline(Sl('k'), FNow));
  AssertFalse('and the key is gone', FCache.Get(Sl('k'), V));
  AssertEquals('so it is missing', Int64(-2), FCache.TtlMs(Sl('k')));
end;

procedure TCacheDiskTest.SetDeadlineOfAMissingKeyIsFalse;
begin
  AssertFalse('nothing to set a deadline on',
    FCache.SetDeadline(Sl('nope'), FNow + 500));
  { AN ALREADY-EXPIRED ROW IS MISSING TOO - not something to set a TTL on. }
  FCache.SetValue(Sl('k'), 'v', FNow + 10);
  Inc(FNow, 10);
  AssertFalse('an expired key is missing', FCache.SetDeadline(Sl('k'), FNow + 500));
end;

procedure TCacheDiskTest.PersistClearsATtlAndReportsWhetherOneWasThere;
begin
  FCache.SetValue(Sl('k'), 'v', FNow + 500);
  AssertTrue('a TTL was cleared', FCache.Persist(Sl('k')));
  AssertEquals('and no TTL is left', Int64(-1), FCache.TtlMs(Sl('k')));
  { A second PERSIST did nothing, and must not claim otherwise. }
  AssertFalse('a second persist is False', FCache.Persist(Sl('k')));
end;

procedure TCacheDiskTest.PersistOfAMissingKeyIsFalse;
begin
  AssertFalse('nothing to clear', FCache.Persist(Sl('nope')));
  FCache.SetValue(Sl('k'), 'v', FNow + 10);
  Inc(FNow, 10);
  AssertFalse('an expired row is missing', FCache.Persist(Sl('k')));
end;

procedure TCacheDiskTest.IncrStartsFromZeroOnAMissingKey;
var
  NewVal: Int64;
  V: AnsiString;
begin
  { A missing key is 0, and the key appears holding the result. }
  AssertEquals('ok', Ord(irOk), Ord(FCache.IncrBy(Sl('k'), 1, NewVal)));
  AssertEquals('from zero', Int64(1), NewVal);
  AssertTrue('and the key exists now', FCache.Get(Sl('k'), V));
  AssertEquals('holding the value', '1', V);
end;

procedure TCacheDiskTest.IncrAddsToAnExistingValueAndPreservesTheTtl;
var
  NewVal: Int64;
  V: AnsiString;
begin
  FCache.SetValue(Sl('k'), '41', FNow + 500);
  AssertEquals('ok', Ord(irOk), Ord(FCache.IncrBy(Sl('k'), 1, NewVal)));
  AssertEquals('41 + 1', Int64(42), NewVal);
  AssertTrue('still there', FCache.Get(Sl('k'), V));
  AssertEquals('holding 42', '42', V);
  { THE TTL IS PRESERVED: "INCR preserves the TTL". }
  AssertEquals('and the deadline is untouched', Int64(500),
    FCache.TtlMs(Sl('k')));
end;

procedure TCacheDiskTest.IncrOfANonIntegerIsRefusedAndLeavesTheKey;
var
  NewVal: Int64;
  V: AnsiString;
begin
  FCache.SetValue(Sl('k'), 'hello', 0);
  AssertEquals('not a number', Ord(irNotANumber),
    Ord(FCache.IncrBy(Sl('k'), 1, NewVal)));
  AssertTrue('the key is still there', FCache.Get(Sl('k'), V));
  AssertEquals('and unchanged', 'hello', V);
end;

procedure TCacheDiskTest.IncrOverflowIsRefusedAndLeavesTheKey;
var
  NewVal: Int64;
  V: AnsiString;
begin
  FCache.SetValue(Sl('k'), AnsiString(IntToStr(High(Int64))), 0);
  AssertEquals('overflow', Ord(irOverflow),
    Ord(FCache.IncrBy(Sl('k'), 1, NewVal)));
  AssertTrue('the key is still there', FCache.Get(Sl('k'), V));
  AssertEquals('with the old value', AnsiString(IntToStr(High(Int64))), V);
end;

procedure TCacheDiskTest.IncrOnAnExpiredKeyStartsFromZero;
var
  NewVal: Int64;
  V: AnsiString;
begin
  { AN EXPIRED ROW IS MISSING: the counter starts from zero, and the stale row
    is replaced - the memory store's rule. A stale TTL must not survive either. }
  FCache.SetValue(Sl('k'), '100', FNow + 10);
  Inc(FNow, 10);
  AssertEquals('ok', Ord(irOk), Ord(FCache.IncrBy(Sl('k'), 1, NewVal)));
  AssertEquals('from zero, not from 100', Int64(1), NewVal);
  AssertTrue('the key is there', FCache.Get(Sl('k'), V));
  AssertEquals('holding 1', '1', V);
  AssertEquals('and no stale deadline is left', Int64(-1),
    FCache.TtlMs(Sl('k')));
end;

initialization
  RegisterTest(TCacheDiskTest);

end.
