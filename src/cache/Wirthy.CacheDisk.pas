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
  Raw: AnsiString;
begin
  Result := False;
  AValue := '';
  if not FDb.GetBlob(SliceBytes(AKey), Exp, Raw) then
    Exit;
  { Expired is MISSING, the same answer as absent - the memory store's rule. }
  if (Exp <> 0) and (NowMs() >= Exp) then
    Exit;
  AValue := Raw;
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

end.
