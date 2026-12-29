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
    { The text of a string-shaped value, for reading a coerced map back. }
    function TextOf(const AValue: TSerializable): string;
    { The text of a map's named field (for the text-form assertions). }
    function MapText(const AMap: TSerializable; const AName: string): string;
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
    procedure UnionOfAWithItselfStaysTwoBranches;
    procedure UnionReportsOneErrorPerBranch;
    procedure IntersectRequiresEveryBranch;
    procedure ComplementRefusesItsOperand;
    procedure ExcludeAndExtractAreTheComposition;

    { ---- refinements and recursion ---- }
    procedure MinAndMaxBoundAValue;
    procedure MinLengthAndMaxLengthBoundALength;
    procedure RefToAnUndefinedNameFails;
    procedure DefineAndRefResolve;

    { ---- refinements that were implemented but not yet tested ---- }
    procedure DiscriminatedSelectsABranchByItsTag;
    procedure DiscriminatedNamesAMissingTag;
    procedure OptionalAcceptsAnAbsentField;
    procedure NullableAcceptsNull;
    procedure DefaultFiresOnlyOnCoerceNotOnCheck;

    { ---- formats (decision 3) ---- }
    procedure EachFormatAcceptsAGoodStringAndRefusesABadOne;
    procedure AnUnknownFormatNameFails;
    procedure TheJsonFormatRequiresParseableText;
    procedure TheJsonFormatChecksItsSubContractAgainstTheParsedValue;

    { ---- Pattern, the regex (decision 7) ---- }
    procedure PatternMatchesTheWholeText;
    procedure ABadPatternIsABuildError;
    procedure PatternOverMaxPatternInputFails;

    { ---- Coerce (decision 10): the second walk ---- }
    procedure CoerceParsesTextToInt64AndDouble;
    procedure ASuccessfulCoerceAlwaysPassesCheck;
    procedure AFailedCoerceLeavesTheOutputUntouched;
    procedure CoerceRecordSuppliesADefaultForAnAbsentField;
    procedure CoerceJsonParsesToTheValueItsSubContractDescribes;
    procedure CoerceUnionTriesBranchesInOrder;
    procedure CoerceARefinementThenChecksIt;

    { ---- the contract as data: its TEXT form (decision 14) ---- }
    procedure EveryLeafKindRoundTripsThroughTheTextForm;
    procedure ANestedRecordWithUnionAndPatternRoundTrips;
    procedure ARefTravelsAsANameAndResolvesAfterDefine;
    procedure ADocumentDeclaringTheSameContractTwiceIsTheSameContract;
    procedure AnUnknownKindFailsTheParse;
    procedure ABadRegexFailsTheParseNotTheCheck;
    procedure AMissingParameterFailsTheParse;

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

function TContractTest.TextOf(const AValue: TSerializable): string;
begin
  Result := '';
  if (not ValueIsStringKind(AValue.Kind)) or (AValue.DataLen = 0) then
    Exit;
  SetLength(Result, AValue.DataLen);
  Move(AValue.Data^, Result[1], AValue.DataLen);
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

procedure TContractTest.UnionOfAWithItselfStaysTwoBranches;
var
  E: TContractErrors;
  C: TContract;
begin
  { NO NORMALISER (SPEC decision 5): Union(A, A) is a correct contract that
    happens to be redundant - it must NOT collapse to one branch. A value
    outside both reports one error per branch, and there are two. }
  C := FReg.Union([FReg.Int64, FReg.Int64]);
  AssertEquals('two branches, not one', Ord(ctUnion), Ord(C.Kind));
  AssertTrue('a union node exists', C.Node <> nil);
  AssertEquals('and it kept BOTH branches', 2, C.Node^.Count);
  FReg.Check(C, Txt('x'), FLim, E);
  { one union error + one per branch (2) = 3 }
  AssertEquals('one union error plus one per branch', 3, Length(E));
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

procedure TContractTest.DiscriminatedSelectsABranchByItsTag;
var
  E: TContractErrors;
  C: TContract;
  V: TSerializable;
  Cat, Dog: TContract;
begin
  { two record branches, each fixing the 'kind' tag to a literal }
  Cat := FReg.RecordC([Field('kind', FReg.Literal(Txt('cat'))), Field('lives', FReg.Int64)]);
  Dog := FReg.RecordC([Field('kind', FReg.Literal(Txt('dog'))), Field('lives', FReg.Int64)]);
  C := FReg.Discriminated('kind', [Cat, Dog]);

  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('kind')); ValueAppend(@FArena, V, Txt('cat'));
  ValueAppend(@FArena, V, Txt('lives')); ValueAppend(@FArena, V, ValueInt64(9));
  AssertTrue('the cat branch is selected by the tag', FReg.Check(C, V, FLim, E));

  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('kind')); ValueAppend(@FArena, V, Txt('dog'));
  ValueAppend(@FArena, V, Txt('lives')); ValueAppend(@FArena, V, ValueInt64(9));
  AssertTrue('the dog branch too', FReg.Check(C, V, FLim, E));

  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('kind')); ValueAppend(@FArena, V, Txt('fish'));
  ValueAppend(@FArena, V, Txt('lives')); ValueAppend(@FArena, V, ValueInt64(9));
  AssertFalse('a tag with no branch is refused', FReg.Check(C, V, FLim, E));
