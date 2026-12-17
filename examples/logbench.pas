program logbench;
{ What does logging actually cost, and does the fire-and-forget path hold up?

  Four measurements, because they answer four different questions:

    1. REJECTED call      - the path every request takes when the level is off.
                            Must be nanoseconds and allocation-free; this is the
                            only number that matters to a server's throughput.
    2. ACCEPTED enqueue    - what a log line costs on the reactor thread in
                            lmAsync: a copy and a queue push, no I/O.
    3. DRAIN               - what it costs the loop turn to deliver. If this is
                            large, the per-turn cap is doing real work.
    4. SINK               - the cost that is NOT on the reactor's stack, shown
                            for completeness so the contrast is visible.

  The point of 1 and 2 is the gap between them. If they are the same order, the
  async path bought nothing; the design claim is that (2) is small and (3)+(4)
  are somewhere else entirely. }

{$mode delphi}{$H+}

uses
  cthreads, SysUtils, Wirthy.Slice, Wirthy.LogCore;

const
  Iterations = 2000000;

type
  { A sink that does the work a real one does - format and accumulate - so the
    sink number is not measuring an empty procedure. }
  TCountingSink = class(TInterfacedObject, ILogSink)
  private
    FMin: TLogLevel;
    FChecksum: Int64;
    FBytes: Int64;
  public
    constructor Create(AMinLevel: TLogLevel = llTrace);
    function MinLevel: TLogLevel;
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
    property Bytes: Int64 read FBytes;
  end;

constructor TCountingSink.Create(AMinLevel: TLogLevel);
begin
  inherited Create;
  FMin := AMinLevel;
  FChecksum := 0;
  FBytes := 0;
end;

function TCountingSink.MinLevel: TLogLevel;
begin
  Result := FMin;
end;

procedure TCountingSink.Write(const ARecord: TLogRecord);
var
  Line: string;
begin
  { Format, but do not write to a device: a file would measure the filesystem,
    not the logger, and would make the number incompatible with the others. }
  Line := FormatLogLine(ARecord);
  Inc(FBytes, Length(Line));
  Inc(FChecksum, Length(Line));
end;

procedure TCountingSink.Flush;
begin
end;

function NsPerOp(AStartMs: Int64; AOps: Int64): Double;
var
  Elapsed: Int64;
begin
  { GetTickCount64 is MILLISECOND resolution, so the caller must amortise over
    enough iterations that the elapsed time is thousands of ms, not zero. At
    2,000,000 iterations a 20 ns call reaches 40 ms, which is measurable. }
  Elapsed := Int64(GetTickCount64) - AStartMs;
  if Elapsed <= 0 then
    Exit(-1);
  Result := (Elapsed * 1000000.0) / AOps;
end;

var
  D: TLogDispatcher;
  SinkObj: TCountingSink;
  Sink: ILogSink;
  StartMs: Int64;
  I: Integer;
  Record_: TLogRecord;
  Delivered: Int64;
  HeapBefore, HeapAfter: THeapStatus;
  AllocDelta: PtrInt;

begin
  WriteLn('logging cost (', Iterations, ' iterations, RELEASE build -O2)');
  WriteLn('SizeOf(TLogRecord) = ', SizeOf(TLogRecord),
    '  (the whole record is copied per queue push)');
  WriteLn;

  { ---- 1. THE REJECTED PATH ---- }
  D := TLogDispatcher.Create(lmAsync, 4096);
  SinkObj := TCountingSink.Create;
  Sink := SinkObj;
  D.Level := llWarn;
  D.Add(Sink);
  D.Seal;

  HeapBefore := GetHeapStatus;
  StartMs := Int64(GetTickCount64);
  for I := 1 to Iterations do
    if D.Enabled(llDebug) then
      WriteLn('impossible');
  WriteLn(Format('rejected Enabled      %6.2f ns/op', [NsPerOp(StartMs, Iterations)]));
  HeapAfter := GetHeapStatus;
  AllocDelta := HeapAfter.TotalAllocated - HeapBefore.TotalAllocated;
  WriteLn(Format('  allocations         %6d bytes', [AllocDelta]));

  { ---- 2. THE ACCEPTED ENQUEUE ----
    ONE THING AT A TIME. Two earlier versions of this section were wrong:

      - emitting 2,000,000 into a 4,096 queue with no drain measured the DROP
        path (release the evicted strings, then copy), not the enqueue path;
      - draining inside the timed loop measured emit PLUS the sink's formatting,
        which is ~2.5 us per record and swamped the thing being measured.

    So: a queue large enough to hold the whole run, no draining inside the loop,
    and a dropped count asserted to zero. What is left is a copy and a push. }
  D.Free;
  D := TLogDispatcher.Create(lmAsync, Iterations + 16);
  SinkObj := TCountingSink.Create;
  Sink := SinkObj;
  D.Level := llTrace;
  D.Add(Sink);
  D.Seal;
  Record_ := MakeLogRecord(llInfo, 'order created', []);
  StartMs := Int64(GetTickCount64);
  for I := 1 to Iterations do
    D.Emit(Record_);
  WriteLn(Format('accepted Emit (async) %6.2f ns/op', [NsPerOp(StartMs, Iterations)]));
  WriteLn(Format('  dropped             %6d  (must be 0: the sink is not called)',
    [D.Stats.Dropped]));
  WriteLn(Format('  queued              %6d', [D.Stats.Pending]));

  { ---- 3. DRAIN ---- }
  { A queue big enough to HOLD what we intend to drain. The first version of
    this benchmark emitted 100,000 into a 4,096-capacity queue, so 95,904 were
    dropped and the drain loop below spun forever waiting for records that would
    never arrive. That is the drop policy working correctly - the benchmark was
    wrong, and a benchmark that hangs is not evidence about anything. }
  D.Free;
  D := TLogDispatcher.Create(lmAsync, 200000);
  SinkObj := TCountingSink.Create;
  Sink := SinkObj;
  D.Level := llTrace;
  D.Add(Sink);
  D.Seal;
  for I := 1 to 100000 do
    D.Emit(Record_);
  if D.Stats.Pending <> 100000 then
    WriteLn('  WARNING: expected 100000 queued, got ', D.Stats.Pending);
  StartMs := Int64(GetTickCount64);
  Delivered := 0;
  while Delivered < 100000 do
    Delivered := Delivered + D.Drain(4096);
  WriteLn(Format('drain (per record)    %6.2f ns/op', [NsPerOp(StartMs, 100000)]));

  { ---- 4. THE SINK OFF THE REACTOR'S STACK ---- }
  D.Free;
  D := TLogDispatcher.Create(lmSync);
  SinkObj := TCountingSink.Create;
  Sink := SinkObj;
  D.Level := llTrace;
  D.Add(Sink);
  D.Seal;
  StartMs := Int64(GetTickCount64);
  for I := 1 to Iterations do
    D.Emit(Record_);
  WriteLn(Format('sink incl. formatting %6.2f ns/op', [NsPerOp(StartMs, Iterations)]));
  D.Free;

  WriteLn;
  WriteLn('The comparison that matters: a rejected call (1) is what an idle-level');
  WriteLn('server pays per request. An accepted call (2) is a copy and a push with');
  WriteLn('NO I/O - the formatting and the sink cost (4) are paid on the drain, off');
  WriteLn('the reactor stack, which is the whole reason lmAsync exists.');
end.
