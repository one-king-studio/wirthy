program dataframe_bench;
{$mode delphi}{$H+}
{ WHAT A DATA FRAME COSTS ON A WIDE, LARGE TABLE.

  THE QUESTION. `transform_bench` compared THREE layouts over 5-column rows and
  settled the layout argument (columns win). This bench prices the layout the
  SPEC settles on - column-major, boxed `TSerializable` cells (v1, "colmap") -
  on the shape a real reporting query returns: MANY COLUMNS, MANY ROWS.

  THE SHAPE, all synthetic, generated once and shared:

    column 0..N-1 : mixed kinds, cycling int64 / double / text / bool
    ~64 columns x 200,000 rows = 12.8M cells

  THE OPERATIONS, in ops per second:

    BUILD     construct the frame from column arrays (rows/s, cells/s)
    SCAN      sum one int64 column                 (the column operation)
    MEAN      mean of one double column            (an accumulator)
    FILTER    count rows where a column passes a predicate
    DERIVE    compute a new column from two others into a fresh frame
    SELECT    project 8 of the 64 columns into a fresh frame
    ROW       read ALL columns of a random row     (the row-as-a-view cost)

  THE MEMORY, both ways:

    arena     the frame's own allocations, bytes per row and per cell
    RSS       resident set size from /proc/self/statm, before and after the build

  USAGE: dataframe_bench [rows] [cols]   (defaults below) }

uses
  {$ifdef unix}cthreads, cwstring, BaseUnix,{$endif}
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable;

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
  { The four cell kinds, cycled across the columns. }
  KInt = 0;
  KDouble = 1;
  KText = 2;
  KBool = 3;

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

{ Resident set size in BYTES, from /proc/self/statm (field 2, in pages, times
  the 4 KiB page size). Linux only, which is what this bench runs on - the same
  source `mem_probe` uses. Named for what it returns: an earlier version of this
  bench called it KiB and then multiplied by 1024 again, printing a memory
  figure 1000x too large. }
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

type
  { ONE COLUMN of the frame: the v1 layout the SPEC settles on - a contiguous
    array of boxed TSerializable cells, indexed by row ordinal. }
  TFrameCol = record
    Name: AnsiString;
    Kind: Integer;
    Cells: array of TSerializable;
    Valid: array of Byte;
  end;

  { THE FRAME. Column-major: each column is its own contiguous array. A row is
    never stored; `Row` gathers the cells on demand. }
  TFrame = class
  private
    FArena: TArena;
  public
    Cols: array of TFrameCol;
    Rows: Integer;
    constructor Create(AColCount: Integer);
    destructor Destroy; override;
    procedure SetCell(AOrdinal, ARow: Integer; const AValue: TSerializable);
    function Cell(AOrdinal, ARow: Integer): TSerializable;
    { Make room for ARows rows in every column. }
    procedure Size(ARows: Integer);
    property Arena: TArena read FArena;
  end;

constructor TFrame.Create(AColCount: Integer);
begin
  inherited Create;
  FArena.Init(1 shl 20, True);
  SetLength(Cols, AColCount);
  Rows := 0;
end;

destructor TFrame.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

procedure TFrame.Size(ARows: Integer);
var
  I: Integer;
begin
  for I := 0 to High(Cols) do
  begin
    SetLength(Cols[I].Cells, ARows);
    SetLength(Cols[I].Valid, ARows);
  end;
  Rows := ARows;
end;

procedure TFrame.SetCell(AOrdinal, ARow: Integer; const AValue: TSerializable);
begin
  Cols[AOrdinal].Cells[ARow] := AValue;
  Cols[AOrdinal].Valid[ARow] := 1;
end;

function TFrame.Cell(AOrdinal, ARow: Integer): TSerializable;
begin
  Result := Cols[AOrdinal].Cells[ARow];
end;

var
  { The synthetic source values, one array per kind, generated once and shared
    by every arm so the bench prices the frame and not the generator. }
  GInt: array of Int64;
  GDouble: array of Double;
  GText: array of AnsiString;
  GBool: array of Boolean;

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

{ ---- the operations, each on the built frame --------------------------- }

{ SCAN: walk one int64 column and sum it. The column operation the layout is for:
  a contiguous array, so this is a linear walk of 8-byte cells. }
