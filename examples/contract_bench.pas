program contract_bench;
{$mode delphi}{$H+}
{ WHAT A CONTRACT CHECK COSTS — the runtime schema of a TSerializable value.

  THE QUESTION. `src/validation/Wirthy.Contract.pas` says a contract is DATA: a
  kind tag plus an arena-owned node, walked to check a value. This bench prices
  that walk — what a caller actually pays per check, what a FAILING check costs
  (the error list, the path), and the SPEC's own promise that a PASSING check
  allocates nothing.

  THE SPEC's TARGETS (docs/features/Validation/Validation_v1.SPEC.md):
    - a passing check allocates NOTHING (asserted here by heap delta)
    - a depth-3 record with 10 scalar fields: under 1 us (in the debug build)
    - no path string is built on success (a path is only built on failure)

  THE ARMS, in ns/check (lower is better):

    SCALAR     Check(Int64, 42)                     the floor
    RECORD     a 10-field record of int64 fields    the SPEC's target shape
    DEPTH      record > record > record             the nesting walk
    ARRAY      array of 100 int64                   the per-item walk
    UNION      4 branches, the LAST matching        tries each branch in turn
    PATTERN    Pattern(Text, '[a-z]+@[a-z]+')       one regex
    COERCE     Coerce(Int64, "42")                  the second walk
    GATE       CheckRow on a 10-column row          the boundary gate
    TEXTFORM   contract -> vkMap -> contract        the contract as data
    FAIL       a 10-field record, one field wrong   the error path
    ALLOCS     heap delta across N passing checks   MUST be 0

  USAGE: contract_bench [iterations] [reps]  (defaults below) }

uses
  {$ifdef unix}cthreads, cwstring, BaseUnix,{$endif}
  SysUtils, Wirthy.Arena, Wirthy.Serializable, Wirthy.Contract, Wirthy.Contract.Frame;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;
  DefaultIterations = 200000;
  DefaultReps = 5;
  Nested = 3;   { "depth 3" }

function clock_gettime(clk_id: TClockId; tp: PTimeSpec): cint; cdecl;
  external 'c' name 'clock_gettime';

function NowNs: Int64;
var
  Ts: TTimeSpec;
begin
  if clock_gettime(CLOCK_MONOTONIC, @Ts) <> 0 then
    Exit(Int64(GetTickCount64) * 1000000);
  Result := Ts.tv_sec * 1000000000 + Ts.tv_nsec;
end;

