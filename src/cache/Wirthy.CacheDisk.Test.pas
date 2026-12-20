unit Wirthy.CacheDisk.Test;
{ Tests for TCacheDisk — the cache's DISK mode over SQLite.

  REAL SQLITE ON A TEMP FILE, an INJECTED clock: the point of the disk store is
  that the engine holds the data and the TTL semantics match the memory store,
  so both are exercised against the real thing, and expiry without a sleep. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.SqliteDb, Wirthy.CacheDisk;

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

initialization
  RegisterTest(TCacheDiskTest);

end.
