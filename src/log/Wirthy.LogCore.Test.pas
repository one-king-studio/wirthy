unit Wirthy.LogCore.Test;
{ Tests for LogCore - the pure logging library (docs/features/Logging/).

  NO CONTAINER, NO REACTOR, NO SOCKET. That is the point of the split: the
  mechanism is exercised as a unit test, and only the facade test needs a booted
  container.

  The load-bearing tests here are the LEVEL GATE ones. Filtering happening once,
  in the dispatcher, before any sink is called, is what makes a rejected log call
  free - and a regression that moves filtering into the sinks would be invisible
  in production while quietly costing every request. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.LogCore;

type
  { Counts Write calls, so a test can assert what did NOT happen. Asserts on
    absence of work, which is the only way to prove a fire-and-forget path. }
  TSpySink = class(TInterfacedObject, ILogSink)
  public
    Writes: Integer;
    Flushes: Integer;
    Min: TLogLevel;
    constructor Create(AMinLevel: TLogLevel = llTrace);
    function MinLevel: TLogLevel;
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
  end;

  { Records what it was given, and appends a marker to a SHARED trace so a test
    can prove both the content and the order across several sinks. }
  TRecordingSink = class(TInterfacedObject, ILogSink)
  public
    Name: string;
    Trace: TStringList;      { not owned }
    Messages: TStringList;   { owned; copies, never retains a record }
    LevelsSeen: array of TLogLevel;
    Raises: Boolean;
    constructor Create(const AName: string; ATrace: TStringList);
    destructor Destroy; override;
    function MinLevel: TLogLevel;
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
  end;

  TLogCoreTest = class(TTestCase)
  published
    procedure ParseLogLevelAcceptsEveryName;
    procedure ParseLogLevelIsCaseInsensitive;
    procedure ParseLogLevelRejectsUnknown;
    procedure LogLevelNameRoundTrips;
    procedure OffAdmitsNothing;
    procedure EnabledRespectsTheLevel;
    procedure EnabledIsAllocationFree;
    procedure RecordDefaultsAreEmpty;
    procedure RecordFieldsAreIndependentlyAssignable;
    { Phase 3: filter once, then deliver. }
    procedure RejectedLevelCallsNoSink;
    procedure SinksReceiveInOrderOfRegistration;
    procedure SinkMinLevelAlsoFilters;
    procedure RaisingSinkDoesNotPropagate;
    procedure SealMakesAddRaise;
    procedure SealIsIdempotent;
    procedure CustomSinkNeedsNoChangeToLogCore;
    { Phase 3b: the fire-and-forget contract. These assert the ABSENCE of work,
      which is what protects the reactor. }
    procedure AsyncEmitCallsNoSink;
    procedure DrainDeliversInPublicationOrder;
    procedure DrainRespectsMaxPerDrain;
    procedure OverflowDropsOldestAndCounts;
    procedure EnqueuedTextSurvivesCallerBufferReuse;
    procedure FlushDrainsWhatIsQueued;
    procedure SyncDeliversInline;
    procedure AsyncAndSyncAgreeOnWhatIsDelivered;
    { Phase 4: the sinks, and the properties that make them safe. }
    procedure NullSinkSwallows;
    procedure CaptureSinkCopies;
    procedure CaptureSinkClearEmpties;
    procedure CrLfInMessageCannotForgeASecondLine;
    procedure CrLfInFieldValueCannotForgeASecondLine;
    procedure FormatLineIsFixedWidthAndStable;
    procedure TooManyFieldsDroppedNotOverflowed;
    procedure FileSinkAppendsAndReopenKeepsContent;
    procedure FileSinkEmptyPathRaisesAtCreate;
    procedure AsyncEmitOpensNoFile;
  end;

implementation

constructor TSpySink.Create(AMinLevel: TLogLevel);
begin
  inherited Create;
  Min := AMinLevel;
  Writes := 0;
end;

function TSpySink.MinLevel: TLogLevel;
begin
  Result := Min;
end;

procedure TSpySink.Write(const ARecord: TLogRecord);
begin
  Inc(Writes);
end;

procedure TSpySink.Flush;
begin
  Inc(Flushes);
end;

constructor TRecordingSink.Create(const AName: string; ATrace: TStringList);
begin
  inherited Create;
  Name := AName;
  Trace := ATrace;
  Messages := TStringList.Create;
  Raises := False;
end;

destructor TRecordingSink.Destroy;
begin
  Messages.Free;
  inherited;
end;

function TRecordingSink.MinLevel: TLogLevel;
begin
  Result := llTrace;
end;

procedure TRecordingSink.Write(const ARecord: TLogRecord);
begin
  { COPIES the message. A sink that stored the record's string would be storing
    a reference to a record the dispatcher may already have recycled - the exact
    mistake the capture sink's own spec warns about. }
  Messages.Add(ARecord.Message);
  SetLength(LevelsSeen, Length(LevelsSeen) + 1);
  LevelsSeen[High(LevelsSeen)] := ARecord.Level;
  if Trace <> nil then
    Trace.Add(Name);
  if Raises then
    raise Exception.Create('sink ' + Name + ' failed on purpose');
end;

procedure TRecordingSink.Flush;
begin
end;

procedure TLogCoreTest.ParseLogLevelAcceptsEveryName;
var
  L: TLogLevel;
begin
  AssertTrue('trace', ParseLogLevel('trace', L));  Assert(L = llTrace,  'trace');
  AssertTrue('debug', ParseLogLevel('debug', L));  Assert(L = llDebug,  'debug');
  AssertTrue('info',  ParseLogLevel('info',  L));  Assert(L = llInfo,   'info');
  AssertTrue('warn',  ParseLogLevel('warn',  L));  Assert(L = llWarn,   'warn');
  AssertTrue('error', ParseLogLevel('error', L));  Assert(L = llError,  'error');
  AssertTrue('fatal', ParseLogLevel('fatal', L));  Assert(L = llFatal,  'fatal');
  AssertTrue('off',   ParseLogLevel('off',   L));  Assert(L = llOff,    'off');
end;

procedure TLogCoreTest.ParseLogLevelIsCaseInsensitive;
var
  L: TLogLevel;
begin
  { An operator typing --log-level WARN in a systemd unit should not be told
    their configuration is invalid. }
  AssertTrue('upper', ParseLogLevel('WARN', L));  Assert(L = llWarn, 'WARN');
  AssertTrue('mixed', ParseLogLevel('Warn', L));  Assert(L = llWarn, 'Warn');
end;

procedure TLogCoreTest.ParseLogLevelRejectsUnknown;
var
  L: TLogLevel;
begin
  { A typo must raise at boot, not silently default. A logger that ignores
    --log-level wran is worse than one that refuses to start. }
  AssertFalse('typo rejected', ParseLogLevel('wran', L));
  AssertFalse('empty rejected', ParseLogLevel('', L));
  AssertFalse('numeric rejected', ParseLogLevel('3', L));
end;

procedure TLogCoreTest.LogLevelNameRoundTrips;
var
  Level: TLogLevel;
  L: TLogLevel;
begin
  { Round-trip, not just "returns something": a name that does not parse back is
    a name an operator cannot use in their config. }
  Level := llTrace;
  while True do
  begin
    AssertTrue('parses back: ' + LogLevelName(Level),
      ParseLogLevel(LogLevelName(Level), L));
    Assert(L = Level, 'round trip for ' + LogLevelName(Level));
    { Break BEFORE Succ: a high(llOff) loop increment runs past the enum and
      raises a range check error under -Cr, which is how this test first
      failed. }
    if Level = llOff then
      Break;
    Level := Succ(Level);
  end;
end;

procedure TLogCoreTest.OffAdmitsNothing;
var
  D: TLogDispatcher;
  Level: TLogLevel;
begin
  { llOff is a configuration sentinel, not a level a record may carry. It must
    be the GREATEST value so a plain comparison switches everything off. }
  Assert(Ord(llOff) > Ord(llFatal), 'llOff must sort above every real level');
  D := TLogDispatcher.Create(lmSync);
  try
    D.Level := llOff;
    Level := llTrace;
    while Level < llOff do
    begin
      AssertFalse('llOff admits nothing: ' + LogLevelName(Level),
        D.Enabled(Level));
      Level := Succ(Level);
    end;
    { And llOff itself must not be emittable either. }
    AssertFalse('llOff admits llOff', D.Enabled(llOff));
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.EnabledRespectsTheLevel;
var
  D: TLogDispatcher;
begin
  D := TLogDispatcher.Create(lmSync);
  try
    D.Level := llInfo;
    AssertFalse('debug below info', D.Enabled(llDebug));
    AssertFalse('trace below info', D.Enabled(llTrace));
    AssertTrue('info admitted', D.Enabled(llInfo));
    AssertTrue('warn above info', D.Enabled(llWarn));
    AssertTrue('fatal above info', D.Enabled(llFatal));
    AssertFalse('llOff never admitted', D.Enabled(llOff));
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.EnabledIsAllocationFree;
const
  Iterations = 1000000;
var
  D: TLogDispatcher;
  I: Integer;
  Before, After: THeapStatus;
  Grew: PtrInt;
begin
  { Asserted by MEASUREMENT, not by inspection. A million rejected calls must
    leave the heap exactly where it was. THeapStatus.TotalAllocated is the
    runtime's own counter, so this catches a string built, an exception raised,
    or a record boxed anywhere on the rejected path. }
  D := TLogDispatcher.Create(lmSync);
  try
    D.Level := llInfo;
    Before := GetHeapStatus;
    for I := 1 to Iterations do
      if D.Enabled(llDebug) then
        Fail('debug must not be enabled at info');
    After := GetHeapStatus;
    Grew := After.TotalAllocated - Before.TotalAllocated;
    AssertEquals('a rejected Enabled call must not allocate', 0, Grew);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.RecordDefaultsAreEmpty;
var
  R: TLogRecord;
begin
  { A zeroed record must be safe: no fields, level llTrace, empty message. The
    dispatcher and the sinks rely on FieldCount bounding the array. }
  R := Default(TLogRecord);
  AssertEquals('no fields by default', 0, R.FieldCount);
  AssertEquals('empty message by default', '', R.Message);
end;

procedure TLogCoreTest.RecordFieldsAreIndependentlyAssignable;
var
  R: TLogRecord;
begin
  { The record OWNS its text (see the async requirement: the queue must be able
    to hold a copy). Assigning the fields must not alias. }
  R := Default(TLogRecord);
  R.Message := 'order created';
  R.FieldCount := 2;
  R.Fields[0].Key := 'id';
  R.Fields[0].Value := '42';
  R.Fields[1].Key := 'total';
  R.Fields[1].Value := '9.99';
  AssertEquals('message', 'order created', R.Message);
  AssertEquals('field 0 key', 'id', R.Fields[0].Key);
  AssertEquals('field 1 value', '9.99', R.Fields[1].Value);
end;

procedure TLogCoreTest.RejectedLevelCallsNoSink;
var
  D: TLogDispatcher;
  Spy: TSpySink;
begin
  { THE test that fails if filtering ever drifts into the sinks. A rejected
    record must cost no sink call at all - the whole reason filtering lives in
    the dispatcher is so the fast path is free. }
  D := TLogDispatcher.Create(lmSync);
  Spy := TSpySink.Create;
  try
    D.Level := llInfo;
    D.Add(Spy);
    D.Seal;
    D.Emit(MakeLogRecord(llDebug, 'too quiet', []));
    AssertEquals('no sink call for a rejected level', 0, Spy.Writes);
    AssertEquals('and it is counted as filtered', 1, Int64(D.Stats.Filtered));
    D.Emit(MakeLogRecord(llInfo, 'admitted', []));
    AssertEquals('an admitted level does reach it', 1, Spy.Writes);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.SinksReceiveInOrderOfRegistration;
var
  D: TLogDispatcher;
  Trace: TStringList;
  A, B: TRecordingSink;
begin
  Trace := TStringList.Create;
  D := TLogDispatcher.Create(lmSync);
  try
    A := TRecordingSink.Create('a', Trace);
    B := TRecordingSink.Create('b', Trace);
    D.Level := llInfo;
    D.Add(A);
    D.Add(B);
    D.Seal;
    D.Emit(MakeLogRecord(llInfo, 'both', []));
    AssertEquals('two sinks, registered order', 'a' + LineEnding + 'b',
      Trim(Trace.Text));
  finally
    D.Free;
    Trace.Free;
  end;
end;

procedure TLogCoreTest.SinkMinLevelAlsoFilters;
var
  D: TLogDispatcher;
  Spy: TSpySink;
begin
  { A sink may legitimately want only errors even when the dispatcher is louder.
    Its MinLevel is a SECOND gate, not the primary one. }
  D := TLogDispatcher.Create(lmSync);
  Spy := TSpySink.Create(llError);
  try
    D.Level := llTrace;
    D.Add(Spy);
    D.Seal;
    D.Emit(MakeLogRecord(llInfo, 'below the sink', []));
    AssertEquals('the sink rejects what is below its own level', 0, Spy.Writes);
    D.Emit(MakeLogRecord(llError, 'at the sink level', []));
    AssertEquals('at its level it receives', 1, Spy.Writes);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.RaisingSinkDoesNotPropagate;
var
  D: TLogDispatcher;
  Trace: TStringList;
  Bad, Good: TRecordingSink;
begin
  { One misbehaving sink must not stop the others, and must never reach the
    reactor. If this ever propagates, a logging bug becomes a serve outage. }
  Trace := TStringList.Create;
  D := TLogDispatcher.Create(lmSync);
  try
    Bad := TRecordingSink.Create('bad', Trace);
    Bad.Raises := True;
    Good := TRecordingSink.Create('good', Trace);
    D.Level := llInfo;
    D.Add(Bad);
    D.Add(Good);
    D.Seal;
    D.Emit(MakeLogRecord(llInfo, 'survives a bad sink', []));
    AssertEquals('the good sink still received it', 1, Good.Messages.Count);
    AssertEquals('the good sink got the right text', 'survives a bad sink',
      Good.Messages[0]);
    AssertEquals('the failure is counted, not swallowed', 1,
      Int64(D.Stats.SinkFailures));
  finally
    D.Free;
    Trace.Free;
  end;
end;

procedure TLogCoreTest.SealMakesAddRaise;
var
  D: TLogDispatcher;
  { Held as an INTERFACE, not a class reference. A TInterfacedObject created as
    `Spy: TSpySink` has refcount 0 and is freed only when something takes an
    interface to it - and here Add raises BEFORE doing so, so nothing would ever
    own it. That is a 56-byte leak the heaptrc gate caught. }
  Sink: ILogSink;
  Raised: Boolean;
begin
  D := TLogDispatcher.Create(lmSync);
  Sink := TSpySink.Create;
  try
    D.Seal;
    Raised := False;
    try
      D.Add(Sink);
    except
      on E: ELogSealed do
        Raised := True;
    end;
    AssertTrue('Add after Seal must raise ELogSealed', Raised);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.SealIsIdempotent;
var
  D: TLogDispatcher;
begin
  D := TLogDispatcher.Create(lmSync);
  try
    D.Seal;
    D.Seal;
    D.Seal;
    AssertTrue('sealing repeatedly is fine', D.Sealed);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.CustomSinkNeedsNoChangeToLogCore;
var
  D: TLogDispatcher;
  Trace: TStringList;
  Custom: TRecordingSink;
begin
  { The extensibility criterion AS A TEST: a sink defined entirely in this test
    unit receives records with no registration, no enum and no change to the
    library. If adding a destination ever requires editing LogCore, this is the
    test that explains why that was a mistake. }
  Trace := TStringList.Create;
  D := TLogDispatcher.Create(lmSync);
  try
    Custom := TRecordingSink.Create('custom', Trace);
    D.Level := llTrace;
    D.Add(Custom);
    D.Seal;
    D.Emit(MakeLogRecord(llTrace, 'from a third-party sink', []));
    AssertEquals('a user-written sink received the record', 1,
      Custom.Messages.Count);
    AssertEquals('trace level is carried', Ord(llTrace),
      Ord(Custom.LevelsSeen[0]));
  finally
    D.Free;
    Trace.Free;
  end;
end;

procedure TLogCoreTest.AsyncEmitCallsNoSink;
var
  D: TLogDispatcher;
  Spy: TSpySink;
begin
  { THE LOAD-BEARING TEST OF THE FEATURE.

    In lmAsync, Emit must not touch a sink. That is what makes a log call safe
    on the reactor thread: docs/research/blocking-io.md measured that one
    blocking call there stalls unrelated requests. If this test ever fails, the
    reactor has a blocking call on its hot path. }
  D := TLogDispatcher.Create(lmAsync, 16);
  Spy := TSpySink.Create;
  try
    D.Level := llInfo;
    D.Add(Spy);
    D.Seal;

    D.Emit(MakeLogRecord(llInfo, 'fire and forget', []));
    AssertEquals('Emit must NOT reach a sink', 0, Spy.Writes);
    AssertEquals('the record is queued instead', 1, D.Stats.Pending);

    D.Drain;
    AssertEquals('Drain is what reaches the sink', 1, Spy.Writes);
    AssertEquals('and the queue is now empty', 0, D.Stats.Pending);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.DrainDeliversInPublicationOrder;
var
  D: TLogDispatcher;
  Trace: TStringList;
  S: TRecordingSink;
begin
  Trace := TStringList.Create;
  D := TLogDispatcher.Create(lmAsync, 8);
  try
    S := TRecordingSink.Create('order', Trace);
    D.Level := llTrace;
    D.Add(S);
    D.Seal;
    D.Emit(MakeLogRecord(llInfo, 'first', []));
    D.Emit(MakeLogRecord(llInfo, 'second', []));
    D.Emit(MakeLogRecord(llInfo, 'third', []));
    D.Drain;
    AssertEquals('three delivered', 3, S.Messages.Count);
    AssertEquals('first', 'first', S.Messages[0]);
    AssertEquals('second', 'second', S.Messages[1]);
    AssertEquals('third', 'third', S.Messages[2]);
  finally
    D.Free;
    Trace.Free;
  end;
end;

procedure TLogCoreTest.DrainRespectsMaxPerDrain;
var
  D: TLogDispatcher;
  Spy: TSpySink;
  I, Delivered: Integer;
begin
  { Bounded draining is what keeps one reactor turn from growing with log
    volume - the same stall, in a different shape. }
  D := TLogDispatcher.Create(lmAsync, 64);
  Spy := TSpySink.Create;
  try
    D.Level := llInfo;
    D.Add(Spy);
    D.Seal;
    for I := 1 to 25 do
      D.Emit(MakeLogRecord(llInfo, 'm', []));
    Delivered := D.Drain(10);
    AssertEquals('only the cap is delivered', 10, Delivered);
    AssertEquals('the cap is enforced at the sink too', 10, Spy.Writes);
    AssertEquals('the rest waits', 15, D.Stats.Pending);
    Delivered := D.Drain(100);
    AssertEquals('a second pass catches up', 15, Delivered);
    AssertEquals('nothing left', 0, D.Stats.Pending);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.OverflowDropsOldestAndCounts;
var
  D: TLogDispatcher;
  Trace: TStringList;
  S: TRecordingSink;
  I: Integer;
begin
  { Fire-and-forget without a bound just relocates the failure to the OOM
    killer. Drop-oldest keeps the recent window and REPORTS the loss, so a
    missing line is distinguishable from a line that never existed. }
  Trace := TStringList.Create;
  D := TLogDispatcher.Create(lmAsync, 4);
  try
    S := TRecordingSink.Create('overflow', Trace);
    D.Level := llTrace;
    D.Add(S);
    D.Seal;
    for I := 0 to 9 do
      D.Emit(MakeLogRecord(llInfo, 'm' + IntToStr(I), []));
    AssertEquals('six were dropped', 6, Int64(D.Stats.Dropped));
    AssertEquals('four are queued', 4, D.Stats.Pending);
    D.Drain;
    AssertEquals('four delivered', 4, S.Messages.Count);
    { Drop-OLDEST, so the survivors are the most recent four. }
    AssertEquals('oldest evicted', 'm6', S.Messages[0]);
    AssertEquals('newest kept', 'm9', S.Messages[3]);
  finally
    D.Free;
    Trace.Free;
  end;
end;

procedure TLogCoreTest.EnqueuedTextSurvivesCallerBufferReuse;
var
  D: TLogDispatcher;
  Trace: TStringList;
  S: TRecordingSink;
  Msg: string;
  R: TLogRecord;
begin
  { Proves the COPY. In lmAsync the record must own its text; a slice into the
    caller's stack would dangle the moment Emit returned, and the sink would
    later read whatever happened to be there. }
  Trace := TStringList.Create;
  D := TLogDispatcher.Create(lmAsync, 8);
  try
    S := TRecordingSink.Create('copy', Trace);
    D.Level := llTrace;
    D.Add(S);
    D.Seal;
    Msg := 'original text';
    R := MakeLogRecord(llInfo, Msg, []);
    D.Emit(R);
    { Overwrite the caller's buffer AFTER the emit. }
    Msg := 'REPLACED AFTER EMIT';
    R.Message := 'REPLACED VIA RECORD';
    D.Drain;
    AssertEquals('the queued text is the original', 'original text',
      S.Messages[0]);
  finally
    D.Free;
    Trace.Free;
  end;
end;

procedure TLogCoreTest.FlushDrainsWhatIsQueued;
var
  D: TLogDispatcher;
  Spy: TSpySink;
begin
  { Accepted records must not be lost at shutdown just because they were still
    queued. Flush drains before flushing sinks. }
  D := TLogDispatcher.Create(lmAsync, 16);
  Spy := TSpySink.Create;
  try
    D.Level := llInfo;
    D.Add(Spy);
    D.Seal;
    D.Emit(MakeLogRecord(llInfo, 'queued at shutdown', []));
    AssertEquals('still queued', 0, Spy.Writes);
    D.Flush;
    AssertEquals('Flush delivers it', 1, Spy.Writes);
    AssertEquals('and flushes the sink', 1, Spy.Flushes);
    AssertEquals('nothing left pending', 0, D.Stats.Pending);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.SyncDeliversInline;
var
  D: TLogDispatcher;
  Spy: TSpySink;
begin
  { lmSync must actually be synchronous - otherwise a test-only path is
    untested by default and quietly rots. }
  D := TLogDispatcher.Create(lmSync);
  Spy := TSpySink.Create;
  try
    D.Level := llInfo;
    D.Add(Spy);
    D.Seal;
    D.Emit(MakeLogRecord(llInfo, 'inline', []));
    AssertEquals('delivered without a Drain', 1, Spy.Writes);
    AssertEquals('lmSync has no queue', 0, D.Stats.Pending);
    AssertEquals('drain is a no-op in lmSync', 0, D.Drain);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.AsyncAndSyncAgreeOnWhatIsDelivered;
var
  AsyncD, SyncD: TLogDispatcher;
  TraceA, TraceS: TStringList;
  SA, SS: TRecordingSink;
begin
  { The two modes must differ only in WHEN, never in WHAT. A divergence here
    would mean a bug reproduces in production and not in tests, or vice versa. }
  TraceA := TStringList.Create;
  TraceS := TStringList.Create;
  AsyncD := TLogDispatcher.Create(lmAsync, 16);
  SyncD := TLogDispatcher.Create(lmSync);
  try
    SA := TRecordingSink.Create('a', TraceA);
    SS := TRecordingSink.Create('s', TraceS);
    AsyncD.Level := llTrace;
    SyncD.Level := llTrace;
    AsyncD.Add(SA);
    AsyncD.Seal;
    SyncD.Add(SS);
    SyncD.Seal;

    AsyncD.Emit(MakeLogRecord(llInfo, 'one', []));
    AsyncD.Emit(MakeLogRecord(llWarn, 'two', []));
    SyncD.Emit(MakeLogRecord(llInfo, 'one', []));
    SyncD.Emit(MakeLogRecord(llWarn, 'two', []));
    AsyncD.Drain;

    AssertEquals('same messages', SS.Messages.Text, SA.Messages.Text);
    AssertEquals('same levels', Ord(SS.LevelsSeen[1]),
      Ord(SA.LevelsSeen[1]));
  finally
    AsyncD.Free;
    SyncD.Free;
    TraceA.Free;
    TraceS.Free;
  end;
end;

procedure TLogCoreTest.NullSinkSwallows;
var
  D: TLogDispatcher;
  Sink: ILogSink;
begin
  { A deliberate silence: usable as a configuration, and as the baseline that
    proves a test asserting "nothing was written" is not vacuous. }
  D := TLogDispatcher.Create(lmSync);
  Sink := TNullLogSink.Create;
  try
    D.Level := llTrace;
    D.Add(Sink);
    D.Seal;
    D.Emit(MakeLogRecord(llFatal, 'goes nowhere', []));
    AssertEquals('delivered to the sink', 1, Int64(D.Stats.Emitted));
    Sink.Flush;
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.CaptureSinkCopies;
var
  D: TLogDispatcher;
  Sink: TCaptureLogSink;
  R: TLogRecord;
begin
  { "Did it log?" as an assertion rather than a grep. And the sink must COPY:
    storing a reference into the record would later read recycled memory. }
  D := TLogDispatcher.Create(lmSync);
  Sink := TCaptureLogSink.Create;
  try
    D.Level := llTrace;
    D.Add(Sink);
    D.Seal;
    R := MakeLogRecord(llWarn, 'captured', []);
    D.Emit(R);
    { Mutate the record AFTER delivery; the captured line must not change. }
    R.Message := 'MUTATED';
    AssertEquals('one line captured', 1, Sink.Count);
    AssertTrue('the captured line kept the original text',
      Pos('captured', Sink.Lines[0]) > 0);
    AssertTrue('and did not pick up the mutation', Pos('MUTATED', Sink.Lines[0]) = 0);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.CaptureSinkClearEmpties;
var
  Sink: TCaptureLogSink;
begin
  Sink := TCaptureLogSink.Create;
  try
    Sink.Write(MakeLogRecord(llInfo, 'one', []));
    Sink.Write(MakeLogRecord(llInfo, 'two', []));
    AssertEquals('two lines', 2, Sink.Count);
    Sink.Clear;
    AssertEquals('cleared', 0, Sink.Count);
  finally
    Sink.Free;
  end;
end;

procedure TLogCoreTest.CrLfInMessageCannotForgeASecondLine;
var
  Line: string;
  R: TLogRecord;
begin
  { LOG INJECTION. A message built from a header or a URL is attacker-influenced
    in the normal case, not the exotic one. If a newline survives, the attacker
    writes their own log lines - which is how a fake "INFO login ok" gets planted
    next to a real one. }
  R := MakeLogRecord(llInfo, 'evil' + #10 + '2026-01-01T00:00:00.000Z INFO forged', []);
  Line := FormatLogLine(R);
  AssertEquals('no LF survives', 0, Pos(#10, Line));
  AssertEquals('no CR survives', 0, Pos(#13, Line));
  AssertTrue('the break is escaped, not dropped', Pos('\n', Line) > 0);
end;

procedure TLogCoreTest.CrLfInFieldValueCannotForgeASecondLine;
var
  Line: string;
  R: TLogRecord;
begin
  { The field VALUE is the more likely injection point than the message: it is
    where a user-supplied string usually lands. }
  R := MakeLogRecord(llInfo, 'login', [LogField('user', 'bob' + #13 + #10 + 'INFO forged')]);
  Line := FormatLogLine(R);
  AssertEquals('no LF in the field half', 0, Pos(#10, Line));
  AssertEquals('no CR in the field half', 0, Pos(#13, Line));
  AssertTrue('the field is present', Pos('user=', Line) > 0);
end;

procedure TLogCoreTest.FormatLineIsFixedWidthAndStable;
var
  Time: string;
  R: TLogRecord;
  A, B: string;
begin
  { Fixed width so lines sort lexicographically and the message column does not
    shift when a level appears that is a different length. }
  Time := FormatLogTime(Int64(1797285452123));
  AssertEquals('ISO-8601 with millis and Z', 24, Length(Time));
  AssertEquals('ends with Z', 'Z', Time[24]);
  AssertEquals('T separates date and time', 'T', Time[11]);

  A := FormatLogLine(MakeLogRecord(llInfo, 'x', []));
  B := FormatLogLine(MakeLogRecord(llError, 'x', []));
  { `info ` and `error` are both padded to 5, so the message begins at the same
    offset in both. }
  AssertEquals('level column is fixed width', Pos('x', A), Pos('x', B));
  R := MakeLogRecord(llInfo, 'x', []);
  AssertEquals('a 4-char level is padded to 5', 'info ',
    Copy(FormatLogLine(R), 26, 5));
end;

procedure TLogCoreTest.TooManyFieldsDroppedNotOverflowed;
var
  D: TLogDispatcher;
  Sink: TCaptureLogSink;
  Fields: array of TLogField;
  I: Integer;
  R: TLogRecord;
begin
  { Writing past LogMaxFields would corrupt adjacent memory. The array is fixed
    size, so the count must be clamped - and it is clamped silently, by design:
    a log line is not a place to raise. }
  SetLength(Fields, LogMaxFields + 5);
  for I := 0 to High(Fields) do
    Fields[I] := LogField('k' + IntToStr(I), 'v' + IntToStr(I));

  R := MakeLogRecord(llInfo, 'many', Fields);
  AssertEquals('clamped to the array size', LogMaxFields, R.FieldCount);

  D := TLogDispatcher.Create(lmSync);
  Sink := TCaptureLogSink.Create;
  try
    D.Level := llTrace;
    D.Add(Sink);
    D.Seal;
    D.Emit(R);
    AssertEquals('one line', 1, Sink.Count);
    AssertTrue('the last admitted field is present',
      Pos('k' + IntToStr(LogMaxFields - 1) + '=', Sink.Lines[0]) > 0);
    AssertTrue('the first dropped field is ABSENT',
      Pos('k' + IntToStr(LogMaxFields) + '=', Sink.Lines[0]) = 0);
  finally
    D.Free;
  end;
end;

procedure TLogCoreTest.FileSinkAppendsAndReopenKeepsContent;
var
  Path: string;
  S1, S2: TFileLogSink;
  L: TStringList;
begin
  { A log that truncates on every restart destroys the evidence an operator
    needs most - the previous run, from a crash loop. }
  Path := 'build/logtest-sink.log';
  if FileExists(Path) then
    DeleteFile(Path);
  S1 := TFileLogSink.Create(Path);
  try
    S1.Write(MakeLogRecord(llInfo, 'first run', []));
  finally
    S1.Free;
  end;
  S2 := TFileLogSink.Create(Path);
  try
    S2.Write(MakeLogRecord(llInfo, 'second run', []));
  finally
    S2.Free;
  end;
  L := TStringList.Create;
  try
    L.LoadFromFile(Path);
    AssertEquals('two lines survived a reopen', 2, L.Count);
    AssertTrue('first run kept', Pos('first run', L[0]) > 0);
    AssertTrue('second run appended', Pos('second run', L[1]) > 0);
  finally
    L.Free;
    DeleteFile(Path);
  end;
end;

procedure TLogCoreTest.FileSinkEmptyPathRaisesAtCreate;
var
  Raised: Boolean;
begin
  { A bad --log-file must fail the BOOT, not the first log line. An operator who
    mistyped the path should learn immediately, not when something goes wrong
    hours later and the diagnostic is also missing. }
  Raised := False;
  try
    TFileLogSink.Create('');
  except
    on E: ELogError do
      Raised := True;
  end;
  AssertTrue('an empty path raises ELogError', Raised);
end;

procedure TLogCoreTest.AsyncEmitOpensNoFile;
var
  D: TLogDispatcher;
  Path: string;
  Sink: ILogSink;
  L: TStringList;
  FileSink: TFileLogSink;
begin
  { The same property as AsyncEmitCallsNoSink, proven at the FILESYSTEM rather
    than through a spy: after Emit the file is still empty, and only Drain puts
    bytes in it. A spy could be fooled by a future sink that writes from
    somewhere else; a file cannot. }
  Path := 'build/logtest-noemit.log';
  if FileExists(Path) then
    DeleteFile(Path);
  FileSink := TFileLogSink.Create(Path);
  Sink := FileSink;
  D := TLogDispatcher.Create(lmAsync, 16);
  try
    D.Level := llTrace;
    D.Add(Sink);
    D.Seal;
    D.Emit(MakeLogRecord(llInfo, 'not written yet', []));

    L := TStringList.Create;
    try
      L.LoadFromFile(Path);
      AssertEquals('Emit must not have written to the file', 0, L.Count);
    finally
      L.Free;
    end;

    D.Drain;

    L := TStringList.Create;
    try
      L.LoadFromFile(Path);
      AssertEquals('Drain is what writes it', 1, L.Count);
    finally
      L.Free;
    end;
  finally
    D.Free;                     { frees the sink through the interface }
    if FileExists(Path) then
      DeleteFile(Path);
  end;
end;

initialization
  RegisterTest(TLogCoreTest);

end.