function OpSum(F: TFrame; ACol: Integer): Int64;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to F.Rows - 1 do
    if F.Cols[ACol].Cells[I].Kind = vkInt64 then
      Result := Result + F.Cols[ACol].Cells[I].Int64Val;
end;

{ MEAN: the accumulator over a double column. }
function OpMean(F: TFrame; ACol: Integer): Double;
var
  I, N: Integer;
begin
  Result := 0;
  N := 0;
  for I := 0 to F.Rows - 1 do
    if F.Cols[ACol].Cells[I].Kind = vkDouble then
    begin
      Result := Result + F.Cols[ACol].Cells[I].DoubleVal;
      Inc(N);
    end;
  if N > 0 then
    Result := Result / N;
end;

{ FILTER: count the rows where a column passes a predicate. A boxed cell is
  read straight from its column array - no chain walk, no key search. }
function OpFilter(F: TFrame; ACol: Integer; AThreshold: Int64): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to F.Rows - 1 do
    if (F.Cols[ACol].Cells[I].Kind = vkInt64) and
       (F.Cols[ACol].Cells[I].Int64Val > AThreshold) then
      Inc(Result);
end;

{ DERIVE: compute a new column from two others into a fresh column array.
  Measures the row-wise pass a Derive does: read two, write one. }
procedure OpDerive(F: TFrame; ASrcA, ASrcB: Integer;
  var ADst: array of TSerializable);
var
  I: Integer;
begin
  for I := 0 to F.Rows - 1 do
    ADst[I] := ValueInt64(F.Cols[ASrcA].Cells[I].Int64Val +
      F.Cols[ASrcB].Cells[I].Int64Val);
end;

{ SELECT: project AKeep columns into a fresh frame. Measures the columnar copy -
  the whole point of keeping each column contiguous. }
function OpSelect(F: TFrame; AKeep: Integer): TFrame;
var
  C, R: Integer;
begin
  Result := TFrame.Create(AKeep);
  try
    for C := 0 to AKeep - 1 do
    begin
      Result.Cols[C].Name := F.Cols[C].Name;
      Result.Cols[C].Kind := F.Cols[C].Kind;
    end;
    Result.Size(F.Rows);
    for C := 0 to AKeep - 1 do
      for R := 0 to F.Rows - 1 do
        Result.Cols[C].Cells[R] := F.Cols[C].Cells[R];
  except
    Result.Free;
    raise;
  end;
end;

{ ROW: read ALL columns of one row - the row-as-a-view cost. O(cols), one
  subscript per field. }
function OpRow(F: TFrame; ARow: Integer): Int64;
var
  C: Integer;
begin
  Result := 0;
  for C := 0 to High(F.Cols) do
    if F.Cols[C].Kind = KInt then
      Result := Result + F.Cols[C].Cells[ARow].Int64Val;
end;

var
  Rows, Cols, Reps, I, C, K: Integer;
  F, Narrow: TFrame;
  Arr: array of TSerializable;
  RSSBefore, RSSAfter, RSSNarrow: Int64;
  T0, T1: Int64;
  OpsSum, OpsMean, OpsFilter, OpsDerive, OpsSelect, OpsRow: Double;
  SumV: Int64;
  MeanV: Double;
  CountV: Integer;
  RowV: Int64;
  Seconds: Double;