var
  Reg: TContractRegistry;
  Lim: TContractLimits;
  Iterations: Integer;
  { the contract and values every arm checks }
  CScalar, CRecord, CDeep, CArray, CUnion, CPattern: TContract;
  VScalar, VRecord, VRecordBad, VArray, VUnion, VPattern: TSerializable;
  VDeep, VNumber: TSerializable;
  FFrame: TFrameContract;
  FCtx: TArena;
  { One shared error list: every arm clears it via Check's own out parameter. }
  ErrsGlobal: TContractErrors;

{ A `TContractField` — the record constructor takes an array of these. }
function Fld(const AName: string; const AC: TContract): TContractField;
begin
  Result.Name := AName;
  Result.Contract := AC;
end;

{ A 10-field record of int64 fields. ABad makes field 9 a string, so the check
  FAILS - the error path. }
function TenFieldRow(AArena: PArena; ABad: Boolean): TSerializable;
var
  I: Integer;
begin
  Result := ValueAggregate(vkMap);
  for I := 0 to 9 do
  begin
    ValueAppend(AArena, Result, ValueString(AArena, 'f' + IntToStr(I)));
    if ABad and (I = 9) then
      ValueAppend(AArena, Result, ValueString(AArena, 'oops'))
    else
      ValueAppend(AArena, Result, ValueInt64(I));
  end;
end;

{ The matching 10-field record CONTRACT. }
function TenFieldContract: TContract;
var
  F: array[0..9] of TContractField;
  I: Integer;
begin
  for I := 0 to 9 do
    F[I] := Fld('f' + IntToStr(I), Reg.Int64);
  Result := Reg.RecordC(F);
end;

{ An arm: run its loop once and answer how many checks passed. }
type
  TArmer = function: Int64;

function ArmScalar: Int64;
var
  J: Integer;
begin
  Result := 0;
  for J := 1 to Iterations do
    if Reg.Check(CScalar, VScalar, Lim, ErrsGlobal) then Inc(Result);
end;

function ArmRecord: Int64;
var
  J: Integer;
begin
  Result := 0;
  for J := 1 to Iterations do
    if Reg.Check(CRecord, VRecord, Lim, ErrsGlobal) then Inc(Result);
end;

function ArmDepth: Int64;
var
  J: Integer;
begin
  Result := 0;
  for J := 1 to Iterations do
    if Reg.Check(CDeep, VDeep, Lim, ErrsGlobal) then Inc(Result);
end;

function ArmArray: Int64;
var
  J: Integer;
begin
  Result := 0;
  for J := 1 to Iterations do
    if Reg.Check(CArray, VArray, Lim, ErrsGlobal) then Inc(Result);
end;

function ArmUnion: Int64;
var
  J: Integer;
begin
  Result := 0;
  for J := 1 to Iterations do
    if Reg.Check(CUnion, VUnion, Lim, ErrsGlobal) then Inc(Result);
end;

function ArmPattern: Int64;
var
  J: Integer;
begin
  Result := 0;
  for J := 1 to Iterations do
    if Reg.Check(CPattern, VPattern, Lim, ErrsGlobal) then Inc(Result);
end;

function ArmCoerce: Int64;
var
  J: Integer;
  OutV: TSerializable;
begin
  Result := 0;
  for J := 1 to Iterations do
    if Reg.Coerce(CScalar, VNumber, @FCtx, Lim, OutV, ErrsGlobal) then Inc(Result);
end;

function ArmGate: Int64;
var
  J: Integer;
begin
  Result := 0;
  for J := 1 to Iterations do
    if CheckRow(FFrame, VRecord, Lim, ErrsGlobal) then Inc(Result);
end;

function ArmTextForm: Int64;
var
  J: Integer;
  Tmp: TArena;
  Doc: TSerializable;
  Back: TContract;
begin
  Tmp.Init(1 shl 16, True);
  Result := 0;
  try
    for J := 1 to Iterations do
    begin
      Doc := ContractToSerializable(CRecord, @Tmp);
      if ContractFromSerializable(Reg, Doc, Lim, Back, ErrsGlobal) then Inc(Result);
    end;
  finally
    Tmp.Done;
  end;
end;

function ArmFail: Int64;
var
  J: Integer;
begin
  Result := 0;
  for J := 1 to Iterations do
    if not Reg.Check(CRecord, VRecordBad, Lim, ErrsGlobal) then Inc(Result);
end;

{ Best-of-reps ns per call for one arm. }
function NsPerCall(AArmer: TArmer; AReps: Integer): Double;
var
  K: Integer;
  T0, T1, Cnt: Int64;
  Seconds: Double;
begin
  Result := 0;
  for K := 1 to AReps do
  begin
    T0 := NowNs;
    Cnt := AArmer();
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Cnt > 0 then
    begin
      if (Result = 0) or (Seconds * 1000000000 / Cnt < Result) then
        Result := Seconds * 1000000000 / Cnt;
    end;
  end;
end;

var
  Reps, I, K: Integer;
  D: TArena;
  H0, H1: THeapStatus;
  AllocRecord, AllocArray: Int64;
  Arr: TSerializable;
  Deep: TContract;

begin
  Iterations := StrToIntDef(ParamStr(1), DefaultIterations);
  Reps := StrToIntDef(ParamStr(2), DefaultReps);
  if Iterations < 1 then Iterations := 1;
  if Reps < 1 then Reps := 1;

  Reg := TContractRegistry.Create;
  Lim := DefaultContractLimits;
  D.Init(1 shl 20, True);
  FCtx.Init(1 shl 16, False);

  CScalar := Reg.Int64;
  CRecord := TenFieldContract;
  { depth 3: record > record > record (10 fields each) }
  Deep := CRecord;
  for K := 1 to Nested - 1 do
    Deep := Reg.RecordC([Fld('inner', Deep)]);
  CDeep := Deep;
  CArray := Reg.ArrayOf(Reg.Int64);
  CUnion := Reg.Union([Reg.Bool, Reg.Double, Reg.Text, Reg.Int64]);
  CPattern := Reg.Pattern(Reg.Text, '[a-z]+@[a-z]+');

  VScalar := ValueInt64(42);
  VRecord := TenFieldRow(@D, False);
  { the value that MATCHES the depth-3 contract: record > record > 10 fields }
  VDeep := VRecord;
  for I := 1 to Nested - 1 do
  begin
    Arr := ValueAggregate(vkMap);
    ValueAppend(@D, Arr, ValueString(@D, 'inner'));
    ValueAppend(@D, Arr, VDeep);
    VDeep := Arr;
  end;
  VRecordBad := TenFieldRow(@D, True);
  Arr := ValueAggregate(vkArray);
  for I := 0 to 99 do
    ValueAppend(@D, Arr, ValueInt64(I));
  VArray := Arr;
  VUnion := ValueString(@D, 'x');       { a text: the union's 3rd branch }
  VPattern := ValueString(@D, 'ada@example');
  VNumber := ValueString(@D, '42');     { what Coerce(Int64) parses }

  FFrame := FrameContractOf(Reg,
    ['f0', 'f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8', 'f9'],
    [Reg.Int64, Reg.Int64, Reg.Int64, Reg.Int64, Reg.Int64,
     Reg.Int64, Reg.Int64, Reg.Int64, Reg.Int64, Reg.Int64]);

  WriteLn('contract_bench  iterations=', Iterations, '  reps=', Reps);
  WriteLn;
  WriteLn(Format('%-10s %12s', ['op', 'ns/check']));
  WriteLn('-------------------------');

  { ---- THE ALLOCATION PROMISE ----
    WARM UP FIRST: the registry's path-step stack grows ONCE (the first push
    allocates its array), so a cold measurement would blame a passing check for
    the stack's own growth. Warm it, then measure. }
  if ArmRecord > 0 then ;
  if ArmArray > 0 then ;

  H0 := GetHeapStatus;
  if ArmRecord > 0 then ;
  H1 := GetHeapStatus;
  AllocRecord := Int64(H1.TotalAllocated) - Int64(H0.TotalAllocated);

  H0 := GetHeapStatus;
  if ArmArray > 0 then ;
  H1 := GetHeapStatus;
  AllocArray := Int64(H1.TotalAllocated) - Int64(H0.TotalAllocated);

  WriteLn(Format('%-10s %12.1f', ['SCALAR', NsPerCall(@ArmScalar, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['RECORD', NsPerCall(@ArmRecord, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['DEPTH', NsPerCall(@ArmDepth, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['ARRAY', NsPerCall(@ArmArray, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['UNION', NsPerCall(@ArmUnion, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['PATTERN', NsPerCall(@ArmPattern, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['COERCE', NsPerCall(@ArmCoerce, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['GATE', NsPerCall(@ArmGate, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['TEXTFORM', NsPerCall(@ArmTextForm, Reps)]));
  WriteLn(Format('%-10s %12.1f', ['FAIL', NsPerCall(@ArmFail, Reps)]));
  WriteLn;
  WriteLn(Format('allocations across %d PASSING checks:', [Iterations]));
  WriteLn(Format('  RECORD (10 fields)  %10d bytes  (MUST be 0)', [AllocRecord]));
  WriteLn(Format('  ARRAY  (100 int64)  %10d bytes  (MUST be 0)', [AllocArray]));

  FCtx.Done;
  D.Done;
  Reg.Free;
end.
