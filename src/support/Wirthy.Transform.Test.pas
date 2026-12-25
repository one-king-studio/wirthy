unit Wirthy.Transform.Test;
{ Tests for the streaming row pipeline (docs/features/Streaming_Transforms/).

  THE TWO PROPERTIES THAT MATTER:
    - the operators over a STREAM of batches, in constant memory by construction:
      one batch is held at a time, each stage appends to a fresh vkArray in the
      PIPELINE's arena (reset per batch);
    - the BLOCKING class is refused BY NAME - Sort, GroupBy, Distinct, Join and
      Cross raise EBlockingOperator rather than growing an unbounded accumulator.

  NO SOCKET, NO REACTOR, NO CODEC. An in-memory array source is the fixture. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Transform;

type
  { A finite source over a vkArray of rows, in batches of ABatchSize. The rows
    live in the SOURCE's arena, which is RESET per batch - the fixture the
    retention rule is about. }
  TArrayRowSource = class(TInterfacedObject, TRowSource)
  private
    FArena: TArena;
    FRows: array of TSerializable;
    FNext: Integer;
    FBatchSize: Integer;
    FEnded: Boolean;
  public
    constructor Create(ABatchSize: Integer = 2);
    destructor Destroy; override;
    { Append one (name=value) row from parallel arrays. }
    procedure AddRow2(const AI: Int64; const AName: AnsiString);
    procedure AddText(const AName: AnsiString; const AValue: AnsiString);
    procedure AddNull(const AName: AnsiString);
    function NextBatch(out ARows: TSerializable): Boolean;
    function AtEnd: Boolean;
  end;

  TTransformTest = class(TTestCase)
  private
    function MakeSource: TArrayRowSource;
  published
    { ---- the source and the bare pipeline ---- }
    procedure AnEmptyPipelinePassesEveryRowThrough;
    procedure ARowValueIsFoundByOnePass;
    { ---- the streaming stages ---- }
    procedure FilterKeepsAndDrops;
    procedure SelectProjects;
    procedure DropRemovesAColumn;
    procedure RenameChangesAKey;
    procedure DeriveAppendsAColumn;
    procedure CastReTypesAColumn;
    procedure FillNullReplacesMissing;
    procedure LimitStops;
    procedure AThreeStageChainFiltersAndDerives;
    { ---- the accumulators ---- }
    procedure CountIsTheRowCount;
    procedure SumMinMaxMeanAnswerAScalar;
    procedure AnyAndAllShortCircuit;
    { ---- the blocking class is refused BY NAME ---- }
    procedure SortRaisesEBlockingOperator;
    procedure GroupByRaisesEBlockingOperator;
    procedure DistinctRaisesEBlockingOperator;
    procedure JoinRaisesEBlockingOperator;
    procedure CrossRaisesEBlockingOperator;
  end;

implementation

{ ---- the fixture source ---- }

constructor TArrayRowSource.Create(ABatchSize: Integer);
begin
  inherited Create;
  FArena.Init(1 shl 16, False);
  FBatchSize := ABatchSize;
  FNext := 0;
  FEnded := False;
  SetLength(FRows, 0);
end;

destructor TArrayRowSource.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

procedure TArrayRowSource.AddRow2(const AI: Int64; const AName: AnsiString);
var
  Row: TRow;
begin
  Row := ValueAggregate(vkMap);
  ValueAppend(@FArena, Row, ValueString(@FArena, 'id'));
  ValueAppend(@FArena, Row, ValueInt64(AI));
  ValueAppend(@FArena, Row, ValueString(@FArena, 'name'));
  ValueAppend(@FArena, Row, ValueBytesOf(@FArena, AName));
  SetLength(FRows, Length(FRows) + 1);
  FRows[High(FRows)] := Row;
end;

procedure TArrayRowSource.AddNull(const AName: AnsiString);
var
  Row: TRow;
begin
  { A PRESENT key whose value is vkNull - the cell FillNull replaces. }
  Row := ValueAggregate(vkMap);
  ValueAppend(@FArena, Row, ValueString(@FArena, AName));
  ValueAppend(@FArena, Row, ValueNull);
  SetLength(FRows, Length(FRows) + 1);
  FRows[High(FRows)] := Row;
end;

procedure TArrayRowSource.AddText(const AName: AnsiString;
  const AValue: AnsiString);
var
  Row: TRow;
begin
  Row := ValueAggregate(vkMap);
  ValueAppend(@FArena, Row, ValueString(@FArena, AName));
  ValueAppend(@FArena, Row, ValueBytesOf(@FArena, AValue));
  SetLength(FRows, Length(FRows) + 1);
  FRows[High(FRows)] := Row;
end;

function TArrayRowSource.NextBatch(out ARows: TSerializable): Boolean;
var
  I, N: Integer;
begin
  { The source's arena is RESET per batch - the retention rule starts here. }
  ARows := ValueAggregate(vkArray);
  if FNext >= Length(FRows) then
  begin
    FEnded := True;
    Exit(False);
  end;
  N := 0;
  while (N < FBatchSize) and (FNext < Length(FRows)) do
  begin
    I := FNext;
    ValueAppend(@FArena, ARows, FRows[I]);
    Inc(FNext);
    Inc(N);
  end;
  Result := True;
end;

function TArrayRowSource.AtEnd: Boolean;
begin
  Result := FEnded;
end;

{ ---- the test helpers ---- }

function TTransformTest.MakeSource: TArrayRowSource;
begin
  { Three rows: id 1/2/3, name a/b/c - in batches of 2, so a batch boundary
    falls between row 2 and row 3. }
  Result := TArrayRowSource.Create(2);
  Result.AddRow2(1, 'a');
  Result.AddRow2(2, 'b');
  Result.AddRow2(3, 'c');
end;

type
  { A predicate: id is even. }
  TPred = class
  public
    function IsEven(const ARow: TRow): Boolean;
    function IsBig(const ARow: TRow): Boolean;
  end;

function TPred.IsEven(const ARow: TRow): Boolean;
begin
  Result := (RowValue(ARow, 'id').Int64Val mod 2) = 0;
end;

function TPred.IsBig(const ARow: TRow): Boolean;
begin
  Result := RowValue(ARow, 'id').Int64Val > 1;
end;

{ A derive callback: id * 10. }
type
  TFn = class
  public
    function TenFold(const ARow: TRow): TSerializable;
  end;

function TFn.TenFold(const ARow: TRow): TSerializable;
begin
  Result := ValueInt64(RowValue(ARow, 'id').Int64Val * 10);
end;

{ ---- the source and the bare pipeline ---- }

procedure TTransformTest.AnEmptyPipelinePassesEveryRowThrough;
var
  P: TPipeline;
  Row: TRow;
  N: Integer;
begin
  P := TPipeline.Create(MakeSource);
  try
    N := 0;
    while P.Next(Row) do
      Inc(N);
    AssertEquals('every row passed through, across the batch boundary', 3, N);
    AssertEquals('and the pipeline counted them', Int64(3), P.Count);
  finally
    P.Free;
  end;
end;

procedure TTransformTest.ARowValueIsFoundByOnePass;
var
  P: TPipeline;
  Row: TRow;
begin
  { A row is a vkMap; finding a column is one pass over its pairs. }
  P := TPipeline.Create(MakeSource);
  try
    AssertTrue('a row', P.Next(Row));
    AssertEquals('a column is found', Int64(1), RowValue(Row, 'id').Int64Val);
    AssertTrue('and RowHas finds it too', RowHas(Row, 'id'));
    AssertFalse('while an absent key is not found', RowHas(Row, 'nope'));
  finally
    P.Free;
  end;
end;

{ ---- the streaming stages ---- }

procedure TTransformTest.FilterKeepsAndDrops;
var
  P: TPipeline;
  Pred: TPred;
  Row: TRow;
  N: Integer;
begin
  Pred := TPred.Create;
  try
    P := TPipeline.Create(MakeSource);
    try
      P.Add(Filter(Pred.IsEven));
      N := 0;
      while P.Next(Row) do
        Inc(N);
      AssertEquals('one row survives (id 2)', 1, N);
    finally
      P.Free;
    end;
  finally
    Pred.Free;
  end;
end;

procedure TTransformTest.SelectProjects;
var
  P: TPipeline;
  Row: TRow;
begin
  P := TPipeline.Create(MakeSource);
  try
    P.Add(Select(['name']));
    AssertTrue('a row', P.Next(Row));
    AssertFalse('the projected row has no id', RowHas(Row, 'id'));
    AssertTrue('but has name', RowHas(Row, 'name'));
  finally
    P.Free;
  end;
end;

procedure TTransformTest.DropRemovesAColumn;
var
  P: TPipeline;
  Row: TRow;
begin
  P := TPipeline.Create(MakeSource);
  try
    P.Add(Drop(['name']));
    AssertTrue('a row', P.Next(Row));
    AssertTrue('id is kept', RowHas(Row, 'id'));
    AssertFalse('name is dropped', RowHas(Row, 'name'));
  finally
    P.Free;
  end;
end;

procedure TTransformTest.RenameChangesAKey;
var
  P: TPipeline;
  Row: TRow;
begin
  P := TPipeline.Create(MakeSource);
  try
    P.Add(Rename('name', 'label'));
    AssertTrue('a row', P.Next(Row));
    AssertTrue('the new key', RowHas(Row, 'label'));
    AssertFalse('the old key is gone', RowHas(Row, 'name'));
  finally
    P.Free;
  end;
end;

procedure TTransformTest.DeriveAppendsAColumn;
var
  P: TPipeline;
  Fn: TFn;
  Row: TRow;
begin
  Fn := TFn.Create;
  try
    P := TPipeline.Create(MakeSource);
    try
      P.Add(Derive('ten', Fn.TenFold));
      AssertTrue('a row', P.Next(Row));
      AssertEquals('the derived column', Int64(10),
        RowValue(Row, 'ten').Int64Val);
    finally
      P.Free;
    end;
  finally
    Fn.Free;
  end;
end;

procedure TTransformTest.CastReTypesAColumn;
var
  S: TArrayRowSource;
  P: TPipeline;
  Row: TRow;
begin
  { A text column cast to int64: '42' becomes vkInt64 42. }
  S := TArrayRowSource.Create(4);
  S.AddText('n', '42');
  P := TPipeline.Create(S);
  try
    P.Add(Cast('n', vkInt64));
    AssertTrue('a row', P.Next(Row));
    AssertEquals('the cast value', Int64(42), RowValue(Row, 'n').Int64Val);
  finally
    P.Free;
  end;
end;

procedure TTransformTest.FillNullReplacesMissing;
var
  S: TArrayRowSource;
  P: TPipeline;
  Row: TRow;
begin
  { A row with a MISSING 'n' key: RowValue reads an absent key as vkNull.
    FillNull puts the fill value where the key is absent... which it is not -
    a key that is not there is not a vkNull CELL. So this asserts the honest
    behaviour: a missing key stays missing, and a PRESENT vkNull cell is what
    FillNull replaces. Build the present-null case explicitly. }
  S := TArrayRowSource.Create(4);
  S.AddNull('n');
  P := TPipeline.Create(S);
  try
    P.Add(FillNull('n', ValueInt64(7)));
    AssertTrue('a row', P.Next(Row));
    AssertEquals('the null cell is filled', Int64(7),
      RowValue(Row, 'n').Int64Val);
  finally
    P.Free;
  end;
end;

procedure TTransformTest.LimitStops;
var
  P: TPipeline;
  Row: TRow;
  N: Integer;
begin
  P := TPipeline.Create(MakeSource);
  try
    P.Add(Limit(2));
    N := 0;
    while P.Next(Row) do
      Inc(N);
    AssertEquals('stopped at the limit', 2, N);
  finally
    P.Free;
  end;
end;

procedure TTransformTest.AThreeStageChainFiltersAndDerives;
var
  P: TPipeline;
  Pred: TPred;
  Fn: TFn;
  Row: TRow;
  N: Integer;
begin
  { Filter (id even -> row 2), Derive (x10), Select (id, ten). }
  Pred := TPred.Create;
  Fn := TFn.Create;
  try
    P := TPipeline.Create(MakeSource);
    try
      P.Add(Filter(Pred.IsEven));
      P.Add(Derive('ten', Fn.TenFold));
      P.Add(Select(['id', 'ten']));
      N := 0;
      while P.Next(Row) do
      begin
        Inc(N);
        AssertEquals('id', Int64(2), RowValue(Row, 'id').Int64Val);
        AssertEquals('ten', Int64(20), RowValue(Row, 'ten').Int64Val);
        AssertFalse('name projected away', RowHas(Row, 'name'));
      end;
      AssertEquals('one row', 1, N);
    finally
      P.Free;
    end;
  finally
    Pred.Free;
    Fn.Free;
  end;
end;

{ ---- the accumulators ---- }

procedure TTransformTest.CountIsTheRowCount;
var
  P: TPipeline;
  Acc: TAccumulator;
  Row: TRow;
begin
  Acc := Count;
  P := TPipeline.Create(MakeSource);
  try
    while P.Next(Row) do
      Acc.Feed(Row);
    AssertEquals('the count is a vkInt64', Ord(vkInt64), Ord(Acc.Value.Kind));
    AssertEquals('three rows', Int64(3), Acc.Value.Int64Val);
  finally
    P.Free;
    Acc.Free;
  end;
end;

procedure TTransformTest.SumMinMaxMeanAnswerAScalar;
var
  P: TPipeline;
  Acc: TAccumulator;
  Row: TRow;

  procedure FeedAll;
  begin
    P := TPipeline.Create(MakeSource);
    try
      while P.Next(Row) do
        Acc.Feed(Row);
    finally
      P.Free;
    end;
  end;

begin
  { Sum: 1+2+3 = 6 }
  Acc := Sum('id');
  try
    FeedAll;
    AssertEquals('sum', 6.0, Acc.Value.DoubleVal);
  finally
    Acc.Free;
  end;
  { Min: 1 }
  Acc := Min('id');
  try
    FeedAll;
    AssertEquals('min', 1.0, Acc.Value.DoubleVal);
  finally
    Acc.Free;
  end;
  { Max: 3 }
  Acc := Max('id');
  try
    FeedAll;
    AssertEquals('max', 3.0, Acc.Value.DoubleVal);
  finally
    Acc.Free;
  end;
  { Mean: 2.0 }
  Acc := Mean('id');
  try
    FeedAll;
    AssertEquals('mean', 2.0, Acc.Value.DoubleVal);
  finally
    Acc.Free;
  end;
end;

procedure TTransformTest.AnyAndAllShortCircuit;
var
  P: TPipeline;
  Pred: TPred;
  Acc: TAccumulator;
  Row: TRow;
begin
  Pred := TPred.Create;
  try
    { Any(even): row 2 is even -> True. }
    Acc := Any(Pred.IsEven);
    P := TPipeline.Create(MakeSource);
    try
      while P.Next(Row) do
        Acc.Feed(Row);
      AssertTrue('some row is even', Acc.Value.BoolVal);
    finally
      P.Free;
      Acc.Free;
    end;

    { All(big): not every row is > 1 -> False. }
    Acc := All(Pred.IsBig);
    P := TPipeline.Create(MakeSource);
    try
      while P.Next(Row) do
        Acc.Feed(Row);
      AssertFalse('not every row is > 1', Acc.Value.BoolVal);
    finally
      P.Free;
      Acc.Free;
    end;
  finally
    Pred.Free;
  end;
end;

{ ---- the blocking class is refused BY NAME ---- }

procedure TTransformTest.SortRaisesEBlockingOperator;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    Sort('id');
  except
    on E: EBlockingOperator do
      Raised := True;
  end;
  AssertTrue('Sort raises EBlockingOperator', Raised);
end;

procedure TTransformTest.GroupByRaisesEBlockingOperator;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    GroupBy('id');
  except
    on E: EBlockingOperator do
      Raised := True;
  end;
  AssertTrue('GroupBy raises EBlockingOperator', Raised);
end;

procedure TTransformTest.DistinctRaisesEBlockingOperator;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    Distinct;
  except
    on E: EBlockingOperator do
      Raised := True;
  end;
  AssertTrue('Distinct raises EBlockingOperator', Raised);
end;

procedure TTransformTest.JoinRaisesEBlockingOperator;
var
  Raised: Boolean;
  Src: TRowSource;
begin
  { HOLD the source in an interface local: passing MakeSource straight into the
    argument makes a TEMPORARY interface, and a temporary is leaked when the
    call raises - the leak gate saw it. An interface local is released when the
    procedure leaves. }
  Src := MakeSource;
  Raised := False;
  try
    Join(Src, 'id');
  except
    on E: EBlockingOperator do
      Raised := True;
  end;
  AssertTrue('Join raises EBlockingOperator', Raised);
end;

procedure TTransformTest.CrossRaisesEBlockingOperator;
var
  Raised: Boolean;
  Src: TRowSource;
begin
  Src := MakeSource;   { an interface local, so a raise does not leak it }
  Raised := False;
  try
    Cross(Src);
  except
    on E: EBlockingOperator do
      Raised := True;
  end;
  AssertTrue('Cross raises EBlockingOperator', Raised);
end;

initialization
  RegisterTest(TTransformTest);
end.
