unit Wirthy.CacheDisk;
{ The cache's DISK mode: a TCacheStore-shaped cache whose data lives in SQLite
  (Cache_v1.SPEC § Storage modes, decision 17).

  WHAT THIS IS NOT. It is not a second memory store. There is no hash table, no
  eviction and no byte budget here - the data is the database. A Get is a
  SELECT, a Set is an INSERT ... ON CONFLICT, a Del is a DELETE. The in-memory
  TCacheStore is unchanged and is still the memory mode.

  THE BUDGET QUESTION IS ANSWERED BY THE ENGINE. A disk cache does not "evict to
  nowhere": the data is already durable, and a key that does not fit is not a
  refusal to store - SQLite stores it. Where MaxBytes bites is the HYBRID mode
  (RAM as a hot tier over this), which is a separate piece.

  SYNCHRONOUS, ON PURPOSE. Every method here is a blocking call, like
  TWirthyDb's - the caller owns the blocking (a work-pool thread, or a test).
  The reactor parks on a TSqliteJob; this unit is what that job calls.

  TTL: absolute monotonic ms, the same convention as the store (0 = none, a
  deadline that has passed reads as missing). The clock is injected so a test
  expires a key without sleeping. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.SqliteDb, Wirthy.CacheStore;

type
  { A disk-backed cache. One database, one clock. }
  TCacheDisk = class
  private
    FDb: TWirthyDb;
    FClock: TCacheClockMs;
    FOwnsDb: Boolean;
    function NowMs: Int64;
  public
    { AClock nil means GetTickCount64. ADb is NOT owned unless AOwnDb - a
      caller that holds its own TWirthyDb can hand it in. }
    constructor Create(const APath: string; AClock: TCacheClockMs = nil;
      AReaders: Integer = SqliteDefaultReaders);
    constructor CreateOn(ADb: TWirthyDb; AClock: TCacheClockMs = nil);
    destructor Destroy; override;

    { False when the key is missing OR its deadline has passed - the two are
      the same answer, exactly as in the memory store. }
    function Get(const AKey: TSlice; out AValue: AnsiString): Boolean;
    { THE SAME GET, ALSO REPORTING THE DEADLINE. Hybrid mode needs it: a key
      promoted into the RAM tier must carry its EXACT TTL, and a guessed one
      would either make the key immortal or expire it early. }
    function GetWithDeadline(const AKey: TSlice; out AValue: AnsiString;
      out AExpireAtMs: Int64): Boolean;
    { AExpireAtMs is an ABSOLUTE monotonic deadline, 0 for none. }
    procedure SetValue(const AKey: TSlice; const AValue: AnsiString;
      AExpireAtMs: Int64);
    { True when a key was removed - including an already-expired one, which
      counts as removed. }
    function Del(const AKey: TSlice): Boolean;
    function Exists(const AKey: TSlice): Boolean;
    { -2 missing/expired, -1 present with no TTL, else ms remaining (never 0
      for a live key). }
    function TtlMs(const AKey: TSlice): Int64;

    { Set or clear the deadline, with the memory store's semantics: a deadline
      at or before now DELETES the key and reports True (Redis's `EXPIRE key 0`),
      an expired or missing key is False, and Persist is True only when a TTL
      was really cleared. }
    function SetDeadline(const AKey: TSlice; ADeadlineMs: Int64): Boolean;
    function Persist(const AKey: TSlice): Boolean;

    { ATOMIC READ-MODIFY-WRITE of a base-10 Int64, preserving the TTL: the
      memory store's IncrBy rule. ADelta is pre-signed (DECR is -1). A
      non-integer or an overflow refuses without changing the key. }
    function IncrBy(const AKey: TSlice; ADelta: Int64;
      out ANewValue: Int64): TCacheIncrResult;

    { THE LIVE KEY COUNT (DBSIZE). Rows whose deadline has passed are NOT
      counted: the memory store's Count is of live keys, and a client that sees
      a count including expired rows would read a divergence that is not there.
      ponytail: one aggregate query, O(rows) on the reader. A deployment with
      millions of keys wants a counter maintained on write; the ceiling is
      stated here and in the DONE. }
    function Count: Int64;
    { DROP EVERY KEY. Returns how many rows went, so a client can tell an
      already-empty cache from one that was cleared. }
    function FlushAll: Int64;

    function NowMsAbs: Int64;
    property Db: TWirthyDb read FDb;
  end;

implementation

function SliceBytes(const S: TSlice): AnsiString;
begin
  SetLength(Result, S.Len);
  if S.Len > 0 then
    Move(S.P^, Result[1], S.Len);
end;

constructor TCacheDisk.Create(const APath: string; AClock: TCacheClockMs;
  AReaders: Integer);
begin
  inherited Create;
  FClock := AClock;
  FDb := TWirthyDb.Create(APath, AReaders);
  FOwnsDb := True;
end;

constructor TCacheDisk.CreateOn(ADb: TWirthyDb; AClock: TCacheClockMs);
begin
  inherited Create;
  if ADb = nil then
    raise EWirthyDb.Create('TCacheDisk: a nil database');
  FClock := AClock;
  FDb := ADb;
  FOwnsDb := False;
end;

destructor TCacheDisk.Destroy;
begin
  if FOwnsDb then
    FreeAndNil(FDb);
  inherited;
end;

function TCacheDisk.NowMs: Int64;
begin
  if Assigned(FClock) then
    Result := FClock()
  else
    Result := Int64(GetTickCount64);
end;

function TCacheDisk.NowMsAbs: Int64;
begin
  Result := NowMs;
end;

function TCacheDisk.Get(const AKey: TSlice; out AValue: AnsiString): Boolean;
var
  Exp: Int64;
begin
  Result := GetWithDeadline(AKey, AValue, Exp);
end;

function TCacheDisk.GetWithDeadline(const AKey: TSlice; out AValue: AnsiString;
  out AExpireAtMs: Int64): Boolean;
var
  Exp: Int64;
  Raw: AnsiString;
begin
  Result := False;
  AValue := '';
  AExpireAtMs := 0;
  if not FDb.GetBlob(SliceBytes(AKey), Exp, Raw) then
    Exit;
  { Expired is MISSING, the same answer as absent - the memory store's rule. }
  if (Exp <> 0) and (NowMs() >= Exp) then
    Exit;
  AValue := Raw;
  AExpireAtMs := Exp;
  Result := True;
end;

procedure TCacheDisk.SetValue(const AKey: TSlice; const AValue: AnsiString;
  AExpireAtMs: Int64);
begin
  FDb.SetBlob(SliceBytes(AKey), AValue, AExpireAtMs);
end;

function TCacheDisk.Del(const AKey: TSlice): Boolean;
begin
  Result := FDb.DeleteBlob(SliceBytes(AKey));
end;

function TCacheDisk.Exists(const AKey: TSlice): Boolean;
var
  Value: AnsiString;
begin
  Result := Get(AKey, Value);
end;

function TCacheDisk.TtlMs(const AKey: TSlice): Int64;
var
  Exp: Int64;
  Raw: AnsiString;
  Now: Int64;
begin
  Result := -2;
  if not FDb.GetBlob(SliceBytes(AKey), Exp, Raw) then
    Exit;
  if Exp = 0 then
    Exit(-1);
  Now := NowMs();
  if Now >= Exp then
    Exit(-2);
  Result := Exp - Now;
  if Result = 0 then
    Result := 1;   { never 0 for a live key }
end;

function TCacheDisk.SetDeadline(const AKey: TSlice; ADeadlineMs: Int64): Boolean;
begin
  { THE DECISION IS THE DB'S, not this function's: ExpireBlob carries the two
    cases (delete-when-past, update-when-future) in ONE serialized statement,
    so nothing can interleave between reading the row and writing its deadline.
    ADeadlineMs = 0 means "no deadline", which the memory store treats as a
    clear rather than a delete - so it is Persist here. }
  if ADeadlineMs = 0 then
    Exit(Self.Persist(AKey));
  Result := FDb.ExpireBlob(SliceBytes(AKey), ADeadlineMs, NowMs());
end;

function TCacheDisk.Persist(const AKey: TSlice): Boolean;
begin
  Result := FDb.PersistBlob(SliceBytes(AKey), NowMs());
end;

function TCacheDisk.IncrBy(const AKey: TSlice; ADelta: Int64;
  out ANewValue: Int64): TCacheIncrResult;
var
  Res: TSqliteIncrResult;
begin
  Result := irOk;
  Res := FDb.IncrBlob(SliceBytes(AKey), ADelta, NowMs(), ANewValue);
  case Res of
    sirOk:          Result := irOk;
    sirNotANumber:  Result := irNotANumber;
    sirOverflow:    Result := irOverflow;
  end;
end;

function TCacheDisk.Count: Int64;
begin
  { EXPIRED ROWS ARE NOT KEYS. The memory store's Count is of live entries, so
    counting rows would report a cache that is larger than it is - and the
    discrepancy would be invisible until a client compared DBSIZE with what it
    could actually read. The deadline is the same monotonic ms as the store's,
    which is why the clock is injected. }
  Result := FDb.ReadInt64(
    'SELECT COUNT(*) FROM kv WHERE expire_at = 0 OR expire_at > ' +
    IntToStr(NowMs()));
end;

function TCacheDisk.FlushAll: Int64;
begin
  { COUNT THEN DELETE, not one statement: TWirthyDb.Exec reports nothing, and
    the count is what tells a client this cleared a populated cache rather than
    an empty one. Both run on the one serialized writer, so no other writer
    interleaves between them; a reader may see the pre-delete count for an
    instant, which is what FLUSHALL means anyway. }
  Result := FDb.ReadInt64('SELECT COUNT(*) FROM kv');
  if Result > 0 then
    FDb.Exec('DELETE FROM kv');
end;

end.
