unit Wirthy.CacheDiskJob.Test;
{ Tests for TCacheDiskJob — one cache operation as an offloadable TWorkJob.

  REAL SQLITE ON A TEMP FILE. The job's whole purpose is that a cache operation
  keeps its MEANING when it crosses to a pool thread, so a fake disk would test
  the switch statement and nothing else. NO REACTOR, NO SOCKET: the job is run
  the way the pool runs it. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.SqliteDb, Wirthy.CacheStore, Wirthy.CacheDisk,
  Wirthy.WorkPool, Wirthy.CacheDiskJob, Wirthy.CacheDiskSeam;

type
  TCacheDiskJobTest = class(TTestCase)
  private
    FPath: string;
    FDb: TWirthyDb;
    FDisk: TCacheDisk;
    FNow: Int64;
    function Now: Int64;
    function Sl(const S: AnsiString): TSlice;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { A binary value must survive the crossing BYTE FOR BYTE: the reason this
      job exists instead of TSqliteJob is that a text read truncates at a NUL. }
    procedure GetReturnsTheValueIncludingNulBytes;
    procedure GetOfAMissingKeyIsAMissNotAnError;
    procedure GetOfAnExpiredKeyIsAMiss;
    procedure SetThenGetRoundTrips;
    procedure DelReportsWhetherARowWent;
    procedure ExistsReportsWhetherTheKeyIsLive;
    procedure TtlCountsDownWithTheClock;
    { A key over the cap is refused BEFORE the disk sees it. }
    procedure OverlongKeyIsRefusedAndNothingIsStored;
    { THE POOL PATH: the job really runs on a pool thread and its status and
      body come back as a TWorkOutcome. }
    procedure TheJobRunsOnThePoolAndKeepsTheCacheMeaning;
    { THE COUNTER: the delta crosses as text and the two refusals come back as
      their own statuses, not as a 200 with a wrong body. }
    procedure IncrReportsTheNewValue;
    procedure IncrOfANonIntegerReportsNotANumber;
    procedure IncrOverflowReportsOverflow;
    { A failing statement reports the engine's own message as an error status,
      not an exception escaping into the pool. }
    procedure AFailingJobReportsAnErrorWithTheMessage;
    { A job with no disk is refused at construction, not at Run. }
    procedure ANilDiskIsRefused;
  end;

implementation

function TCacheDiskJobTest.Sl(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Result := SliceEmpty
  else
    Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

function TCacheDiskJobTest.Now: Int64;
begin
  Result := FNow;
end;

procedure TCacheDiskJobTest.SetUp;
begin
  FNow := 1000;
  FPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-cachediskjob-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  FDb := TWirthyDb.Create(FPath, 2);
  FDisk := TCacheDisk.CreateOn(FDb, Now);
end;

procedure TCacheDiskJobTest.TearDown;
begin
  FreeAndNil(FDisk);
  FreeAndNil(FDb);
  if FPath <> '' then
    DeleteFile(FPath);
  FPath := '';
end;

procedure TCacheDiskJobTest.GetReturnsTheValueIncludingNulBytes;
var
  Job: TCacheDiskJob;
  Val: AnsiString;
begin
  { A value with an embedded NUL, which a text reader would truncate at. }
  Val := 'a'#0'b'#0#0'c';
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'k', Val);
  Job.Run;
  AssertEquals('the write succeeded', CacheJobOk, Integer(Job.Status));
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdGet, 'k');
  try
    Job.Run;
    AssertEquals('the read succeeded', CacheJobOk, Integer(Job.Status));
    AssertEquals('and every byte came back', Val, Job.Body);
    AssertEquals('including the length', 6, Length(Job.Body));
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.GetOfAMissingKeyIsAMissNotAnError;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdGet, 'nope');
  try
    Job.Run;
    AssertEquals('a miss, not an error', CacheJobMiss, Integer(Job.Status));
    AssertEquals('with an empty body', '', Job.Body);
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.GetOfAnExpiredKeyIsAMiss;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'k', 'v', 1500);
  Job.Run;
  Job.Free;

  FNow := 1500;
  Job := TCacheDiskJob.Create(FDisk, cdGet, 'k');
  try
    Job.Run;
    AssertEquals('expired reads as missing', CacheJobMiss, Integer(Job.Status));
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.SetThenGetRoundTrips;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'k', 'hello');
  Job.Run;
  AssertEquals('set ok', CacheJobOk, Integer(Job.Status));
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdGet, 'k');
  try
    Job.Run;
    AssertEquals('get ok', CacheJobOk, Integer(Job.Status));
    AssertEquals('the value', 'hello', Job.Body);
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.DelReportsWhetherARowWent;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'k', 'v');
  Job.Run;
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdDel, 'k');
  try
    Job.Run;
    AssertEquals('a row went', '1', Job.Body);
  finally
    Job.Free;
  end;

  Job := TCacheDiskJob.Create(FDisk, cdDel, 'k');
  try
    Job.Run;
    AssertEquals('and a second delete removes nothing', '0', Job.Body);
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.ExistsReportsWhetherTheKeyIsLive;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'k', 'v', 1500);
  Job.Run;
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdExists, 'k');
  Job.Run;
  AssertEquals('present before the deadline', '1', Job.Body);
  Job.Free;

  FNow := 1500;
  Job := TCacheDiskJob.Create(FDisk, cdExists, 'k');
  try
    Job.Run;
    AssertEquals('gone after it', '0', Job.Body);
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.TtlCountsDownWithTheClock;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'k', 'v', 1500);
  Job.Run;
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdTtl, 'k');
  Job.Run;
  AssertEquals('500 ms left', '500', Job.Body);
  Job.Free;

  FNow := 1200;
  Job := TCacheDiskJob.Create(FDisk, cdTtl, 'k');
  Job.Run;
  AssertEquals('and it counts down', '300', Job.Body);
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdTtl, 'nope');
  try
    Job.Run;
    AssertEquals('a missing key is -2', '-2', Job.Body);
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.OverlongKeyIsRefusedAndNothingIsStored;
var
  Job: TCacheDiskJob;
  Big: AnsiString;
  Got: AnsiString;