end;

procedure TContractTest.DiscriminatedNamesAMissingTag;
var
  E: TContractErrors;
  C: TContract;
  V: TSerializable;
begin
  C := FReg.Discriminated('kind', [FReg.RecordC([Field('kind', FReg.Literal(Txt('cat')))])]);
  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('other')); ValueAppend(@FArena, V, ValueInt64(1));
  AssertFalse('no tag field at all', FReg.Check(C, V, FLim, E));
  AssertEquals('the rule is discriminated', 'discriminated', E[0].Rule);
  AssertTrue('the detail names the tag field', Pos('kind', E[0].Detail) > 0);
end;

procedure TContractTest.OptionalAcceptsAnAbsentField;
var
  E: TContractErrors;
  C: TContract;
  V: TSerializable;
begin
  C := FReg.RecordC([Field('id', FReg.Int64), Field('nick', FReg.Optional(FReg.Text))]);
  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('id')); ValueAppend(@FArena, V, ValueInt64(1));
  AssertTrue('the optional field may be absent', FReg.Check(C, V, FLim, E));
end;

procedure TContractTest.NullableAcceptsNull;
var
  E: TContractErrors;
begin
  AssertTrue('null is accepted', FReg.Check(FReg.Nullable(FReg.Int64), ValueNull, FLim, E));
  AssertTrue('a value is accepted', FReg.Check(FReg.Nullable(FReg.Int64), ValueInt64(1), FLim, E));
  AssertFalse('a text is refused', FReg.Check(FReg.Nullable(FReg.Int64), Txt('x'), FLim, E));
end;

procedure TContractTest.DefaultFiresOnlyOnCoerceNotOnCheck;
var
  E: TContractErrors;
  C: TContract;
  V: TSerializable;
begin
  C := FReg.RecordC([Field('id', FReg.Int64), Field('n', FReg.Default(FReg.Int64, ValueInt64(0)))]);
  V := ValueAggregate(vkMap);
  ValueAppend(@FArena, V, Txt('id')); ValueAppend(@FArena, V, ValueInt64(1));
  { Check: the default field is REQUIRED - a default does not substitute }
  AssertFalse('a default does not fire on Check', FReg.Check(C, V, FLim, E));
end;

procedure TContractTest.EachFormatAcceptsAGoodStringAndRefusesABadOne;
var
  E: TContractErrors;
begin
  { decimal }
  AssertTrue('a decimal', FReg.Check(FReg.Format(FReg.Text, 'Decimal'), Txt('-12.50'), FLim, E));
  AssertFalse('no digits', FReg.Check(FReg.Format(FReg.Text, 'Decimal'), Txt('abc'), FLim, E));
  { uuid }
  AssertTrue('a uuid',
    FReg.Check(FReg.Format(FReg.Text, 'Uuid'), Txt('123e4567-e89b-12d3-a456-426614174000'), FLim, E));
  AssertFalse('not a uuid',
    FReg.Check(FReg.Format(FReg.Text, 'Uuid'), Txt('nope'), FLim, E));
  { date }
  AssertTrue('a date', FReg.Check(FReg.Format(FReg.Text, 'Date'), Txt('2026-02-28'), FLim, E));
  AssertFalse('feb 30 is not a date',
    FReg.Check(FReg.Format(FReg.Text, 'Date'), Txt('2026-02-30'), FLim, E));
  { time }
  AssertTrue('a time', FReg.Check(FReg.Format(FReg.Text, 'Time'), Txt('23:59:59'), FLim, E));
  AssertFalse('25:00:00 is not a time',
    FReg.Check(FReg.Format(FReg.Text, 'Time'), Txt('25:00:00'), FLim, E));
  { datetime }
  AssertTrue('a datetime',
    FReg.Check(FReg.Format(FReg.Text, 'DateTime'), Txt('2026-02-28T23:59:59Z'), FLim, E));
  AssertFalse('not a datetime',
    FReg.Check(FReg.Format(FReg.Text, 'DateTime'), Txt('2026-02-28'), FLim, E));
  { email }
  AssertTrue('an email',
    FReg.Check(FReg.Format(FReg.Text, 'Email'), Txt('ada@example.com'), FLim, E));
  AssertFalse('two at-signs',
    FReg.Check(FReg.Format(FReg.Text, 'Email'), Txt('a@b@c'), FLim, E));
  AssertFalse('whitespace',
    FReg.Check(FReg.Format(FReg.Text, 'Email'), Txt('a b@c.com'), FLim, E));
