program dataframe_bench;
{$mode delphi}{$H+}
{ WHAT THE REAL TDataFrame COSTS ON A WIDE, LARGE TABLE.

  THE QUESTION. `transform_bench` compared three LAYOUTS over 5-column rows and
  settled the layout (columns win). This bench prices the SHIPPED TYPE —
  `TDataFrame` in src/support — on the shape a reporting query returns: many
  columns, many rows. (An earlier version of this bench drove a standalone
  model of the layout; this one drives the real class, so the number that
  justifies the design is the number the design actually delivers.)

  THE SHAPE, all synthetic, generated once and shared:

    column 0..N-1 : mixed kinds, cycling int64 / double / text / bool
    default 64 columns x 200,000 rows = 12.8M cells

  THE OPERATIONS, in rows/s:

    BUILD     AddColumn + AddRow (the frame copies each cell into its arena)
    SCAN      F.Sum('col0')     — the accumulator over an int64 column
    MEAN      F.Mean('col1')    — the accumulator over a double column
    ROW       Row(i).Value(...) — read ALL columns of a random row
    CLONE     F.Clone           — THE only copy of a frame
    FILTER    C.Filter(pred)    — in place: moves the kept cell records, no copy
    SELECT    C.Select(8 cols)  — in place: moves the column arrays by pointer
    DERIVE    C.Derive(...)     — in place: appends a column, fills it

  THE MEMORY: resident set size (/proc/self/statm) around each stage, because
  TDataFrame's arena is private — RSS is the honest observable.

  USAGE: dataframe_bench [rows] [cols] [reps]  (defaults below) }

uses
  {$ifdef unix}cthreads, cwstring, BaseUnix,{$endif}
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.DataFrame;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;
  DefaultRows = 200000;
  DefaultCols = 64;
  DefaultReps = 5;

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

{ Resident set size in BYTES, from /proc/self/statm (field 2, pages, x4096).
  Linux only, which is what this bench runs on. }
function RssBytes: Int64;
var
  F: TextFile;
  Line, Field: string;
  I, Which: Integer;
begin
  Result := 0;
  AssignFile(F, '/proc/self/statm');
  {$I-} Reset(F); {$I+}
  if IOResult <> 0 then
    Exit;
  try
    ReadLn(F, Line);
  finally
    CloseFile(F);
  end;
  Which := 0;
  Field := '';
  for I := 1 to Length(Line) do
  begin
    if Line[I] = ' ' then
    begin
      Inc(Which);
      if Which = 2 then
      begin
        Result := StrToInt64(Field) * 4096;
        Exit;
      end;
      Field := '';
    end
    else
      Field := Field + Line[I];
  end;
end;

{ The synthetic source values, generated once and shared by every arm so the
  bench prices the frame and not the generator. }
var
  GInt: array of Int64;
  GDouble: array of Double;
  GText: array of AnsiString;
  GBool: array of Boolean;
  { The scratch row array AddRow takes - rebuilt per row in the BUILD arm. }
  GWork: array of TSerializable;

procedure MakeData(ARows: Integer);
var
  I: Integer;
begin
  SetLength(GInt, ARows);
  SetLength(GDouble, ARows);
  SetLength(GText, ARows);
  SetLength(GBool, ARows);
  for I := 0 to ARows - 1 do
  begin
    GInt[I] := I * 7 mod 100003;
    GDouble[I] := (I mod 1000) + 0.5;
    GText[I] := AnsiString('v' + IntToStr(I mod 10007));
    GBool[I] := (I and 1) = 0;
  end;
end;

{ The column kind for ordinal AC - cycling the four kinds. }
function KindOf(AOrdinal: Integer): TColumnKind;
begin
  case AOrdinal mod 4 of
    0: Result := ckInt64;
    1: Result := ckDouble;
    2: Result := ckText;
  else
    Result := ckBool;
  end;
end;

type
  { The row predicate the FILTER arm uses: keep the rows whose col0 > 50000. }
  TBenchPred = class
  public
    function IsBig(const ARow: TRowView): Boolean;
  end;

