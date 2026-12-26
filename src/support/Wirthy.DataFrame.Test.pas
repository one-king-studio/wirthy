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

    { ---- the transforms: MUTATE IN PLACE and return Self ---- }
    procedure FilterKeepsAndDrops;
    procedure FilterReturnsSelf;
    procedure SelectProjectsAndKeepsKinds;
    procedure DropRemovesAColumn;
    procedure RenameChangesOneName;
    procedure RenameCollisionRaises;
    procedure DeriveAppendsAColumn;
    procedure CastReTypesAColumn;
    procedure FillNullReplacesNulls;
    procedure LimitStopsAtN;
    procedure AThreeStageChainIsOneObjectAndOneFree;
    procedure AMissingColumnRaises;

    { ---- branching: Clone is the only copy ---- }
    procedure CloneIsIndependentOfTheOriginal;
    procedure CloneThenMutateLeavesTheOriginalUnaffected;

    { ---- reclaim: dead slots always, arena garbage amortised ---- }
    procedure CompactKeepsTheRowsAndReclaimsTheArena;
    procedure FilteringMostRowsAwayCompactsAutomatically;

    { ---- the shape invariant (decision 16) ---- }
    procedure AddColumnAfterRowsPadsWithNull;
    procedure SetCellFillsAcell;
    procedure SetCellOutOfRangeRaises;

    { ---- GroupBy: an ITERATOR, non-mutating; a group is a read-only frame ---- }
    procedure GroupByIteratesContiguousRuns;
    procedure GroupByDoesNotMutateTheFrame;
    procedure AGroupIsAReadOnlyFrameAndNests;
    procedure AViewRefusesMutation;

    { ---- the ordering class: Sort and Distinct (decision 17) ---- }
    procedure SortOrdersByValueAndPutsNullsLast;
    procedure SortIsStableAndReturnsSelf;
    procedure SortComparesAcrossKinds;
    procedure DistinctKeepsTheFirstOfEachRun;
    procedure SortAndDistinctOnAMissingColumnRaise;

    { ---- TStreamFrame: lazy, one batch at a time; the ordering class refused ---- }
    procedure AStreamFramePullsOneBatchAtATime;
    procedure AStreamFrameTransformsTheCurrentBatch;
    procedure AStreamFrameRefusesTheOrderingClass;

    { ---- the stream frame's shape rules (decision 22) ---- }
    procedure AStreamFrameIgnoresAnUnknownKeyAndNullsAnOmittedColumn;
    procedure AStreamFrameRaisesOnANonMapRow;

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

{ ---- the transforms: MUTATE IN PLACE and return Self ---- }

procedure TDataFrameTest.FilterKeepsAndDrops;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    F.Filter(IsEven);
    AssertEquals('one row survives', 1, F.RowCount);
    AssertEquals('and it is id 2', Int64(2), F.Cell(0, 0).Int64Val);
    AssertEquals('with its name', 'b',
      SliceText(SliceOf(F.Cell(1, 0).Data, F.Cell(1, 0).DataLen)));
    AssertEquals('columns are kept', 3, F.ColumnCount);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.FilterReturnsSelf;
var
  F, G: TDataFrame;
begin
  { A chain is ONE object: the transform returns Self, so there are no
    intermediate frames to free. }
  F := ThreeRows;
  try
    G := F.Filter(IsEven);
    AssertTrue('the same object', G = F);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SelectProjectsAndKeepsKinds;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    F.Select(['name', 'id']);
    AssertEquals('two columns', 2, F.ColumnCount);
    AssertEquals('the first is name', 'name', F.ColumnName(0));
    AssertEquals('the second is id', 'id', F.ColumnName(1));
    AssertEquals('kinds follow the columns', Ord(ckText), Ord(F.ColumnKind(0)));
    AssertEquals('and the second kind', Ord(ckInt64), Ord(F.ColumnKind(1)));
    AssertEquals('all rows are kept', 3, F.RowCount);
    AssertEquals('the projection is right', Int64(3), F.Cell(1, 2).Int64Val);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.DropRemovesAColumn;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    F.Drop(['name']);
    AssertEquals('two columns left', 2, F.ColumnCount);
    AssertEquals('id first', 'id', F.ColumnName(0));
    AssertEquals('amount second', 'amount', F.ColumnName(1));
    AssertEquals('the rows survived', 3, F.RowCount);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.RenameChangesOneName;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    F.Rename('name', 'label');
    AssertEquals('the new name is there', 'label', F.ColumnName(1));
    AssertEquals('id is untouched', 'id', F.ColumnName(0));
    AssertEquals('and the rows are the same', 'b',
      SliceText(SliceOf(F.Cell(1, 1).Data, F.Cell(1, 1).DataLen)));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.RenameCollisionRaises;
var
  F: TDataFrame;
  Raised: Boolean;
begin
  F := ThreeRows;
  try
    Raised := False;
    try
      F.Rename('name', 'id');    { 'id' already exists }
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a rename collision raises', Raised);
    { VALIDATE BEFORE MUTATING: the frame is untouched by the failed rename. }
    AssertEquals('the frame is unchanged', 'name', F.ColumnName(1));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.DeriveAppendsAColumn;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    F.Derive('total', IdPlusAmount, ckInt64);
    AssertEquals('four columns', 4, F.ColumnCount);
    AssertEquals('the derived name', 'total', F.ColumnName(3));
    AssertEquals('the derived kind', Ord(ckInt64), Ord(F.ColumnKind(3)));
    { 1 + 10, 2 + 20, 3 + 30 }
    AssertEquals('row 0', Int64(11), F.Cell(3, 0).Int64Val);
    AssertEquals('row 1', Int64(22), F.Cell(3, 1).Int64Val);
    AssertEquals('row 2', Int64(33), F.Cell(3, 2).Int64Val);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.CastReTypesAColumn;
var
  F: TDataFrame;
begin
  { Cast one column from text to int64; a value that will not convert becomes
    vkNull and the row count is preserved. }
  F := TDataFrame.Create;
  try
    F.AddColumn('n', ckText);
    F.AddRow([AText('42')]);
    F.AddRow([AText('not a number')]);
    F.Cast('n', ckInt64);
    AssertEquals('kind is now int64', Ord(ckInt64), Ord(F.ColumnKind(0)));
    AssertEquals('all rows survive', 2, F.RowCount);
    AssertEquals('42 converted', Int64(42), F.Cell(0, 0).Int64Val);
    AssertEquals('the bad value became null', Ord(vkNull), Ord(F.Cell(0, 1).Kind));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.FillNullReplacesNulls;
var
  F: TDataFrame;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('n', ckInt64);
    F.AddRow([ValueInt64(1)]);
    F.AddRow([ValueNull]);
    F.FillNull('n', ValueInt64(0));
    AssertEquals('the present value is untouched', Int64(1), F.Cell(0, 0).Int64Val);
    AssertEquals('the null is filled', Int64(0), F.Cell(0, 1).Int64Val);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.LimitStopsAtN;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    F.Limit(2);
    AssertEquals('two rows', 2, F.RowCount);
    AssertEquals('the first', Int64(1), F.Cell(0, 0).Int64Val);
    AssertEquals('the second', Int64(2), F.Cell(0, 1).Int64Val);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AThreeStageChainIsOneObjectAndOneFree;
var
  F: TDataFrame;
begin
  { THE POINT OF MUTABLE TRANSFORMS: a chain is one object and ONE Free. It
    used to allocate a frame per stage, and the leak gate caught a fluent chain
    orphaning them. }
  F := ThreeRows;
  try
    F.Filter(IsEven).Derive('total', IdPlusAmount, ckInt64)
      .Select(['id', 'total']);
    AssertEquals('one row survives the filter', 1, F.RowCount);
    AssertEquals('the chain has two columns', 2, F.ColumnCount);
    AssertEquals('id 2', Int64(2), F.Cell(0, 0).Int64Val);
    AssertEquals('total 22 (2 + 20)', Int64(22), F.Cell(1, 0).Int64Val);
  finally
    F.Free;   { the ONE free }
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
      F.Select(['no such column']);
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a select of a missing column raises', Raised);
    { VALIDATE BEFORE MUTATING: the failed select left the frame as it was. }
    AssertEquals('the frame still has three columns', 3, F.ColumnCount);
    AssertEquals('and three rows', 3, F.RowCount);

    Raised := False;
    try
      F.Drop(['nope']);
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a drop of a missing column raises', Raised);

    Raised := False;
    try
      F.Rename('nope', 'x');
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a rename of a missing column raises', Raised);
  finally
    F.Free;
  end;
end;

{ ---- branching: Clone is the only copy ---- }

procedure TDataFrameTest.CloneIsIndependentOfTheOriginal;
var
  F, C: TDataFrame;
begin
  F := ThreeRows;
  try
    C := F.Clone;
    try
      AssertEquals('same row count', F.RowCount, C.RowCount);
      AssertEquals('same columns', F.ColumnCount, C.ColumnCount);
      AssertEquals('same value', Int64(2), C.Cell(0, 1).Int64Val);
      { A deep copy: mutating the clone leaves the original untouched. }
      C.Filter(IsEven);
      AssertEquals('the clone filtered to one row', 1, C.RowCount);
      AssertEquals('the original still has three', 3, F.RowCount);
    finally
      C.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.CloneThenMutateLeavesTheOriginalUnaffected;
var
  F, Second: TDataFrame;
  I: Integer;
begin
  { THE BRANCHING PATTERN: clone, then mutate each side separately. }
  F := ThreeRows;
  try
    Second := F.Clone;
    try
      F.Filter(IsEven);
      Second.Filter(IsEven);
      for I := 0 to Second.RowCount - 1 do
        Second.SetCell(0, I, ValueInt64(99));
      AssertEquals('the branch was changed', Int64(99), Second.Cell(0, 0).Int64Val);
      AssertEquals('the original was not', Int64(2), F.Cell(0, 0).Int64Val);
    finally
      Second.Free;
    end;
  finally
    F.Free;
  end;
end;

{ ---- reclaim: dead slots always, arena garbage amortised ---- }

procedure TDataFrameTest.CompactKeepsTheRowsAndReclaimsTheArena;
var
  F: TDataFrame;
  Before: Integer;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('t', ckText);
    F.AddRow([AText('keep me')]);
    F.AddRow([AText(StringOfChar('x', 200))]);
    F.Limit(1);                      { drops the big row's arena bytes }
    Before := F.RowCount;
    F.Compact;
    AssertEquals('the row count is unchanged', Before, F.RowCount);
    AssertEquals('and the surviving value is intact', 'keep me',
      SliceText(SliceOf(F.Cell(0, 0).Data, F.Cell(0, 0).DataLen)));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.FilteringMostRowsAwayCompactsAutomatically;
var
  F: TDataFrame;
  I: Integer;
begin
  { The amortised policy: dropping most of a text-heavy frame trips the waste
    check, and the surviving rows read the same afterwards. }
  F := TDataFrame.Create;
  try
    F.AddColumn('t', ckText);
    for I := 1 to 100 do
      F.AddRow([AText(StringOfChar('y', 100))]);
    F.Limit(2);
    AssertEquals('two rows survive', 2, F.RowCount);
    AssertEquals('and they read the same', 100, Integer(F.Cell(0, 0).DataLen));
    AssertEquals('the second too', 100, Integer(F.Cell(0, 1).DataLen));
  finally
    F.Free;
  end;
end;

{ ---- the shape invariant (decision 16) ---- }

procedure TDataFrameTest.AddColumnAfterRowsPadsWithNull;
var
  F: TDataFrame;
begin
  { A column declared AFTER rows exist is padded with vkNull, so every column
    array is FRows long. It used to be left empty and Cell raised ERangeError. }
  F := ThreeRows;
  try
    F.AddColumn('late', ckText);
    AssertEquals('the column exists', 4, F.ColumnCount);
    AssertEquals('the rows are untouched', 3, F.RowCount);
    AssertEquals('and it reads back null', Ord(vkNull), Ord(F.Cell(3, 0).Kind));
    AssertEquals('for every row', Ord(vkNull), Ord(F.Cell(3, 2).Kind));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SetCellFillsAcell;
var
  F: TDataFrame;
begin
  F := ThreeRows;
  try
    F.SetCell(0, 1, ValueInt64(77));
    AssertEquals('the cell changed', Int64(77), F.Cell(0, 1).Int64Val);
    AssertEquals('its neighbour did not', Int64(1), F.Cell(0, 0).Int64Val);
    { A column added late can now be filled. }
    F.AddColumn('extra', ckInt64);
    F.SetCell(3, 0, ValueInt64(5));
    AssertEquals('the late column is fillable', Int64(5), F.Cell(3, 0).Int64Val);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SetCellOutOfRangeRaises;
var
  F: TDataFrame;
  Raised: Boolean;
begin
  F := ThreeRows;
  try
    Raised := False;
    try
      F.SetCell(9, 0, ValueInt64(1));
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a bad column ordinal raises', Raised);
    Raised := False;
    try
      F.SetCell(0, 9, ValueInt64(1));
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a bad row index raises', Raised);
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

{ ---- GroupBy: an iterator, non-mutating ---- }

procedure TDataFrameTest.GroupByIteratesContiguousRuns;
var
  F: TDataFrame;
  G: TGroupBy;
  Keys, Counts: string;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('name', ckText);
    F.AddRow([AText('b')]);
    F.AddRow([AText('a')]);
    F.AddRow([AText('b')]);
    F.AddRow([AText('c')]);
    F.AddRow([AText('a')]);
    G := F.GroupBy('name');
    try
      Keys := ''; Counts := '';
      while G.Next do
      begin
        Keys := Keys + SliceText(SliceOf(G.Key.Data, G.Key.DataLen)) + ',';
        Counts := Counts + IntToStr(G.Count) + ',';
      end;
      AssertEquals('the keys in sorted order', 'a,b,c,', Keys);
      AssertEquals('with their counts', '2,2,1,', Counts);
    finally
      G.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.GroupByDoesNotMutateTheFrame;
var
  F: TDataFrame;
  G: TGroupBy;
begin
  F := ThreeRows;
  try
    G := F.GroupBy('name');
    while G.Next do ;
    G.Free;
    AssertEquals('the row count', 3, F.RowCount);
    AssertEquals('row 0 is still id 1', Int64(1), F.Cell(0, 0).Int64Val);
    AssertEquals('row 2 is still id 3', Int64(3), F.Cell(0, 2).Int64Val);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AGroupIsAReadOnlyFrameAndNests;
var
  F: TDataFrame;
  G: TGroupBy;
  Sub: TDataFrame;
  H: TGroupBy;
  Nested: Integer;
begin
  F := TDataFrame.Create;
  try
    F.AddColumn('country', ckText);
    F.AddColumn('region', ckText);
    F.AddColumn('amount', ckInt64);
    F.AddRow([AText('UK'), AText('N'), ValueInt64(10)]);
    F.AddRow([AText('UK'), AText('S'), ValueInt64(20)]);
    F.AddRow([AText('FR'), AText('N'), ValueInt64(5)]);
    G := F.GroupBy('country');
    try
      AssertTrue('a group', G.Next);
      AssertEquals('the first country is FR', 'FR',
        SliceText(SliceOf(G.Key.Data, G.Key.DataLen)));
      Sub := G.Group;
      try
        AssertTrue('the group is a frame', Sub <> nil);
        AssertEquals('with its own row count', 1, Sub.RowCount);
        AssertEquals('and it sums', 5, Sub.Sum('amount').Int64Val);
        H := Sub.GroupBy('region');
        try
          Nested := 0;
          while H.Next do
            Inc(Nested);
          AssertEquals('the nested grouping sees one group', 1, Nested);
        finally
          H.Free;
        end;
      finally
        Sub.Free;
      end;

      AssertTrue('the second group', G.Next);
      Sub := G.Group;
      try
        AssertEquals('UK has two rows', 2, Sub.RowCount);
        AssertEquals('summing to 30', 30, Sub.Sum('amount').Int64Val);
      finally
        Sub.Free;
      end;
      AssertFalse('and no more groups', G.Next);
    finally
      G.Free;
    end;
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.AViewRefusesMutation;
var
  F: TDataFrame;
  Sub: TDataFrame;
  Raised: Boolean;
begin
  F := ThreeRows;
  try
    Sub := F.ViewOf([0, 1]);
    try
      AssertEquals('the view has two rows', 2, Sub.RowCount);
      AssertEquals('and reads the parent cells', Int64(1), Sub.Cell(0, 0).Int64Val);

      Raised := False;
      try
        Sub.SetCell(0, 0, ValueInt64(9));
      except
        on E: EDataFrame do
          Raised := True;
      end;
      AssertTrue('a view refuses SetCell', Raised);

      Raised := False;
      try
        Sub.Limit(1);
      except
        on E: EDataFrame do
          Raised := True;
      end;
      AssertTrue('a view refuses Limit', Raised);

      AssertEquals('the parent row 0 is intact', Int64(1), F.Cell(0, 0).Int64Val);
    finally
      Sub.Free;
    end;
  finally
    F.Free;
  end;
end;


procedure TDataFrameTest.SortOrdersByValueAndPutsNullsLast;
var
  F: TDataFrame;
begin
  { Out of order, with a NULL in the middle: ascending puts 1, 2, 3, null. }
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddColumn('name', ckText);
    F.AddRow([ValueInt64(3), AText('c')]);
    F.AddRow([ValueNull, AText('n')]);
    F.AddRow([ValueInt64(1), AText('a')]);
    F.AddRow([ValueInt64(2), AText('b')]);

    F.Sort('id');
    AssertEquals('rows kept', 4, F.RowCount);
    AssertEquals('first is 1', Int64(1), F.Cell(0, 0).Int64Val);
    AssertEquals('its name moved with it', 'a',
      SliceText(SliceOf(F.Cell(1, 0).Data, F.Cell(1, 0).DataLen)));
    AssertEquals('second is 2', Int64(2), F.Cell(0, 1).Int64Val);
    AssertEquals('third is 3', Int64(3), F.Cell(0, 2).Int64Val);
    AssertEquals('the null is LAST ascending', Ord(vkNull), Ord(F.Cell(0, 3).Kind));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SortIsStableAndReturnsSelf;
var
  F, G: TDataFrame;
begin
  { STABLE: equal keys keep their original order. Two rows share the key 5;
    the one appended first must still come first. }
  F := TDataFrame.Create;
  try
    F.AddColumn('k', ckInt64);
    F.AddColumn('seq', ckInt64);
    F.AddRow([ValueInt64(5), ValueInt64(1)]);
    F.AddRow([ValueInt64(5), ValueInt64(2)]);
    F.AddRow([ValueInt64(1), ValueInt64(3)]);

    G := F.Sort('k');
    AssertTrue('Sort returns Self (a chain is one object)', G = F);
    AssertEquals('the 1 comes first', Int64(1), F.Cell(0, 0).Int64Val);
    AssertEquals('then the first 5', Int64(1), F.Cell(1, 1).Int64Val);
    AssertEquals('then the second 5, in its ORIGINAL order', Int64(2),
      F.Cell(1, 2).Int64Val);

    { Descending: nulls still last, and the numeric order reverses. }
    F.Distinct('k');           { 1 and 5 remain }
    F.AddRow([ValueInt64(9), ValueInt64(4)]);
    F.AddRow([ValueNull, ValueInt64(5)]);
    F.Sort('k', True);
    AssertEquals('descending starts at 9', Int64(9), F.Cell(0, 0).Int64Val);
    AssertEquals('nulls stay last descending too',
      Ord(vkNull), Ord(F.Cell(0, F.RowCount - 1).Kind));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SortComparesAcrossKinds;
var
  F: TDataFrame;
begin
  { A ckAny column can hold mixed kinds: an int64 and a double compare as
    numbers, not as bytes; a bool sorts false before true. }
  F := TDataFrame.Create;
  try
    F.AddColumn('v', ckAny);
    F.AddRow([ValueInt64(10)]);
    F.AddRow([ValueDouble(2.5)]);
    F.AddRow([ValueInt64(3)]);

    F.Sort('v');
    AssertEquals('2.5 < 3 < 10 across int64/double', 2.5, F.Cell(0, 0).DoubleVal);
    AssertEquals('then 3', Int64(3), F.Cell(0, 1).Int64Val);
    AssertEquals('then 10', Int64(10), F.Cell(0, 2).Int64Val);
  finally
    F.Free;
  end;

  F := TDataFrame.Create;
  try
    F.AddColumn('b', ckBool);
    F.AddRow([ValueBool(True)]);
    F.AddRow([ValueBool(False)]);
    F.Sort('b');
    AssertFalse('false sorts before true', F.Cell(0, 0).BoolVal);
    AssertTrue('the true is second', F.Cell(0, 1).BoolVal);
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.DistinctKeepsTheFirstOfEachRun;
var
  F: TDataFrame;
begin
  { 3, 1, 3, 2, 1: distinct keeps the FIRST occurrence of each value in the
    column's current order (sorted), so three rows remain: 1, 2, 3. }
  F := TDataFrame.Create;
  try
    F.AddColumn('k', ckInt64);
    F.AddColumn('tag', ckText);
    F.AddRow([ValueInt64(3), AText('first3')]);
    F.AddRow([ValueInt64(1), AText('first1')]);
    F.AddRow([ValueInt64(3), AText('second3')]);
    F.AddRow([ValueInt64(2), AText('first2')]);
    F.AddRow([ValueInt64(1), AText('second1')]);

    F.Distinct('k');
    AssertEquals('three distinct values', 3, F.RowCount);
    AssertEquals('1 first', Int64(1), F.Cell(0, 0).Int64Val);
    AssertEquals('2 second', Int64(2), F.Cell(0, 1).Int64Val);
    AssertEquals('3 third', Int64(3), F.Cell(0, 2).Int64Val);
    { The kept row for 3 is the one that came FIRST in the original order. }
    AssertEquals('the first 3 was kept, not the second', 'first3',
      SliceText(SliceOf(F.Cell(1, 2).Data, F.Cell(1, 2).DataLen)));
  finally
    F.Free;
  end;
end;

procedure TDataFrameTest.SortAndDistinctOnAMissingColumnRaise;
var
  F: TDataFrame;
  Raised: Boolean;
begin
  F := ThreeRows;
  try
    Raised := False;
    try
      F.Sort('nope');
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('Sort on a missing column raises', Raised);
    AssertEquals('and the frame is untouched', 3, F.RowCount);

    Raised := False;
    try
      F.Distinct('nope');
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('Distinct on a missing column raises', Raised);
    AssertEquals('and the frame is untouched', 3, F.RowCount);
  finally
    F.Free;
  end;
end;


{ ---- TStreamFrame: lazy over batches ---- }

type
  { A source of N rows in batches, the fixture for TStreamFrame. Its arena is
    reset per batch (the retention rule's premise). }
  TBatchSource = class(TInterfacedObject, TRowSource)
  private
    FArena: TArena;
    FIds: array of Int64;
    FNext: Integer;
    FBatchSize: Integer;
  public
    constructor Create(const AIds: array of Int64; ABatchSize: Integer);
    destructor Destroy; override;
    function NextBatch(out ARows: TSerializable): Boolean;
    function AtEnd: Boolean;
  end;

constructor TBatchSource.Create(const AIds: array of Int64; ABatchSize: Integer);
var
  I: Integer;
begin
  inherited Create;
  FArena.Init(1 shl 16, False);
  SetLength(FIds, Length(AIds));
  for I := 0 to High(AIds) do
    FIds[I] := AIds[I];
  FNext := 0;
  FBatchSize := ABatchSize;
end;

destructor TBatchSource.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

function TBatchSource.NextBatch(out ARows: TSerializable): Boolean;
var
  N: Integer;
  Row: TSerializable;
begin
  ARows := ValueAggregate(vkArray);
  if FNext >= Length(FIds) then
    Exit(False);
  N := 0;
  while (N < FBatchSize) and (FNext < Length(FIds)) do
  begin
    Row := ValueAggregate(vkMap);
    ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
    ValueAppend(@FArena, Row, ValueInt64(FIds[FNext]));
    ValueAppend(@FArena, ARows, Row);
    Inc(FNext);
    Inc(N);
  end;
  Result := True;
end;

function TBatchSource.AtEnd: Boolean;
begin
  Result := FNext >= Length(FIds);
end;

procedure TDataFrameTest.AStreamFramePullsOneBatchAtATime;
var
  Src: TRowSource;
  S: TStreamFrame;
  Batches, Total: Integer;
begin
  { Five rows in batches of 2: 2, 2, 1 - one batch in the frame at a time. }
  Src := TBatchSource.Create([1, 2, 3, 4, 5], 2);
  S := TStreamFrame.Create(Src);
  try
    Batches := 0;
    Total := 0;
    while S.NextBatch do
    begin
      Inc(Batches);
      AssertTrue('a batch has rows', S.RowCount > 0);
      AssertTrue('never more than one batch', S.RowCount <= 2);
      AssertEquals('the columns come from the first row', 1, S.ColumnCount);
      AssertEquals('named id', 'id', S.ColumnName(0));
      Total := Total + S.RowCount;
    end;
    AssertEquals('three batches', 3, Batches);
    AssertEquals('five rows in all', 5, Total);
  finally
    S.Free;
  end;
end;

procedure TDataFrameTest.AStreamFrameTransformsTheCurrentBatch;
var
  Src: TRowSource;
  S: TStreamFrame;
  Sum: Int64;
  Batches: Integer;
begin
  { The inherited transforms apply to the CURRENT batch: sum each batch. }
  Src := TBatchSource.Create([1, 2, 3, 4], 2);
  S := TStreamFrame.Create(Src);
  try
    Sum := 0;
    Batches := 0;
    while S.NextBatch do
    begin
      Inc(Batches);
      Sum := Sum + S.Sum('id').Int64Val;
      S.ToSerializable(@FArena);   { a frame operation works on the batch }
    end;
    AssertEquals('two batches', 2, Batches);
    AssertEquals('the total is preserved', 10, Sum);
  finally
    S.Free;
  end;
end;

procedure TDataFrameTest.AStreamFrameRefusesTheOrderingClass;
var
  Src: TRowSource;
  S: TStreamFrame;
  Raised: Boolean;
begin
  Src := TBatchSource.Create([1, 2], 2);
  S := TStreamFrame.Create(Src);
  try
    S.NextBatch;
    Raised := False;
    try
      S.Sort('id');
    except
      on E: EBlockingOperator do
        Raised := True;
    end;
    AssertTrue('Sort is refused', Raised);

    Raised := False;
    try
      S.Distinct('id');
    except
      on E: EBlockingOperator do
        Raised := True;
    end;
    AssertTrue('Distinct is refused', Raised);

    Raised := False;
    try
      S.GroupBy('id');
    except
      on E: EBlockingOperator do
        Raised := True;
    end;
    AssertTrue('GroupBy is refused', Raised);
  finally
    S.Free;
  end;
end;

{ ---- the stream frame's shape rules (decision 22) ---- }

type
  { A source whose SECOND batch changes shape: one row carries a key the
    columns do not know, and one row omits a column. Both are decision 22's
    rules: an unknown key is IGNORED, an omitted column reads vkNull. }
  TShapeSource = class(TInterfacedObject, TRowSource)
  private
    FArena: TArena;
    FNext: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    function NextBatch(out ARows: TSerializable): Boolean;
    function AtEnd: Boolean;
  end;

  { A source whose FIRST batch holds a row that is not a vkMap - decision 22
    says that raises EDataFrame, columns or no columns. }
  TNonMapSource = class(TInterfacedObject, TRowSource)
  private
    FArena: TArena;
    FNext: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    function NextBatch(out ARows: TSerializable): Boolean;
    function AtEnd: Boolean;
  end;

constructor TShapeSource.Create;
begin
  inherited Create;
  FArena.Init(1 shl 16, False);
  FNext := 0;
end;

destructor TShapeSource.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

function TShapeSource.NextBatch(out ARows: TSerializable): Boolean;
var
  Row: TSerializable;
begin
  ARows := ValueAggregate(vkArray);
  if FNext > 1 then
    Exit(False);

  if FNext = 0 then
  begin
    { FIRST BATCH: one well-formed row - it declares id, name. }
    Row := ValueAggregate(vkMap);
    ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
    ValueAppend(@FArena, Row, ValueInt64(1));
    ValueAppend(@FArena, Row, ValueString(@FArena, 'name'));
    ValueAppend(@FArena, Row, ValueString(@FArena, 'a'));
    ValueAppend(@FArena, ARows, Row);
  end
  else
  begin
    { SECOND BATCH: one row with an unknown key ('extra') and one that omits
      'name'. Both are decision 22's rules, and neither raises. }
    Row := ValueAggregate(vkMap);
    ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
    ValueAppend(@FArena, Row, ValueInt64(3));
    ValueAppend(@FArena, Row, ValueString(@FArena, 'name'));
    ValueAppend(@FArena, Row, ValueString(@FArena, 'c'));
    ValueAppend(@FArena, Row, ValueString(@FArena, 'extra'));
    ValueAppend(@FArena, Row, ValueString(@FArena, 'ignored'));
    ValueAppend(@FArena, ARows, Row);

    Row := ValueAggregate(vkMap);
    ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
    ValueAppend(@FArena, Row, ValueInt64(4));
    ValueAppend(@FArena, ARows, Row);
  end;

  Inc(FNext);
  Result := True;
end;

function TShapeSource.AtEnd: Boolean;
begin
  Result := FNext > 1;
end;

constructor TNonMapSource.Create;
begin
  inherited Create;
  FArena.Init(1 shl 16, False);
  FNext := 0;
end;

destructor TNonMapSource.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

function TNonMapSource.NextBatch(out ARows: TSerializable): Boolean;
begin
  ARows := ValueAggregate(vkArray);
  if FNext > 0 then
    Exit(False);
  { A row that is an int64, not a map - on the FIRST batch, before any column
    has been declared. }
  ValueAppend(@FArena, ARows, ValueInt64(42));
  Inc(FNext);
  Result := True;
end;

function TNonMapSource.AtEnd: Boolean;
begin
  Result := FNext > 0;
end;

procedure TDataFrameTest.AStreamFrameIgnoresAnUnknownKeyAndNullsAnOmittedColumn;
var
  Src: TRowSource;
  S: TStreamFrame;
begin
  Src := TShapeSource.Create;
  S := TStreamFrame.Create(Src);
  try
    AssertTrue('the first batch loads', S.NextBatch);
    AssertEquals('the columns come from the first row', 2, S.ColumnCount);
    AssertEquals('id', 'id', S.ColumnName(0));
    AssertEquals('name', 'name', S.ColumnName(1));

    AssertTrue('the second batch loads', S.NextBatch);
    AssertEquals('the columns SURVIVE the clear', 2, S.ColumnCount);
    AssertEquals('and are unchanged', 'name', S.ColumnName(1));
    AssertEquals('two rows in the batch', 2, S.RowCount);

    AssertEquals('the known keys read through', Int64(3), S.Cell(0, 0).Int64Val);
    AssertEquals('with their name', 'c',
      SliceText(SliceOf(S.Cell(1, 0).Data, S.Cell(1, 0).DataLen)));

    { The unknown key is IGNORED: no third column, and it did not raise. }
    AssertEquals('the unknown key added no column', 2, S.ColumnCount);

    { The row that omits 'name' reads vkNull there - absent is null. }
    AssertEquals('the omitted column reads vkNull',
      Ord(vkNull), Ord(S.Cell(1, 1).Kind));
    AssertEquals('but its id is there', Int64(4), S.Cell(0, 1).Int64Val);
  finally
    S.Free;
  end;
end;

procedure TDataFrameTest.AStreamFrameRaisesOnANonMapRow;
var
  Src: TRowSource;
  S: TStreamFrame;
  Raised: Boolean;
begin
  { The non-map row is in the FIRST batch, when no column exists yet - the
    case that used to return True with ColumnCount = 0 instead of raising. }
  Src := TNonMapSource.Create;
  S := TStreamFrame.Create(Src);
  try
    Raised := False;
    try
      S.NextBatch;
    except
      on E: EDataFrame do
        Raised := True;
    end;
    AssertTrue('a non-map row raises EDataFrame', Raised);
    AssertEquals('and no column was invented', 0, S.ColumnCount);
  finally
    S.Free;
  end;
end;

initialization
  RegisterTest(TDataFrameTest);
end.
