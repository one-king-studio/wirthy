unit Wirthy.DataFrame.Test;
{ Tests for TDataFrame (docs/features/Data_Frame/).

  THE SHAPE, PHASE 2 OF THE TODO. A frame is column-major: each column is its
  own contiguous array, and a row is a VIEW over the columns - never stored as a
  map. These tests assert that shape (the accessors and the view) and the
  ownership rule that makes a frame safe to keep: AddRow COPIES, so the
  producer's arena may be reset straight afterwards.

  The transforms, accumulators and ToSerializable are later phases. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json,
  Wirthy.DataFrame;

type
  TDataFrameTest = class(TTestCase)
  private
    FArena: TArena;
    function AText(const AText: AnsiString): TSerializable;
    { A three-row frame: id (1,2,3), name (a,b,c), amount (10.5, 20.5, 30.5). }
    function ThreeRows: TDataFrame;
    { The callbacks the transforms take: a predicate and a derived value. }
    function IsEven(const ARow: TRowView): Boolean;
    function IdPlusAmount(const ARow: TRowView): TSerializable;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { ---- the shape ---- }
    procedure AddColumnAndAddRowBuildTheShape;
    procedure ColumnKindIsDeclaredOrDefaulted;
    procedure ColumnKindIsInferredFromTheFirstValue;
    procedure ColIndexFindsAColumnAndIsMinusOneWhenAbsent;

    { ---- reading: the row is a view ---- }
    procedure CellAndRowViewAgree;
    procedure ARowViewReadsByName;
    procedure RowViewValueOnAMissingColumnIsNull;
    procedure RowViewHasReportsPresence;
    procedure AnOutOfRangeCellRaises;

    { ---- ownership: AddRow copies ---- }
    procedure AddRowCopiesSoTheProducersArenaMayBeReset;
    procedure ClearEmptiesRowsAndKeepsColumns;

    { ---- the transforms: each returns a NEW frame, the source is intact ---- }
    procedure FilterKeepsAndDrops;
    procedure FilterLeavesTheSourceIntact;
    procedure SelectProjectsAndKeepsKinds;
    procedure DropRemovesAColumn;
    procedure RenameChangesOneName;
    procedure RenameCollisionRaises;
    procedure DeriveAppendsAColumn;
    procedure CastReTypesAColumn;
    procedure FillNullReplacesNulls;
    procedure LimitStopsAtN;
    procedure AThreeStageChainEqualsTheStagesByHand;
    procedure AMissingColumnRaises;

    { ---- the accumulators: one TSerializable scalar each ---- }
    procedure CountIsTheRowCount;
    procedure SumAddsAnIntegerColumn;
    procedure SumOnADoubleColumnAnswersADouble;
    procedure MinAndMaxAcrossAKind;
    procedure MeanIsADouble;
    procedure AnyAndAllShortCircuitOnAPredicate;
    procedure SumOnATextColumnRaises;
    procedure AnAccumulatorOnAMissingColumnRaises;

    { ---- encoding: ToSerializable -> JsonEncode ---- }
    procedure ToSerializableIsAnArrayOfMaps;
    procedure ToSerializableEncodesToJSONText;
    procedure AnEmptyFrameEncodesAsAnEmptyArray;
  end;

implementation

procedure TDataFrameTest.SetUp;
begin
  FArena.Init(1 shl 16, False);
end;

procedure TDataFrameTest.TearDown;
begin
  FArena.Done;
end;

function TDataFrameTest.AText(const AText: AnsiString): TSerializable;
begin
  Result := ValueBytesOf(@FArena, AText);
end;

procedure TDataFrameTest.AddColumnAndAddRowBuildTheShape;
var
  F: TDataFrame;
begin
  F := TDataFrame.Create;
  try
    AssertEquals('an empty frame has no rows', 0, F.RowCount);
    AssertEquals('and no columns', 0, F.ColumnCount);

    F.AddColumn('id', ckInt64);
    F.AddColumn('name', ckText);
    AssertEquals('two columns', 2, F.ColumnCount);
    AssertEquals('first name', 'id', F.ColumnName(0));
    AssertEquals('second name', 'name', F.ColumnName(1));

    F.AddRow([ValueInt64(1), AText('ada')]);
    F.AddRow([ValueInt64(2), AText('grace')]);
    AssertEquals('two rows', 2, F.RowCount);
    AssertEquals('the first cell', Int64(1), F.Cell(0, 0).Int64Val);
    AssertEquals('the second row', Int64(2), F.Cell(0, 1).Int64Val);
    AssertTrue('the text is intact',
      SliceText(SliceOf(F.Cell(1, 0).Data, F.Cell(1, 0).DataLen)) = 'ada');
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.ColumnKindIsDeclaredOrDefaulted;
var
  F: TDataFrame;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('n', ckInt64);
    F.AddColumn('anything');
    AssertEquals('declared', Ord(ckInt64), Ord(F.ColumnKind(0)));
    AssertEquals('default', Ord(ckAny), Ord(F.ColumnKind(1)));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.ColumnKindIsInferredFromTheFirstValue;
var
  F: TDataFrame;
begin
  { A source that does not know its field types can still get a useful kind:
    the FIRST non-null value sets it, and it is not re-set afterwards. }
  F := TDataFrame.Create;
  try
    F.AddColumn('a');          { ckAny - undeclared }
    F.AddColumn('b');
    F.AddColumn('c');
    F.AddRow([ValueInt64(5), ValueDouble(1.5), AText('x')]);
    AssertEquals('int64 inferred', Ord(ckInt64), Ord(F.ColumnKind(0)));
    AssertEquals('double inferred', Ord(ckDouble), Ord(F.ColumnKind(1)));
    AssertEquals('text inferred', Ord(ckText), Ord(F.ColumnKind(2)));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.ColIndexFindsAColumnAndIsMinusOneWhenAbsent;
var
  F: TDataFrame;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddColumn('name', ckText);
    AssertEquals('finds id', 0, F.ColIndex('id'));
    AssertEquals('finds name', 1, F.ColIndex('name'));
    AssertEquals('absent is -1', -1, F.ColIndex('nope'));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.CellAndRowViewAgree;
var
  F: TDataFrame;
  V: TRowView;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddColumn('name', ckText);
    F.AddRow([ValueInt64(7), AText('seven')]);
    V := F.Row(0);
    AssertEquals('by ordinal agrees with Cell', Int64(7), V.ValueAt(0).Int64Val);
    AssertEquals('and with the second column', Int64(7), F.Cell(0, 0).Int64Val);
    AssertTrue('text agrees',
      SliceText(SliceOf(V.ValueAt(1).Data, V.ValueAt(1).DataLen)) = 'seven');
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.ARowViewReadsByName;
var
  F: TDataFrame;
  V: TRowView;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddColumn('name', ckText);
    F.AddRow([ValueInt64(8), AText('eight')]);
    V := F.Row(0);
    AssertEquals('by name', Int64(8), V.Value('id').Int64Val);
    AssertTrue('the text by name',
      SliceText(SliceOf(V.Value('name').Data, V.Value('name').DataLen)) = 'eight');
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.RowViewValueOnAMissingColumnIsNull;
var
  F: TDataFrame;
  V: TRowView;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddRow([ValueInt64(1)]);
    V := F.Row(0);
    AssertEquals('a missing name is vkNull, not an error',
      Ord(vkNull), Ord(V.Value('nope').Kind));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.RowViewHasReportsPresence;
var
  F: TDataFrame;
  V: TRowView;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddRow([ValueInt64(1)]);
    V := F.Row(0);
    AssertTrue('present', V.Has('id'));
    AssertFalse('absent', V.Has('nope'));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AnOutOfRangeCellRaises;
var
  F: TDataFrame;
  Raised: Boolean;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddRow([ValueInt64(1)]);
    Raised := False;
    try
      F.Cell(5, 0);
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a bad column ordinal raises', Raised);

    Raised := False;
    try
      F.Cell(0, 9);
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a bad row index raises', Raised);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AddRowCopiesSoTheProducersArenaMayBeReset;
var
  Src: TArena;
  F: TDataFrame;
  V: TSerializable;
begin
  Src.Init(4096, False);
  try
    V := ValueBytesOf(@Src, 'from the producer');
    F := TDataFrame.Create;
    try
      F.AddColumn('t', ckText);
      F.AddRow([V]);
      { THE OWNERSHIP RULE. The producer's arena is reset and scribbled over;
        the frame must still read. }
      Src.Reset;
      FillChar(Src.Base^, 64, $FF);
      AssertTrue('the frame still owns its copy',
        SliceText(SliceOf(F.Cell(0, 0).Data, F.Cell(0, 0).DataLen)) = 'from the producer');
    finally
      F.Free;
    end;
  finally
    Src.Done;
  end;
end;

procedure TDataFrameTest.ClearEmptiesRowsAndKeepsColumns;
var
  F: TDataFrame;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddRow([ValueInt64(1)]);
    F.AddRow([ValueInt64(2)]);
    F.Clear;
    AssertEquals('no rows', 0, F.RowCount);
    AssertEquals('columns are kept', 1, F.ColumnCount);
    F.AddRow([ValueInt64(3)]);
    AssertEquals('and a row can be added again', 1, F.RowCount);
    AssertEquals('with the right value', Int64(3), F.Cell(0, 0).Int64Val);
  finally
    F.Free;
  end;
end;

{ ---- the helpers the transform tests share ---- }

function TDataFrameTest.ThreeRows: TDataFrame;
begin
  Result := TDataFrame.Create;
  Result.AddColumn('id', ckInt64);
  Result.AddColumn('name', ckText);
  Result.AddColumn('amount', ckDouble);
  Result.AddRow([ValueInt64(1), AText('a'), ValueDouble(10.5)]);
  Result.AddRow([ValueInt64(2), AText('b'), ValueDouble(20.5)]);
  Result.AddRow([ValueInt64(3), AText('c'), ValueDouble(30.5)]);
end;

function TDataFrameTest.IsEven(const ARow: TRowView): Boolean;
begin
  Result := (ARow.Value('id').Int64Val mod 2) = 0;
end;

function TDataFrameTest.IdPlusAmount(const ARow: TRowView): TSerializable;
begin
  Result := ValueInt64(ARow.Value('id').Int64Val +
    Trunc(ARow.Value('amount').DoubleVal));
end;

{ ---- the transforms ---- }

procedure TDataFrameTest.FilterKeepsAndDrops;
var
  F, K: TDataFrame;
begin
  F := ThreeRows;
  try
    K := F.Filter(IsEven);
    try
      AssertEquals('one row survives', 1, K.RowCount);
      AssertEquals('and it is id 2', Int64(2), K.Cell(0, 0).Int64Val);
      AssertEquals('with its name', 'b',
        SliceText(SliceOf(K.Cell(1, 0).Data, K.Cell(1, 0).DataLen)));
      AssertEquals('columns are kept', 3, K.ColumnCount);
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.FilterLeavesTheSourceIntact;
var
  F, K: TDataFrame;
begin
  { A transform returns a NEW frame; the source must be untouched, so it can be
    transformed again or kept. }
  F := ThreeRows;
  try
    K := F.Filter(IsEven);
    try
      AssertEquals('the source still has three rows', 3, F.RowCount);
      AssertEquals('and its first row is unchanged', Int64(1), F.Cell(0, 0).Int64Val);
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SelectProjectsAndKeepsKinds;
var
  F, K: TDataFrame;
begin
  F := ThreeRows;
  try
    K := F.Select(['name', 'id']);
    try
      AssertEquals('two columns', 2, K.ColumnCount);
      AssertEquals('the first is name', 'name', K.ColumnName(0));
      AssertEquals('the second is id', 'id', K.ColumnName(1));
      AssertEquals('kinds follow the columns', Ord(ckText), Ord(K.ColumnKind(0)));
      AssertEquals('and the second kind', Ord(ckInt64), Ord(K.ColumnKind(1)));
      AssertEquals('all rows are kept', 3, K.RowCount);
      AssertEquals('the projection is right', Int64(3), K.Cell(1, 2).Int64Val);
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.DropRemovesAColumn;
var
  F, K: TDataFrame;
begin
  F := ThreeRows;
  try
    K := F.Drop(['name']);
    try
      AssertEquals('two columns left', 2, K.ColumnCount);
      AssertEquals('id first', 'id', K.ColumnName(0));
      AssertEquals('amount second', 'amount', K.ColumnName(1));
      AssertEquals('the rows survived', 3, K.RowCount);
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.RenameChangesOneName;
var
  F, K: TDataFrame;
begin
  F := ThreeRows;
  try
    K := F.Rename('name', 'label');
    try
      AssertEquals('the new name is there', 'label', K.ColumnName(1));
      AssertEquals('id is untouched', 'id', K.ColumnName(0));
      AssertEquals('and the rows are the same', 'b',
        SliceText(SliceOf(K.Cell(1, 1).Data, K.Cell(1, 1).DataLen)));
      AssertEquals('the source is untouched', 'name', F.ColumnName(1));
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.RenameCollisionRaises;
var
  F, K: TDataFrame;
  Raised: Boolean;
begin
  F := ThreeRows;
  try
    Raised := False;
    K := nil;
    try
      K := F.Rename('name', 'id');    { 'id' already exists }
    except
      on E: EDataFrame do
        Raised := True;
    end;
    K.Free;
    AssertTrue('a rename collision raises', Raised);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.DeriveAppendsAColumn;
var
  F, K: TDataFrame;
begin
  F := ThreeRows;
  try
    K := F.Derive('total', IdPlusAmount, ckInt64);
    try
      AssertEquals('four columns', 4, K.ColumnCount);
      AssertEquals('the derived name', 'total', K.ColumnName(3));
      AssertEquals('the derived kind', Ord(ckInt64), Ord(K.ColumnKind(3)));
      { 1 + 10, 2 + 20, 3 + 30 }
      AssertEquals('row 0', Int64(11), K.Cell(3, 0).Int64Val);
      AssertEquals('row 1', Int64(22), K.Cell(3, 1).Int64Val);
      AssertEquals('row 2', Int64(33), K.Cell(3, 2).Int64Val);
      AssertEquals('the source has three columns', 3, F.ColumnCount);
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.CastReTypesAColumn;
var
  F, K: TDataFrame;
begin
  { Cast one column from text to int64; a value that will not convert becomes
    vkNull and the row count is preserved. }
  F := TDataFrame.Create;
  try
    F.AddColumn('n', ckText);
    F.AddRow([AText('42')]);
    F.AddRow([AText('not a number')]);
    K := F.Cast('n', ckInt64);
    try
      AssertEquals('kind is now int64', Ord(ckInt64), Ord(K.ColumnKind(0)));
      AssertEquals('all rows survive', 2, K.RowCount);
      AssertEquals('42 converted', Int64(42), K.Cell(0, 0).Int64Val);
      AssertEquals('the bad value became null', Ord(vkNull), Ord(K.Cell(0, 1).Kind));
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.FillNullReplacesNulls;
var
  F, K: TDataFrame;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('n', ckInt64);
    F.AddRow([ValueInt64(1)]);
    F.AddRow([ValueNull]);
    K := F.FillNull('n', ValueInt64(0));
    try
      AssertEquals('the present value is untouched', Int64(1), K.Cell(0, 0).Int64Val);
      AssertEquals('the null is filled', Int64(0), K.Cell(0, 1).Int64Val);
      AssertEquals('the source still has the null', Ord(vkNull), Ord(F.Cell(0, 1).Kind));
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.LimitStopsAtN;
var
  F, K: TDataFrame;
begin
  F := ThreeRows;
  try
    K := F.Limit(2);
    try
      AssertEquals('two rows', 2, K.RowCount);
      AssertEquals('the first', Int64(1), K.Cell(0, 0).Int64Val);
      AssertEquals('the second', Int64(2), K.Cell(0, 1).Int64Val);
    finally
      K.Free;
    end;
    K := F.Limit(99);
    try
      AssertEquals('a limit past the end is all of them', 3, K.RowCount);
    finally
      K.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AThreeStageChainEqualsTheStagesByHand;
var
  F, Stage1, Stage2, Chained: TDataFrame;
  I: Integer;
begin
  { Filter, then Derive, then Select - the stages applied step by step must
    equal the same stages applied by hand, and each stage must be freed.

    NOT A FLUENT CHAIN: `F.Filter(p).Derive(...).Select(...)` (or reassigning
    one variable) LEAKS every intermediate frame - each transform returns a NEW
    TDataFrame. The leak gate caught exactly that in this test. That is a real
    footgun in the API, recorded in the SPEC: a caller must hold and free each
    stage, and a fluent form would need an owned-chain helper. }
  F := ThreeRows;
  try
    Stage1 := F.Filter(IsEven);
    Stage2 := Stage1.Derive('total', IdPlusAmount, ckInt64);
    Chained := Stage2.Select(['id', 'total']);
    try
      AssertEquals('one row survives the filter', 1, Stage1.RowCount);
      AssertEquals('two stages of columns', 4, Stage2.ColumnCount);
      AssertEquals('the chain has two columns', 2, Chained.ColumnCount);
      for I := 0 to Chained.RowCount - 1 do
      begin
        { 1 row only (id 2): total = 2 + 20 = 22 }
        AssertEquals('the id at row ' + IntToStr(I), Int64(2),
          Chained.Cell(0, I).Int64Val);
        AssertEquals('the total at row ' + IntToStr(I), Int64(22),
          Chained.Cell(1, I).Int64Val);
      end;
    finally
      Chained.Free;
      Stage2.Free;
      Stage1.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AMissingColumnRaises;
var
  F: TDataFrame;
  Raised: Boolean;
begin
  F := ThreeRows;
  try
    Raised := False;
    try
      F.Select(['no such column']).Free;
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a select of a missing column raises', Raised);

    Raised := False;
    try
      F.Drop(['nope']).Free;
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a drop of a missing column raises', Raised);

    Raised := False;
    try
      F.Rename('nope', 'x').Free;
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a rename of a missing column raises', Raised);
  finally
    F.Free;
  end;
end;

{ ---- the accumulators: one TSerializable scalar each ---- }

procedure TDataFrameTest.CountIsTheRowCount;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    AssertEquals('three rows', Int64(3), F.Count);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SumAddsAnIntegerColumn;
var
  F: TDataFrame;
  R: TSerializable;
begin
  { ThreeRows: id = 1, 2, 3 -> 6. }
  F := ThreeRows;
  try
    R := F.Sum('id');
    AssertEquals('the right kind', Ord(vkInt64), Ord(R.Kind));
    AssertEquals('the sum', Int64(6), R.Int64Val);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SumOnADoubleColumnAnswersADouble;
var
  F: TDataFrame;
  R: TSerializable;
begin
  { ThreeRows: amount = 10.5, 20.5, 30.5 -> 61.5. }
  F := ThreeRows;
  try
    R := F.Sum('amount');
    AssertEquals('a double column sums to a double', Ord(vkDouble), Ord(R.Kind));
    AssertEquals('the sum', 61.5, R.DoubleVal);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.MinAndMaxAcrossAKind;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    AssertEquals('min id', Int64(1), F.Min('id').Int64Val);
    AssertEquals('max id', Int64(3), F.Max('id').Int64Val);
    AssertEquals('min amount', 10.5, F.Min('amount').DoubleVal);
    AssertEquals('max amount', 30.5, F.Max('amount').DoubleVal);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.MeanIsADouble;
var
  F: TDataFrame;
  R: TSerializable;
begin
  { ThreeRows: id 1+2+3 = 6 / 3 = 2.0, as a DOUBLE whatever the column's kind. }
  F := ThreeRows;
  try
    R := F.Mean('id');
    AssertEquals('mean of an int column is still a double', Ord(vkDouble),
      Ord(R.Kind));
    AssertEquals('the mean', 2.0, R.DoubleVal);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AnyAndAllShortCircuitOnAPredicate;
var
  F: TDataFrame;
begin
  { IsEven: rows 1(even), 2(even) are even; 3 is odd. Any -> True; All -> False. }
  F := ThreeRows;
  try
    AssertTrue('some row is even', F.Any(IsEven));
    AssertFalse('not every row is even', F.All(IsEven));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SumOnATextColumnRaises;
var
  F: TDataFrame;
  Raised: Boolean;
begin
  { A named error, not a silent zero: summing text is a caller mistake. }
  F := ThreeRows;
  try
    Raised := False;
    try
      F.Sum('name');
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a sum on a text column raises', Raised);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AnAccumulatorOnAMissingColumnRaises;
var
  F: TDataFrame;
  Raised: Boolean;
begin
  F := ThreeRows;
  try
    Raised := False;
    try
      F.Sum('nope');
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a sum on a missing column raises', Raised);

    Raised := False;
    try
      F.Mean('nope');
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a mean on a missing column raises', Raised);
  finally
    F.Free;
  end;
end;

{ ---- encoding: ToSerializable -> JsonEncode ---- }

procedure TDataFrameTest.ToSerializableIsAnArrayOfMaps;
var
  F: TDataFrame;
  Doc: TSerializable;
  State: PSerializableChunk;
  Idx, N: Integer;
  Item: TSerializable;
begin
  { A vkArray of vkMap rows, in the CALLER's arena. }
  F := ThreeRows;
  try
    Doc := F.ToSerializable(@FArena);
    AssertEquals('an array', Ord(vkArray), Ord(Doc.Kind));
    AssertEquals('three rows', 3, Doc.Total);
    State := nil; Idx := 0; N := 0;
    while ValueNext(Doc, State, Idx, Item) do
    begin
      AssertEquals('each item is a map', Ord(vkMap), Ord(Item.Kind));
      AssertEquals('a map of three columns', 6, Item.Total);   { key+value x3 }
      Inc(N);
    end;
    AssertEquals('three maps', 3, N);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.ToSerializableEncodesToJSONText;
var
  F: TDataFrame;
  Doc: TSerializable;
  Buf: array[0..4095] of Byte;
  N: PtrUInt;
  E: TJsonError;
  Text: AnsiString;
begin
  { THE BRIDGE, asserted as TEXT - not a row count. The whole point of the
    feature is that a frame encodes with the EXISTING codec, no new one. }
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddColumn('name', ckText);
    F.AddRow([ValueInt64(1), AText('ada')]);
    F.AddRow([ValueInt64(2), AText('grace')]);
    Doc := F.ToSerializable(@FArena);
    AssertTrue('encoded', JsonEncode(TJsonValue(Doc), @Buf[0], SizeOf(Buf),
      N, E));
    SetLength(Text, N);
    if N > 0 then
      Move(Buf[0], Text[1], N);
    AssertEquals('the JSON text',
      '[{"id":1,"name":"ada"},{"id":2,"name":"grace"}]', string(Text));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AnEmptyFrameEncodesAsAnEmptyArray;
var
  F: TDataFrame;
  Doc: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
  Text: AnsiString;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    Doc := F.ToSerializable(@FArena);
    AssertTrue('encoded', JsonEncode(TJsonValue(Doc), @Buf[0], SizeOf(Buf),
      N, E));
    SetLength(Text, N);
    if N > 0 then
      Move(Buf[0], Text[1], N);
    AssertEquals('an empty array', '[]', string(Text));
  finally
    F.Free;
  end;
end;

initialization
  RegisterTest(TDataFrameTest);
end.