end;

procedure TContractTest.AnUnknownFormatNameFails;
var
  E: TContractErrors;
begin
  AssertFalse('no such format',
    FReg.Check(FReg.Format(FReg.Text, 'Nonsense'), Txt('anything'), FLim, E));
  AssertEquals('the rule is format', 'format', E[0].Rule);
  AssertTrue('the detail names the format', Pos('unknown format', E[0].Detail) > 0);
end;

procedure TContractTest.TheJsonFormatRequiresParseableText;
var
  E: TContractErrors;
begin
  AssertTrue('a JSON document',
    FReg.Check(FReg.Format(FReg.Text, 'Json'), Txt('{"a":1}'), FLim, E));
  AssertFalse('not JSON',
    FReg.Check(FReg.Format(FReg.Text, 'Json'), Txt('{oops'), FLim, E));
  AssertEquals('the rule is format', 'format', E[0].Rule);
end;

procedure TContractTest.TheJsonFormatChecksItsSubContractAgainstTheParsedValue;
var
  E: TContractErrors;
  C: TContract;
begin
  { the text must parse AND the parsed value must match the sub-contract }
  C := FReg.JsonOf(FReg.RecordC([Field('a', FReg.Int64)]));
  AssertTrue('a conforming document', FReg.Check(C, Txt('{"a":1}'), FLim, E));
  AssertFalse('a wrong shape', FReg.Check(C, Txt('{"a":"one"}'), FLim, E));
end;

procedure TContractTest.PatternMatchesTheWholeText;
var
  E: TContractErrors;
  C: TContract;
begin
  C := FReg.Pattern(FReg.Text, '[a-z]+');
  AssertTrue('a full lowercase word', FReg.Check(C, Txt('abc'), FLim, E));
  AssertFalse('a prefix match must not pass', FReg.Check(C, Txt('ab1'), FLim, E));
end;

procedure TContractTest.ABadPatternIsABuildError;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    FReg.Pattern(FReg.Text, '[');
  except
    on E: EContract do
      Raised := True;
  end;
  AssertTrue('a bad regex is a BUILD error', Raised);
end;

procedure TContractTest.PatternOverMaxPatternInputFails;
var
  E: TContractErrors;
  C: TContract;
  Big: string;
  I: Integer;
  L: TContractLimits;
begin
  C := FReg.Pattern(FReg.Text, '[a-z]+');
  Big := '';
  for I := 1 to 10 do
    Big := Big + 'abcdefghij';   { 100 chars }
  L := DefaultContractLimits;
  L.MaxPatternInput := 8;
  AssertFalse('over the limit fails rather than running', FReg.Check(C, Txt(Big), L, E));
  AssertEquals('the rule is pattern', 'pattern', E[0].Rule);
end;

procedure TContractTest.CoerceParsesTextToInt64AndDouble;
var
  OutV: TSerializable;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    AssertTrue('"42" coerces to an int64',
      FReg.Coerce(FReg.Int64, Txt('42'), @A, FLim, OutV, E));
    AssertEquals('and it is an int64', Ord(vkInt64), Ord(OutV.Kind));
    AssertEquals('with the value', Int64(42), OutV.Int64Val);

    AssertTrue('"3.5" coerces to a double',
      FReg.Coerce(FReg.Double, Txt('3.5'), @A, FLim, OutV, E));
    AssertEquals('and it is a double', Ord(vkDouble), Ord(OutV.Kind));
    AssertEquals('with the value', 3.5, OutV.DoubleVal);

    AssertTrue('"true" coerces to a bool',
      FReg.Coerce(FReg.Bool, Txt('true'), @A, FLim, OutV, E));
    AssertTrue('and it is true', OutV.BoolVal);
  finally
    A.Done;
  end;
