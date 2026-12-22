unit Wirthy.CacheDiskJob;
{ A cache operation as a TWorkJob: the cache's half of the non-blocking disk
  bridge (Cache_v1.SPEC § Storage modes: "GET in disk/hybrid mode is a parked
  read, SET is a parked write on the single writer").

  WHY NOT TSqliteJob. That job takes SQL TEXT and reports text; a cache command
  is typed and its value is BYTES (a GET of a binary value through ReadText
  would truncate at the first NUL and mangle the encoding). This job calls
  TCacheDisk's own methods, so the cache's answer keeps the cache's meaning.

  THE ANSWER CROSSES THE SEAM AS Status + Body, because that is all
  IProtocolHost.TakeParked hands back. So Status carries the ANSWER, not just
  success or failure:

    CacheJobOk         the operation completed; Body is its result
    CacheJobMiss       GET: the key is absent or expired (Body is '')
    CacheJobKeyTooLarge  the key is over the cap; nothing was stored
    CacheJobError      Body is the engine's own message

  A miss is NOT an error and must not become a 500-shaped reply: the protocol
  renders it as a nil bulk string, the same reply the memory store gives.

  SYNCHRONOUS WHERE IT RUNS. Run is a blocking call like every TWorkJob - it
  runs on a pool thread, and the reactor parks on the outcome. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.CacheDisk, Wirthy.CacheStore, Wirthy.WorkPool,
  Wirthy.CacheDiskSeam;

type
  { ONE cache operation, runnable on a pool thread. Owns its inputs (they are
    string copies), so nothing it holds points into a connection buffer that
    dies when the handler returns. }
  TCacheDiskJob = class(TWorkJob)
  private
    FDisk: TCacheDisk;
    FOp: TCacheDiskOp;
    FKey: AnsiString;
    FValue: AnsiString;
    FExpireAt: Int64;
    { The deadline read back by cdGetForPromote, so the hybrid RAM tier can be
      given the key's EXACT TTL rather than a guess. }
    FPromoteExpireAt: Int64;
    { How long the key has left, which is what the RAM tier needs: its clock is
      its own, so an absolute tick from this store's clock would be a different
      epoch. Zero means no TTL. }
    FPromoteTtlMs: Int64;
    FMaxKeyBytes: PtrUInt;
    function KeySlice: TSlice;
  public
    { FDisk is NOT owned: the worker holds one and it outlives every job. }
    constructor Create(ADisk: TCacheDisk; AOp: TCacheDiskOp;
      const AKey: AnsiString; const AValue: AnsiString = '';
      AExpireAt: Int64 = 0);
    procedure Run; override;
    { The key cap, from the same constant the memory store defaults to. Set
      before submitting. There is no value cap here on purpose: in disk mode a
      value lives in SQLite, not in RAM, so the 1 MiB in-memory cap (SPEC
      decision 18) does not apply - the protocol's input cap is the bound. }
    property MaxKeyBytes: PtrUInt read FMaxKeyBytes write FMaxKeyBytes;
    property Op: TCacheDiskOp read FOp;
  end;

implementation

function SliceOfBytes(const AData: AnsiString): TSlice;
begin
  if Length(AData) = 0 then
    Result := SliceEmpty
  else
    Result := SliceOf(PAnsiChar(AData), PtrUInt(Length(AData)));
end;

constructor TCacheDiskJob.Create(ADisk: TCacheDisk; AOp: TCacheDiskOp;
  const AKey: AnsiString; const AValue: AnsiString; AExpireAt: Int64);
begin
  inherited Create;
  if ADisk = nil then
    raise Exception.Create('TCacheDiskJob: a nil disk store');
  FDisk := ADisk;
  FOp := AOp;
  FKey := AKey;
  FValue := AValue;
  FExpireAt := AExpireAt;
  FMaxKeyBytes := CacheDefaultMaxKeyBytes;
  Status := CacheJobOk;
  Body := '';
end;

function TCacheDiskJob.KeySlice: TSlice;
begin
  Result := SliceOfBytes(FKey);
end;

procedure TCacheDiskJob.Run;
var
  Val: AnsiString;
  Promoted: AnsiString;
  N: Int64;
begin
  Status := CacheJobOk;
  Body := '';
  { ON A POOL THREAD. Blocking here is the point; the exception boundary keeps
    a failure a reported 500 with the engine's message rather than a dead
    worker. }
  try
    if PtrUInt(Length(FKey)) > FMaxKeyBytes then
    begin
      Status := CacheJobKeyTooLarge;
      Exit;
    end;
    case FOp of
      cdGet:
        if FDisk.Get(KeySlice, Val) then
        begin
          Status := CacheJobOk;
          Body := Val;
        end
        else
          Status := CacheJobMiss;
      cdGetForPromote:
        { THE TTL REMAINING TRAVELS WITH THE VALUE so a promoted key keeps its
          EXACT lifetime: 8 bytes of Int64 REMAINING ms (0 = no TTL), then the
          value bytes. REMAINING, not an absolute deadline, because the RAM tier
          has its own clock - an absolute tick from the disk store's clock would
          be a different epoch in any test that injects one, and a guessed
          lifetime would make a key immortal or expire it early. }
        if FDisk.GetWithDeadline(KeySlice, Val, FPromoteExpireAt) then
        begin
          Status := CacheJobOk;
          if FPromoteExpireAt > 0 then
            FPromoteTtlMs := FPromoteExpireAt - FDisk.NowMsAbs()
          else
            FPromoteTtlMs := 0;
          if FPromoteTtlMs < 0 then
            FPromoteTtlMs := 0;
          { A LOCAL, not Body[1]: Body is a PROPERTY, so indexing it has no
            address and Move cannot take it. }
          SetLength(Promoted, 8 + Length(Val));
          Move(FPromoteTtlMs, Promoted[1], 8);
          if Length(Val) > 0 then
            Move(Val[1], Promoted[9], Length(Val));
          Body := Promoted;
        end
        else
          Status := CacheJobMiss;
      cdSet:    FDisk.SetValue(KeySlice, FValue, FExpireAt);
      cdDel:    if FDisk.Del(KeySlice) then Body := '1' else Body := '0';
      cdExists: if FDisk.Exists(KeySlice) then Body := '1' else Body := '0';
      cdTtl:    Body := IntToStr(FDisk.TtlMs(KeySlice));
      cdCount:  Body := IntToStr(FDisk.Count);
      cdFlush:  Body := IntToStr(FDisk.FlushAll);
      cdExpire: if FDisk.SetDeadline(KeySlice, FExpireAt) then Body := '1'
                else Body := '0';
      cdPersist: if FDisk.Persist(KeySlice) then Body := '1'
                 else Body := '0';
      cdIncr:
        begin
          { THE DELTA CROSSES AS TEXT: one string body is what the seam
            carries, and a base-10 Int64 round-trips through it exactly. }
          N := StrToInt64Def(FValue, 0);
          case FDisk.IncrBy(KeySlice, N, N) of
            irOk:          Body := IntToStr(N);
            irNotANumber:  Status := CacheJobNotANumber;
            irOverflow:    Status := CacheJobOverflow;
            irOutOfMemory: Status := CacheJobOverflow;
            irKeyTooLarge: Status := CacheJobKeyTooLarge;
          end;
        end;
    end;
  except
    on E: Exception do
    begin
      Status := CacheJobError;
      Body := E.Message;
    end;
  end;
end;

end.
