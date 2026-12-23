program cache_fill_bench;
{$mode delphi}{$H+}
{ What the cache-fill gate (TCacheFill) actually buys, priced in-process.

  NO SOCKET, NO REACTOR, NO HTTP. This is the floor the gate is measured
  against, exactly like queue_bench's in-process store arm: the only things
  running are the gate, the store and the producer.

  THE CLAIM IS A COUNT, NOT A RATIO. A stampede gate does not make the producer
  faster; it makes it run FEWER TIMES. So the headline number here is

      producer runs:   1        (gate on)
      producer runs:   N        (gate off)

  which is an integer with no noise in it, and a wall-time ratio that follows
  from it. A throughput number would hide the whole point.

  THE PRODUCER IS REAL WORK, NOT A SLEEP: DeriveFromFile - open the file, read
  it in 256 KiB chunks, scan every byte counting lines and printable
  characters, return a short summary. That is a real disk read with O_DIRECT
  (the page cache defeated, and the response says so if the fallback happened)
  and a real CPU scan. It is the SAME function the /file route offloads, so a
  number here is comparable with docs/research/blocking-io.md.

  WHAT IS SIMULATED, and it is stated plainly: the gate is REACTOR-THREAD ONLY
  (no lock - Cache_v1.SPEC decision 7), so a burst of N concurrent callers is
  modelled on one thread as: the leader calls BeginFill (cfLeader), the other
  N-1 callers call BeginFill (cfWaiter) - they are the requests that arrive
  while the leader's producer is running - then the leader produces, stores the
  value and calls Complete, which wakes all N-1. The Wake callback is where a
  real host would resume a parked connection, so it does what a resumed waiter
  does: read the value back out of the store.

  The "gate off" arm is the stampede: every one of the N callers misses and
  runs the producer and stores its result.

  USAGE: cache_fill_bench [file] [callers] [iterations] [direct]
    file        the file the producer derives from
                (default build/bench/static-1048576.bin)
    callers     N in the burst (default 64)
    iterations  repeats per arm (default 20)
    direct      'direct' asks for O_DIRECT; anything else uses the page cache }

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, BaseUnix,
  Wirthy.Slice, Wirthy.CacheStore, Wirthy.CacheFill, Wirthy.WorkPool;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;

function clock_gettime(clk_id: TClockId; tp: PTimeSpec): cint; cdecl;
  external 'c' name 'clock_gettime';

function NowNs: Int64; inline;
var
  Ts: TTimeSpec;
begin
  if clock_gettime(CLOCK_MONOTONIC, @Ts) <> 0 then
    Exit(Int64(GetTickCount64) * 1000000);
  Result := Ts.tv_sec * 1000000000 + Ts.tv_nsec;
end;

type
  { THE PROBE. Holds the store, the gate, and the counters that ARE the
    measurement. }
  TProbe = class
  public
    Store: TCacheStore;
    Gate: TCacheFill;
    FilePath: string;
    Direct: Boolean;
    { PRODUCER RUNS - the headline. One per produce, whoever calls it. }
    ProducerRuns: Integer;
    { WAITER WAKES - one per resolved waiter, fired by the gate. }
    WakeCount: Integer;
    WakeFilled: Integer;
    WakeBytes: Int64;
    procedure Wake(ASlot: Integer; AOutcome: TCacheFillOutcome;
      const AKey: TSlice);
    function Produce(out AStatus: Word; out ANote: string): string;
  end;

procedure TProbe.Wake(ASlot: Integer; AOutcome: TCacheFillOutcome;
  const AKey: TSlice);
var
  V: TSlice;
begin
  Inc(WakeCount);
  if AOutcome = foFilled then
    Inc(WakeFilled);
  { WHAT A RESUMED WAITER DOES: read the value the leader stored. A gate that
    answered a waiter with nothing readable would not be a cache fill. }
  if Store.Get(AKey, V) then
    Inc(WakeBytes, Int64(V.Len));
end;

function TProbe.Produce(out AStatus: Word; out ANote: string): string;
begin
  { THE REAL WORK. Not a Sleep: a disk read and a byte scan, through the same
    exported function the /file route offloads. }
  Inc(ProducerRuns);
  Result := DeriveFromFile(FilePath, Direct, AStatus, ANote);
end;