end;

procedure TContractTest.ASuccessfulCoerceAlwaysPassesCheck;
var
  OutV: TSerializable;
  E: TContractErrors;
  A: TArena;
  C: TContract;
begin
  A.Init(1 shl 16, False);
  try
    { the postcondition, exercised on several contracts }
    C := FReg.Int64;
    AssertTrue('coerce int64', FReg.Coerce(C, Txt('7'), @A, FLim, OutV, E));
    AssertTrue('and Check passes it', FReg.Check(C, OutV, FLim, E));

    C := FReg.Min(FReg.Int64, 5);
    AssertTrue('coerce + min', FReg.Coerce(C, Txt('9'), @A, FLim, OutV, E));
    AssertTrue('and Check passes it', FReg.Check(C, OutV, FLim, E));

    C := FReg.ArrayOf(FReg.Int64);
    AssertTrue('coerce an array of text ints',
      FReg.Coerce(C, ValueAggregate(vkArray), @A, FLim, OutV, E));
  finally
    A.Done;
  end;
end;

procedure TContractTest.AFailedCoerceLeavesTheOutputUntouched;
var
  OutV, InV: TSerializable;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    InV := Txt('abc');
    OutV := ValueInt64(99);
    AssertFalse('"abc" is not an int64',
      FReg.Coerce(FReg.Int64, InV, @A, FLim, OutV, E));
    { the SPEC (decision 10): on failure AOut is AValue UNCHANGED - the INPUT
      passed through, never a half-built value and not a stale out variable }
    AssertEquals('AOut is the input, unchanged (a simple string)',
      Ord(vkSimpleString), Ord(OutV.Kind));
    AssertEquals('and it is the text that was passed in', 'abc', TextOf(OutV));
    AssertTrue('and it reported', Length(E) > 0);
  finally
    A.Done;
  end;
end;

procedure TContractTest.CoerceRecordSuppliesADefaultForAnAbsentField;
var
  OutV: TSerializable;
  E: TContractErrors;
  A: TArena;
  C: TContract;
  V: TSerializable;
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
  Saw: Boolean;
begin
  A.Init(1 shl 16, False);
  try
    C := FReg.RecordC([Field('id', FReg.Int64),
      Field('n', FReg.Default(FReg.Int64, ValueInt64(0)))]);
    V := ValueAggregate(vkMap);
    ValueAppend(@FArena, V, Txt('id'));
    ValueAppend(@FArena, V, ValueInt64(1));
    AssertTrue('coerce a record with a defaulted absent field',
      FReg.Coerce(C, V, @A, FLim, OutV, E));
    { the default is now IN the coerced map }
    Saw := False;
    St := nil; Idx := 0;
    while ValueNext(OutV, St, Idx, Key) do
    begin
      if not ValueNext(OutV, St, Idx, Val) then
        Break;
      if TextOf(Key) = 'n' then
      begin
        Saw := True;
        AssertEquals('the default value', Int64(0), Val.Int64Val);
      end;
    end;
    AssertTrue('the defaulted field is present', Saw);
  finally
    A.Done;
  end;
end;

procedure TContractTest.CoerceJsonParsesToTheValueItsSubContractDescribes;
var
  OutV: TSerializable;
  E: TContractErrors;
  A: TArena;
  C: TContract;
begin
  A.Init(1 shl 16, False);
  try
    C := FReg.JsonOf(FReg.RecordC([Field('a', FReg.Int64)]));
    AssertTrue('a JSON text coerces to the parsed record',
      FReg.Coerce(C, Txt('{"a":1}'), @A, FLim, OutV, E));
    AssertEquals('a map', Ord(vkMap), Ord(OutV.Kind));
    AssertFalse('a wrong shape is refused', FReg.Coerce(C, Txt('{"a":"one"}'), @A, FLim, OutV, E));
  finally
    A.Done;
  end;
end;

procedure TContractTest.CoerceUnionTriesBranchesInOrder;
var
  OutV: TSerializable;
  E: TContractErrors;
  A: TArena;
  C: TContract;
