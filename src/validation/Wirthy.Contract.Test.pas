unit Wirthy.Contract.Test;
{ Tests for TContractRegistry (docs/features/Validation/).

  THE CONTRACT IS DATA: a kind tag plus an arena-owned node, built at runtime
  from the registry. These tests cover the leaf kinds, the containers, the
  algebra, the refinements and the check - and the error list, which is data
  too (path, contract, rule, detail).

  Every operator is a unit test over a TSerializable value: no socket, no
  reactor, no database. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Arena, Wirthy.Serializable, Wirthy.Contract;

type
  TContractTest = class(TTestCase)
  private
    FArena: TArena;
    FReg: TContractRegistry;
    FLim: TContractLimits;
    function Txt(const AText: string): TSerializable;
    function Field(const AName: string; const AC: TContract): TContractField;
    function Row2(const AKey1: string; const AVal1: TSerializable;
      const AKey2: string; const AVal2: TSerializable): TSerializable;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { ---- the scalar leaves ---- }
    procedure Int64MatchesItsKindAndRefusesAnother;
    procedure EveryScalarLeafMatchesItsKind;
    procedure TextAcceptsTheStringShapedKinds;
    procedure BytesAcceptsOnlyBytes;

    { ---- literals and enumerations ---- }
    procedure LiteralMatchesKindAndContent;
    procedure EnumMatchesOneOfItsMembers;

    { ---- containers ---- }
    procedure ArrayChecksEveryItem;
    procedure TupleChecksLengthAndEachItem;
    procedure RecordRequiresItsFieldsAndIgnoresExtraKeys;
    procedure RecordRefusesADuplicateFieldName;
    procedure MapChecksEveryPair;

    { ---- the algebra ---- }
    procedure UnionAcceptsAValueInAnyBranch;
    procedure UnionReportsOneErrorPerBranch;
    procedure IntersectRequiresEveryBranch;
    procedure ComplementRefusesItsOperand;
    procedure ExcludeAndExtractAreTheComposition;

    { ---- refinements and recursion ---- }
    procedure MinAndMaxBoundAValue;
    procedure MinLengthAndMaxLengthBoundALength;
    procedure RefToAnUndefinedNameFails;
    procedure DefineAndRefResolve;

    { ---- the error list ---- }
    procedure CheckReportsPathContractRuleAndDetail;
    procedure ANestedFailurePathNamesTheFieldAndIndex;
    procedure MaxErrorsCapsTheList;
    procedure MaxDepthStopsTheDescent;
    procedure CheckToSerializableEncodesTheErrors;
  end;

implementation

procedure TContractTest.SetUp;
begin
  FArena.Init(1 shl 16, False);
  FReg := TContractRegistry.Create;
  FLim := DefaultContractLimits;
end;

procedure TContractTest.TearDown;
begin
  FReg.Free;
  FArena.Done;
end;

function TContractTest.Txt(const AText: string): TSerializable;
begin
  Result := ValueString(@FArena, AText);
end;

function TContractTest.Field(const AName: string; const AC: TContract): TContractField;
begin
  Result.Name := AName;
  Result.Contract := AC;
end;

function TContractTest.Row2(const AKey1: string; const AVal1: TSerializable;
  const AKey2: string; const AVal2: TSerializable): TSerializable;
begin
  Result := ValueAggregate(vkMap);
  ValueAppend(@FArena, Result, Txt(AKey1));
  ValueAppend(@FArena, Result, AVal1);
  ValueAppend(@FArena, Result, Txt(AKey2));
  ValueAppend(@FArena, Result, AVal2);
end;

procedure TContractTest.Int64MatchesItsKindAndRefusesAnother;
var
  E: TContractErrors;
begin
  AssertTrue('an int64 matches', FReg.Check(FReg.Int64, ValueInt64(42), FLim, E));
  AssertEquals('no errors on a match', 0, Length(E));

  AssertFalse('a string does not',
    FReg.Check(FReg.Int64, Txt('42'), FLim, E));
  AssertEquals('one error', 1, Length(E));
  AssertEquals('the rule is the kind', 'int64', E[0].Rule);
end;

procedure TContractTest.EveryScalarLeafMatchesItsKind;
var
  E: TContractErrors;
begin
  AssertTrue('bool', FReg.Check(FReg.Bool, ValueBool(True), FLim, E));
  AssertTrue('double', FReg.Check(FReg.Double, ValueDouble(1.5), FLim, E));
  AssertTrue('text', FReg.Check(FReg.Text, Txt('x'), FLim, E));
  AssertTrue('null', FReg.Check(FReg.Null, ValueNull, FLim, E));
  AssertTrue('any takes anything', FReg.Check(FReg.Any, ValueInt64(1), FLim, E));
  AssertFalse('never refuses everything', FReg.Check(FReg.Never, ValueInt64(1), FLim, E));
end;

procedure TContractTest.TextAcceptsTheStringShapedKinds;
var
  E: TContractErrors;
begin
  { the SAME set the frame calls ckText (KindOfValue) }
  AssertTrue('bytes', FReg.Check(FReg.Text, ValueBytesOf(@FArena, 'x'), FLim, E));
  AssertTrue('simple string', FReg.Check(FReg.Text, Txt('x'), FLim, E));
  AssertTrue('verbatim is text',
    FReg.Check(FReg.Text, ValueVerbatim(@FArena, 'txt', PByte(PAnsiChar('hi')), 2),
      FLim, E));
  AssertTrue('bignum is text',
    FReg.Check(FReg.Text, ValueBignum(@FArena, '123456789012345678901234567890'),
      FLim, E));
  AssertFalse('an int64 is not text', FReg.Check(FReg.Text, ValueInt64(1), FLim, E));
end;

procedure TContractTest.BytesAcceptsOnlyBytes;
var
  E: TContractErrors;
begin
  AssertTrue('bytes', FReg.Check(FReg.Bytes, ValueBytesOf(@FArena, 'x'), FLim, E));
  AssertFalse('a simple string is not bytes',
    FReg.Check(FReg.Bytes, Txt('x'), FLim, E));
end;

procedure TContractTest.LiteralMatchesKindAndContent;
var
  E: TContractErrors;
begin
  AssertTrue('the same int64', FReg.Check(FReg.Literal(ValueInt64(1)),
    ValueInt64(1), FLim, E));
  AssertFalse('a different int64', FReg.Check(FReg.Literal(ValueInt64(1)),
    ValueInt64(2), FLim, E));
  AssertFalse('an int64 is not a double',
    FReg.Check(FReg.Literal(ValueInt64(1)), ValueDouble(1.0), FLim, E));
  AssertTrue('the same text', FReg.Check(FReg.Literal(Txt('cat')), Txt('cat'), FLim, E));
end;

procedure TContractTest.EnumMatchesOneOfItsMembers;
var
  E: TContractErrors;
  C: TContract;
begin
  C := FReg.Enum([Txt('red'), Txt('green')]);
  AssertTrue('a member', FReg.Check(C, Txt('green'), FLim, E));
  AssertFalse('not a member', FReg.Check(C, Txt('blue'), FLim, E));
end;

procedure TContractTest.ArrayChecksEveryItem;
var
  E: TContractErrors;
  A: TSerializable;
begin
  A := ValueAggregate(vkArray);
  ValueAppend(@FArena, A, ValueInt64(1));
  ValueAppend(@FArena, A, ValueInt64(2));
  AssertTrue('all int64', FReg.Check(FReg.ArrayOf(FReg.Int64), A, FLim, E));

  ValueAppend(@FArena, A, Txt('nope'));
  AssertFalse('one bad item fails the array',
    FReg.Check(FReg.ArrayOf(FReg.Int64), A, FLim, E));
  AssertEquals('the failing path is the index', '[2]', E[0].Path[0]);
end;

procedure TContractTest.TupleChecksLengthAndEachItem;
var
  E: TContractErrors;
  T: TContract;
  A: TSerializable;
begin
  T := FReg.Tuple([FReg.Int64, FReg.Text]);
  A := ValueAggregate(vkArray);
  ValueAppend(@FArena, A, ValueInt64(1));
  ValueAppend(@FArena, A, Txt('x'));
  AssertTrue('two items of the right kinds', FReg.Check(T, A, FLim, E));

  ValueAppend(@FArena, A, Txt('extra'));
  AssertFalse('three items is a tuple failure', FReg.Check(T, A, FLim, E));
  AssertEquals('the rule is tuple', 'tuple', E[0].Rule);
end;

procedure TContractTest.RecordRequiresItsFieldsAndIgnoresExtraKeys;
var
  E: TContractErrors;
  R: TContract;
  V: TSerializable;
begin
  R := FReg.RecordC([Field('id', FReg.Int64), Field('name', FReg.Text)]);
  V := Row2('id', ValueInt64(7), 'name', Txt('ada'));
  AssertTrue('both fields present', FReg.Check(R, V, FLim, E));

  { an extra key the record does not name is ignored }
  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('id'));
  ValueAppend(@FArena, V, ValueInt64(7));
  ValueAppend(@FArena, V, Txt('name'));
  ValueAppend(@FArena, V, Txt('ada'));
  ValueAppend(@FArena, V, Txt('extra'));
  ValueAppend(@FArena, V, Txt('ignored'));
  AssertTrue('an extra key is ignored', FReg.Check(R, V, FLim, E));

  { a missing required field fails with its path }
  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('id'));
  ValueAppend(@FArena, V, ValueInt64(7));
  AssertFalse('a missing required field fails', FReg.Check(R, V, FLim, E));
  AssertEquals('the path names the field', 'name', E[0].Path[0]);
