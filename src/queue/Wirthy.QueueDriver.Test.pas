unit Wirthy.QueueDriver.Test;
{ Tests for TQueueDriver - the queue's wire protocol
  (docs/features/Queue/Queue_v1.DONE.md Phase 2).

  NO SOCKET, NO SQLITE: a stub host answers the park synchronously, so what is
  asserted is the driver's own job - the command surface, the reply framing,
  and that a blocking pop PARKS and renders its outcome on resume. The store's
  state machine is the store suite's; the park seam's mechanics are the core's. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetOutbound, Wirthy.QueueSeam,
  Wirthy.QueueDriver;

type
  { A STUB QUEUE HOST: it records what the driver asked for and answers the park
    synchronously. Its lifetime belongs to the driver's interface field - see
    the note in the finally blocks. }
  TStubQueueHost = class(TInterfacedObject, IProtocolHost, IQueueHost)
  public
    LastOp: TQueueOp;
    ParkCount: Integer;
    { HOW MANY OPS THE STUB RAN SYNCHRONOUSLY. Zero by default: CanRunNow is
      False until a test sets it, so the park path is what every existing test
      still exercises. }
    NowCount: Integer;
    CanRunNow: Boolean;
    Status: Word;
    Body: string;
    Accept: Boolean;
    constructor Create;
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;
    function ParkOnQueueOp(ASlot: Integer; const AOp: TQueueOp): Boolean;
    function RunQueueOpNow(const AOp: TQueueOp; out AStatus: Word;
      out ABody: string): Boolean;
  end;

  TQueueDriverTest = class(TTestCase)
  private
    FDriver: TQueueDriver;
    FHost: TStubQueueHost;
    function Send(const AData: AnsiString): AnsiString;
    function ActionOf(const AData: AnsiString): TProtocolAction;
    function JobBody(AId, AAttempts: Int64;
      const APayload: AnsiString): AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure PushAndPopRoundTrip;
    { THE BLOCKING POP: the connection parks, and the outcome is rendered on
      resume through the one serialiser. }
    procedure ABlockingPopParksAndResumesOnEnqueue;
    procedure ABlockingPopTimesOut;
    procedure AckAndNackReportWhetherARowWent;
    procedure AFailedPopRendersAsNilNotNull;
    procedure QueueFullIsAnErrorNotASilentDrop;
    procedure QlenReportsTheCount;
    procedure AnUnknownVerbIsAnErrorAndTheConnectionStaysOpen;
    procedure ADeadLetteredNackAnswersTwo;
  end;

implementation

constructor TStubQueueHost.Create;
begin
  inherited Create;
  ParkCount := 0;
  NowCount := 0;
  CanRunNow := False;
  Status := QueueOpOk;
  Body := '';
  Accept := True;
end;

function TStubQueueHost.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
begin
  Result := False;
end;

function TStubQueueHost.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
begin
  Result := False;
end;

function TStubQueueHost.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  AStatus := Status;
  ABody := Body;
  Result := True;
end;

procedure TStubQueueHost.CountRequest(ASlot: Integer; ARejected: Boolean);
begin
end;

procedure TStubQueueHost.NoteHandlerFailure;
begin
end;

function TStubQueueHost.ParkOnQueueOp(ASlot: Integer;
  const AOp: TQueueOp): Boolean;
begin
  Result := Accept;
  if not Accept then
    Exit;
  Inc(ParkCount);
  LastOp := AOp;
end;

function TStubQueueHost.RunQueueOpNow(const AOp: TQueueOp; out AStatus: Word;
  out ABody: string): Boolean;
begin
  { THE SYNCHRONOUS PATH IN THE STUB. False says "this host cannot run it" -
    a stub with no store reports that, and the driver then refuses. CanRunNow
    is False by default so every EXISTING test still takes the park path; a
    test that wants the synchronous one sets it. }
  Result := False;
  AStatus := 0;
  ABody := '';
  if not CanRunNow then
    Exit;
  Inc(NowCount);
  LastOp := AOp;
  AStatus := Status;
  ABody := Body;
  Result := True;
end;

function Cmd(const AParts: array of AnsiString): AnsiString;
var
  I: Integer;
begin
  Result := '*' + AnsiString(IntToStr(Length(AParts))) + #13#10;
  for I := 0 to High(AParts) do
    Result := Result + '$' + AnsiString(IntToStr(Length(AParts[I]))) + #13#10 +
      AParts[I] + #13#10;
end;

function TQueueDriverTest.JobBody(AId, AAttempts: Int64;
  const APayload: AnsiString): AnsiString;
begin
  Result := '';
  SetLength(Result, 16 + Length(APayload));
  Move(AId, Result[1], 8);
  Move(AAttempts, Result[9], 8);
  if Length(APayload) > 0 then
    Move(APayload[1], Result[17], Length(APayload));
end;

procedure TQueueDriverTest.SetUp;
var
  Cfg: TQueueDriverConfig;
begin
  Cfg := DefaultQueueDriverConfig;
  FHost := TStubQueueHost.Create;
  FDriver := TQueueDriver.Create(Cfg, FHost, 0);
end;

procedure TQueueDriverTest.TearDown;
begin
  FDriver.Free;
  { NO FHost.Free: the driver holds it through its interface field. }
  FHost := nil;
end;

function TQueueDriverTest.Send(const AData: AnsiString): AnsiString;
var
  S, OutSlice: TSlice;
begin
  if Length(AData) > 0 then
    S := SliceOf(@AData[1], PtrUInt(Length(AData)))
  else
    S := SliceEmpty;
  FDriver.OnData(S);
  OutSlice := FDriver.TakeOutput;
  SetLength(Result, OutSlice.Len);
  if OutSlice.Len > 0 then
    Move(OutSlice.P^, Result[1], OutSlice.Len);
end;

function TQueueDriverTest.ActionOf(const AData: AnsiString): TProtocolAction;
begin
  Result := FDriver.OnData(SliceOf(@AData[1], PtrUInt(Length(AData))));
end;

procedure TQueueDriverTest.PushAndPopRoundTrip;
var
  Wire: AnsiString;
begin
  { PUSH parks, and its outcome is the new id. }
  Wire := Cmd(['PUSH', 'default', 'the-payload']);
  AssertEquals('PUSH parks', Ord(paPark), Ord(ActionOf(Wire)));
  AssertEquals('asking for a push', Ord(qoPush), Ord(FHost.LastOp.Kind));
  AssertEquals('on the named queue', 'default', FHost.LastOp.Queue);
  AssertEquals('with the payload bytes', 'the-payload',
    FHost.LastOp.Payload);
  FHost.Status := QueueOpOk;
  FHost.Body := '7';
  FDriver.OnResume;
  AssertEquals('the id comes back as an integer', ':7'#13#10, Send(''));

  { POP parks, and its outcome is the job: id, attempts, payload. }
  Wire := Cmd(['POP', 'default']);
  AssertEquals('POP parks', Ord(paPark), Ord(ActionOf(Wire)));
  AssertEquals('asking for a pop', Ord(qoPop), Ord(FHost.LastOp.Kind));
  FHost.Status := QueueOpOk;
  FHost.Body := JobBody(7, 1, 'the-payload');
  FDriver.OnResume;
  AssertEquals('the job comes back as an array',
    '*3'#13#10':7'#13#10':1'#13#10'$11'#13#10'the-payload'#13#10, Send(''));
end;

procedure TQueueDriverTest.ABlockingPopParksAndResumesOnEnqueue;
var
  Wire: AnsiString;
begin
  { THE BLOCKING POP: the driver parks the connection and the HOST holds it
    until a job is ready. Nothing is polled. }
  Wire := Cmd(['BPOP', 'default', '5000']);
  AssertEquals('BPOP parks', Ord(paPark), Ord(ActionOf(Wire)));
  AssertEquals('asking for a blocking pop', Ord(qoBlockPop),
    Ord(FHost.LastOp.Kind));
  AssertEquals('with the queue', 'default', FHost.LastOp.Queue);
  AssertEquals('and the timeout', 5000, FHost.LastOp.TimeoutMs);

  { THE JOB ARRIVED: the host answers, and the resume renders it. }
  FHost.Status := QueueOpOk;
  FHost.Body := JobBody(11, 1, 'work');
  FDriver.OnResume;
  AssertEquals('the job is rendered on resume',
    '*3'#13#10':11'#13#10':1'#13#10'$4'#13#10'work'#13#10, Send(''));
end;

procedure TQueueDriverTest.ABlockingPopTimesOut;
var
  Wire: AnsiString;
begin
  Wire := Cmd(['BPOP', 'default', '100']);
  AssertEquals('parks', Ord(paPark), Ord(ActionOf(Wire)));
  { A TIMEOUT IS NOT AN ERROR: the host answers QueueOpEmpty and the client
    reads a nil array - "no job arrived", which is what it asked about. }
  FHost.Status := QueueOpEmpty;
  FHost.Body := '';
  FDriver.OnResume;
  AssertEquals('a timeout renders as nil', '$-1'#13#10, Send(''));
end;

procedure TQueueDriverTest.AckAndNackReportWhetherARowWent;
var
  Wire: AnsiString;
begin
  Wire := Cmd(['ACK', '7']);
  AssertEquals('ACK parks', Ord(paPark), Ord(ActionOf(Wire)));
  AssertEquals('asking for an ack', Ord(qoAck), Ord(FHost.LastOp.Kind));
  AssertEquals('with the id', Int64(7), FHost.LastOp.Id);
  FHost.Status := QueueOpOk;
  FHost.Body := '1';
  FDriver.OnResume;
  AssertEquals('a row went', ':1'#13#10, Send(''));

  Wire := Cmd(['NACK', '7', '500']);
  AssertEquals('NACK parks', Ord(paPark), Ord(ActionOf(Wire)));
  AssertEquals('asking for a nack', Ord(qoNack), Ord(FHost.LastOp.Kind));
  AssertEquals('with the retry time', Int64(500), FHost.LastOp.RetryAtMs);
  FHost.Status := QueueOpOk;
  FHost.Body := '0';
  FDriver.OnResume;
  AssertEquals('no such job', ':0'#13#10, Send(''));

  { A POP ON AN EMPTY QUEUE IS A NIL ARRAY, not an error. }
  Wire := Cmd(['POP', 'default']);
  ActionOf(Wire);
  FHost.Status := QueueOpEmpty;
  FHost.Body := '';
  FDriver.OnResume;
  AssertEquals('an empty pop is nil', '$-1'#13#10, Send(''));
end;

procedure TQueueDriverTest.AFailedPopRendersAsNilNotNull;
var
  Wire: AnsiString;
begin
  { A SHORT BODY IS TREATED AS NOTHING TO POP rather than a malformed array:
    the host may legitimately answer an empty body after a timeout. }
  Wire := Cmd(['POP', 'default']);
  ActionOf(Wire);
  FHost.Status := QueueOpOk;
  FHost.Body := '';
  FDriver.OnResume;
  AssertEquals('an empty body renders as nil', '$-1'#13#10, Send(''));
end;

procedure TQueueDriverTest.QueueFullIsAnErrorNotASilentDrop;
var
  Wire: AnsiString;
  Got: AnsiString;
begin
  Wire := Cmd(['PUSH', 'default', 'x']);
  ActionOf(Wire);
  { THE BOUND REFUSES: MaxPending is full, and the client must learn that
    rather than believe its job was queued. }
  FHost.Status := QueueOpFull;
  FHost.Body := '';
  FDriver.OnResume;
  Got := Send('');
  AssertTrue('an error: ' + Got, Pos('-ERR', Got) = 1);
  AssertTrue('saying the queue is full', Pos('full', Got) > 0);
end;

procedure TQueueDriverTest.QlenReportsTheCount;
var
  Wire: AnsiString;
begin
  Wire := Cmd(['QLEN', 'default']);
  AssertEquals('QLEN parks', Ord(paPark), Ord(ActionOf(Wire)));
  AssertEquals('asking for a count', Ord(qoCount), Ord(FHost.LastOp.Kind));
  FHost.Status := QueueOpOk;
  FHost.Body := '42';
  FDriver.OnResume;
  AssertEquals('the count', ':42'#13#10, Send(''));
end;

procedure TQueueDriverTest.AnUnknownVerbIsAnErrorAndTheConnectionStaysOpen;
var
  Got: AnsiString;
begin
  Got := Send(Cmd(['NONSENSE']));
  AssertTrue('an error: ' + Got, Pos('-ERR', Got) = 1);
  AssertTrue('naming the verb', Pos('unknown command', Got) > 0);
  { AND THE CONNECTION IS STILL USABLE: a bad verb is not a close, and the next
    command - which parks - still works and answers on its resume. }
  AssertEquals('the next command parks',
    Ord(paPark), Ord(ActionOf(Cmd(['QLEN', 'q']))));
  FHost.Status := QueueOpOk;
  FHost.Body := '0';
  FDriver.OnResume;
  AssertEquals('and answers', ':0'#13#10, Send(''));
end;

procedure TQueueDriverTest.ADeadLetteredNackAnswersTwo;
var
  Wire: AnsiString;
begin
  Wire := Cmd(['NACK', '7']);
  ActionOf(Wire);
  { THE THIRD FAILURE DEAD-LETTERS THE JOB: the client is told, so it can stop
    retrying a poison job it would otherwise loop on forever. }
  FHost.Status := QueueOpDead;
  FHost.Body := '';
  FDriver.OnResume;
  AssertEquals('dead-lettered answers 2', ':2'#13#10, Send(''));
end;

initialization
  RegisterTest(TQueueDriverTest);

end.
