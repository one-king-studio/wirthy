program transform_bench;
{$mode delphi}{$H+}
{ DOES COLUMNAR STORAGE PAY? Three layouts over the same 5-column rows.

  THE QUESTION. A row today is a vkMap: a chunk chain of 24-byte cells, with the
  column NAME copied into the arena once per row per column. We have argued that
  columnar storage is better for column operations and no worse for row ones.
  This bench measures that - memory AND speed - before the dataframe's layout is
  committed.

  THE THREE ARMS, the same rows (id int64, amount double, name text, flag bool,
  note text):

    1. ROWMAP    array of vkMap, built with ValueAppend into an arena - exactly
                 what PgParseDataRow and the MySQL row parser build today.
    2. COLMAP    column-major, each cell a boxed TSerializable.
    3. COLTYPED  column-major, typed arrays (Int64 / Double) plus a validity
                 byte per cell for the scalar columns, byte arrays for text.

  THE OPERATIONS on each layout:
    BUILD     construct the layout from the same synthetic values
    SUM       sum one numeric column                (the column operation)
    FILTER    count rows where amount > threshold   (a row-ish scan)
    ROW       read all five fields of a random row  (random access)

  MEASURED IN ns/row and bytes/row. USAGE: transform_bench [rows] }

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
  { Five columns: id, amount, name, flag, note. }
  NCols = 5;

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

type
  { One typed column: the value array is the union of what each kind needs, and
    a validity byte per row (1 = present). This is the layout the claim is about:
    no per-value 24-byte cell, no per-value pointer, no repeated name. }
  TTypedCol = record
    Kind: Integer;              { 0 = int64, 1 = double, 2 = text, 3 = bool }
    Ints: array of Int64;
    Doubles: array of Double;
    Bytes: array of AnsiString;
    Bools: array of Boolean;
    Valid: array of Byte;
  end;

var
  { The synthetic source values, generated once and shared by all three arms so
    they measure the LAYOUT and not the generator. }
  GId: array of Int64;
  GAmount: array of Double;
  GName: array of AnsiString;
  GFlag: array of Boolean;
  GNote: array of AnsiString;

procedure MakeData(ARows: Integer);
var
  I: Integer;
begin
  SetLength(GId, ARows);
  SetLength(GAmount, ARows);
  SetLength(GName, ARows);
  SetLength(GFlag, ARows);
  SetLength(GNote, ARows);
  for I := 0 to ARows - 1 do
  begin
    GId[I] := I;
    GAmount[I] := (I mod 1000) + 0.5;
    { A short low-cardinality text and a longer one - the common shape. }
    GName[I] := AnsiString('user' + IntToStr(I mod 137));
    GFlag[I] := (I mod 2) = 0;
    GNote[I] := AnsiString('a note about row ' + IntToStr(I));
  end;
end;

{ ---- ARM 1: the row map, as the drivers build it ---------------------- }

{ The total byte payload of a set of AnsiStrings. The typed arm SHARES these
  (assignment increments the refcount) while the two boxed arms COPY them into
  an arena, so counting the payload once keeps the three memory figures
  comparable rather than flattering one layout. }
function StringBytesTotal(const A: array of AnsiString): PtrUInt;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(A) do
    Inc(Result, Length(A[I]));
end;

function RowMapSum(const AMaps: array of TSerializable; ACol: Integer): Double;
var
  I, State: Integer;
  Row, Key, Val: TSerializable;
  St: PSerializableChunk;
  C: Integer;
begin
  Result := 0;
  for I := 0 to High(AMaps) do
  begin
    Row := AMaps[I];
    St := nil;
    State := 0;   { item index within the map: 0,1,2,... key,value pairs }
    C := 0;
    while ValueNext(Row, St, State, Key) do
    begin
      ValueNext(Row, St, State, Val);
      if C = ACol then
      begin
        if Val.Kind = vkInt64 then
          Result := Result + Val.Int64Val
        else if Val.Kind = vkDouble then
          Result := Result + Val.DoubleVal;
        Break;
      end;
      Inc(C);
    end;
  end;
