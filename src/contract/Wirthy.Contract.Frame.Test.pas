unit Wirthy.Contract.Frame.Test;
{ Tests for the dataframe bridge (docs/features/Validation/, SPEC decision 2).

  THE FRAME IS NOT EDITED: a frame contract answers a TColumnKind for storage
  and a TRowPredicate for a gate - both of which TDataFrame already consumes.
  Nothing is checked until asked. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Arena, Wirthy.Serializable, Wirthy.DataFrame, Wirthy.Contract,
  Wirthy.Contract.Frame;

type
  TContractFrameTest = class(TTestCase)
  private
    FArena: TArena;
    FReg: TContractRegistry;
    FLim: TContractLimits;
    procedure RecordFailure(const AError: TContractError);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure ColumnKindOfMapsAScalarContract;
    procedure ColumnKindOfWalksThroughARefinement;
    procedure AFrameContractChecksARow;
    procedure TheGateDropsARowThatDoesNotConform;
    procedure CheckRowIsTheShapeOfAResultSet;
  end;

implementation

procedure TContractFrameTest.SetUp;
begin
  FArena.Init(1 shl 16, False);
  FReg := TContractRegistry.Create;
  FLim := DefaultContractLimits;
end;

procedure TContractFrameTest.TearDown;
begin
  FReg.Free;
  FArena.Done;
end;

procedure TContractFrameTest.RecordFailure(const AError: TContractError);
begin
  { the gate reported a failure - nothing to keep for these tests }
end;

procedure TContractFrameTest.ColumnKindOfMapsAScalarContract;
begin
  AssertEquals('int64', Ord(ckInt64), Ord(ColumnKindOf(FReg.Int64)));
  AssertEquals('double', Ord(ckDouble), Ord(ColumnKindOf(FReg.Double)));
  AssertEquals('text', Ord(ckText), Ord(ColumnKindOf(FReg.Text)));
  AssertEquals('bool', Ord(ckBool), Ord(ColumnKindOf(FReg.Bool)));
  AssertEquals('an aggregate has no scalar kind', Ord(ckAny),
    Ord(ColumnKindOf(FReg.ArrayOf(FReg.Int64))));
end;

procedure TContractFrameTest.ColumnKindOfWalksThroughARefinement;
begin
  { a refinement keeps the kind of its operand }
  AssertEquals('min(int64) is ckInt64', Ord(ckInt64),
    Ord(ColumnKindOf(FReg.Min(FReg.Int64, 0))));
  AssertEquals('nullable(text) is ckText', Ord(ckText),
    Ord(ColumnKindOf(FReg.Nullable(FReg.Text))));
end;

procedure TContractFrameTest.AFrameContractChecksARow;
var
  FC: TFrameContract;
  Row: TSerializable;
  E: TContractErrors;
begin
  FC := FrameContractOf(FReg, ['id', 'name'], [FReg.Int64, FReg.Text]);

  Row := ValueAggregate(vkMap);
  ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
  ValueAppend(@FArena, Row, ValueInt64(1));
  ValueAppend(@FArena, Row, ValueString(@FArena, 'name'));
  ValueAppend(@FArena, Row, ValueString(@FArena, 'ada'));
  AssertTrue('a conforming row', CheckRow(FC, Row, FLim, E));

  Row := ValueAggregate(vkMap);
  ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
  ValueAppend(@FArena, Row, ValueString(@FArena, 'not-an-int'));
  ValueAppend(@FArena, Row, ValueString(@FArena, 'name'));
  ValueAppend(@FArena, Row, ValueString(@FArena, 'ada'));
  AssertFalse('a bad column fails', CheckRow(FC, Row, FLim, E));
  AssertTrue('and the path names the column',
    (Length(E) > 0) and (E[0].Path[0] = 'id'));
end;

procedure TContractFrameTest.TheGateDropsARowThatDoesNotConform;
var
  FC: TFrameContract;
  F: TDataFrame;
  Gate: TFrameGate;
begin
  { a frame: id (1,2), name (ada,grace) - both conform }
  F := TDataFrame.Create;
  try
    F.AddColumn('id', ckInt64);
    F.AddColumn('name', ckText);
    F.AddRow([ValueInt64(1), ValueString(@FArena, 'ada')]);
    F.AddRow([ValueInt64(2), ValueString(@FArena, 'grace')]);

    FC := FrameContractOf(FReg, ['id'], [FReg.Int64]);
    Gate := TFrameGate.Create(FC, RecordFailure);
    try
      F.Filter(Gate.Match);
    finally
      Gate.Free;
    end;
    AssertEquals('both rows survive the gate', 2, F.RowCount);
  finally
    F.Free;
  end;
end;

procedure TContractFrameTest.CheckRowIsTheShapeOfAResultSet;
var
  FC: TFrameContract;
  Row: TSerializable;
  E: TContractErrors;
begin
  { a result set: id int64, email a pattern }
  FC := FrameContractOf(FReg, ['id', 'email'],
    [FReg.Int64, FReg.Pattern(FReg.Text, '[a-z]+@[a-z]+')]);

  Row := ValueAggregate(vkMap);
  ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
  ValueAppend(@FArena, Row, ValueInt64(7));
  ValueAppend(@FArena, Row, ValueString(@FArena, 'email'));
  ValueAppend(@FArena, Row, ValueString(@FArena, 'ada@example'));
  AssertTrue('a conforming result row', CheckRow(FC, Row, FLim, E));

  { a row that OMITS a column is refused }
  Row := ValueAggregate(vkMap);
  ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
  ValueAppend(@FArena, Row, ValueInt64(7));
  AssertFalse('an omitted column fails', CheckRow(FC, Row, FLim, E));
  AssertTrue('and the path names it', (Length(E) > 0) and (E[0].Path[0] = 'email'));
end;

initialization
  RegisterTest(TContractFrameTest);
end.
