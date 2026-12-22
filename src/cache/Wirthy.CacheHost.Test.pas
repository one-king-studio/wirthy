unit Wirthy.CacheHost.Test;
{ Tests for TCacheHost — the cache's IProtocolHost: a work pool, a park, a take.

  REAL SQLITE ON A TEMP FILE. The park seam's whole point is that a SQLite call
  runs off the reactor thread and its outcome comes back to the connection that
  parked, so a fake pool would prove the wiring but not the thing the wiring is
  for. NO SOCKET: Drain is public, so a test pumps it the way the loop would. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetReactorCore, Wirthy.WorkPool,
  Wirthy.SqliteDb, Wirthy.SqliteJob, Wirthy.CacheHost;

type
  { A PROTOCOL THAT ONLY COUNTS RESUMES. The recycled-slot guard is about a
    resume that must NOT happen, so the assertion is a counter that stays zero. }
  TCountResume = class(TInterfacedObject, IConnectionProtocol, IResumableProtocol)
  public
    Resumes: Integer;
    constructor Create;
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function OnResume: TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  TCacheHostTest = class(TTestCase)
  private
    FPath: string;
    FDb: TWirthyDb;
    FCore: TReactorCore;
    FHost: TCacheHost;
    FResumeCount: TCountResume;
    function NewDb: TWirthyDb;
    { Pump Drain until the slot's outcome is stowed, or the deadline passes. }
    function WaitTake(ASlot: Integer; ATimeoutMs: Integer;
      out AStatus: Word; out ABody: string): Boolean;
    function MakeCountResume(AHost: IProtocolHost;
      ASlot: Integer): IConnectionProtocol;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { THE WHOLE POINT: a SQLite job submitted on a slot runs on a pool thread
      and its outcome comes back through TakeParked. }
    procedure AParkedJobComesBackThroughTakeParked;
    { One take per park: a second OnResume must not answer the same request
      twice on a keep-alive connection. }
    procedure TakeParkedIsOneTakePerPark;
    procedure TakeParkedOfAnUnparkedSlotIsFalse;
    { A failing statement reports the ENGINE's message at 500, never a generic
      one. }
    procedure AFailingJobReports500WithTheEngineMessage;
    { The HTTP-shaped hooks are refused rather than faked: a path is not a
      SQLite operation and the cache has no outbound calls. }
    procedure ParkOnWorkIsRefused;
    procedure ParkOnOutboundIsRefused;
    { A worker that only ever serves the memory store must not pay for a pool:
      TWorkPool.Create starts its threads eagerly. }
    procedure NoWorkPoolUntilSomethingParks;
    { The host attaches itself: the core's factory is handed it, so a protocol
      created by this core has something to park on. }
    procedure TheHostIsTheCoresProtocolHost;
    { A slot outside the table is refused, not stowed out of bounds. }
    procedure ParkOnASlotOutsideTheTableIsRefused;
    { THE RECYCLED-SLOT GUARD: a slot that is no longer ccWaiting is NOT
      resumed - the connection closed while its work was in flight and the slot
      may now belong to somebody else. }
    procedure AParkedJobOnASlotThatIsNoLongerParkedIsNotResumed;
    { AND THE CONTROL: when the slot IS still parked, the resume happens. }
    procedure AParkedJobOnASlotThatIsStillParkedIsResumed;
  end;

implementation

{ TCountResume }

constructor TCountResume.Create;
begin
  inherited Create;
  Resumes := 0;
end;

function TCountResume.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  Result := paContinue;
end;

function TCountResume.OnResume: TProtocolAction;
begin
  Inc(Resumes);
  Result := paRespond;
end;

function TCountResume.TakeOutput: TSlice;
begin
  Result := SliceEmpty;
end;

procedure TCountResume.OnClosed;
begin
end;

function TCountResume.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TCountResume.IsLongLived: Boolean;
begin
  Result := True;
end;

function TCacheHostTest.MakeCountResume(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  FResumeCount := TCountResume.Create;
  Result := FResumeCount;
end;

procedure TCacheHostTest.SetUp;
begin
  FPath := '';
  FDb := nil;
  FCore := TReactorCore.Create(0);
  FHost := TCacheHost.Create(FCore);
end;

procedure TCacheHostTest.TearDown;
begin
  { The host first: the core holds an interface reference to it, and the pool's
    threads are joined there. FResumeCount is a RAW pointer: the core's
    FProtocols holds the only reference, so it is cleared before the core
    frees the object. }
  FHost := nil;
  FResumeCount := nil;
  FreeAndNil(FCore);
  FreeAndNil(FDb);
  if FPath <> '' then
    DeleteFile(FPath);
  FPath := '';
end;

function TCacheHostTest.NewDb: TWirthyDb;
begin
  FPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-cachehost-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  FDb := TWirthyDb.Create(FPath, 2);
  Result := FDb;
end;

function TCacheHostTest.WaitTake(ASlot: Integer; ATimeoutMs: Integer;
  out AStatus: Word; out ABody: string): Boolean;
var
  Deadline: Int64;
begin
  Result := False;
  AStatus := 0;
  ABody := '';
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  repeat
    FHost.Drain;
    if FHost.TakeParked(ASlot, AStatus, ABody) then
      Exit(True);
    Sleep(1);
  until Int64(GetTickCount64) >= Deadline;
end;

procedure TCacheHostTest.AParkedJobComesBackThroughTakeParked;
var
  Db: TWirthyDb;
  Status: Word;
  Body: string;
begin
  Db := NewDb;
  AssertTrue('the write job was accepted', FHost.ParkOnJob(7,
    TSqliteJob.Create(Db, sjWrite,
      'INSERT INTO kv (k, v) VALUES (''p'', ''pool'')')));
  AssertTrue('the outcome came back for the slot it parked on',
    WaitTake(7, 2000, Status, Body));
  AssertEquals('with a 200 status', 200, Integer(Status));

  { A read on another slot: the value it read is in the body. The two slots
    coexist, because the outcome is keyed by slot. }
  AssertTrue('the read job was accepted', FHost.ParkOnJob(8,
    TSqliteJob.Create(Db, sjReadText,
      'SELECT v FROM kv WHERE k = ''p''')));
  AssertTrue('the read outcome arrived', WaitTake(8, 2000, Status, Body));
  AssertEquals('the read value is in the body', 'pool', Body);
end;

procedure TCacheHostTest.TakeParkedIsOneTakePerPark;
var
  Db: TWirthyDb;
  Status: Word;
  Body: string;
begin
  Db := NewDb;
  AssertTrue('accepted', FHost.ParkOnJob(3,
    TSqliteJob.Create(Db, sjReadText, 'SELECT 1')));
  AssertTrue('first take', WaitTake(3, 2000, Status, Body));
  AssertFalse('the same park cannot be taken twice',
    FHost.TakeParked(3, Status, Body));
end;

procedure TCacheHostTest.TakeParkedOfAnUnparkedSlotIsFalse;
var
  Status: Word;
  Body: string;
begin
  Status := 99;
  Body := 'untouched';
  AssertFalse('nothing parked on slot 5',
    FHost.TakeParked(5, Status, Body));
  AssertEquals('and the out parameters were cleared', Integer(0), Integer(Status));
  AssertEquals('and so was the body', '', Body);
end;

procedure TCacheHostTest.AFailingJobReports500WithTheEngineMessage;
var
  Db: TWirthyDb;
  Status: Word;
  Body: string;
begin
  Db := NewDb;
  AssertTrue('accepted', FHost.ParkOnJob(1,
    TSqliteJob.Create(Db, sjWrite, 'INSERT INTO nope VALUES (1)')));
  AssertTrue('an outcome arrived', WaitTake(1, 2000, Status, Body));
  AssertEquals('a 500 status', 500, Integer(Status));
  AssertTrue('carrying the engine message: ' + Body, Pos('nope', Body) > 0);
end;

procedure TCacheHostTest.ParkOnWorkIsRefused;
begin
  { IProtocolHost's file-shaped hook. The cache has no file to derive and a
    SQLite operation is not a path, so it answers False rather than parking the
    connection on something nobody will run. }
  AssertFalse('the file hook is refused',
    FHost.ParkOnWork(0, '/etc/hostname', 10));
end;

procedure TCacheHostTest.ParkOnOutboundIsRefused;
begin
  AssertFalse('the cache makes no outbound calls',
    FHost.ParkOnOutbound(0, nil));
end;

procedure TCacheHostTest.NoWorkPoolUntilSomethingParks;
var
  Db: TWirthyDb;
  Status: Word;
  Body: string;
begin
  AssertEquals('no pool before any park', -1, FHost.WakeIndex);
  Db := NewDb;
  AssertTrue('accepted', FHost.ParkOnJob(2,
    TSqliteJob.Create(Db, sjReadText, 'SELECT 1')));
  AssertTrue('the pool exists once a job parks', FHost.WakeIndex >= 0);
  AssertTrue('and the job still completes', WaitTake(2, 2000, Status, Body));
end;

procedure TCacheHostTest.TheHostIsTheCoresProtocolHost;
var
  AsHost: IProtocolHost;
begin
  { The host attaches itself in its constructor: the core is the only thing it
    can attach to, and a worker that forgot the assignment would hand every
    protocol a nil host and turn each park into a stall. }
  AsHost := FHost;
  AssertTrue('the core was handed the host', FCore.ProtocolHost = AsHost);
end;

procedure TCacheHostTest.ParkOnASlotOutsideTheTableIsRefused;
var
  Db: TWirthyDb;
  Job: TSqliteJob;
begin
  Db := NewDb;
  Job := TSqliteJob.Create(Db, sjReadText, 'SELECT 1');
  { On False the CALLER still owns the job - the pool only takes it on True.
    Freeing it here is what keeps the leak gate honest about the contract. }
  AssertFalse('a negative slot is refused',
    FHost.ParkOnJob(-1, Job));
  AssertFalse('a slot past the table is refused',
    FHost.ParkOnJob(CoreMaxConnections, Job));
  Job.Free;
end;

procedure TCacheHostTest.AParkedJobOnASlotThatIsNoLongerParkedIsNotResumed;
var
  Db: TWirthyDb;
  Status: Word;
  Body: string;
begin
  { A CONNECTION CAN CLOSE WHILE ITS OPERATION IS IN FLIGHT, and the slot is
    then recycled. The core refuses a ccFree slot itself, but a slot already
    handed to a NEW connection is not free - so resuming it would answer a
    connection that never asked. }
  Db := NewDb;
  FCore.ProtocolFactory := MakeCountResume;
  FCore.BeginProtocol(7);
  AssertTrue('the job parked', FHost.ParkOnJob(7,
    TSqliteJob.Create(Db, sjReadText, 'SELECT 1')));
  { THE SLOT IS NOT ccWaiting (no connection bound it), so the resume is
    SKIPPED - the counter stays at zero. }
  AssertTrue('the outcome came back', WaitTake(7, 2000, Status, Body));
  AssertEquals('the protocol was NOT resumed', 0, FResumeCount.Resumes);
end;

procedure TCacheHostTest.AParkedJobOnASlotThatIsStillParkedIsResumed;
var
  Db: TWirthyDb;
  Status: Word;
  Body: string;
  Pair: array[0..1] of cint;
begin
  { THE CONTROL: when the slot really is parked, the resume DOES happen - so
    the guard is a guard and not a blanket refusal. A real descriptor is needed:
    the core re-arms interest on it after the resume. }
  Db := NewDb;
  AssertTrue('a socketpair', fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pair[0]) = 0);
  try
    FCore.ProtocolFactory := MakeCountResume;
    FCore.BeginProtocol(7);
    FCore.ConnectionAt(7)^.Fd := Pair[0];
    FCore.ConnectionAt(7)^.State := ccWaiting;
    AssertTrue('the job parked', FHost.ParkOnJob(7,
      TSqliteJob.Create(Db, sjReadText, 'SELECT 1')));
    AssertTrue('the outcome came back', WaitTake(7, 2000, Status, Body));
    AssertEquals('the protocol WAS resumed', 1, FResumeCount.Resumes);
  finally
    FCore.ConnectionAt(7)^.Fd := -1;
    fpClose(Pair[0]);
    fpClose(Pair[1]);
  end;
end;

initialization
  RegisterTest(TCacheHostTest);

end.