begin
  SetLength(Big, CacheDefaultMaxKeyBytes + 1);
  FillChar(Big[1], Length(Big), Ord('k'));
  Job := TCacheDiskJob.Create(FDisk, cdSet, Big, 'v');
  try
    Job.Run;
    AssertEquals('refused before the disk saw it', CacheJobKeyTooLarge,
      Integer(Job.Status));
  finally
    Job.Free;
  end;
  { AND NOTHING WAS STORED: the refusal is not a partial write. }
  AssertFalse('the store really is untouched', FDisk.Get(Sl(Big), Got));
end;

procedure TCacheDiskJobTest.TheJobRunsOnThePoolAndKeepsTheCacheMeaning;
var
  Pool: TWorkPool;
  Out_: TWorkOutcome;
  Waited: Integer;
  Ok: Boolean;
begin
  { THE POOL PATH: what the reactor actually does with one of these. }
  Pool := TWorkPool.Create(1);
  try
    AssertTrue('the set job was accepted',
      Pool.SubmitJob(3, TCacheDiskJob.Create(FDisk, cdSet, 'p', 'poolvalue')));
    Ok := False;
    for Waited := 1 to 2000 do
    begin
      if Pool.Take(Out_) then
      begin
        Ok := True;
        Break;
      end;
      Sleep(1);
    end;
    AssertTrue('the write outcome arrived', Ok);
    AssertEquals('on its slot', 3, Out_.Slot);
    AssertEquals('ok', CacheJobOk, Integer(Out_.Status));

    AssertTrue('the get job was accepted',
      Pool.SubmitJob(4, TCacheDiskJob.Create(FDisk, cdGet, 'p')));
    Ok := False;
    for Waited := 1 to 2000 do
    begin
      if Pool.Take(Out_) then
      begin
        Ok := True;
        Break;
      end;
      Sleep(1);
    end;
    AssertTrue('the read outcome arrived', Ok);
    AssertEquals('ok', CacheJobOk, Integer(Out_.Status));
    AssertEquals('with the value as its body', 'poolvalue', Out_.Body);
  finally
    Pool.Free;
  end;
end;

procedure TCacheDiskJobTest.IncrReportsTheNewValue;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'n', '41');
  Job.Run;
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdIncr, 'n', '1');
  try
    Job.Run;
    AssertEquals('ok', CacheJobOk, Integer(Job.Status));
    AssertEquals('the new value in the body', '42', Job.Body);
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.IncrOfANonIntegerReportsNotANumber;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'n', 'hello');
  Job.Run;
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdIncr, 'n', '1');
  try
    Job.Run;
    { ITS OWN STATUS, not a 200 with a wrong body: the protocol turns this into
      the command's exact error string. }
    AssertEquals('not a number', CacheJobNotANumber, Integer(Job.Status));
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.IncrOverflowReportsOverflow;
var
  Job: TCacheDiskJob;
begin
  Job := TCacheDiskJob.Create(FDisk, cdSet, 'n',
    AnsiString(IntToStr(High(Int64))));
  Job.Run;
  Job.Free;

  Job := TCacheDiskJob.Create(FDisk, cdIncr, 'n', '1');
  try
    Job.Run;
    AssertEquals('overflow', CacheJobOverflow, Integer(Job.Status));
  finally
    Job.Free;
  end;
end;

procedure TCacheDiskJobTest.AFailingJobReportsAnErrorWithTheMessage;
var
  Job: TCacheDiskJob;
  Db: TWirthyDb;
  Disk: TCacheDisk;
begin
  { A database whose file has been replaced by a directory is unopenable - the
    engine refuses, and the job must report ITS message as an error status
    rather than letting the exception escape into the pool thread. }
  Db := TWirthyDb.Create(FPath + '-broken', 1);
  Disk := TCacheDisk.CreateOn(Db, Now);
  try
    { Point the disk at a table that does not exist: a GET raises. }
    Db.Exec('DROP TABLE kv');
    Job := TCacheDiskJob.Create(Disk, cdGet, 'k');
    try
      Job.Run;
      AssertEquals('an error status', CacheJobError, Integer(Job.Status));
      AssertTrue('carrying the engine message: ' + Job.Body,
        Pos('kv', Job.Body) > 0);
    finally
      Job.Free;
    end;
  finally
    Disk.Free;
    Db.Free;
    DeleteFile(FPath + '-broken');
  end;
end;

procedure TCacheDiskJobTest.ANilDiskIsRefused;
var
  Raised: Boolean;
begin
  { NIL IS A CALLER BUG, not a runtime condition: it is refused at construction
    where the stack points at the caller, rather than at Run where the only
    evidence is a pool thread an hour later. }
  Raised := False;
  try
    TCacheDiskJob.Create(nil, cdGet, 'k').Free;
  except
    on E: Exception do
      Raised := True;
  end;
  AssertTrue('a nil disk is refused', Raised);
end;

initialization
  RegisterTest(TCacheDiskJobTest);

end.