end;

procedure TContractTest.RecordRefusesADuplicateFieldName;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    FReg.RecordC([Field('id', FReg.Int64), Field('id', FReg.Text)]);
  except
    on E: EContract do
      Raised := True;
  end;
  AssertTrue('a duplicate field name is a BUILD error', Raised);
end;

procedure TContractTest.MapChecksEveryPair;
var
  E: TContractErrors;
  V: TSerializable;
begin
  V := Row2('a', ValueInt64(1), 'b', ValueInt64(2));
  AssertTrue('every value is an int64',
    FReg.Check(FReg.MapOf(FReg.Text, FReg.Int64), V, FLim, E));

  V := Row2('a', ValueInt64(1), 'b', Txt('two'));
  AssertFalse('one value is not an int64',
    FReg.Check(FReg.MapOf(FReg.Text, FReg.Int64), V, FLim, E));
end;

procedure TContractTest.UnionAcceptsAValueInAnyBranch;
var
  E: TContractErrors;
  C: TContract;
begin
  C := FReg.Union([FReg.Int64, FReg.Text]);
  AssertTrue('an int64 is in the union', FReg.Check(C, ValueInt64(1), FLim, E));
  AssertTrue('a text is in the union', FReg.Check(C, Txt('x'), FLim, E));
  AssertFalse('a double is not', FReg.Check(C, ValueDouble(1.0), FLim, E));