function Sl(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Result := SliceEmpty
  else
    Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

procedure SortInt64(var A: array of Int64; ACount: Integer);
var
  I, J: Integer;
  T: Int64;
begin
  for I := 1 to ACount - 1 do
  begin
    T := A[I];
    J := I - 1;
    while (J >= 0) and (A[J] > T) do
    begin
      A[J + 1] := A[J];
      Dec(J);
    end;
    A[J + 1] := T;
  end;
end;

var
  P: TProbe;
  FileArg: string;
  Callers, Iters, I, J: Integer;
  DirectArg: string;
  Status: Word;
  Note, DummyNote, Key, Body: AnsiString;
  K: TSlice;
  Cfg: TCacheStoreConfig;
  FCfg: TCacheFillConfig;
  T0, T1: Int64;
  GateTimes: array of Int64;
  OffTimes: array of Int64;
  GateRuns, OffRuns: Integer;
  GateWake, OffWake: Integer;
  GateTotal, OffTotal: Double;
  OneRunNs: Int64;
  OneNote: string;
  Ratio, OverheadNs: Double;

begin
  FileArg := ParamStr(1);
  if FileArg = '' then
    FileArg := 'build/bench/static-1048576.bin';
  Callers := StrToIntDef(ParamStr(2), 64);
  if Callers < 1 then
    Callers := 1;
  Iters := StrToIntDef(ParamStr(3), 20);
  if Iters < 1 then
    Iters := 1;
  DirectArg := ParamStr(4);
  if not FileExists(FileArg) then
  begin
    WriteLn(StdErr, 'cache_fill_bench: no such file: ', FileArg);
    Halt(1);
  end;

  P := TProbe.Create;
  P.FilePath := FileArg;
  P.Direct := SameText(DirectArg, 'direct');
  P.ProducerRuns := 0;
  P.WakeCount := 0;
  P.WakeFilled := 0;
  P.WakeBytes := 0;

  Cfg := DefaultCacheStoreConfig;
  { The store's own value cap is 1 MiB; the derived summary is a few hundred
    bytes, so the default cap is fine and the body always fits. }
  P.Store := TCacheStore.Create(Cfg);

  FCfg := Default(TCacheFillConfig);
  FCfg.DeadlineMs := 60000;
  FCfg.Wake := P.Wake;
  P.Gate := TCacheFill.Create(FCfg, nil);

  WriteLn('cache_fill_bench  file=', FileArg, '  callers=', Callers,
    '  iterations=', Iters, '  direct=', P.Direct);

  { ---- what one producer run costs, and whether it really reached the disk - }
  T0 := NowNs;
  Body := P.Produce(Status, Note);
  OneRunNs := NowNs - T0;
  OneNote := Note;
  WriteLn(Format('one producer run:     %.3f ms  (status=%d, summary %d B)',
    [OneRunNs / 1e6, Status, Length(Body)]));
  if OneNote <> '' then
    WriteLn('  ', OneNote);
  P.ProducerRuns := 0;

  SetLength(GateTimes, Iters);
  SetLength(OffTimes, Iters);

  { ---- ARM 1: the gate ON ------------------------------------------------ }
  GateRuns := 0;
  GateWake := 0;
  GateTotal := 0;
  for I := 1 to Iters do
  begin
    Key := AnsiString('fragment:' + IntToStr(I));
    K := Sl(Key);
    P.ProducerRuns := 0;
    P.WakeCount := 0;
    T0 := NowNs;
    { THE BURST. The leader is decided first; the N-1 waiters are the requests
      that arrive while its producer is in flight. }
    if P.Gate.BeginFill(K, 0, 0) <> cfLeader then
    begin
      WriteLn(StdErr, 'cache_fill_bench: expected a leader');
      Halt(1);
    end;
    for J := 1 to Callers - 1 do
      if P.Gate.BeginFill(K, J, 0) <> cfWaiter then
      begin
        WriteLn(StdErr, 'cache_fill_bench: expected a waiter');
        Halt(1);
      end;
    { THE LEADER produces ONCE and stores it. }
    Body := P.Produce(Status, DummyNote);
    P.Store.SetValue(K, Sl(Body), 0, False, False);
    { ONE WAKE PER WAITER, on the reactor thread in a real host. }
    P.Gate.Complete(K);
    T1 := NowNs - T0;
    GateTimes[I - 1] := T1;
    GateTotal := GateTotal + T1;
    Inc(GateRuns, P.ProducerRuns);
    Inc(GateWake, P.WakeCount);
  end;

  { ---- ARM 2: the gate OFF - the stampede -------------------------------- }
  OffRuns := 0;
  OffWake := 0;
  OffTotal := 0;
  for I := 1 to Iters do
  begin
    Key := AnsiString('fragment:' + IntToStr(I));
    K := Sl(Key);
    P.ProducerRuns := 0;
    T0 := NowNs;
    { EVERY caller misses and produces its own copy - one producer run per
      caller, which is the cost the gate exists to remove. }
    for J := 0 to Callers - 1 do
    begin
      Body := P.Produce(Status, DummyNote);
      P.Store.SetValue(K, Sl(Body), 0, False, False);
    end;
    T1 := NowNs - T0;
    OffTimes[I - 1] := T1;
    OffTotal := OffTotal + T1;
    Inc(OffRuns, P.ProducerRuns);
  end;

  SortInt64(GateTimes, Iters);
  SortInt64(OffTimes, Iters);

  WriteLn;
  WriteLn(Format('%-22s %14s %14s', ['', 'gate ON', 'gate OFF']));
  WriteLn(Format('%-22s %14d %14d', ['producer runs (total)', GateRuns, OffRuns]));
  WriteLn(Format('%-22s %14.2f %14.2f', ['producer runs / burst',
    GateRuns / Iters, OffRuns / Iters]));
  WriteLn(Format('%-22s %14.3f %14.3f', ['p50 burst ms',
    GateTimes[Iters div 2] / 1e6, OffTimes[Iters div 2] / 1e6]));
  WriteLn(Format('%-22s %14.3f %14.3f', ['p95 burst ms',
    GateTimes[(Iters * 95) div 100] / 1e6,
    OffTimes[(Iters * 95) div 100] / 1e6]));
  WriteLn(Format('%-22s %14.3f %14.3f', ['mean burst ms',
    GateTotal / Iters / 1e6, OffTotal / Iters / 1e6]));
  WriteLn(Format('%-22s %14d %14d', ['waiter wakes (total)', GateWake, OffWake]));

  Ratio := OffTotal / GateTotal;
  if GateTotal > 0 then
  begin
    WriteLn;
    WriteLn(Format('the gate turns %.1fx the producer work into %.1fx: ' +
      '%.2fx fewer wall ms over %d bursts', [Callers * 1.0, 1.0, Ratio,
      Iters]));
    WriteLn(Format('  one producer run %.3f ms x %d callers = %.1f ms of ' +
      'work without the gate; the gate serves it in %.1f ms',
      [OneRunNs / 1e6, Callers, OneRunNs / 1e6 * Callers,
       (GateTotal / Iters) / 1e6]));
  end;

  { ---- ARM 3: THE GATE'S OWN BOOKKEEPING, with no producer at all --------
    The burst arms above mix the producer's cost with the gate's, so the gate's
    share CANNOT be recovered by subtraction - that gave a negative number (a
    single 0.97 ms sample minus a 0.86 ms mean), which is not a measurement.
    Measure it directly instead: N BeginFills and one Complete on a gate whose
    wake does nothing, so the number is the registry cost and nothing else. }
  P.WakeCount := 0;
  P.ProducerRuns := 0;
  T0 := NowNs;
  for I := 1 to Iters do
  begin
    Key := AnsiString('bookkeeping:' + IntToStr(I));
    K := Sl(Key);
    P.Gate.BeginFill(K, 0, 0);
    for J := 1 to Callers - 1 do
      P.Gate.BeginFill(K, J, 0);
    P.Gate.Complete(K);
  end;
  T1 := NowNs - T0;
  OverheadNs := T1 / (Iters * Callers);
  WriteLn;
  WriteLn(Format('gate bookkeeping alone (no producer): %.2f us per waiter ' +
    '(N=%d join + one Complete, %d bursts)', [OverheadNs / 1e3, Callers, Iters]));
  WriteLn(Format('  so a burst of %d costs the producer once (%.3f ms) + ' +
    '%.2f ms of gate = %.2f ms', [Callers, OneRunNs / 1e6,
     (OverheadNs * Callers) / 1e6,
     OneRunNs / 1e6 + (OverheadNs * Callers) / 1e6]));

  P.Gate.Free;
  P.Store.Free;
  P.Free;
end.