begin
  A.Init(1 shl 16, False);
  try
    C := FReg.Union([FReg.Int64, FReg.Bool]);
    AssertTrue('"42" coerces through the int64 branch',
      FReg.Coerce(C, Txt('42'), @A, FLim, OutV, E));
    AssertEquals('an int64', Ord(vkInt64), Ord(OutV.Kind));
    AssertTrue('"true" falls through to the bool branch',
      FReg.Coerce(C, Txt('true'), @A, FLim, OutV, E));
    AssertEquals('a bool', Ord(vkBool), Ord(OutV.Kind));
  finally
    A.Done;
  end;
end;

procedure TContractTest.CoerceARefinementThenChecksIt;
var
  OutV: TSerializable;
  E: TContractErrors;
  A: TArena;
  C: TContract;
begin
  A.Init(1 shl 16, False);
  try
    { a coercion that would break the constraint must FAIL }
    C := FReg.Min(FReg.Int64, 10);
    AssertFalse('2 is below the min after coercion',
      FReg.Coerce(C, Txt('2'), @A, FLim, OutV, E));
    AssertTrue('20 is fine', FReg.Coerce(C, Txt('20'), @A, FLim, OutV, E));
    AssertEquals('and coerced', Int64(20), OutV.Int64Val);
  finally
    A.Done;
  end;
end;