begin
  Rows := StrToIntDef(ParamStr(1), DefaultRows);
  Cols := StrToIntDef(ParamStr(2), DefaultCols);
  if Rows < 1 then Rows := 1;
  if Cols < 4 then Cols := 4;
  MakeData(Rows);

  WriteLn('dataframe_bench  rows=', Rows, '  cols=', Cols,
    '  cells=', Int64(Rows) * Cols);
  WriteLn;

  RSSBefore := RssBytes;

  { ---- BUILD: the columnar frame, boxed cells ------------------------- }
  T0 := NowNs;
  F := TFrame.Create(Cols);
  F.Size(Rows);
  for C := 0 to Cols - 1 do
  begin
    F.Cols[C].Name := AnsiString('col' + IntToStr(C));
    K := C mod 4;
    F.Cols[C].Kind := K;
    for I := 0 to Rows - 1 do
    begin
      case K of
        KInt:    F.SetCell(C, I, ValueInt64(GInt[I]));
        KDouble: F.SetCell(C, I, ValueDouble(GDouble[I]));
        KText:   F.SetCell(C, I, ValueBytes(@F.Arena, PByte(PAnsiChar(GText[I])),
                   PtrUInt(Length(GText[I]))));
      else       { KBool }
        F.SetCell(C, I, ValueBool(GBool[I]));
      end;
    end;
  end;
  T1 := NowNs;
  Seconds := (T1 - T0) / 1000000000;
  WriteLn(Format('BUILD   %10.1f rows/s  %12.0f cells/s  (%.3f s)',
    [Rows / Seconds, (Int64(Rows) * Cols) / Seconds, Seconds]));

  RSSAfter := RssBytes;
  WriteLn(Format('        memory %10.1f B/row  %8.1f B/cell  arena=%d KiB  RSS +%d KiB',
    [(RSSAfter - RSSBefore) / Rows,
     (RSSAfter - RSSBefore) / (Int64(Rows) * Cols),
     F.Arena.HighWater div 1024, (RSSAfter - RSSBefore) div 1024]));
  WriteLn;

  { ---- the operations -------------------------------------------------
    EACH IS RUN REPS TIMES AND THE BEST TAKEN. A single pass over one column is
    milliseconds, so one sample is noise-dominated - the first run of this bench
    reported 464 MILLION rows/s for a column scan (buffered into a few ms). The
    BEST of N is the steady-state number; the loop is long enough that the
    timing is a rate, not a jitter measurement. }
  Reps := StrToIntDef(ParamStr(3), DefaultReps);
  if Reps < 1 then Reps := 1;

  OpsSum := 0;
  for K := 1 to Reps do
  begin
    T0 := NowNs;
    SumV := OpSum(F, 0);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsSum then OpsSum := Rows / Seconds;
  end;

  OpsMean := 0;
  for K := 1 to Reps do
  begin
    T0 := NowNs;
    MeanV := OpMean(F, 1);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsMean then OpsMean := Rows / Seconds;
  end;

  OpsFilter := 0;
  for K := 1 to Reps do
  begin
    T0 := NowNs;
    CountV := OpFilter(F, 0, 50000);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsFilter then OpsFilter := Rows / Seconds;
  end;

  SetLength(Arr, Rows);
  OpsDerive := 0;
  for K := 1 to Reps do
  begin
    T0 := NowNs;
    OpDerive(F, 0, 4, Arr);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsDerive then OpsDerive := Rows / Seconds;
  end;

  OpsSelect := 0;
  Narrow := nil;
  for K := 1 to Reps do
  begin
    Narrow.Free;
    T0 := NowNs;
    Narrow := OpSelect(F, 8);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsSelect then OpsSelect := Rows / Seconds;
  end;
  RSSNarrow := RssBytes;

  OpsRow := 0;
  RowV := 0;
  for K := 1 to Reps do
  begin
    T0 := NowNs;
    for I := 0 to Rows - 1 do
      RowV := RowV + OpRow(F, (I * 7919) mod Rows);
    T1 := NowNs;
    Seconds := (T1 - T0) / 1000000000;
    if Rows / Seconds > OpsRow then OpsRow := Rows / Seconds;
  end;
  if (SumV < 0) and (MeanV < 0) and (CountV < 0) and (RowV < 0) then ;
  if (SumV = 77) or (MeanV = 77) or (CountV = 77) or (RowV = 77) then ;

  WriteLn(Format('SCAN    %10.0f rows/s   (sum one int column)', [OpsSum]));
  WriteLn(Format('MEAN    %10.0f rows/s   (mean one double column)', [OpsMean]));
  WriteLn(Format('FILTER  %10.0f rows/s   (keep where col0 > 50000)', [OpsFilter]));
  WriteLn(Format('DERIVE  %10.0f rows/s   (new column from two others)', [OpsDerive]));
  WriteLn(Format('SELECT  %10.0f rows/s   (project 8 of %d columns)', [OpsSelect, Cols]));
  WriteLn(Format('ROW     %10.0f rows/s   (read ALL %d columns of a row)', [OpsRow, Cols]));
  WriteLn;
  WriteLn(Format('select frame: RSS +%d KiB  (%.1f B/row for 8 columns)',
    [(RSSNarrow - RSSAfter) div 1024, (RSSNarrow - RSSAfter) / Rows]));

  Narrow.Free;
  F.Free;
end.