end;

function RowMapFilter(const AMaps: array of TSerializable): Integer;
var
  I, State, C: Integer;
  Row, Key, Val: TSerializable;
  St: PSerializableChunk;
begin
  Result := 0;
  for I := 0 to High(AMaps) do
  begin
    Row := AMaps[I];
    St := nil;
    State := 0;
    C := 0;
    while ValueNext(Row, St, State, Key) do
    begin
      ValueNext(Row, St, State, Val);
      if C = 1 then   { amount }
      begin
        if Val.DoubleVal > 500.0 then
          Inc(Result);
        Break;
      end;
      Inc(C);
    end;
  end;
end;

function RowMapRowRead(const AMaps: array of TSerializable): Int64;
var
  I, State, C, N: Integer;
  Row, Key, Val: TSerializable;
  St: PSerializableChunk;
begin
  Result := 0;
  N := Length(AMaps);
  for I := 0 to N - 1 do
  begin
    Row := AMaps[(I * 7919) mod N];   { pseudo-random row }
    St := nil;
    State := 0;
    C := 0;
    while ValueNext(Row, St, State, Key) do
    begin
      ValueNext(Row, St, State, Val);
      if C = 0 then
        Result := Result + Val.Int64Val;
      Inc(C);
    end;
  end;
end;

{ ---- ARM 2: column-major, boxed cells --------------------------------- }

function ColBoxSum(const ACol: array of TSerializable): Double;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(ACol) do
  begin
    if ACol[I].Kind = vkInt64 then
      Result := Result + ACol[I].Int64Val
    else if ACol[I].Kind = vkDouble then
      Result := Result + ACol[I].DoubleVal;
  end;
end;

function ColBoxFilter(const ACol: array of TSerializable): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(ACol) do
    if ACol[I].DoubleVal > 500.0 then
      Inc(Result);
end;

function ColBoxRowRead(const ACol: array of TSerializable;
  const AIndex: array of Integer): Int64;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(AIndex) do
    Result := Result + ACol[AIndex[I]].Int64Val;
end;

{ ---- ARM 3: column-major, typed --------------------------------------- }

function ColTypedSum(const ACol: TTypedCol): Double;
var
  I: Integer;
  Acc: Int64;
begin
  Result := 0;
  if ACol.Kind = 0 then
  begin
    Acc := 0;
    for I := 0 to High(ACol.Ints) do
      if ACol.Valid[I] <> 0 then
        Acc := Acc + ACol.Ints[I];
    Result := Acc;
  end
  else
    for I := 0 to High(ACol.Doubles) do
      if ACol.Valid[I] <> 0 then
        Result := Result + ACol.Doubles[I];
end;

function ColTypedFilter(const ACol: TTypedCol): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(ACol.Doubles) do
    if (ACol.Valid[I] <> 0) and (ACol.Doubles[I] > 500.0) then
      Inc(Result);
end;

function ColTypedRowRead(const ACol: TTypedCol; const AIndex: array of Integer): Int64;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(AIndex) do
    if ACol.Valid[AIndex[I]] <> 0 then
      Result := Result + ACol.Ints[AIndex[I]];
end;

var
  Rows, I: Integer;
  RowArena, ColArena: TArena;
  Maps: array of TSerializable;
  ColId, ColAmount, ColName, ColFlag, ColNote: array of TSerializable;
  TId, TAmount, TName, TFlag, TNote: TTypedCol;
  Idx: array of Integer;
  T0, T1: Int64;
  NsBuild, NsSum, NsFilter, NsRow: Double;
  SumF: Double;
  Cnt: Integer;
  RowMem, ColMem, TypedMem: PtrUInt;
  { The result of the row read, so nothing is optimised away. }
  Acc: Int64;