end;

procedure TContractTest.UnionReportsOneErrorPerBranch;
var
  E: TContractErrors;
  C: TContract;
begin
  C := FReg.Union([FReg.Int64, FReg.Text]);
  FReg.Check(C, ValueDouble(1.0), FLim, E);
  { one 'no branch matched' + one per branch (2 branches) = 3 }
  AssertEquals('the union error plus one per branch', 3, Length(E));
  AssertEquals('the first is the union rule', 'union', E[0].Rule);
  AssertEquals('the branch rule is qualified', 'union/int64', E[1].Rule);
  AssertEquals('and the second branch', 'union/text', E[2].Rule);
end;

procedure TContractTest.IntersectRequiresEveryBranch;
var
  E: TContractErrors;
  C: TContract;
begin
  C := FReg.Intersect([FReg.Int64, FReg.Min(FReg.Int64, 10)]);
  AssertTrue('an int64 of 42 is in both', FReg.Check(C, ValueInt64(42), FLim, E));
  AssertFalse('an int64 of 2 fails the min branch',
    FReg.Check(C, ValueInt64(2), FLim, E));
end;

procedure TContractTest.ComplementRefusesItsOperand;
var
  E: TContractErrors;
  C: TContract;
begin
  C := FReg.Complement(FReg.Int64);
  AssertFalse('an int64 is refused', FReg.Check(C, ValueInt64(1), FLim, E));
  AssertTrue('a text is accepted', FReg.Check(C, Txt('x'), FLim, E));
end;

procedure TContractTest.ExcludeAndExtractAreTheComposition;
var
  E: TContractErrors;
  C: TContract;
  Num: TContract;
begin
  { Exclude(A, B) is A ∩ ~B: an int64 that is not an int64-in-range }
  Num := FReg.Int64;
  C := FReg.Exclude(Num, FReg.Literal(ValueInt64(1)));
  AssertTrue('2 is not excluded', FReg.Check(C, ValueInt64(2), FLim, E));
  AssertFalse('1 is excluded', FReg.Check(C, ValueInt64(1), FLim, E));

  { Extract(A, B) is A ∩ B }
  C := FReg.Extract(Num, FReg.Min(Num, 10));
  AssertTrue('42 is in range', FReg.Check(C, ValueInt64(42), FLim, E));
  AssertFalse('2 is out of range', FReg.Check(C, ValueInt64(2), FLim, E));
end;

procedure TContractTest.MinAndMaxBoundAValue;
var
  E: TContractErrors;
begin
  AssertTrue('10 is at the min', FReg.Check(FReg.Min(FReg.Int64, 10), ValueInt64(10), FLim, E));
  AssertFalse('9 is below the min', FReg.Check(FReg.Min(FReg.Int64, 10), ValueInt64(9), FLim, E));
  AssertEquals('the rule is min', 'min', E[0].Rule);
  AssertTrue('10 is at the max', FReg.Check(FReg.Max(FReg.Int64, 10), ValueInt64(10), FLim, E));
  AssertFalse('11 is above the max', FReg.Check(FReg.Max(FReg.Int64, 10), ValueInt64(11), FLim, E));
  AssertEquals('the rule is max', 'max', E[0].Rule);
end;