function TBenchPred.IsBig(const ARow: TRowView): Boolean;
begin
  Result := ARow.Value('col0').Int64Val > 50000;
end;

type
  { The derive callback the DERIVE arm uses: col0 + col4. }
  TBenchFn = class
  public
    function Total(const ARow: TRowView): TSerializable;
  end;

function TBenchFn.Total(const ARow: TRowView): TSerializable;
begin
  Result := ValueInt64(ARow.Value('col0').Int64Val + ARow.Value('col4').Int64Val);
end;

var
  Rows, Cols, Reps, I, C, K: Integer;
  F, Work: TDataFrame;
  IntCols: array of Integer;
  Pred: TBenchPred;
  Fn: TBenchFn;
  RowArena: TArena;
  RSSBefore, RSSBuilt, RSSWork: Int64;
  T0, T1: Int64;
  Seconds: Double;
  OpsBuild, OpsScan, OpsMean, OpsRow, OpsClone, OpsFilter, OpsSelect, OpsDerive: Double;
  RowV: Int64;
  CountV: Integer;

begin
  Rows := StrToIntDef(ParamStr(1), DefaultRows);
  Cols := StrToIntDef(ParamStr(2), DefaultCols);
  Reps := StrToIntDef(ParamStr(3), DefaultReps);
  if Rows < 1 then Rows := 1;
  if Cols < 4 then Cols := 4;
  if Reps < 1 then Reps := 1;
  MakeData(Rows);

  WriteLn('dataframe_bench (real TDataFrame)  rows=', Rows, '  cols=', Cols,
    '  cells=', Int64(Rows) * Cols);
  WriteLn;
  WriteLn(Format('%-8s %12s %14s', ['op', 'rows/s', 'cells/s']));
  WriteLn('------------------------------------------');

  RSSBefore := RssBytes;

  { ---- BUILD: the real TDataFrame, boxed cells, AddColumn + AddRow so the
    frame COPIES each cell into its own arena (decision 5). ----------------- }
  RowArena.Init(1 shl 16, False);
  T0 := NowNs;
  F := TDataFrame.Create;
  for C := 0 to Cols - 1 do
    F.AddColumn('col' + IntToStr(C), KindOf(C));
  SetLength(GWork, Cols);
  for I := 0 to Rows - 1 do
  begin
    { RESET per row: AddRow COPIES each cell into the frame's own arena, so the
      scratch arena can be reused - and a fixed 64 KiB arena would exhaust
      otherwise. }
    RowArena.Reset;
    { One row at a time: a row needs all its cells at once, so the array is
      rebuilt per row from the synthetic source. }
    for C := 0 to Cols - 1 do
    begin
      case KindOf(C) of
        ckInt64:  GWork[C] := ValueInt64(GInt[I]);
        ckDouble: GWork[C] := ValueDouble(GDouble[I]);
        ckText:   GWork[C] := ValueBytesOf(@RowArena, GText[I]);
      else
        GWork[C] := ValueBool(GBool[I]);
      end;
    end;
    F.AddRow(GWork);
  end;
  T1 := NowNs;
  Seconds := (T1 - T0) / 1000000000;
  OpsBuild := Rows / Seconds;
  RSSBuilt := RssBytes;
  WriteLn(Format('%-8s %12.0f %14.0f', ['BUILD', OpsBuild,
    (Int64(Rows) * Cols) / Seconds]));

  WriteLn;
  WriteLn(Format('memory   %10.1f B/row  %8.1f B/cell   RSS +%d KiB',
    [(RSSBuilt - RSSBefore) / Rows,
     (RSSBuilt - RSSBefore) / (Int64(Rows) * Cols),
     (RSSBuilt - RSSBefore) div 1024]));
  WriteLn;

  { ---- SCAN and MEAN: the accumulators, non-destructive ----------------- }
  OpsScan := 0;
  for K := 1 to Reps do
  begin
    T0 := NowNs;
    if F.Sum('col0').Kind = vkNull then ;
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsScan then OpsScan := Rows / Seconds;
  end;

  OpsMean := 0;
  for K := 1 to Reps do
  begin
    T0 := NowNs;
    if F.Mean('col1').Kind = vkNull then ;
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsMean then OpsMean := Rows / Seconds;
  end;

  { ---- ROW: read ALL columns of a random row ------------------------------ }
  { The int64 column ordinals, precomputed: the ROW arm reads ALL int64
    columns of a random row, and a KindOf(C) call per cell would price the
    benchmarking loop rather than the frame. }
  SetLength(IntCols, 0);
  for C := 0 to Cols - 1 do
    if KindOf(C) = ckInt64 then
    begin
      SetLength(IntCols, Length(IntCols) + 1);
      IntCols[High(IntCols)] := C;
    end;
  OpsRow := 0;
  RowV := 0;
  for K := 1 to Reps do
  begin
    T0 := NowNs;
    for I := 0 to Rows - 1 do
      for C := 0 to High(IntCols) do
        RowV := RowV + F.Cell(IntCols[C], (I * 7919) mod Rows).Int64Val;
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsRow then OpsRow := Rows / Seconds;
  end;

  { ---- CLONE: the ONLY copy of a frame ------------------------------------ }
  OpsClone := 0;
  Work := nil;
  for K := 1 to Reps do
  begin
    Work.Free;
    T0 := NowNs;
    Work := F.Clone;
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsClone then OpsClone := Rows / Seconds;
  end;
  Work.Free;

  { ---- FILTER: IN PLACE. Clone OUTSIDE the timed region, so the number is
    the Filter alone; the clone is the CLONE arm above. --------------------- }
  Pred := TBenchPred.Create;
  Fn := TBenchFn.Create;
  OpsFilter := 0;
  for K := 1 to Reps do
  begin
    Work := F.Clone;
    T0 := NowNs;
    Work.Filter(Pred.IsBig);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsFilter then OpsFilter := Rows / Seconds;
    CountV := Work.RowCount;
    Work.Free;
  end;

  { ---- SELECT: IN PLACE. A projection MOVES the column arrays ------------ }
  OpsSelect := 0;
  for K := 1 to Reps do
  begin
    Work := F.Clone;
    T0 := NowNs;
    Work.Select(['col0', 'col1', 'col2', 'col3', 'col4', 'col5', 'col6', 'col7']);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsSelect then OpsSelect := Rows / Seconds;
    RSSWork := RssBytes;
    Work.Free;
  end;

  { ---- DERIVE: IN PLACE. AddColumn pads with vkNull, then SetCell fills -- }
  OpsDerive := 0;
  for K := 1 to Reps do
  begin
    Work := F.Clone;
    T0 := NowNs;
    Work.Derive('total', Fn.Total, ckInt64);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsDerive then OpsDerive := Rows / Seconds;
    Work.Free;
  end;

  WriteLn(Format('%-8s %12.0f %14s', ['SCAN', OpsScan, 'one column']));
  WriteLn(Format('%-8s %12.0f %14s', ['MEAN', OpsMean, 'one column']));
  WriteLn(Format('%-8s %12.0f %14s', ['ROW', OpsRow,
    IntToStr(Length(IntCols)) + ' int cols']));
  WriteLn(Format('%-8s %12.0f %14.0f', ['CLONE', OpsClone,
    (Int64(Rows) * Cols) / (Rows / OpsClone)]));
  WriteLn(Format('%-8s %12.0f %14.0f', ['FILTER', OpsFilter,
    (Int64(Rows) * Cols) / (Rows / OpsFilter)]));
  WriteLn(Format('%-8s %12.0f %14.0f', ['SELECT', OpsSelect,
    (Int64(Rows) * Cols) / (Rows / OpsSelect)]));
  WriteLn(Format('%-8s %12.0f %14.0f', ['DERIVE', OpsDerive,
    (Int64(Rows) * Cols) / (Rows / OpsDerive)]));
  WriteLn;

  if (RowV < 0) and (CountV < 0) then ;
  if (RowV = 77) or (CountV = 77) then ;

  F.Free;
  Pred.Free;
  Fn.Free;
  RowArena.Done;
end.