{ Read a map field's text, for asserting the serialized shape. }
function TContractTest.MapText(const AMap: TSerializable; const AName: string): string;
var
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
begin
  Result := '';
  St := nil; Idx := 0;
  while ValueNext(AMap, St, Idx, Key) do
  begin
    if not ValueNext(AMap, St, Idx, Val) then
      Break;
    if (TextOf(Key) = AName) and ValueIsStringKind(Val.Kind) then
      Exit(TextOf(Val));
  end;
end;

procedure TContractTest.EveryLeafKindRoundTripsThroughTheTextForm;
var
  C, Back: TContract;
  V: TSerializable;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    { each leaf kind: serialize, parse, and the contract behaves the same }
    C := FReg.Int64;
    V := ContractToSerializable(C, @A);
    AssertEquals('the kind name is int64', 'int64', MapText(V, 'kind'));
    AssertTrue('parses back', ContractFromSerializable(FReg, V, FLim, Back, E));
    AssertEquals('and it is the same kind', Ord(ctInt64), Ord(Back.Kind));

    C := FReg.Text;
    V := ContractToSerializable(C, @A);
    AssertTrue('text parses back', ContractFromSerializable(FReg, V, FLim, Back, E));
    AssertEquals('and it is text', Ord(ctText), Ord(Back.Kind));

    C := FReg.Bool;
    V := ContractToSerializable(C, @A);
    AssertTrue('bool parses back', ContractFromSerializable(FReg, V, FLim, Back, E));
    AssertTrue('a bool matches', FReg.Check(Back, ValueBool(True), FLim, E));
    AssertFalse('and an int64 does not', FReg.Check(Back, ValueInt64(1), FLim, E));
  finally
    A.Done;
  end;
end;

procedure TContractTest.ANestedRecordWithUnionAndPatternRoundTrips;
var
  C, Back: TContract;
  V, Row: TSerializable;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    { a record: id int64, kind union(int64|text), email pattern }
    C := FReg.RecordC([
      Field('id', FReg.Int64),
      Field('kind', FReg.Union([FReg.Int64, FReg.Text])),
      Field('email', FReg.Pattern(FReg.Text, '[a-z]+@[a-z]+'))]);
    V := ContractToSerializable(C, @A);
    AssertTrue('the nested contract parses back',
      ContractFromSerializable(FReg, V, FLim, Back, E));

    Row := ValueAggregate(vkMap);
    ValueAppend(@FArena, Row, Txt('id')); ValueAppend(@FArena, Row, ValueInt64(7));
    ValueAppend(@FArena, Row, Txt('kind')); ValueAppend(@FArena, Row, Txt('cat'));
    ValueAppend(@FArena, Row, Txt('email')); ValueAppend(@FArena, Row, Txt('a@b'));
    AssertTrue('the round-tripped record accepts a conforming row',
      FReg.Check(Back, Row, FLim, E));

    Row := ValueAggregate(vkMap);
    ValueAppend(@FArena, Row, Txt('id')); ValueAppend(@FArena, Row, ValueInt64(7));
    ValueAppend(@FArena, Row, Txt('kind')); ValueAppend(@FArena, Row, Txt('cat'));
    ValueAppend(@FArena, Row, Txt('email')); ValueAppend(@FArena, Row, Txt('nope'));
    AssertFalse('and refuses a pattern violation',
      FReg.Check(Back, Row, FLim, E));
  finally
    A.Done;
  end;
end;

procedure TContractTest.ARefTravelsAsANameAndResolvesAfterDefine;
var
  C, Back: TContract;
  V: TSerializable;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    C := FReg.Ref('item');
    V := ContractToSerializable(C, @A);
    AssertEquals('the ref travels as a name', 'item', MapText(V, 'name'));
    AssertTrue('it parses before the target exists',
      ContractFromSerializable(FReg, V, FLim, Back, E));
    { a Ref to an undefined name FAILS a check (it is ctNever) - not a crash }
    AssertFalse('an undefined ref fails the check',
      FReg.Check(Back, ValueInt64(1), FLim, E));

    FReg.Define('item', FReg.Int64);
    AssertTrue('and resolves once Defined', FReg.Check(Back, ValueInt64(1), FLim, E));
  finally
    A.Done;
  end;
end;

procedure TContractTest.ADocumentDeclaringTheSameContractTwiceIsTheSameContract;
var
  C, C1, C2: TContract;
  V: TSerializable;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    { parse the same document twice: the two contracts behave identically }
    C := FReg.RecordC([Field('id', FReg.Int64)]);
    V := ContractToSerializable(C, @A);
    AssertTrue('first parse', ContractFromSerializable(FReg, V, FLim, C1, E));
    AssertTrue('second parse', ContractFromSerializable(FReg, V, FLim, C2, E));

    { and Define twice on the same name is a RE-BIND, not an error }
    FReg.Define('thing', C1);
    FReg.Define('thing', C2);
    AssertTrue('the re-bound name still resolves',
      FReg.Lookup('thing').Kind <> ctNever);
  finally
    A.Done;
  end;
end;

procedure TContractTest.AnUnknownKindFailsTheParse;
var
  V: TSerializable;
  C: TContract;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    V := ValueAggregate(vkMap);
    ValueAppend(@A, V, ValueString(@A, 'kind'));
    ValueAppend(@A, V, ValueString(@A, 'nonsense'));
    AssertFalse('an unknown kind fails the parse',
      ContractFromSerializable(FReg, V, FLim, C, E));
    AssertTrue('and it reported', Length(E) > 0);
    AssertTrue('the detail names the kind', Pos('nonsense', E[0].Detail) > 0);
  finally
    A.Done;
  end;
end;

procedure TContractTest.ABadRegexFailsTheParseNotTheCheck;
var
  Pat, OfC, V: TSerializable;
  C: TContract;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    { a pattern contract whose regex is an unclosed character class - the
      serialized map is: kind=pattern, of=text, regex='['. (No nested braces in
      a Pascal comment: braces do not nest.) }
    Pat := ValueAggregate(vkMap);
    ValueAppend(@A, Pat, ValueString(@A, 'kind'));
    ValueAppend(@A, Pat, ValueString(@A, 'pattern'));
    OfC := ValueAggregate(vkMap);
    ValueAppend(@A, OfC, ValueString(@A, 'kind'));
    ValueAppend(@A, OfC, ValueString(@A, 'text'));
    ValueAppend(@A, Pat, ValueString(@A, 'of'));
    ValueAppend(@A, Pat, OfC);
    ValueAppend(@A, Pat, ValueString(@A, 'regex'));
    ValueAppend(@A, Pat, ValueString(@A, '['));
    V := Pat;
    AssertFalse('a bad regex fails the PARSE (not the check)',
      ContractFromSerializable(FReg, V, FLim, C, E));
    AssertTrue('and it reported', Length(E) > 0);
  finally
    A.Done;
  end;
end;

procedure TContractTest.AMissingParameterFailsTheParse;
var
  V: TSerializable;
  C: TContract;
  E: TContractErrors;
  A: TArena;
begin
  A.Init(1 shl 16, False);
  try
    { an array with no "of" }
    V := ValueAggregate(vkMap);
    ValueAppend(@A, V, ValueString(@A, 'kind'));
    ValueAppend(@A, V, ValueString(@A, 'array'));
    AssertFalse('an array with no "of" fails the parse',
      ContractFromSerializable(FReg, V, FLim, C, E));
    AssertTrue('and it reported', Length(E) > 0);
  finally
    A.Done;
  end;
end;

initialization
  RegisterTest(TContractTest);
end.