procedure TContractTest.MinLengthAndMaxLengthBoundALength;
var
  E: TContractErrors;
begin
  AssertTrue('three chars is long enough',
    FReg.Check(FReg.MinLength(FReg.Text, 2), Txt('abc'), FLim, E));
  AssertFalse('one char is too short',
    FReg.Check(FReg.MinLength(FReg.Text, 2), Txt('a'), FLim, E));
  AssertTrue('two chars is at the max',
    FReg.Check(FReg.MaxLength(FReg.Text, 2), Txt('ab'), FLim, E));
  AssertFalse('three chars is too long',
    FReg.Check(FReg.MaxLength(FReg.Text, 2), Txt('abc'), FLim, E));
end;

procedure TContractTest.RefToAnUndefinedNameFails;
var
  E: TContractErrors;
begin
  AssertFalse('an undefined ref fails', FReg.Check(FReg.Ref('nope'), ValueInt64(1), FLim, E));
  AssertEquals('with the ref rule', 'ref', E[0].Rule);
  AssertTrue('the detail names the contract',
    Pos('unknown contract', E[0].Detail) > 0);
end;

procedure TContractTest.DefineAndRefResolve;
var
  E: TContractErrors;
  C: TContract;
begin
  { 'small' = an int64 of at most 10 (Max is the UPPER bound) }
  FReg.Define('small', FReg.Max(FReg.Int64, 10));
  C := FReg.Ref('small');
  AssertTrue('5 is small', FReg.Check(C, ValueInt64(5), FLim, E));
  AssertFalse('50 is not small', FReg.Check(C, ValueInt64(50), FLim, E));
  AssertEquals('the error names the defined contract', 'small', E[0].Contract);
end;

procedure TContractTest.CheckReportsPathContractRuleAndDetail;
var
  E: TContractErrors;
begin
  FReg.Check(FReg.Int64, Txt('x'), FLim, E);
  AssertEquals('one error', 1, Length(E));
  AssertEquals('the rule', 'int64', E[0].Rule);
  AssertTrue('the detail names what was expected and got',
    (Pos('expected int64', E[0].Detail) > 0) and (Pos('got', E[0].Detail) > 0));
end;

procedure TContractTest.ANestedFailurePathNamesTheFieldAndIndex;
var
  E: TContractErrors;
  C: TContract;
  V: TSerializable;
  A: TSerializable;
begin
  { a record whose 'items' field is an array of int64 }
  C := FReg.RecordC([Field('items', FReg.ArrayOf(FReg.Int64))]);
  A := ValueAggregate(vkArray);
  ValueAppend(@FArena, A, ValueInt64(1));
  ValueAppend(@FArena, A, Txt('two'));
  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('items'));
  ValueAppend(@FArena, V, A);

  AssertFalse('the array has a bad item', FReg.Check(C, V, FLim, E));
  AssertEquals('the path names the field first', 'items', E[0].Path[0]);
  AssertEquals('and then the index', '[1]', E[0].Path[1]);
end;

procedure TContractTest.MaxErrorsCapsTheList;
var
  E: TContractErrors;
  A: TSerializable;
  I: Integer;
  L: TContractLimits;
begin
  A := ValueAggregate(vkArray);
  for I := 1 to 10 do
    ValueAppend(@FArena, A, Txt('bad'));
  L := DefaultContractLimits;
  L.MaxErrors := 3;
  FReg.Check(FReg.ArrayOf(FReg.Int64), A, L, E);
  AssertEquals('at most MaxErrors failures', 3, Length(E));
end;

procedure TContractTest.MaxDepthStopsTheDescent;
var
  E: TContractErrors;
  C: TContract;
  L: TContractLimits;
  I: Integer;
  V: TSerializable;
begin
  { a contract nested 8 deep, checked with a depth limit of 3 }
  C := FReg.Int64;
  for I := 1 to 8 do
    C := FReg.Nullable(C);
  L := DefaultContractLimits;
  L.MaxDepth := 3;
  V := ValueInt64(1);
  AssertFalse('the depth limit answers an error', FReg.Check(C, V, L, E));
  AssertEquals('the rule is depth', 'depth', E[0].Rule);
end;

procedure TContractTest.CheckToSerializableEncodesTheErrors;
var
  R: TSerializable;
  St: PSerializableChunk;
  Idx: Integer;
  Item: TSerializable;
begin
  R := FReg.CheckToSerializable(FReg.Int64, Txt('x'), @FArena, FLim);
  AssertEquals('an array', Ord(vkArray), Ord(R.Kind));
  St := nil; Idx := 0;
  AssertTrue('one error row', ValueNext(R, St, Idx, Item));
  AssertEquals('a map', Ord(vkMap), Ord(Item.Kind));
end;

initialization
  RegisterTest(TContractTest);
end.
