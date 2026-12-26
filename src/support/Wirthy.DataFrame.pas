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
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable;

type
  { Raised when a frame operation is given something it cannot accept - a
    column that does not exist, an out-of-range ordinal or row, a bad cast. A
    named error rather than a silent `nil`. }
  EDataFrame = class(Exception);

  { Raised when a BLOCKING operator is asked for on a frame that cannot do it -
    Sort/GroupBy/Distinct on a STREAM frame (they need the whole set in memory).
    A named error, never an unbounded accumulator. }
  EBlockingOperator = class(Exception);

  { THE SOURCE of a stream frame: yields rows in BATCHES. ARows is a vkArray of
    vkMap rows, allocated from the SOURCE's arena, which is reset on the next
    call. The frame copies the batch into its own columns before asking for
    another. }
  TRowSource = interface
    function NextBatch(out ARows: TSerializable): Boolean;
    function AtEnd: Boolean;
  end;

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

  { A PREDICATE over one row; True = keep. }
  TRowPredicate = function(const ARow: TRowView): Boolean of object;

  { A DERIVED VALUE from one row. }
  TRowFn = function(const ARow: TRowView): TSerializable of object;

  { THE GROUPBY ITERATOR (decision 18). It does NOT mutate the frame: it holds a
    SORTED INDEX ARRAY and walks contiguous runs of it. `Group` hands back a
    READ-ONLY TDataFrame view over the parent's columns plus the run, so nested
    GroupBy works - a view is a frame too.

    Order: keys ascending, nulls last (the same CmpCells comparison the Sort
    uses). Iterate with Next; read Key/Start/Count; call Group for the frame.
    The iterator is invalidated by any mutation of the parent. Caller frees it. }
  TGroupBy = class
  private
    FParent: TDataFrame;
    FIdx: array of Integer;   { the parent's row ordinals, sorted by FCol }
    FPos: Integer;
    FKey: TSerializable;
    FStart: Integer;
    FCount: Integer;
    FCol: Integer;
  public
    constructor Create(AParent: TDataFrame; const ACol: string);
    function Next: Boolean;
    { The group's rows as a read-only TDataFrame view. Nil before the first
      Next, and after Next returns False. }
    function Group: TDataFrame;
    property Key: TSerializable read FKey;
    property Start: Integer read FStart;
    property Count: Integer read FCount;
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
    { Compaction baseline (decision 15): the arena bytes and cell count right
      after the last compaction, so waste can be estimated. }
    FUsedAfterCompact: PtrUInt;
    FCellsAfterCompact: Int64;
    { ---- a VIEW over a parent's rows (decision 19) ----
      FRowMap is nil on a root frame (row i is row i). On a view it maps a VIEW
      row ordinal to the PARENT's row ordinal, so every read goes through
      RowAt. The view shares the parent's column arrays (dynamic-array
      assignment shares) and NEVER mutates: its mutators raise EDataFrame.
      A view has no arena of its own (FArena.FOwned = False, so Done is safe). }
    FParent: TDataFrame;
    FRowMap: array of Integer;
    procedure Fail(const AMsg: string);
    { The parent row ordinal for a view row (identity on a root frame).
      INLINE: every cell READ routes through here (decision 19), so a call
      per row is what a column scan pays - measured 334M -> 800M rows/s. }
    function RowAt(AIndex: Integer): Integer; inline;
    { Refuse a mutation on a view. }
    procedure RequireMutable;
    { Compact when the arena's waste exceeds about half. Called by the mutators. }
    procedure MaybeCompact;
    { The column ordinal, or a named error - for the accumulators and casts. }
    function MustFind(const ACol: string): Integer;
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
    { Replace one cell. Copies into the frame's own arena. }
    procedure SetCell(ACol, ARow: Integer; const AValue: TSerializable);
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

    { ---- the transforms: MUTATE THIS FRAME IN PLACE and return Self ----
      A chain is one object, one free, no copying. VALIDATE BEFORE MUTATING: a
      bad column name raises with the frame untouched. }
    function Filter(const APred: TRowPredicate): TDataFrame;
    function Select(const ACols: array of string): TDataFrame;
    function Drop(const ACols: array of string): TDataFrame;
    function Rename(const AFrom, ATo: string): TDataFrame;
    function Derive(const AName: string; const AFn: TRowFn;
      AKind: TColumnKind = ckAny): TDataFrame;
    function Cast(const ACol: string; ATo: TColumnKind): TDataFrame;
    function FillNull(const ACol: string; const AFill: TSerializable): TDataFrame;
    function Limit(AMax: Integer): TDataFrame;

    { ---- the ORDERING class: affordable because the set is materialised ----
      These need the whole set, which is exactly what a TDataFrame has. A
      STREAMING frame refuses them (they would need the whole set in memory). }

    { Sort by one column, in place. STABLE (equal keys keep their order), and
      NULLS LAST regardless of direction. Kind-aware: int64/double compare
      numerically, text bytewise, bool false-before-true. }
    function Sort(const ACol: string; ADescending: Boolean = False): TDataFrame; virtual;

    { Distinct by one column, in place: the FIRST occurrence of each value in
      the column's current order is kept, the rest dropped. }
    function Distinct(const ACol: string): TDataFrame; virtual;

    { THE GROUPBY ITERATOR (decision 18): does NOT mutate. Caller frees it. }
    function GroupBy(const ACol: string): TGroupBy; virtual;

    { A read-only VIEW over this frame's rows AMap (decision 19). The view
      shares the parent's columns and has no arena; its mutators raise. Used by
      GroupBy, and available to a streaming window. }
    function ViewOf(const AMap: array of Integer): TDataFrame;

    { ---- branching: the ONLY copy of a frame ---- }
    function Clone: TDataFrame;
    { Rebuild the arena in place, reclaiming the bytes of dropped cells. }
    procedure Compact;

    { ---- the accumulators: one TSerializable scalar each ---- }
    function Count: Int64;
    function Sum(const ACol: string): TSerializable;
    function Min(const ACol: string): TSerializable;
    function Max(const ACol: string): TSerializable;
    function Mean(const ACol: string): TSerializable;
    function Any(const APred: TRowPredicate): Boolean;
    function All(const APred: TRowPredicate): Boolean;

    { ---- encoding ---- }
    { A vkArray of vkMap rows in AArena - the argument JsonEncode takes. The
      caller owns AArena; the frame's own storage is not disturbed. }
    function ToSerializable(AArena: PArena): TSerializable;
  end;

  { A LAZY STREAM FRAME (decision 21): a TDataFrame whose rows are the CURRENT
    BATCH of a TRowSource. One batch in memory at a time - never the whole set -
    so it is the constant-memory sibling of a materialised frame.

    Every inherited transform (Filter/Select/Derive/...) applies to the current
    batch, in place. `NextBatch` pulls the next batch: the frame is cleared and
    loaded from the source, so the caller reads a batch at a time:

      while S.NextBatch do
        ... read S.RowCount rows, S.Filter(p), S.Sum('x'), S.ToSerializable ...

    THE ORDERING CLASS IS REFUSED - Sort, Distinct and GroupBy need the whole
    set, which a stream frame does not have - they raise EBlockingOperator. }
  TStreamFrame = class(TDataFrame)
  private
    FSource: TRowSource;
    FLoadedOnce: Boolean;
  public
    constructor Create(const ASource: TRowSource);
    { Pull the next batch into the frame (clearing the previous one). False when
      the source is exhausted. }
    function NextBatch: Boolean;
    { OVERRIDES: the ordering class needs the whole set. }
    function Sort(const ACol: string; ADescending: Boolean = False): TDataFrame; override;
    function Distinct(const ACol: string): TDataFrame; override;
    function GroupBy(const ACol: string): TGroupBy; override;
  end;

implementation

{ Convert ONE cell to ATo. A value that cannot be converted becomes vkNull -
  the row count is preserved and the failure is visible in the cell. Text is
  allocated in AArena because a converted number has to live somewhere. }
function ConvertValue(AArena: PArena; const V: TSerializable;
  ATo: TColumnKind): TSerializable;
var
  S: AnsiString;
  Code: Integer;
  I64: Int64;
  D: Double;
begin
  Result := ValueNull;
  if V.Kind = vkNull then
    Exit;
  case ATo of
    ckAny: Exit(ValueNull);

    ckInt64:
      case V.Kind of
        vkInt64: Exit(V);
        vkDouble: Exit(ValueInt64(Trunc(V.DoubleVal)));
        vkBool: if V.BoolVal then Exit(ValueInt64(1)) else Exit(ValueInt64(0));
        vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
          begin
            SetString(S, PAnsiChar(V.Data), V.DataLen);
            Val(string(S), I64, Code);
            if Code = 0 then
              Exit(ValueInt64(I64));
          end;
      else
        Exit(ValueNull);   { an aggregate has no int64 form }
      end;

    ckDouble:
      case V.Kind of
        vkDouble: Exit(V);
        vkInt64: Exit(ValueDouble(V.Int64Val));
        vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
          begin
            SetString(S, PAnsiChar(V.Data), V.DataLen);
            Val(string(S), D, Code);
            if Code = 0 then
              Exit(ValueDouble(D));
          end;
      else
        Exit(ValueNull);
      end;

    ckBool:
      case V.Kind of
        vkBool: Exit(V);
        vkInt64: Exit(ValueBool(V.Int64Val <> 0));
        vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
          begin
            SetString(S, PAnsiChar(V.Data), V.DataLen);
            if (string(S) = 't') or (string(S) = 'true') or (string(S) = '1') then
              Exit(ValueBool(True));
            if (string(S) = 'f') or (string(S) = 'false') or (string(S) = '0') then
              Exit(ValueBool(False));
          end;
      else
        Exit(ValueNull);
      end;

    ckText:
      case V.Kind of
        vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
          Exit(V);
        vkInt64: Exit(ValueBytesOf(AArena, AnsiString(IntToStr(V.Int64Val))));
        vkDouble: Exit(ValueBytesOf(AArena, AnsiString(FloatToStr(V.DoubleVal))));
        vkBool: if V.BoolVal then
            Exit(ValueBytesOf(AArena, 'true'))
          else
            Exit(ValueBytesOf(AArena, 'false'));
      else
        Exit(ValueNull);
      end;
  end;
end;

procedure TDataFrame.Fail(const AMsg: string);
begin
  raise EDataFrame.Create(AMsg);
end;

function TDataFrame.RowAt(AIndex: Integer): Integer;
begin
  if FRowMap = nil then
    Result := AIndex
  else
    Result := FRowMap[AIndex];
end;

procedure TDataFrame.RequireMutable;
begin
  if FRowMap <> nil then
    Fail('DataFrame: this is a read-only VIEW over a parent frame; ' +
      'Clone it to transform');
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
  FUsedAfterCompact := FArena.Used;
  FCellsAfterCompact := 0;
  FParent := nil;
  SetLength(FRowMap, 0);
end;

destructor TDataFrame.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

procedure TDataFrame.AddColumn(const AName: string; AKind: TColumnKind);
var
  N, I: Integer;
begin
  RequireMutable;
  if ColIndex(AName) >= 0 then
    Fail('DataFrame: a column named "' + AName + '" already exists');
  N := Length(FColNames);
  SetLength(FColNames, N + 1);
  SetLength(FColKinds, N + 1);
  SetLength(FCells, N + 1);
  FColNames[N] := AName;
  FColKinds[N] := AKind;
  { THE SHAPE INVARIANT (decision 16): every column array is FRows long. A
    column declared AFTER rows exist is padded with vkNull, which is what lets
    Derive append a column to a populated frame. It used to be left empty,
    which made Cell raise ERangeError. }
  SetLength(FCells[N], FRows);
  for I := 0 to FRows - 1 do
    FCells[N][RowAt(I)] := ValueNull;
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
  RequireMutable;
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
  RequireMutable;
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
  Result := FCells[ACol][RowAt(ARow)];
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

{ ---- the transforms: MUTATE THIS FRAME IN PLACE and return Self ----
  One object, one free, no copying: `F.Filter(p).Select([...])` mutates F at
  each step and returns Self. VALIDATE BEFORE MUTATING - a bad column name
  raises with the frame untouched. }

{ ---- reclaim: dead slots always, arena garbage amortised (decision 15) ---- }

procedure TDataFrame.Compact;
var
  I, C: Integer;
  Fresh: TArena;
  Row: array of TSerializable;
begin
  { REBUILD the arena: every live cell is deep-copied into the fresh arena, so
    the bytes of dropped cells are reclaimed. The live cells are unchanged by
    value; the one thing this replaces is every cell's arena pointer. }
  Fresh.Init(1 shl 12, True);
  try
    SetLength(Row, ColumnCount);
    for I := 0 to FRows - 1 do
    begin
      for C := 0 to ColumnCount - 1 do
        Row[C] := ValueCopy(@Fresh, FCells[C][RowAt(I)]);
      for C := 0 to ColumnCount - 1 do
        FCells[C][RowAt(I)] := Row[C];
    end;
  except
    Fresh.Done;
    raise;
  end;
  FArena.Done;
  FArena := Fresh;
  FUsedAfterCompact := FArena.Used;
  FCellsAfterCompact := Int64(FRows) * ColumnCount;
end;

procedure TDataFrame.MaybeCompact;
var
  LiveCells: Int64;
  BytesPerCell, LiveBytes, Used: PtrUInt;
begin
  { WASTE exceeds about half. Estimate: the average bytes a cell took at the
    last compaction, times the live cell count. Compacting on EVERY mutation
    would deep-copy the live set per stage - the ~100x cost this design avoids. }
  LiveCells := Int64(FRows) * ColumnCount;
  Used := FArena.Used;
  if (FCellsAfterCompact <= 0) or (LiveCells <= 0) then
  begin
    { Nothing to estimate from: compact only when no live cell remains. }
    if (LiveCells = 0) and (Used > FUsedAfterCompact) then
      Compact;
    Exit;
  end;
  BytesPerCell := FUsedAfterCompact div PtrUInt(FCellsAfterCompact);
  if BytesPerCell = 0 then
    BytesPerCell := 1;
  LiveBytes := PtrUInt(LiveCells) * BytesPerCell;
  if Used > LiveBytes + (LiveBytes div 2) then
    Compact;
end;

procedure TDataFrame.SetCell(ACol, ARow: Integer; const AValue: TSerializable);
begin
  RequireMutable;
  if (ACol < 0) or (ACol >= Length(FCells)) then
    Fail(Format('DataFrame: no column at ordinal %d', [ACol]));
  if (ARow < 0) or (ARow >= FRows) then
    Fail(Format('DataFrame: no row at index %d', [ARow]));
  { The value is COPIED into this frame's arena, as AddRow does. }
  FCells[ACol][ARow] := ValueCopy(@FArena, AValue);
  if (FColKinds[ACol] = ckAny) and (AValue.Kind <> vkNull) then
    FColKinds[ACol] := KindOfValue(AValue);
end;

function TDataFrame.Clone: TDataFrame;
var
  I, C: Integer;
  Row: array of TSerializable;
begin
  { THE ONLY COPY OF A FRAME. Everything is deep-copied into the new frame's
    own arena, so the two share nothing; mutating the clone leaves the original
    unchanged. }
  Result := TDataFrame.Create;
  try
    for C := 0 to ColumnCount - 1 do
      Result.AddColumn(FColNames[C], FColKinds[C]);
    SetLength(Row, ColumnCount);
    for I := 0 to FRows - 1 do
    begin
      for C := 0 to ColumnCount - 1 do
        Row[C] := FCells[C][RowAt(I)];
      Result.AddRow(Row);
    end;
  except
    Result.Free;
    raise;
  end;
end;

{ ---- Filter: keep the rows the predicate accepts, compacting IN PLACE ---- }

function TDataFrame.Filter(const APred: TRowPredicate): TDataFrame;
var
  I, C, Keep: Integer;
  Kids: array of Integer;
begin
  RequireMutable;
  { Two passes: evaluate the predicate over the CURRENT rows, then move the
    kept cells down. NO CELL IS COPIED - the surviving cells keep their arena
    bytes; only the 24-byte records move. }
  SetLength(Kids, FRows);
  Keep := 0;
  for I := 0 to FRows - 1 do
    if APred(Self.Row(I)) then
    begin
      Kids[Keep] := I;
      Inc(Keep);
    end;

  for C := 0 to ColumnCount - 1 do
  begin
    for I := 0 to Keep - 1 do
      FCells[C][RowAt(I)] := FCells[C][Kids[I]];
    SetLength(FCells[C], Keep);
  end;
  FRows := Keep;
  MaybeCompact;
  Result := Self;
end;

function TDataFrame.Select(const ACols: array of string): TDataFrame;
var
  J: Integer;
  Ord_: array of Integer;
  NewNames: array of string;
  NewKinds: array of TColumnKind;
  NewCells: array of array of TSerializable;
begin
  RequireMutable;
  { VALIDATE FIRST - a bad name raises with the frame untouched. }
  SetLength(Ord_, Length(ACols));
  for J := 0 to High(ACols) do
  begin
    Ord_[J] := ColIndex(ACols[J]);
    if Ord_[J] < 0 then
      Fail('DataFrame.Select: no column named "' + ACols[J] + '"');
  end;

  SetLength(NewNames, Length(ACols));
  SetLength(NewKinds, Length(ACols));
  SetLength(NewCells, Length(ACols));
  for J := 0 to High(ACols) do
  begin
    NewNames[J] := FColNames[Ord_[J]];
    NewKinds[J] := FColKinds[Ord_[J]];
    { A projection MOVES each column array - it does not copy a single cell. }
    NewCells[J] := FCells[Ord_[J]];
  end;

  FColNames := NewNames;
  FColKinds := NewKinds;
  FCells := NewCells;
  MaybeCompact;
  Result := Self;
end;

function TDataFrame.Drop(const ACols: array of string): TDataFrame;
var
  DropIt: array of Boolean;
  C, J, Kept: Integer;
  NewNames: array of string;
  NewKinds: array of TColumnKind;
  NewCells: array of array of TSerializable;
begin
  RequireMutable;
  SetLength(DropIt, ColumnCount);
  for C := 0 to ColumnCount - 1 do
    DropIt[C] := False;
  for J := 0 to High(ACols) do
  begin
    C := ColIndex(ACols[J]);
    if C < 0 then
      Fail('DataFrame.Drop: no column named "' + ACols[J] + '"');
    DropIt[C] := True;
  end;

  Kept := 0;
  for C := 0 to ColumnCount - 1 do
    if not DropIt[C] then
      Inc(Kept);
  SetLength(NewNames, Kept);
  SetLength(NewKinds, Kept);
  SetLength(NewCells, Kept);
  Kept := 0;
  for C := 0 to ColumnCount - 1 do
    if not DropIt[C] then
    begin
      NewNames[Kept] := FColNames[C];
      NewKinds[Kept] := FColKinds[C];
      NewCells[Kept] := FCells[C];
      Inc(Kept);
    end;

  FColNames := NewNames;
  FColKinds := NewKinds;
  FCells := NewCells;
  MaybeCompact;
  Result := Self;
end;

function TDataFrame.Rename(const AFrom, ATo: string): TDataFrame;
var
  From_: Integer;
begin
  RequireMutable;
  From_ := ColIndex(AFrom);
  if From_ < 0 then
    Fail('DataFrame.Rename: no column named "' + AFrom + '"');
  if (ColIndex(ATo) >= 0) and (ATo <> AFrom) then
    Fail('DataFrame.Rename: a column named "' + ATo + '" already exists');
  FColNames[From_] := ATo;
  Result := Self;
end;

function TDataFrame.Derive(const AName: string; const AFn: TRowFn;
  AKind: TColumnKind): TDataFrame;
var
  I, C: Integer;
begin
  RequireMutable;
  if ColIndex(AName) >= 0 then
    Fail('DataFrame.Derive: a column named "' + AName + '" already exists');
  { AddColumn pads the existing rows with vkNull (decision 16), so the shape
    invariant holds while the new column is filled. }
  AddColumn(AName, AKind);
  C := ColumnCount - 1;
  for I := 0 to FRows - 1 do
    SetCell(C, I, AFn(Self.Row(I)));
  Result := Self;
end;

function TDataFrame.Cast(const ACol: string; ATo: TColumnKind): TDataFrame;
var
  C, I: Integer;
begin
  RequireMutable;
  C := ColIndex(ACol);
  if C < 0 then
    Fail('DataFrame.Cast: no column named "' + ACol + '"');
  for I := 0 to FRows - 1 do
    { Convert into the frame's own arena (a text cast allocates) and copy the
      result in. A value that will not convert becomes vkNull. }
    FCells[C][RowAt(I)] := ValueCopy(@FArena,
      ConvertValue(@FArena, FCells[C][RowAt(I)], ATo));
  FColKinds[C] := ATo;
  Result := Self;
end;

function TDataFrame.FillNull(const ACol: string;
  const AFill: TSerializable): TDataFrame;
var
  C, I: Integer;
begin
  RequireMutable;
  C := ColIndex(ACol);
  if C < 0 then
    Fail('DataFrame.FillNull: no column named "' + ACol + '"');
  for I := 0 to FRows - 1 do
    if FCells[C][RowAt(I)].Kind = vkNull then
      FCells[C][RowAt(I)] := ValueCopy(@FArena, AFill);
  Result := Self;
end;

function TDataFrame.Limit(AMax: Integer): TDataFrame;
var
  C: Integer;
begin
  RequireMutable;
  if AMax < 0 then
    AMax := 0;
  if FRows > AMax then
  begin
    for C := 0 to ColumnCount - 1 do
      SetLength(FCells[C], AMax);
    FRows := AMax;
    MaybeCompact;
  end;
  Result := Self;
end;

{ ---- the ordering class: in place, on a materialised set ---- }

{ Compare two cells for ORDERING. Nulls sort LAST in both directions; numbers
  compare numerically (an int64 and a double compare as doubles), text bytewise,
  bool false-before-true. Kinds may differ between cells of a ckAny column, so
  the decision is made from the two VALUES, not from the column kind. }
function CmpCells(const A, B: TSerializable; ADescending: Boolean): Integer;
var
  ANull, BNull: Boolean;
  AD, BD: Double;
  SA, SB: AnsiString;
begin
  ANull := A.Kind = vkNull;
  BNull := B.Kind = vkNull;
  if ANull and BNull then Exit(0);
  if ANull then Exit(1);        { nulls last, whatever the direction }
  if BNull then Exit(-1);

  if (A.Kind in [vkInt64, vkDouble]) and (B.Kind in [vkInt64, vkDouble]) then
  begin
    if A.Kind = vkInt64 then AD := A.Int64Val else AD := A.DoubleVal;
    if B.Kind = vkInt64 then BD := B.Int64Val else BD := B.DoubleVal;
    if AD < BD then Result := -1
    else if AD > BD then Result := 1
    else Result := 0;
  end
  else if (A.Kind = vkBool) and (B.Kind = vkBool) then
  begin
    if A.BoolVal = B.BoolVal then Result := 0
    else if A.BoolVal then Result := 1    { false < true }
    else Result := -1;
  end
  else
  begin
    SetString(SA, PAnsiChar(A.Data), A.DataLen);
    SetString(SB, PAnsiChar(B.Data), B.DataLen);
    if SA < SB then Result := -1
    else if SA > SB then Result := 1
    else Result := 0;
  end;

  if ADescending then
    Result := -Result;
end;

{ A STABLE merge sort over the row indices of AC. Stability is why it is a
  merge sort and not a quicksort: equal keys keep their original order, which
  is what a caller sorting by a secondary column then a primary one expects. }
procedure SortIndices(var AIdx: array of Integer; const AC: Integer;
  const ADest: array of TSerializable; ADescending: Boolean);
var
  Tmp: array of Integer;
  Width, L, Mid, R, N: Integer;
  Cmp: Integer;

  procedure Merge(ALo, AMid, AHi: Integer);
  var
    P, Q, Out_: Integer;
  begin
    P := ALo; Q := AMid + 1; Out_ := ALo;
    while (P <= AMid) and (Q <= AHi) do
    begin
      Cmp := CmpCells(ADest[AIdx[P]], ADest[AIdx[Q]], ADescending);
      if Cmp <= 0 then      { <= keeps the LEFT on a tie: stable }
      begin
        Tmp[Out_] := AIdx[P];
        Inc(P);
      end
      else
      begin
        Tmp[Out_] := AIdx[Q];
        Inc(Q);
      end;
      Inc(Out_);
    end;
    while P <= AMid do
    begin
      Tmp[Out_] := AIdx[P];
      Inc(P);
      Inc(Out_);
    end;
    while Q <= AHi do
    begin
      Tmp[Out_] := AIdx[Q];
      Inc(Q);
      Inc(Out_);
    end;
    for Out_ := ALo to AHi do
      AIdx[Out_] := Tmp[Out_];
  end;

begin
  N := Length(AIdx);
  if N < 2 then
    Exit;
  SetLength(Tmp, N);
  Width := 1;
  while Width < N do
  begin
    L := 0;
    while L < N do
    begin
      Mid := L + Width - 1;
      R := L + 2 * Width - 1;
      if Mid >= N then
        Mid := N - 1;
      if R >= N then
        R := N - 1;
      if Mid < R then
        Merge(L, Mid, R);
      Inc(L, 2 * Width);
    end;
    Width := Width * 2;
  end;
  if AC < 0 then ;   { AC is the column ordinal, kept for the doc comment only }
end;

procedure PermuteColumn(var ACells: array of TSerializable;
  const AIdx: array of Integer);
var
  Tmp: array of TSerializable;
  I: Integer;
begin
  SetLength(Tmp, Length(AIdx));
  for I := 0 to High(AIdx) do
    Tmp[I] := ACells[AIdx[I]];
  for I := 0 to High(AIdx) do
    ACells[I] := Tmp[I];
end;

function TDataFrame.Sort(const ACol: string; ADescending: Boolean): TDataFrame;
var
  C, I, N: Integer;
  Idx: array of Integer;
  Col: array of TSerializable;
begin
  RequireMutable;
  C := ColIndex(ACol);
  if C < 0 then
    Fail('DataFrame.Sort: no column named "' + ACol + '"');
  N := FRows;
  if N < 2 then
    Exit(Self);

  { ONE index array, then every column is permuted by it. The cells themselves
    are 24-byte records - moving them is the cost, and a copy would double it. }
  SetLength(Idx, N);
  for I := 0 to N - 1 do
    Idx[I] := I;
  { Copy the sort key into a local array so the comparator reads it directly. }
  SetLength(Col, N);
  for I := 0 to N - 1 do
    Col[I] := FCells[C][RowAt(I)];
  SortIndices(Idx, C, Col, ADescending);

  { Every column is permuted by the SAME index array. }
  for C := 0 to ColumnCount - 1 do
    PermuteColumn(FCells[C], Idx);

  MaybeCompact;
  Result := Self;
end;

function TDataFrame.Distinct(const ACol: string): TDataFrame;
var
  C, I, Keep, N: Integer;
  Idx: array of Integer;
  Col: array of TSerializable;
  Kids: array of Integer;
begin
  RequireMutable;
  C := ColIndex(ACol);
  if C < 0 then
    Fail('DataFrame.Distinct: no column named "' + ACol + '"');
  N := FRows;
  if N < 2 then
    Exit(Self);

  { Sort by the column, then keep the FIRST of each run - in place, one pass.
    Sorting is the cheap path to distinct without a hash table. }
  SetLength(Idx, N);
  for I := 0 to N - 1 do
    Idx[I] := I;
  SetLength(Col, N);
  for I := 0 to N - 1 do
    Col[I] := FCells[C][RowAt(I)];
  SortIndices(Idx, C, Col, False);

  SetLength(Kids, N);
  Keep := 0;
  for I := 0 to N - 1 do
  begin
    if (Keep = 0) or
       (CmpCells(FCells[C][Idx[I]], FCells[C][Kids[Keep - 1]], False) <> 0) then
    begin
      Kids[Keep] := Idx[I];
      Inc(Keep);
    end;
  end;

  { Compact the columns by the kept indices. }
  SetLength(Idx, Keep);
  for I := 0 to Keep - 1 do
    Idx[I] := Kids[I];
  for C := 0 to ColumnCount - 1 do
    PermuteColumn(FCells[C], Idx);
  FRows := Keep;
  MaybeCompact;
  Result := Self;
end;

{ ---- the group-by iterator and the read-only view (decisions 18, 19) ---- }

function TDataFrame.ViewOf(const AMap: array of Integer): TDataFrame;
var
  I: Integer;
begin
  Result := TDataFrame.Create;
  { A VIEW HAS NO ARENA OF ITS OWN: release the one Create gave it, and leave
    the frame unowned so its destructor is safe. }
  Result.FArena.Done;
  Result.FParent := Self;
  SetLength(Result.FRowMap, Length(AMap));
  for I := 0 to High(AMap) do
  begin
    if (AMap[I] < 0) or (AMap[I] >= FRows) then
      Fail(Format('DataFrame.ViewOf: row %d is out of range', [AMap[I]]));
    { COMPOSE through our own map, so a view of a view resolves to the root. }
    Result.FRowMap[I] := RowAt(AMap[I]);
  end;
  Result.FRows := Length(AMap);
  { Share the columns: a dynamic-array assignment shares the storage, and a
    view never mutates, so nothing copies or writes back. }
  Result.FCells := FCells;
  Result.FColNames := FColNames;
  Result.FColKinds := FColKinds;
end;

function TDataFrame.GroupBy(const ACol: string): TGroupBy;
begin
  Result := TGroupBy.Create(Self, ACol);
end;

constructor TGroupBy.Create(AParent: TDataFrame; const ACol: string);
var
  I, N: Integer;
  Col: array of TSerializable;
begin
  inherited Create;
  FParent := AParent;
  FCol := AParent.ColIndex(ACol);
  if FCol < 0 then
    raise EDataFrame.Create('DataFrame.GroupBy: no column named "' + ACol + '"');
  FPos := 0;
  FCount := 0;
  FStart := 0;
  FKey := ValueNull;
  N := AParent.RowCount;
  SetLength(FIdx, N);
  for I := 0 to N - 1 do
    FIdx[I] := I;
  { SORT THE INDEX ARRAY, NEVER THE FRAME - that is what makes GroupBy
    non-mutating. The same stable merge sort Sort uses, so the group order and
    the null-last rule agree with it. }
  SetLength(Col, N);
  for I := 0 to N - 1 do
    Col[I] := AParent.Cell(FCol, I);
  SortIndices(FIdx, FCol, Col, False);
end;

function TGroupBy.Next: Boolean;
var
  N: Integer;
  K: TSerializable;
begin
  Result := False;
  N := Length(FIdx);
  if FPos >= N then
    Exit;
  FStart := FPos;
  K := FParent.Cell(FCol, FIdx[FPos]);
  FKey := K;
  FCount := 0;
  { One run of equal keys in the sorted index array - contiguous, so the group
    is a slice with no hash table. }
  while (FPos < N) and
        (CmpCells(FParent.Cell(FCol, FIdx[FPos]), K, False) = 0) do
  begin
    Inc(FPos);
    Inc(FCount);
  end;
  Result := True;
end;

function TGroupBy.Group: TDataFrame;
var
  M: array of Integer;
  I: Integer;
begin
  if FCount = 0 then
    Exit(nil);
  SetLength(M, FCount);
  for I := 0 to FCount - 1 do
    M[I] := FIdx[FStart + I];
  { A READ-ONLY FRAME: the group is a TDataFrame too, so Group.GroupBy(...)
    nests and every read/accumulator works on it. }
  Result := FParent.ViewOf(M);
end;

{ ---- the accumulators: one TSerializable scalar each ---- }

function TDataFrame.Count: Int64;
begin
  Result := FRows;
end;

{ The column ordinal, or a NAMED error - an accumulator on a missing column is a
  caller mistake, not a silent zero. }
function TDataFrame.MustFind(const ACol: string): Integer;
begin
  Result := ColIndex(ACol);
  if Result < 0 then
    Fail('DataFrame: no column named "' + ACol + '"');
end;

{ Sum is numeric: an int64 column sums to vkInt64, a double column to vkDouble.
  Summing text is a caller mistake and raises. }
function TDataFrame.Sum(const ACol: string): TSerializable;
var
  C, I: Integer;
  I64: Int64;
  D: Double;
  K: TColumnKind;
begin
  C := MustFind(ACol);
  K := ColumnKind(C);
  if (K = ckText) or (K = ckBool) then
    Fail('DataFrame.Sum: "' + ACol + '" is not a numeric column');
  if K = ckDouble then
  begin
    D := 0;
    for I := 0 to FRows - 1 do
      if FCells[C][RowAt(I)].Kind = vkDouble then
        D := D + FCells[C][RowAt(I)].DoubleVal
      else if FCells[C][RowAt(I)].Kind = vkInt64 then
        D := D + FCells[C][RowAt(I)].Int64Val;
    Exit(ValueDouble(D));
  end;
  I64 := 0;
  for I := 0 to FRows - 1 do
    if FCells[C][RowAt(I)].Kind = vkInt64 then
      I64 := I64 + FCells[C][RowAt(I)].Int64Val;
  Result := ValueInt64(I64);
end;

function TDataFrame.Min(const ACol: string): TSerializable;
var
  C, I: Integer;
  Seen: Boolean;
  BestI: Int64;
  BestD: Double;
  K: TColumnKind;
  V: TSerializable;
begin
  C := MustFind(ACol);
  K := ColumnKind(C);
  Seen := False;
  BestI := 0;
  BestD := 0;
  for I := 0 to FRows - 1 do
  begin
    V := FCells[C][RowAt(I)];
    if V.Kind = vkNull then
      Continue;
    if K = ckDouble then
    begin
      if V.Kind = vkDouble then
      begin
        if (not Seen) or (V.DoubleVal < BestD) then
          BestD := V.DoubleVal;
        Seen := True;
      end
      else if V.Kind = vkInt64 then
      begin
        if (not Seen) or (V.Int64Val < BestD) then
          BestD := V.Int64Val;
        Seen := True;
      end;
    end
    else if V.Kind = vkInt64 then
    begin
      if (not Seen) or (V.Int64Val < BestI) then
        BestI := V.Int64Val;
      Seen := True;
    end;
  end;
  if not Seen then
    Exit(ValueNull);
  if K = ckDouble then
    Result := ValueDouble(BestD)
  else
    Result := ValueInt64(BestI);
end;

function TDataFrame.Max(const ACol: string): TSerializable;
var
  C, I: Integer;
  Seen: Boolean;
  BestI: Int64;
  BestD: Double;
  K: TColumnKind;
  V: TSerializable;
begin
  C := MustFind(ACol);
  K := ColumnKind(C);
  Seen := False;
  BestI := 0;
  BestD := 0;
  for I := 0 to FRows - 1 do
  begin
    V := FCells[C][RowAt(I)];
    if V.Kind = vkNull then
      Continue;
    if K = ckDouble then
    begin
      if V.Kind = vkDouble then
      begin
        if (not Seen) or (V.DoubleVal > BestD) then
          BestD := V.DoubleVal;
        Seen := True;
      end
      else if V.Kind = vkInt64 then
      begin
        if (not Seen) or (V.Int64Val > BestD) then
          BestD := V.Int64Val;
        Seen := True;
      end;
    end
    else if V.Kind = vkInt64 then
    begin
      if (not Seen) or (V.Int64Val > BestI) then
        BestI := V.Int64Val;
      Seen := True;
    end;
  end;
  if not Seen then
    Exit(ValueNull);
  if K = ckDouble then
    Result := ValueDouble(BestD)
  else
    Result := ValueInt64(BestI);
end;

{ Mean is ALWAYS a double, whatever the column's kind. }
function TDataFrame.Mean(const ACol: string): TSerializable;
var
  C, I, N: Integer;
  D: Double;
  K: TColumnKind;
begin
  C := MustFind(ACol);
  K := ColumnKind(C);
  if (K = ckText) or (K = ckBool) then
    Fail('DataFrame.Mean: "' + ACol + '" is not a numeric column');
  D := 0;
  N := 0;
  for I := 0 to FRows - 1 do
    if FCells[C][RowAt(I)].Kind = vkDouble then
    begin
      D := D + FCells[C][RowAt(I)].DoubleVal;
      Inc(N);
    end
    else if FCells[C][RowAt(I)].Kind = vkInt64 then
    begin
      D := D + FCells[C][RowAt(I)].Int64Val;
      Inc(N);
    end;
  if N = 0 then
    Exit(ValueNull);
  Result := ValueDouble(D / N);
end;

function TDataFrame.Any(const APred: TRowPredicate): Boolean;
var
  I: Integer;
begin
  for I := 0 to FRows - 1 do
    if APred(Row(I)) then
      Exit(True);
  Result := False;
end;

function TDataFrame.All(const APred: TRowPredicate): Boolean;
var
  I: Integer;
begin
  for I := 0 to FRows - 1 do
    if not APred(Row(I)) then
      Exit(False);
  Result := True;
end;

{ ---- encoding: the bridge to the existing codecs, with no new one ---- }

function TDataFrame.ToSerializable(AArena: PArena): TSerializable;
var
  I, C: Integer;
  Row: TSerializable;
begin
  { A vkArray of vkMap rows, allocated in AArena - the frame's own storage is
    untouched. ValueCopy puts every cell into AArena, so the result outlives
    this frame if the caller wants it to. }
  Result := ValueAggregate(vkArray);
  for I := 0 to FRows - 1 do
  begin
    Row := ValueAggregate(vkMap);
    for C := 0 to ColumnCount - 1 do
    begin
      ValueAppend(AArena, Row, ValueString(AArena, FColNames[C]));
      ValueAppend(AArena, Row, ValueCopy(AArena, FCells[C][RowAt(I)]));
    end;
    ValueAppend(AArena, Result, Row);
  end;
end;

{ ---- TStreamFrame: a LAZY frame over the current batch of a TRowSource ---- }

constructor TStreamFrame.Create(const ASource: TRowSource);
begin
  inherited Create;
  FSource := ASource;
  FLoadedOnce := False;
end;

{ Pull the next batch and load it as this frame's rows.

  THE FRAME OWNS THE BATCH: each row is copied into the frame's own arena via
  AddRow, so the source's arena may be reset on its next call. One batch is in
  memory at a time - the constant-memory property. Columns are taken from the
  FIRST batch's first row's keys (a stream source does not declare a schema);
  a later batch may differ: a key the columns do not know is IGNORED and a
  column the row omits reads vkNull (decision 22's "absent is null" rule).
  A row that is not a vkMap raises EDataFrame. }
function TStreamFrame.NextBatch: Boolean;
var
  Batch, Row: TSerializable;
  BSt, RSt: PSerializableChunk;
  BIdx, RIdx, C, N: Integer;
  Key, Val: TSerializable;
  RowBuf: array of TSerializable;
  Names: array of string;
  RowCounted: Boolean;
begin
  Result := False;
  if FSource = nil then
    Exit;
  if not FSource.NextBatch(Batch) then
    Exit;

  { Clear the previous batch's ROWS; the columns (and their kinds) survive. }
  Clear;

  { TWO INDEPENDENT ITERATORS: BSt/BIdx walk the BATCH (the vkArray of rows),
    RSt/RIdx walk ONE ROW's pairs. They must not share state. }

  { THE COLUMNS COME FROM THE FIRST ROW'S KEYS - a stream source declares no
    schema. Declared once (ColumnCount = 0), then reused for every batch.
    THE KIND IS CHECKED FIRST: a non-map first row used to skip the declaration
    entirely and return True with no columns (decision 22 promises a raise). }
  if ColumnCount = 0 then
  begin
    BSt := nil; BIdx := 0;
    if ValueNext(Batch, BSt, BIdx, Row) then
    begin
      if Row.Kind <> vkMap then
        Fail('StreamFrame: a batch row is not a vkMap');
      N := 0;
      RSt := nil; RIdx := 0;
      while ValueNext(Row, RSt, RIdx, Key) do
      begin
        if not ValueNext(Row, RSt, RIdx, Val) then
          Break;
        SetLength(Names, N + 1);
        Names[N] := SliceText(SliceOf(Key.Data, Key.DataLen));
        Inc(N);
      end;
      for C := 0 to N - 1 do
        AddColumn(Names[C], ckAny);
    end;
  end;

  { LOAD EVERY ROW: read the pairs by name into column order. AddRow COPIES
    into the frame's own arena, so the source may reset its arena next call. }
  RowCounted := ColumnCount > 0;
  if RowCounted then
  begin
    SetLength(RowBuf, ColumnCount);
    BSt := nil; BIdx := 0;
    while ValueNext(Batch, BSt, BIdx, Row) do
    begin
      if Row.Kind <> vkMap then
        Fail('StreamFrame: a batch row is not a vkMap');
      for C := 0 to ColumnCount - 1 do
        RowBuf[C] := ValueNull;
      RSt := nil; RIdx := 0;
      while ValueNext(Row, RSt, RIdx, Key) do
      begin
        if not ValueNext(Row, RSt, RIdx, Val) then
          Break;
        C := ColIndex(SliceText(SliceOf(Key.Data, Key.DataLen)));
        if C >= 0 then
          RowBuf[C] := Val;
      end;
      AddRow(RowBuf);
    end;
  end;
  Result := True;
end;

function TStreamFrame.Sort(const ACol: string; ADescending: Boolean): TDataFrame;
begin
  raise EBlockingOperator.Create('StreamFrame.Sort: sorting needs the whole ' +
    'set; a stream frame holds one batch. Use TDataFrame.');
  Result := nil;
end;

function TStreamFrame.Distinct(const ACol: string): TDataFrame;
begin
  raise EBlockingOperator.Create('StreamFrame.Distinct: distinct needs the ' +
    'whole set; a stream frame holds one batch. Use TDataFrame.');
  Result := nil;
end;

function TStreamFrame.GroupBy(const ACol: string): TGroupBy;
begin
  raise EBlockingOperator.Create('StreamFrame.GroupBy: grouping needs the ' +
    'whole set; a stream frame holds one batch. Use TDataFrame.');
  Result := nil;
end;


end.
