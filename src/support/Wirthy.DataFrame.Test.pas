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
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.DataFrame;

type
  TDataFrameTest = class(TTestCase)
  private
    FArena: TArena;
    function AText(const AText: AnsiString): TSerializable;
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

initialization
  RegisterTest(TDataFrameTest);
end.
