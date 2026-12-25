unit Wirthy.DataFrame;
{ A COLUMNAR, OWNING ROW SET - the shape a database result flows into.

  WHY COLUMNS. `examples/transform_bench.pas` measured three layouts over the
  same 5-column rows at 200,000 rows: column-major is 0.31x the memory of the
  row map the drivers build today, ~13x faster on a column scan, ~40x faster on
  a random row, and 5x faster to build (the row map copies every column NAME
  into the arena once per row). `examples/dataframe_bench.pas` repeated it at
  the reporting-query shape (64 columns x 1M rows): 29 bytes a cell, half a
  billion rows a second on a column scan.

  A ROW IS A VIEW. `Row(i)` gathers the cells from the columns on demand - it is
  never stored as a map. Cost is O(columns), one subscript per field, against
  the O(n) chunk-chain walk a row map pays.

  THE FRAME OWNS ITS VALUES. `AddRow` copies each cell into the frame's own
  arena through `ValueCopy`, so the producer's arena may be reset immediately
  afterwards and a transform may free its source frame.

  A KIND PER COLUMN. `TColumnKind` is the runtime typing that avoids a
  statically typed record per row shape: a producer that knows its field types
  (a Postgres type OID, a MySQL field type) declares them, and a source that
  does not gets the kind inferred from the first non-null value.

  NOT a schema, not an index, not an expression language, no join - see
  docs/features/Data_Frame/FEATURE.md.

  v1 stores each cell as a boxed TSerializable. Typed dense columns are the
  measured follow-up behind the same API. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Arena, Wirthy.Serializable;

type
  { Raised when a frame operation is given something it cannot accept - a
    column that does not exist, an out-of-range ordinal or row, a bad cast. A
    named error rather than a silent `nil`. }
  EDataFrame = class(Exception);

  { The runtime type of a column. ckAny means "not declared"; a producer with a
    field type sets the exact one. }
  TColumnKind = (ckAny, ckInt64, ckDouble, ckText, ckBool);

  TDataFrame = class;

  { A ROW AS A VIEW. Gathered from the columns on demand - never stored as a
    map. Cheap to copy: two words. The frame must outlive the view. }
  TRowView = record
    Frame: TDataFrame;
    Index: Integer;
    { The value of a column by name, or vkNull when there is no such column. }
    function Value(const AName: string): TSerializable;
    { The value of a column by ordinal; vkNull when out of range. }
    function ValueAt(AOrdinal: Integer): TSerializable;
    { True when the frame has a column of this name. }
    function Has(const AName: string): Boolean;
  end;

  TDataFrame = class
  private
    FArena: TArena;
    FColNames: array of string;
    FColKinds: array of TColumnKind;
    { Column-major: one contiguous array of cells per column. FRows is the row
      count; every column array has at least that many entries. }
    FCells: array of array of TSerializable;
    FRows: Integer;
    procedure Fail(const AMsg: string);
  public
    constructor Create;
    destructor Destroy; override;

    { ---- building ---- }
    { Declare a column. Producers that know their field types declare them
      first; ckAny is for a source that does not. }
    procedure AddColumn(const AName: string; AKind: TColumnKind = ckAny);
    { Append a row. Copies every value into the frame's own arena, so the
      producer's arena can be reset immediately afterwards. }
    procedure AddRow(const AValues: array of TSerializable);
    procedure Clear;

    { ---- shape ---- }
    function RowCount: Integer;
    function ColumnCount: Integer;
    function ColumnName(AOrdinal: Integer): string;
    function ColumnKind(AOrdinal: Integer): TColumnKind;
    { Column ordinal by name, or -1 when absent. A linear scan: a frame has few
      columns, and a map key lookup does not exist in the value model. }
    function ColIndex(const AName: string): Integer;

    { ---- reading ---- }
    { O(1) per field: the cell comes straight from its column array. }
    function Cell(ACol, ARow: Integer): TSerializable;
    function Row(AIndex: Integer): TRowView;
  end;

implementation

procedure TDataFrame.Fail(const AMsg: string);
begin
  raise EDataFrame.Create(AMsg);
end;

constructor TDataFrame.Create;
begin
  inherited Create;
  { Growable: a frame does not know its row count up front, and TArena's growth
    is additive now (a4dc9b0) - blocks are chained, never relocated, so a cell
    already handed out stays valid. }
  FArena.Init(1 shl 12, True);
  FRows := 0;
  SetLength(FColNames, 0);
  SetLength(FColKinds, 0);
  SetLength(FCells, 0);
end;

destructor TDataFrame.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

procedure TDataFrame.AddColumn(const AName: string; AKind: TColumnKind);
var
  N: Integer;
begin
  if ColIndex(AName) >= 0 then
    Fail('DataFrame: a column named "' + AName + '" already exists');
  N := Length(FColNames);
  SetLength(FColNames, N + 1);
  SetLength(FColKinds, N + 1);
  SetLength(FCells, N + 1);
  FColNames[N] := AName;
  FColKinds[N] := AKind;
  SetLength(FCells[N], 0);
end;

function TDataFrame.ColumnCount: Integer;
begin
  Result := Length(FColNames);
end;

function TDataFrame.RowCount: Integer;
begin
  Result := FRows;
end;

function TDataFrame.ColIndex(const AName: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(FColNames) do
    if FColNames[I] = AName then
      Exit(I);
  Result := -1;
end;

function TDataFrame.ColumnName(AOrdinal: Integer): string;
begin
  if (AOrdinal < 0) or (AOrdinal >= Length(FColNames)) then
    Fail(Format('DataFrame: no column at ordinal %d', [AOrdinal]));
  Result := FColNames[AOrdinal];
end;

function TDataFrame.ColumnKind(AOrdinal: Integer): TColumnKind;
begin
  if (AOrdinal < 0) or (AOrdinal >= Length(FColKinds)) then
    Fail(Format('DataFrame: no column at ordinal %d', [AOrdinal]));
  Result := FColKinds[AOrdinal];
end;

{ The kind a value implies, for a column declared ckAny. }
function KindOfValue(const AValue: TSerializable): TColumnKind;
begin
  case AValue.Kind of
    vkNull: Result := ckAny;      { a null says nothing about the column }
    vkBool: Result := ckBool;
    vkInt64: Result := ckInt64;
    vkDouble: Result := ckDouble;
    vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
      Result := ckText;
  else
    Result := ckAny;             { an aggregate column is not a scalar kind }
  end;
end;

procedure TDataFrame.AddRow(const AValues: array of TSerializable);
var
  I, N: Integer;
  Copied: TSerializable;
begin
  N := Length(FColNames);
  if Length(AValues) <> N then
    Fail(Format('DataFrame: expected %d values, got %d row values',
      [N, Length(AValues)]));

  for I := 0 to N - 1 do
  begin
    { THE OWNERSHIP RULE: the cell is COPIED into this frame's arena, so the
      producer's arena may be reset straight after. }
    Copied := ValueCopy(@FArena, AValues[I]);
    SetLength(FCells[I], FRows + 1);
    FCells[I][FRows] := Copied;
    { A column declared ckAny learns its kind from the first non-null value, and
      is not re-set afterwards. }
    if (FColKinds[I] = ckAny) and (Copied.Kind <> vkNull) then
      FColKinds[I] := KindOfValue(Copied);
  end;
  Inc(FRows);
end;

procedure TDataFrame.Clear;
var
  I: Integer;
begin
  { The columns are KEPT (their names and kinds); only the rows go. The arena is
    reset so the memory is reusable rather than accumulating across queries. }
  FArena.Reset;
  for I := 0 to High(FCells) do
    SetLength(FCells[I], 0);
  FRows := 0;
end;

function TDataFrame.Cell(ACol, ARow: Integer): TSerializable;
begin
  if (ACol < 0) or (ACol >= Length(FCells)) then
    Fail(Format('DataFrame: no column at ordinal %d', [ACol]));
  if (ARow < 0) or (ARow >= FRows) then
    Fail(Format('DataFrame: no row at index %d', [ARow]));
  Result := FCells[ACol][ARow];
end;

function TDataFrame.Row(AIndex: Integer): TRowView;
begin
  if (AIndex < 0) or (AIndex >= FRows) then
    Fail(Format('DataFrame: no row at index %d', [AIndex]));
  Result.Frame := Self;
  Result.Index := AIndex;
end;

{ ---- TRowView: the row is gathered from the columns, never stored ---- }

function TRowView.Value(const AName: string): TSerializable;
var
  C: Integer;
begin
  C := Frame.ColIndex(AName);
  if C < 0 then
    Exit(ValueNull);
  Result := Frame.Cell(C, Index);
end;

function TRowView.ValueAt(AOrdinal: Integer): TSerializable;
begin
  if (AOrdinal < 0) or (AOrdinal >= Frame.ColumnCount) then
    Exit(ValueNull);
  Result := Frame.Cell(AOrdinal, Index);
end;

function TRowView.Has(const AName: string): Boolean;
begin
  Result := Frame.ColIndex(AName) >= 0;
end;

end.