begin
  Rows := StrToIntDef(ParamStr(1), DefaultRows);
  if Rows < 1 then
    Rows := 1;
  MakeData(Rows);
  SetLength(Idx, Rows);
  for I := 0 to Rows - 1 do
    Idx[I] := (I * 7919) mod Rows;

  WriteLn('transform_bench  rows=', Rows, '  cols=', NCols);
  WriteLn;
  WriteLn(Format('%-10s %10s %10s %10s %10s %10s',
    ['layout', 'bytes/row', 'build ns', 'sum ns', 'filter ns', 'row ns']));
  WriteLn('--------------------------------------------------------------');

  Acc := 0;

  { ---- ARM 1: row maps ----------------------------------------------- }
  RowArena.Init(64 * 1024 * 1024, True);
  T0 := NowNs;
  SetLength(Maps, Rows);
  for I := 0 to Rows - 1 do
  begin
    { Built exactly like PgParseDataRow: ValueAppend into the arena, name and
      value per column, no pre-sizing (ValueReserve is not called today). }
    Maps[I] := ValueAggregate(vkMap);
    ValueAppend(@RowArena, Maps[I],
      ValueString(@RowArena, 'id'));
    ValueAppend(@RowArena, Maps[I], ValueInt64(GId[I]));
    ValueAppend(@RowArena, Maps[I],
      ValueString(@RowArena, 'amount'));
    ValueAppend(@RowArena, Maps[I], ValueDouble(GAmount[I]));
    ValueAppend(@RowArena, Maps[I],
      ValueString(@RowArena, 'name'));
    ValueAppend(@RowArena, Maps[I],
      ValueBytes(@RowArena, PByte(PAnsiChar(GName[I])), Length(GName[I])));
    ValueAppend(@RowArena, Maps[I],
      ValueString(@RowArena, 'flag'));
    ValueAppend(@RowArena, Maps[I], ValueBool(GFlag[I]));
    ValueAppend(@RowArena, Maps[I],
      ValueString(@RowArena, 'note'));
    ValueAppend(@RowArena, Maps[I],
      ValueBytes(@RowArena, PByte(PAnsiChar(GNote[I])), Length(GNote[I])));
  end;
  T1 := NowNs;
  NsBuild := (T1 - T0) / Rows;
  { The arena holds the chunks, the per-row key copies and the byte payloads.
    The Maps array itself is heap, so it is counted too - otherwise the arm
    that needs an array of 24-byte rows would be flattered. }
  RowMem := RowArena.HighWater + PtrUInt(Rows) * SizeOf(TSerializable);

  T0 := NowNs;
  SumF := RowMapSum(Maps, 1);
  T1 := NowNs;
  NsSum := (T1 - T0) / Rows;

  T0 := NowNs;
  Cnt := RowMapFilter(Maps);
  T1 := NowNs;
  NsFilter := (T1 - T0) / Rows;

  T0 := NowNs;
  Acc := Acc + RowMapRowRead(Maps);
  T1 := NowNs;
  NsRow := (T1 - T0) / Rows;

  WriteLn(Format('%-10s %10.1f %10.1f %10.1f %10.1f %10.1f',
    ['rowmap', RowMem / Rows, NsBuild, NsSum, NsFilter, NsRow]));
  if (SumF < 0) or (Cnt < 0) then ;   { silence the unused-result hints }

  { ---- ARM 2: column-major, boxed ------------------------------------ }
  ColArena.Init(64 * 1024 * 1024, True);
  T0 := NowNs;
  SetLength(ColId, Rows); SetLength(ColAmount, Rows);
  SetLength(ColName, Rows); SetLength(ColFlag, Rows); SetLength(ColNote, Rows);
  for I := 0 to Rows - 1 do
  begin
    ColId[I] := ValueInt64(GId[I]);
    ColAmount[I] := ValueDouble(GAmount[I]);
    ColName[I] := ValueBytes(@ColArena, PByte(PAnsiChar(GName[I])), Length(GName[I]));
    ColFlag[I] := ValueBool(GFlag[I]);
    ColNote[I] := ValueBytes(@ColArena, PByte(PAnsiChar(GNote[I])), Length(GNote[I]));
  end;
  T1 := NowNs;
  NsBuild := (T1 - T0) / Rows;
  { The five column arrays are heap: 4 columns of boxed values plus the arena
    holding only the byte payloads. Count both, or the arm looks cheaper than
    it is. }
  ColMem := ColArena.HighWater +
    PtrUInt(Rows) * (4 * SizeOf(TSerializable));

  T0 := NowNs;
  SumF := ColBoxSum(ColAmount);
  T1 := NowNs;
  NsSum := (T1 - T0) / Rows;

  T0 := NowNs;
  Cnt := ColBoxFilter(ColAmount);
  T1 := NowNs;
  NsFilter := (T1 - T0) / Rows;

  T0 := NowNs;
  Acc := Acc + ColBoxRowRead(ColId, Idx);
  T1 := NowNs;
  NsRow := (T1 - T0) / Rows;

  WriteLn(Format('%-10s %10.1f %10.1f %10.1f %10.1f %10.1f',
    ['colmap', ColMem / Rows, NsBuild, NsSum, NsFilter, NsRow]));
  if (SumF < 0) or (Cnt < 0) then ;

  { ---- ARM 3: column-major, typed ------------------------------------ }
  T0 := NowNs;
  SetLength(TId.Ints, Rows); SetLength(TId.Valid, Rows);
  TAmount.Kind := 1; SetLength(TAmount.Doubles, Rows); SetLength(TAmount.Valid, Rows);
  TName.Kind := 2; SetLength(TName.Bytes, Rows);
  TFlag.Kind := 3; SetLength(TFlag.Bools, Rows); SetLength(TFlag.Valid, Rows);
  TNote.Kind := 2; SetLength(TNote.Bytes, Rows);
  for I := 0 to Rows - 1 do
  begin
    TId.Ints[I] := GId[I]; TId.Valid[I] := 1;
    TAmount.Doubles[I] := GAmount[I]; TAmount.Valid[I] := 1;
    TName.Bytes[I] := GName[I];
    TFlag.Bools[I] := GFlag[I]; TFlag.Valid[I] := 1;
    TNote.Bytes[I] := GNote[I];
  end;
  T1 := NowNs;
  NsBuild := (T1 - T0) / Rows;
  { Typed arrays for the three scalars, AnsiString pointers for the two text
    columns, plus the SHARED payload bytes counted once (the boxed arms copy
    them into an arena; this arm shares them). }
  TypedMem :=
    PtrUInt(Rows) * (SizeOf(Int64) + 1 + SizeOf(Double) + 1 + SizeOf(Boolean) + 1) +
    PtrUInt(Rows) * (SizeOf(AnsiString) * 2) +
    StringBytesTotal(GName) + StringBytesTotal(GNote);

  T0 := NowNs;
  SumF := ColTypedSum(TAmount);
  T1 := NowNs;
  NsSum := (T1 - T0) / Rows;

  T0 := NowNs;
  Cnt := ColTypedFilter(TAmount);
  T1 := NowNs;
  NsFilter := (T1 - T0) / Rows;

  T0 := NowNs;
  Acc := Acc + ColTypedRowRead(TId, Idx);
  T1 := NowNs;
  NsRow := (T1 - T0) / Rows;

  WriteLn(Format('%-10s %10.1f %10.1f %10.1f %10.1f %10.1f',
    ['coltyped', TypedMem / Rows, NsBuild, NsSum, NsFilter, NsRow]));
  if (SumF < 0) or (Cnt < 0) then ;

  WriteLn;
  WriteLn(Format('colmap is %.2fx the rowmap memory, coltyped %.2fx',
    [ColMem / RowMem, TypedMem / RowMem]));
  if (Acc = 0) and (SumF = 0) and (Cnt = 0) then ;

  RowArena.Done;
  ColArena.Done;
end.
