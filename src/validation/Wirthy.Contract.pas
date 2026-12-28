unit Wirthy.Contract;
{ RUNTIME CONTRACTS - the runtime schema of a TSerializable value.

  A contract is DATA: a kind tag plus an arena-owned node. It is built at
  runtime from a registry that is also its arena and its namespace, composed
  with the usual algebra (unions, intersections, complements, discriminated
  unions, refinements), named, and checked against any TSerializable value.

  THERE IS NO CODE GENERATION AND NO STATIC TYPE - the shapes are runtime (a
  query result, a JSON body), so nothing is generated. This is protobuf's
  schema idea without its codegen.

  ONE THING, TWO USES: the contract is the type AND the validation. A value's
  kind is what its contract says, and checking a value against it is the
  runtime typing (docs/features/Data_Frame/DataFrame_v1.SPEC.md decision 23).

  NO CALLBACKS. A contract carries no function pointer, so it can be compared,
  sent, persisted, or built from a config file - Data contracts are data. A
  shape is a regex (`Pattern`) or a named format; a conversion is `Coerce`.

  Pure: no codec, no socket, no database. One dependency: Wirthy.Serializable.
  See docs/features/Validation/. }

{$mode delphi}{$H+}{$POINTERMATH ON}

interface

uses
  SysUtils, RegExpr, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json;

type
  { Raised when a contract is BUILT wrongly - a duplicate record field name, a
    tuple with no items, a pattern that does not compile. A programming error,
    never a value error: a check never raises for a value it does not like. }
  EContract = class(Exception);

  { The stable tag of what a contract is. }
  TContractKind = (
    ctAny, ctNull, ctNever,
    ctBool, ctInt64, ctDouble, ctText, ctBytes,
    ctLiteral, ctEnum,
    ctArray, ctTuple, ctRecord, ctMap,
    ctUnion, ctIntersect, ctComplement, ctDiscriminated,
    ctRef,
    ctMin, ctMax, ctMinLength, ctMaxLength, ctFormat, ctPattern,
    ctOptional, ctNullable, ctDefault);

  { One step of a path, as text: a field name, or a bracketed index. }
  TContractPath = array of string;

  { ONE FAILURE. Answers the four things a caller can act on: WHERE (path), WHAT
    (the contract's name, or '' when anonymous), WHICH RULE, the detail. }
  TContractError = record
    Path: TContractPath;
    Contract: string;
    Rule: string;
    Detail: string;
  end;

  { The list a check appends to. The caller owns it; its strings are owned by
    the caller too - nothing here is arena-managed, because an error list
    outlives the arena that produced the value. }
  TContractErrors = array of TContractError;

  { The bounds of a check (SPEC decision 8). }
  TContractLimits = record
    MaxDepth: Integer;    { nesting; DefaultContractLimits = 64 }
    MaxErrors: Integer;   { cap on collected failures; 0 = no cap }
    MaxPatternInput: Integer;  { longest text a Pattern runs on; 4096 default }
  end;

  { The node is arena-owned and declared below; a forward pointer so a contract
    can name it. }
  PContractNode = ^TContractNode;

  TContract = record
    Kind: TContractKind;
    Node: PContractNode;
  end;
  PContract = ^TContract;

  { One field of a Record: a name and a contract. Optionality is carried by
    Optional(contract) on the contract itself, so there is one place to say it. }
  TContractField = record
    Name: string;
    Contract: TContract;
  end;

  { A NODE: the parameters and children of a contract, arena-owned. Immutable
    once built. Its strings are arena bytes, so a node never owns an AnsiString
    the arena cannot finalise. }
  TContractNode = record
    Kind: TContractKind;
    { children (a contract array in the arena) }
    Count: Integer;
    Kids: PContract;
    { a numeric parameter: Min/Max bound, MinLength/MaxLength bound }
    IntVal: Int64;
    { a string parameter: a format name, a regex, a tag, a ref name }
    StrData: PByte;
    StrLen: PtrUInt;
    { a literal or enum value, copied into the arena }
    Lit: TSerializable;
  end;

  { ONE STEP of the path a nested check is walking (SPEC: the path is built
    LAZILY - a step is pushed while a nested check runs, and the path TEXT is
    formatted only when a failure is recorded, so a passing check builds none). }
  TContractStep = record
    IsIndex: Boolean;
    Index: Integer;     { the array ordinal, for an index step }
    Name: PByte;        { the field name, ARENA bytes - not owned }
    NameLen: PtrUInt;
  end;

  { The registry: the arena, the namespace, and the interner (SPEC decision 6). }
  TContractRegistry = class
  private
    FArena: TArena;
    { THE CURRENT PATH: a push/pop stack of steps (see TContractStep). }
    FSteps: array of TContractStep;
    FStepCount: Integer;
    { A scratch arena the Json format parses into (reset at the top of Check). }
    FScratch: TArena;
    { Compiled regexes for Pattern nodes. The node stores an INDEX into this
      list (a TRegExpr is a class, and a node is arena POD). }
    FPatterns: array of TRegExpr;
    FNames: array of record
      Name: string;
      Contract: TContract;
    end;
    procedure PushName(const ANode: PContractNode);
    procedure PushIndex(AIndex: Integer);
    procedure PopStep;
    function NewNode(AKind: TContractKind): PContractNode;
    function NewKids(ACount: Integer): PContract;
    procedure ArenaStr(const AText: string; out AData: PByte; out ALen: PtrUInt);
    function Leaf(AKind: TContractKind): TContract;
    function Unary(AKind: TContractKind; const AOf: TContract): TContract;
    function Fail(const APath: TContractPath; const AContract, ARule,
      ADetail: string; const ALimits: TContractLimits;
      var AErrors: TContractErrors): Boolean;
    function CheckAt(const AC: TContract; const AValue: TSerializable;
      const APath: TContractPath; const AName: string; ADepth: Integer;
      const ALimits: TContractLimits; var AErrors: TContractErrors): Boolean;
    function CheckField(const AField: TContract; const AValue: TSerializable;
      const APath: TContractPath; const AName: string; ADepth: Integer;
      const ALimits: TContractLimits; var AErrors: TContractErrors;
      AOutPresent: Boolean): Boolean;
    { The named format check over AText. True when it holds. }
    function FormatHolds(const AName, AText: string; out ADetail: string): Boolean;
    { The coercion walk (decision 10). }
    function CoerceAt(const AC: TContract; const AValue: TSerializable;
      AArena: PArena; const APath: TContractPath; const AName: string;
      ADepth: Integer; const ALimits: TContractLimits;
      out AOut: TSerializable; var AErrors: TContractErrors): Boolean;
    { Compile a regex for a Pattern node; raises EContract on a bad pattern. }
    function CompilePattern(const ARegex: string): Integer;
  public
    constructor Create;
    destructor Destroy; override;

    { ---- the scalar leaves ---- }
    function Any: TContract;
    function Null: TContract;
    function Never: TContract;
    function Bool: TContract;
    function Int64: TContract;
    function Double: TContract;
    function Text: TContract;
    function Bytes: TContract;

    { ---- literals and enumerations ---- }
    function Literal(const AValue: TSerializable): TContract;
    function Enum(const AValues: array of TSerializable): TContract;

    { ---- containers ---- }
    function ArrayOf(const AItem: TContract): TContract;
    function Tuple(const AItems: array of TContract): TContract;
    function RecordC(const AFields: array of TContractField): TContract;
    function MapOf(const AKey, AValue: TContract): TContract;

    { ---- the algebra (SPEC decision 5) ---- }
    function Union(const ABranches: array of TContract): TContract;
    function Intersect(const ABranches: array of TContract): TContract;
    function Complement(const AOf: TContract): TContract;
    function Exclude(const ABase, AWithout: TContract): TContract;
    function Extract(const ABase, AFrom: TContract): TContract;
    function Discriminated(const ATag: string;
      const ABranches: array of TContract): TContract;

    { ---- refinements; they return the SAME kind, tightened ---- }
    function Min(const AC: TContract; AValue: Int64): TContract;
    function Max(const AC: TContract; AValue: Int64): TContract;
    function MinLength(const AC: TContract; AValue: Integer): TContract;
    function MaxLength(const AC: TContract; AValue: Integer): TContract;
    function Format(const AC: TContract; const AName: string): TContract;
    { A JSON format with a SUB-CONTRACT: the text parses as JSON AND the parsed
      value matches ASub. Format(Text, 'Json') is the parse-only case. }
    function JsonOf(const ASub: TContract): TContract;
    function Pattern(const AC: TContract; const ARegex: string): TContract;
    function Optional(const AC: TContract): TContract;
    function Nullable(const AC: TContract): TContract;
    function Default(const AC: TContract; const AValue: TSerializable): TContract;

    { ---- names, and recursion ---- }
    function Define(const AName: string; const AC: TContract): TContract;
    function Ref(const AName: string): TContract;
    function Lookup(const AName: string): TContract;

    { ---- the check ---- }
    function Check(const AC: TContract; const AValue: TSerializable;
      const ALimits: TContractLimits; out AErrors: TContractErrors): Boolean;
    function CheckToSerializable(const AC: TContract; const AValue: TSerializable;
      AArena: PArena; const ALimits: TContractLimits): TSerializable;

    { ---- the COERCE (decision 10) ---- }
    { A value in, a value out: convert AValue to the shape AC describes, and
      report. Returns True when the coercion produced a value that matches AC -
      the POSTCONDITION: a successful Coerce always passes Check. On failure,
      AErrors says why and AOut is AValue UNCHANGED (never a half-built value).
      A Default supplies a missing record field on Coerce; it never fires on
      Check. }
    function Coerce(const AC: TContract; const AValue: TSerializable;
      AArena: PArena; const ALimits: TContractLimits;
      out AOut: TSerializable; out AErrors: TContractErrors): Boolean;
  end;

{ The default bounds: depth 64, no error cap, pattern input 4096. }
function DefaultContractLimits: TContractLimits;

{ The text name of a kind, and back. Used by the text form. }
function ContractKindName(AKind: TContractKind): string;

{ Deep equality of two values: kind AND content, recursively. }
function ValueEqual(const A, B: TSerializable): Boolean;

{ ---- the TEXT FORM (SPEC decision 14) ----

  A contract as data: a vkMap carrying its kind, its parameters and its
  children, so JsonEncode makes a document of it and a contract can be stored,
  sent, or read from a config file. Every kind round-trips.

  A Ref travels as a NAME (so a recursive type is expressible before its target
  exists); a bad regex FAILS the parse; no code ever travels in the text. }

{ A contract -> a TSerializable (a vkMap) in AArena. }
function ContractToSerializable(const AC: TContract; AArena: PArena): TSerializable;

{ A TSerializable (a vkMap) -> a contract in AReg. False with an error list when
  the value is not a contract (an unknown kind, a missing parameter, a bad
  regex). Bounded by ALimits. }
function ContractFromSerializable(AReg: TContractRegistry;
  const ASerializable: TSerializable; const ALimits: TContractLimits;
  out AContract: TContract; out AErrors: TContractErrors): Boolean;

implementation

function DefaultContractLimits: TContractLimits;
begin
  Result.MaxDepth := 64;
  Result.MaxErrors := 0;
  Result.MaxPatternInput := 4096;
end;

function ContractKindName(AKind: TContractKind): string;
begin
  case AKind of
    ctAny: Result := 'any';
    ctNull: Result := 'null';
    ctNever: Result := 'never';
    ctBool: Result := 'bool';
    ctInt64: Result := 'int64';
    ctDouble: Result := 'double';
    ctText: Result := 'text';
    ctBytes: Result := 'bytes';
    ctLiteral: Result := 'literal';
    ctEnum: Result := 'enum';
    ctArray: Result := 'array';
    ctTuple: Result := 'tuple';
    ctRecord: Result := 'record';
    ctMap: Result := 'map';
    ctUnion: Result := 'union';
    ctIntersect: Result := 'intersect';
    ctComplement: Result := 'complement';
    ctDiscriminated: Result := 'discriminated';
    ctRef: Result := 'ref';
    ctMin: Result := 'min';
    ctMax: Result := 'max';
    ctMinLength: Result := 'minlength';
    ctMaxLength: Result := 'maxlength';
    ctFormat: Result := 'format';
    ctPattern: Result := 'pattern';
    ctOptional: Result := 'optional';
    ctNullable: Result := 'nullable';
    ctDefault: Result := 'default';
  end;
end;

{ ---- deep equality ---- }

function ValueEqual(const A, B: TSerializable): Boolean;
var
  SA, SB: PSerializableChunk;
  IA, IB: Integer;
  VA, VB: TSerializable;
begin
  Result := False;
  if A.Kind <> B.Kind then
    Exit;
  case A.Kind of
    vkNull: Result := True;
    vkBool: Result := A.BoolVal = B.BoolVal;
    vkInt64: Result := A.Int64Val = B.Int64Val;
    vkDouble: Result := A.DoubleVal = B.DoubleVal;
    vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
      Result := (A.DataLen = B.DataLen) and
        ((A.DataLen = 0) or (CompareByte(A.Data^, B.Data^, A.DataLen) = 0));
  else
    begin
      { an aggregate: walk both and compare item by item }
      SA := nil; IA := 0;
      SB := nil; IB := 0;
      Result := True;
      while ValueNext(A, SA, IA, VA) do
      begin
        if not ValueNext(B, SB, IB, VB) then
          Exit(False);
        if not ValueEqual(VA, VB) then
          Exit(False);
      end;
      if ValueNext(B, SB, IB, VB) then
        Exit(False);
    end;
  end;
end;

{ ---- the registry ---- }

constructor TContractRegistry.Create;
begin
  inherited Create;
  FArena.Init(1 shl 12, True);   { growable: a contract graph is unbounded }
  FScratch.Init(1 shl 12, True); { the Json format's parse arena }
  SetLength(FPatterns, 0);
end;

destructor TContractRegistry.Destroy;
var
  I: Integer;
begin
  for I := 0 to High(FPatterns) do
    FPatterns[I].Free;
  SetLength(FPatterns, 0);
  FScratch.Done;
  FArena.Done;
  inherited Destroy;
end;

function TContractRegistry.CompilePattern(const ARegex: string): Integer;
var
  R: TRegExpr;
  Wrapped: string;
begin
  { FULL match: TRegExpr.Exec is an unanchored SEARCH, so anchor it - and use
    the non-capturing group so a pattern with a top-level alternation (a|b)
    anchors as a whole. }
  Wrapped := '^(?:' + ARegex + ')$';
  R := TRegExpr.Create(Wrapped);
  try
    R.Compile;                     { raises ERegExpr on a bad pattern }
  except
    on E: ERegExpr do
    begin
      R.Free;
      raise EContract.CreateFmt('Pattern: %s', [E.Message]);
    end;
  end;
  Result := Length(FPatterns);
  SetLength(FPatterns, Result + 1);
  FPatterns[Result] := R;
end;

function TContractRegistry.NewNode(AKind: TContractKind): PContractNode;
begin
  Result := PContractNode(FArena.AllocZeroed(SizeOf(TContractNode)));
  Result^.Kind := AKind;
end;

function TContractRegistry.NewKids(ACount: Integer): PContract;
begin
  if ACount <= 0 then
    Exit(nil);
  Result := PContract(FArena.AllocZeroed(PtrUInt(ACount) * SizeOf(TContract)));
end;

procedure TContractRegistry.ArenaStr(const AText: string; out AData: PByte;
  out ALen: PtrUInt);
var
  B: AnsiString;
begin
  ALen := 0;
  AData := nil;
  if AText = '' then
    Exit;
  B := AnsiString(AText);
  ALen := PtrUInt(Length(B));
  AData := PByte(FArena.AllocZeroed(ALen));
  Move(B[1], AData^, ALen);
end;

function TContractRegistry.Leaf(AKind: TContractKind): TContract;
begin
  Result.Kind := AKind;
  Result.Node := nil;
end;

function TContractRegistry.Unary(AKind: TContractKind; const AOf: TContract): TContract;
var
  N: PContractNode;
begin
  N := NewNode(AKind);
  N^.Count := 1;
  N^.Kids := NewKids(1);
  N^.Kids^ := AOf;
  Result.Kind := AKind;
  Result.Node := N;
end;

function TContractRegistry.Any: TContract;
begin
  Result := Leaf(ctAny);
end;

function TContractRegistry.Null: TContract;
begin
  Result := Leaf(ctNull);
end;

function TContractRegistry.Never: TContract;
begin
  Result := Leaf(ctNever);
end;

function TContractRegistry.Bool: TContract;
begin
  Result := Leaf(ctBool);
end;

function TContractRegistry.Int64: TContract;
begin
  Result := Leaf(ctInt64);
end;

function TContractRegistry.Double: TContract;
begin
  Result := Leaf(ctDouble);
end;

function TContractRegistry.Text: TContract;
begin
  Result := Leaf(ctText);
end;

function TContractRegistry.Bytes: TContract;
begin
  Result := Leaf(ctBytes);
end;

function TContractRegistry.Literal(const AValue: TSerializable): TContract;
var
  N: PContractNode;
begin
  N := NewNode(ctLiteral);
  N^.Lit := ValueCopy(@FArena, AValue);
  Result.Kind := ctLiteral;
  Result.Node := N;
end;

function TContractRegistry.Enum(const AValues: array of TSerializable): TContract;
var
  N: PContractNode;
  I: Integer;
begin
  if Length(AValues) = 0 then
    raise EContract.Create('Enum: at least one value is required');
  N := NewNode(ctEnum);
  N^.Count := Length(AValues);
  N^.Kids := NewKids(Length(AValues));
  for I := 0 to High(AValues) do
  begin
    { each enum member is a one-value LITERAL node }
    N^.Kids[I].Kind := ctLiteral;
    N^.Kids[I].Node := NewNode(ctLiteral);
    N^.Kids[I].Node^.Lit := ValueCopy(@FArena, AValues[I]);
  end;
  Result.Kind := ctEnum;
  Result.Node := N;
end;

function TContractRegistry.ArrayOf(const AItem: TContract): TContract;
begin
  Result := Unary(ctArray, AItem);
end;

function TContractRegistry.Tuple(const AItems: array of TContract): TContract;
var
  N: PContractNode;
  I: Integer;
begin
  if Length(AItems) = 0 then
    raise EContract.Create('Tuple: at least one item is required');
  N := NewNode(ctTuple);
  N^.Count := Length(AItems);
  N^.Kids := NewKids(Length(AItems));
  for I := 0 to High(AItems) do
    N^.Kids[I] := AItems[I];
  Result.Kind := ctTuple;
  Result.Node := N;
end;

function TContractRegistry.RecordC(const AFields: array of TContractField): TContract;
var
  N: PContractNode;
  I, J: Integer;
begin
  { a duplicate field name is a BUILD error (EContract) }
  for I := 0 to High(AFields) do
    for J := I + 1 to High(AFields) do
      if AFields[I].Name = AFields[J].Name then
        raise EContract.CreateFmt('Record: duplicate field "%s"', [AFields[I].Name]);
  N := NewNode(ctRecord);
  N^.Count := Length(AFields);
  N^.Kids := NewKids(Length(AFields));
  { a record's fields are PAIRS: a name and a contract. Store the contracts in
    Kids, and the names as a parallel array of arena strings - the names live in
    the node's StrData as a NUL-separated block. Simpler: one node per field
    with the name in StrData and the contract in Kids[0]. }
  for I := 0 to High(AFields) do
  begin
    { reuse the literal-free encoding: Kids[I] is a one-child node of kind
      ctOptional? No - keep it explicit: a field is a node whose Stats name is
      the field name and whose single child is the field's contract. }
    N^.Kids[I].Kind := AFields[I].Contract.Kind;
    N^.Kids[I].Node := NewNode(AFields[I].Contract.Kind);
    N^.Kids[I].Node^.Count := 1;
    N^.Kids[I].Node^.Kids := NewKids(1);
    N^.Kids[I].Node^.Kids^ := AFields[I].Contract;
    ArenaStr(AFields[I].Name, N^.Kids[I].Node^.StrData, N^.Kids[I].Node^.StrLen);
  end;
  Result.Kind := ctRecord;
  Result.Node := N;
end;

function TContractRegistry.MapOf(const AKey, AValue: TContract): TContract;
var
  N: PContractNode;
begin
  N := NewNode(ctMap);
  N^.Count := 2;
  N^.Kids := NewKids(2);
  N^.Kids[0] := AKey;
  N^.Kids[1] := AValue;
  Result.Kind := ctMap;
  Result.Node := N;
end;

function TContractRegistry.Union(const ABranches: array of TContract): TContract;
var
  N: PContractNode;
  I: Integer;
begin
  if Length(ABranches) = 0 then
    raise EContract.Create('Union: at least one branch is required');
  N := NewNode(ctUnion);
  N^.Count := Length(ABranches);
  N^.Kids := NewKids(Length(ABranches));
  for I := 0 to High(ABranches) do
    N^.Kids[I] := ABranches[I];
  Result.Kind := ctUnion;
  Result.Node := N;
end;

function TContractRegistry.Intersect(const ABranches: array of TContract): TContract;
var
  N: PContractNode;
  I: Integer;
begin
  if Length(ABranches) = 0 then
    raise EContract.Create('Intersect: at least one branch is required');
  N := NewNode(ctIntersect);
  N^.Count := Length(ABranches);
  N^.Kids := NewKids(Length(ABranches));
  for I := 0 to High(ABranches) do
    N^.Kids[I] := ABranches[I];
  Result.Kind := ctIntersect;
  Result.Node := N;
end;

function TContractRegistry.Complement(const AOf: TContract): TContract;
begin
  Result := Unary(ctComplement, AOf);
end;

function TContractRegistry.Exclude(const ABase, AWithout: TContract): TContract;
begin
  { SUGAR: A ∩ ~B, with no kind of its own (SPEC decision 5) }
  Result := Intersect([ABase, Complement(AWithout)]);
end;

function TContractRegistry.Extract(const ABase, AFrom: TContract): TContract;
begin
  { SUGAR: A ∩ B }
  Result := Intersect([ABase, AFrom]);
end;

function TContractRegistry.Discriminated(const ATag: string;
  const ABranches: array of TContract): TContract;
var
  N: PContractNode;
  I: Integer;
begin
  if Length(ABranches) = 0 then
    raise EContract.Create('Discriminated: at least one branch is required');
  N := NewNode(ctDiscriminated);
  N^.Count := Length(ABranches);
  N^.Kids := NewKids(Length(ABranches));
  for I := 0 to High(ABranches) do
    N^.Kids[I] := ABranches[I];
  ArenaStr(ATag, N^.StrData, N^.StrLen);
  Result.Kind := ctDiscriminated;
  Result.Node := N;
end;

function TContractRegistry.Min(const AC: TContract; AValue: Int64): TContract;
begin
  Result := Unary(ctMin, AC);
  Result.Node^.IntVal := AValue;
end;

function TContractRegistry.Max(const AC: TContract; AValue: Int64): TContract;
begin
  Result := Unary(ctMax, AC);
  Result.Node^.IntVal := AValue;
end;

function TContractRegistry.MinLength(const AC: TContract; AValue: Integer): TContract;
begin
  Result := Unary(ctMinLength, AC);
  Result.Node^.IntVal := AValue;
end;

function TContractRegistry.MaxLength(const AC: TContract; AValue: Integer): TContract;
begin
  Result := Unary(ctMaxLength, AC);
  Result.Node^.IntVal := AValue;
end;

function TContractRegistry.Format(const AC: TContract; const AName: string): TContract;
begin
  Result := Unary(ctFormat, AC);
  ArenaStr(AName, Result.Node^.StrData, Result.Node^.StrLen);
end;

function TContractRegistry.JsonOf(const ASub: TContract): TContract;
var
  N: PContractNode;
begin
  { TWO children: the operand (the text) and the SUB-CONTRACT the parsed value
    must match. Format(Text, 'Json') is the parse-only case (Count = 1). }
  N := NewNode(ctFormat);
  N^.Count := 2;
  N^.Kids := NewKids(2);
  N^.Kids[0] := Text;
  N^.Kids[1] := ASub;
  ArenaStr('json', N^.StrData, N^.StrLen);
  Result.Kind := ctFormat;
  Result.Node := N;
end;

function TContractRegistry.Pattern(const AC: TContract; const ARegex: string): TContract;
var
  Idx: Integer;
begin
  { A regex is data. It is COMPILED HERE, so a bad pattern is a build error
    (EContract), never a value failure; the node holds the index into the
    compiled list. }
  Idx := CompilePattern(ARegex);
  Result := Unary(ctPattern, AC);
  ArenaStr(ARegex, Result.Node^.StrData, Result.Node^.StrLen);
  Result.Node^.IntVal := Idx;
end;

function TContractRegistry.Optional(const AC: TContract): TContract;
begin
  Result := Unary(ctOptional, AC);
end;

function TContractRegistry.Nullable(const AC: TContract): TContract;
begin
  Result := Unary(ctNullable, AC);
end;

function TContractRegistry.Default(const AC: TContract; const AValue: TSerializable): TContract;
begin
  Result := Unary(ctDefault, AC);
  Result.Node^.Lit := ValueCopy(@FArena, AValue);
end;

function TContractRegistry.Define(const AName: string; const AC: TContract): TContract;
var
  I, N: Integer;
begin
  N := Length(FNames);
  for I := 0 to N - 1 do
    if FNames[I].Name = AName then
    begin
      FNames[I].Contract := AC;
      Exit(AC);
    end;
  SetLength(FNames, N + 1);
  FNames[N].Name := AName;
  FNames[N].Contract := AC;
  Result := AC;
end;

function TContractRegistry.Ref(const AName: string): TContract;
var
  N: PContractNode;
begin
  N := NewNode(ctRef);
  ArenaStr(AName, N^.StrData, N^.StrLen);
  Result.Kind := ctRef;
  Result.Node := N;
end;

function TContractRegistry.Lookup(const AName: string): TContract;
var
  I: Integer;
begin
  for I := 0 to High(FNames) do
    if FNames[I].Name = AName then
      Exit(FNames[I].Contract);
  Result.Kind := ctNever;
  Result.Node := nil;
end;

{ ---- the check ---- }

procedure TContractRegistry.PushName(const ANode: PContractNode);
begin
  if FStepCount >= Length(FSteps) then
    SetLength(FSteps, FStepCount + 8);
  FSteps[FStepCount].IsIndex := False;
  FSteps[FStepCount].Index := 0;
  FSteps[FStepCount].Name := ANode^.StrData;
  FSteps[FStepCount].NameLen := ANode^.StrLen;
  Inc(FStepCount);
end;

procedure TContractRegistry.PushIndex(AIndex: Integer);
begin
  if FStepCount >= Length(FSteps) then
    SetLength(FSteps, FStepCount + 8);
  FSteps[FStepCount].IsIndex := True;
  FSteps[FStepCount].Index := AIndex;
  FSteps[FStepCount].Name := nil;
  FSteps[FStepCount].NameLen := 0;
  Inc(FStepCount);
end;

procedure TContractRegistry.PopStep;
begin
  if FStepCount > 0 then
    Dec(FStepCount);
end;

{ Build the path TEXT from the step stack - called ONLY when a failure is
  recorded, which is what makes a passing check allocate no path at all. }
function StepsToPath(const ASteps: array of TContractStep;
  ACount: Integer): TContractPath;
var
  I: Integer;
begin
  Result := nil;
  SetLength(Result, ACount);
  for I := 0 to ACount - 1 do
  begin
    if ASteps[I].IsIndex then
      Result[I] := '[' + IntToStr(ASteps[I].Index) + ']'
    else if ASteps[I].NameLen > 0 then
    begin
      SetLength(Result[I], ASteps[I].NameLen);
      Move(ASteps[I].Name^, Result[I][1], ASteps[I].NameLen);
    end
    else
      Result[I] := '';
  end;
end;

function TContractRegistry.Fail(const APath: TContractPath;
  const AContract, ARule, ADetail: string;
  const ALimits: TContractLimits;
  var AErrors: TContractErrors): Boolean;
var
  N: Integer;
begin
  Result := False;
  if (ALimits.MaxErrors > 0) and (Length(AErrors) >= ALimits.MaxErrors) then
    Exit;
  N := Length(AErrors);
  SetLength(AErrors, N + 1);
  { THE PATH IS FORMATTED HERE - the one place it becomes text }
  AErrors[N].Path := StepsToPath(FSteps, FStepCount);
  AErrors[N].Contract := AContract;
  AErrors[N].Rule := ARule;
  AErrors[N].Detail := ADetail;
end;

{ ---- the format checks (SPEC decision 3) ---- }

function IsDigitByte(B: Byte): Boolean;
begin
  Result := (B >= Ord('0')) and (B <= Ord('9'));
end;

function IsHexByte(B: Byte): Boolean;
begin
  Result := IsDigitByte(B) or ((B >= Ord('a')) and (B <= Ord('f'))) or
    ((B >= Ord('A')) and (B <= Ord('F')));
end;

{ True for a real calendar date: month 1..12, day 1..days-in-month, leap years. }
function IsRealDate(const AText: string): Boolean;
var
  Y, M, D: Integer;
  Days: Integer;
  Leap: Boolean;
begin
  Result := False;
  if Length(AText) <> 10 then
    Exit;
  if (AText[5] <> '-') or (AText[8] <> '-') then
    Exit;
  if not (IsDigitByte(Ord(AText[1])) and IsDigitByte(Ord(AText[2])) and
          IsDigitByte(Ord(AText[3])) and IsDigitByte(Ord(AText[4])) and
          IsDigitByte(Ord(AText[6])) and IsDigitByte(Ord(AText[7])) and
          IsDigitByte(Ord(AText[9])) and IsDigitByte(Ord(AText[10]))) then
    Exit;
  Y := StrToInt(Copy(AText, 1, 4));
  M := StrToInt(Copy(AText, 6, 2));
  D := StrToInt(Copy(AText, 9, 2));
  if (M < 1) or (M > 12) or (D < 1) then
    Exit;
  Leap := ((Y mod 4) = 0) and (((Y mod 100) <> 0) or ((Y mod 400) = 0));
  case M of
    1, 3, 5, 7, 8, 10, 12: Days := 31;
    4, 6, 9, 11: Days := 30;
    2: if Leap then Days := 29 else Days := 28;
  else
    Days := 0;
  end;
  Result := D <= Days;
end;

{ HH:MM:SS with an optional fraction: true. }
function IsRealTime(const AText: string): Boolean;
var
  H, M, S, I: Integer;
  Parts: string;
begin
  Result := False;
  if Length(AText) < 8 then
    Exit;
  if (AText[3] <> ':') or (AText[6] <> ':') then
    Exit;
  if not (IsDigitByte(Ord(AText[1])) and IsDigitByte(Ord(AText[2])) and
          IsDigitByte(Ord(AText[4])) and IsDigitByte(Ord(AText[5])) and
          IsDigitByte(Ord(AText[7])) and IsDigitByte(Ord(AText[8]))) then
    Exit;
  H := StrToInt(Copy(AText, 1, 2));
  M := StrToInt(Copy(AText, 4, 2));
  S := StrToInt(Copy(AText, 7, 2));
  if (H > 23) or (M > 59) or (S > 60) then
    Exit;
  if Length(AText) > 8 then
  begin
    if AText[9] <> '.' then
      Exit;
    Parts := Copy(AText, 10, Length(AText));
    if Parts = '' then
      Exit;
    for I := 1 to Length(Parts) do
      if not IsDigitByte(Ord(Parts[I])) then
        Exit;
  end;
  Result := True;
end;

function TContractRegistry.FormatHolds(const AName, AText: string;
  out ADetail: string): Boolean;
var
  N: string;
  I, J: Integer;
  At: Integer;
  Domain: string;
  Local: string;
  Rest: string;
begin
  Result := False;
  ADetail := '';
  N := LowerCase(AName);

  if N = 'decimal' then
  begin
    { an optional sign, one or more digits or a fraction, an optional exponent }
    I := 0;                       { digits seen }
    At := 1;
    if (At <= Length(AText)) and ((AText[At] = '+') or (AText[At] = '-')) then
      Inc(At);
    J := At;
    while (J <= Length(AText)) and IsDigitByte(Ord(AText[J])) do
    begin
      Inc(J);
      Inc(I);
    end;
    At := J;
    if (At <= Length(AText)) and (AText[At] = '.') then
    begin
      Inc(At);
      J := At;
      while (J <= Length(AText)) and IsDigitByte(Ord(AText[J])) do
      begin
        Inc(J);
        Inc(I);
      end;
      At := J;
    end;
    if I = 0 then
      Exit;                       { no digits anywhere }
    if (At <= Length(AText)) and ((AText[At] = 'e') or (AText[At] = 'E')) then
    begin
      Inc(At);
      if (At <= Length(AText)) and ((AText[At] = '+') or (AText[At] = '-')) then
        Inc(At);
      J := At;
      while (J <= Length(AText)) and IsDigitByte(Ord(AText[J])) do
        Inc(J);
      if J = At then
        Exit;                     { an exponent with no digits }
      At := J;
    end;
    Result := At > Length(AText);
    if not Result then
      ADetail := 'not a decimal: ' + AText;
    Exit;
  end;

  if N = 'uuid' then
  begin
    Result := (Length(AText) = 36) and
      (AText[9] = '-') and (AText[14] = '-') and (AText[19] = '-') and (AText[24] = '-');
    if Result then
      for I := 1 to 36 do
        if (I <> 9) and (I <> 14) and (I <> 19) and (I <> 24) and
           not IsHexByte(Ord(AText[I])) then
        begin
          Result := False;
          Break;
        end;
    if not Result then
      ADetail := 'not a uuid: ' + AText;
    Exit;
  end;

  if N = 'date' then
  begin
    Result := IsRealDate(AText);
    if not Result then
      ADetail := 'not a date (YYYY-MM-DD): ' + AText;
    Exit;
  end;

  if N = 'time' then
  begin
    Result := IsRealTime(AText);
    if not Result then
      ADetail := 'not a time (HH:MM:SS): ' + AText;
    Exit;
  end;

  if N = 'datetime' then
  begin
    { YYYY-MM-DDTHH:MM:SS with an optional fraction and an optional offset/Z }
    if (Length(AText) < 19) or not (AText[11] in ['T', 't', ' ']) then
    begin
      ADetail := 'not a datetime (YYYY-MM-DDTHH:MM:SS): ' + AText;
      Exit;
    end;
    if not IsRealDate(Copy(AText, 1, 10)) then
    begin
      ADetail := 'not a datetime (bad date): ' + AText;
      Exit;
    end;
    { the TIME part, with any zone suffix stripped first }
    Rest := Copy(AText, 12, Length(AText) - 11);
    if (Length(Rest) > 0) and ((Rest[Length(Rest)] = 'Z') or (Rest[Length(Rest)] = 'z')) then
      SetLength(Rest, Length(Rest) - 1)
    else if (Length(Rest) > 6) and
            ((Rest[Length(Rest) - 5] = '+') or (Rest[Length(Rest) - 5] = '-')) then
      SetLength(Rest, Length(Rest) - 6);    { the +HH:MM / -HH:MM offset }
    Result := IsRealTime(Rest);
    if not Result then
      ADetail := 'not a datetime (bad time): ' + AText;
    Exit;
  end;

  if N = 'email' then
  begin
    { the addr-spec shape: one @, a non-empty local and domain, no whitespace }
    At := Pos('@', AText);
    if At = 0 then
      Exit;
    { exactly one @ }
    for I := 1 to Length(AText) do
      if (AText[I] = '@') and (I <> At) then
        Exit;
    Local := Copy(AText, 1, At - 1);
    Domain := Copy(AText, At + 1, Length(AText));
    if (Local = '') or (Domain = '') then
      Exit;
    for I := 1 to Length(AText) do
      if (AText[I] <= ' ') or (AText[I] = #9) then
        Exit;
    Result := True;
    Exit;
  end;

  { unknown }
  ADetail := 'unknown format ''' + AName + '''';
  Result := False;
end;

{ The text of a string-shaped value. The bytes are copied (the value may be a
  view). }
function ValueTextOf(const AValue: TSerializable): string;
begin
  Result := '';
  if not ValueIsStringKind(AValue.Kind) then
    Exit;
  if AValue.DataLen = 0 then
    Exit;
  SetLength(Result, AValue.DataLen);
  Move(AValue.Data^, Result[1], AValue.DataLen);
end;

function NodeStr(const AN: PContractNode): string;
begin
  if (AN = nil) or (AN^.StrLen = 0) then
    Exit('');
  SetLength(Result, AN^.StrLen);
  Move(AN^.StrData^, Result[1], AN^.StrLen);
end;

{ True when the record node N names AName as one of its fields. }
function IsRecordField(const AN: PContractNode; const AName: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 0 to AN^.Count - 1 do
    if NodeStr(AN^.Kids[I].Node) = AName then
      Exit(True);
end;

{ The number of items in an aggregate, counted by walking it. }
function AggregateCount(const AValue: TSerializable): Integer;
var
  St: PSerializableChunk;
  Idx: Integer;
  Item: TSerializable;
begin
  Result := 0;
  St := nil;
  Idx := 0;
  while ValueNext(AValue, St, Idx, Item) do
    Inc(Result);
end;

{ The value of a named field in a vkMap, or False when absent. }
function MapField(const AMap: TSerializable; const AName: string;
  out AValue: TSerializable): Boolean;
var
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
begin
  Result := False;
  if AMap.Kind <> vkMap then
    Exit;
  St := nil; Idx := 0;
  while ValueNext(AMap, St, Idx, Key) do
  begin
    if not ValueNext(AMap, St, Idx, Val) then
      Break;
    if ValueIsStringKind(Key.Kind) and (Key.DataLen = PtrUInt(Length(AName))) and
       ((Key.DataLen = 0) or (CompareByte(Key.Data^, PAnsiChar(AName)^, Key.DataLen) = 0)) then
    begin
      AValue := Val;
      Exit(True);
    end;
  end;
end;

{ The ordinal of the record field whose name equals AKey, or -1 when the record
  does not name it. A scan of the RECORD's own names (few), not of the row's
  pairs - which is what makes a record check O(pairs) instead of O(fields x
  pairs). }
function FieldIndex(const AN: PContractNode; const AKey: TSerializable): Integer;
var
  I: Integer;
begin
  Result := -1;
  if not ValueIsStringKind(AKey.Kind) then
    Exit;
  for I := 0 to AN^.Count - 1 do
    if (AN^.Kids[I].Node^.StrLen = AKey.DataLen) and
       ((AKey.DataLen = 0) or
        (CompareByte(AN^.Kids[I].Node^.StrData^, AKey.Data^, AKey.DataLen) = 0)) then
      Exit(I);
end;

function TContractRegistry.CheckAt(const AC: TContract; const AValue: TSerializable;
  const APath: TContractPath; const AName: string; ADepth: Integer;
  const ALimits: TContractLimits; var AErrors: TContractErrors): Boolean;
var
  N: PContractNode;
  I: Integer;
  Err: TContractErrors;
  St: PSerializableChunk;
  Idx, Count: Integer;
  Item, Key, Val: TSerializable;
  SeenArr: array of Boolean;
  SeenBits: QWord;
  Branch: TContract;
  TagVal: TSerializable;
  TagName: string;
  AnyOk: Boolean;
  Len: Int64;
  { the format/pattern arms }
  AText, ADetail: string;
  Parsed: TSerializable;
  Consumed: PtrUInt;
  JErr: TJsonError;
  JR: TJsonResult;
begin
  N := AC.Node;

  if ADepth > ALimits.MaxDepth then
    Exit(Fail(APath, AName, 'depth', 'contract nesting deeper than MaxDepth', ALimits, AErrors));

  case AC.Kind of
    ctAny: Result := True;

    ctNull: Result := (AValue.Kind = vkNull) or
      Fail(APath, AName, 'null', 'expected null, got ' + ValueKindName(AValue.Kind),
        ALimits, AErrors);

    ctNever: Result := Fail(APath, AName, 'never', 'no value matches never', ALimits, AErrors);

    ctBool: Result := (AValue.Kind = vkBool) or
      Fail(APath, AName, 'bool', 'expected bool, got ' + ValueKindName(AValue.Kind),
        ALimits, AErrors);

    ctInt64: Result := (AValue.Kind = vkInt64) or
      Fail(APath, AName, 'int64', 'expected int64, got ' + ValueKindName(AValue.Kind),
        ALimits, AErrors);

    ctDouble: Result := (AValue.Kind = vkDouble) or
      Fail(APath, AName, 'double', 'expected double, got ' + ValueKindName(AValue.Kind),
        ALimits, AErrors);

    ctText: Result := ValueIsStringKind(AValue.Kind) or
      Fail(APath, AName, 'text', 'expected text, got ' + ValueKindName(AValue.Kind),
        ALimits, AErrors);

    ctBytes: Result := (AValue.Kind = vkBytes) or
      Fail(APath, AName, 'bytes', 'expected bytes, got ' + ValueKindName(AValue.Kind),
        ALimits, AErrors);

    ctLiteral:
      Result := ValueEqual(AValue, N^.Lit) or
        Fail(APath, AName, 'literal', 'expected the literal value', ALimits, AErrors);

    ctEnum:
      begin
        AnyOk := False;
        for I := 0 to N^.Count - 1 do
          if ValueEqual(AValue, N^.Kids[I].Node^.Lit) then
          begin
            AnyOk := True;
            Break;
          end;
        Result := AnyOk or
          Fail(APath, AName, 'enum', 'expected one of the enum values', ALimits, AErrors);
      end;

    ctArray:
      begin
        if AValue.Kind <> vkArray then
          Exit(Fail(APath, AName, 'array', 'expected array, got ' + ValueKindName(AValue.Kind),
            ALimits, AErrors));
        Result := True;
        Count := 0;
        St := nil; Idx := 0;
        while ValueNext(AValue, St, Idx, Item) do
        begin
          { LAZY PATH: a step is pushed, the text is formatted only on failure }
          PushIndex(Count);
          if not CheckAt(N^.Kids^, Item, APath, AName, ADepth + 1, ALimits, AErrors) then
            Result := False;
          PopStep;
          Inc(Count);
        end;
      end;

    ctTuple:
      begin
        if AValue.Kind <> vkArray then
          Exit(Fail(APath, AName, 'tuple', 'expected array, got ' + ValueKindName(AValue.Kind),
            ALimits, AErrors));
        Count := AggregateCount(AValue);
        if Count <> N^.Count then
          Exit(Fail(APath, AName, 'tuple',
            SysUtils.Format('expected %d items, got %d', [N^.Count, Count]), ALimits, AErrors));
        Result := True;
        I := 0;
        St := nil; Idx := 0;
        while ValueNext(AValue, St, Idx, Item) do
        begin
          PushIndex(I);
          if not CheckAt(N^.Kids[I], Item, APath, AName, ADepth + 1, ALimits, AErrors) then
            Result := False;
          PopStep;
          Inc(I);
        end;
      end;

    ctRecord:
      begin
        if AValue.Kind <> vkMap then
          Exit(Fail(APath, AName, 'record', 'expected map, got ' + ValueKindName(AValue.Kind),
            ALimits, AErrors));
        { ONE PASS OVER THE MAP, not one walk per field: the old MapField-per-field
          loop was O(fields x pairs) - a 10-field record did 100 key comparisons
          (measured 2.6 us against 70 ns for a scalar; contract_bench). }
        { A BITSET for records of up to 64 fields - ZERO ALLOCATION, which is
          what makes a passing record check allocate nothing (a dynamic
          SetLength(Seen, ...) per check cost 224 bytes, measured). }
        SeenBits := 0;
        SeenArr := nil;
        if N^.Count > 64 then
        begin
          SetLength(SeenArr, N^.Count);
          for I := 0 to N^.Count - 1 do
            SeenArr[I] := False;
        end;
        Result := True;
        St := nil; Idx := 0;
        while ValueNext(AValue, St, Idx, Key) do
        begin
          if not ValueNext(AValue, St, Idx, Val) then
            Break;
          I := FieldIndex(N, Key);
          if I < 0 then
            Continue;               { a key the record does not name is IGNORED }
          if SeenArr <> nil then
            SeenArr[I] := True
          else
            SeenBits := SeenBits or (QWord(1) shl I);
          PushName(N^.Kids[I].Node);
          if not CheckAt(N^.Kids[I].Node^.Kids^, Val, APath, AName, ADepth + 1,
            ALimits, AErrors) then
            Result := False;
          PopStep;
        end;
        { the fields the map did not carry: Optional passes, required fails }
        for I := 0 to N^.Count - 1 do
        begin
          if SeenArr <> nil then
          begin
            if SeenArr[I] then
              Continue;
          end
          else if (SeenBits and (QWord(1) shl I)) <> 0 then
            Continue;
          if N^.Kids[I].Node^.Kids^.Kind = ctOptional then
            Continue;
          PushName(N^.Kids[I].Node);
          if not Fail(APath, AName, 'record',
            'required field "' + NodeStr(N^.Kids[I].Node) + '" is absent',
            ALimits, AErrors) then
            Result := False;
          PopStep;
        end;
      end;

    ctMap:
      begin
        if AValue.Kind <> vkMap then
          Exit(Fail(APath, AName, 'map', 'expected map, got ' + ValueKindName(AValue.Kind),
            ALimits, AErrors));
        Result := True;
        St := nil; Idx := 0;
        while ValueNext(AValue, St, Idx, Key) do
        begin
          if not ValueNext(AValue, St, Idx, Val) then
            Break;
          if not CheckAt(N^.Kids[0], Key, APath, AName, ADepth + 1, ALimits, AErrors) then
            Result := False;
          if not CheckAt(N^.Kids[1], Val, APath, AName, ADepth + 1, ALimits, AErrors) then
            Result := False;
        end;
      end;

    ctUnion:
      begin
        { every branch is tried; a failure reports ONE error per branch }
        AnyOk := False;
        for I := 0 to N^.Count - 1 do
        begin
          Err := nil;  { a scratch error list per branch }
          if CheckAt(N^.Kids[I], AValue, APath, AName, ADepth + 1, ALimits, Err) then
          begin
            AnyOk := True;
            Break;
          end;
        end;
        if AnyOk then
          Exit(True);
        Fail(APath, AName, 'union', 'no branch matched', ALimits, AErrors);
        { and one error per branch, with the branch's own detail }
        for I := 0 to N^.Count - 1 do
        begin
          Err := nil;
          CheckAt(N^.Kids[I], AValue, APath, AName, ADepth + 1, ALimits, Err);
          if (ALimits.MaxErrors > 0) and (Length(AErrors) >= ALimits.MaxErrors) then
            Break;
          if Length(Err) > 0 then
          begin
            { only the FIRST error of each branch is reported }
            SetLength(AErrors, Length(AErrors) + 1);
            AErrors[High(AErrors)] := Err[0];
            AErrors[High(AErrors)].Rule := 'union/' + Err[0].Rule;
          end;
        end;
        Result := False;
      end;

    ctIntersect:
      begin
        Result := True;
        for I := 0 to N^.Count - 1 do
          if not CheckAt(N^.Kids[I], AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
            Result := False;
      end;

    ctComplement:
      begin
        Err := nil;
        { it passes exactly when the operand does not }
        if CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, Err) then
          Result := Fail(APath, AName, 'complement', 'value is excluded by complement',
            ALimits, AErrors)
        else
          Result := True;
      end;

    ctDiscriminated:
      begin
        if AValue.Kind <> vkMap then
          Exit(Fail(APath, AName, 'discriminated',
            'expected map, got ' + ValueKindName(AValue.Kind), ALimits, AErrors));
        TagName := NodeStr(N);
        if not MapField(AValue, TagName, TagVal) then
          Exit(Fail(APath, AName, 'discriminated',
            'the tag field "' + TagName + '" is absent', ALimits, AErrors));
        Branch.Kind := ctNever; Branch.Node := nil;
        { find the branch whose tag field literal equals the value's tag }
        AnyOk := False;
        for I := 0 to N^.Count - 1 do
          if N^.Kids[I].Kind = ctRecord then
          begin
            { look up the branch's own tag field contract }
            for Idx := 0 to N^.Kids[I].Node^.Count - 1 do
              if NodeStr(N^.Kids[I].Node^.Kids[Idx].Node) = TagName then
              begin
                if (N^.Kids[I].Node^.Kids[Idx].Node^.Kids^.Kind = ctLiteral) and
                   ValueEqual(TagVal, N^.Kids[I].Node^.Kids[Idx].Node^.Kids^.Node^.Lit) then
                begin
                  Branch := N^.Kids[I];
                  AnyOk := True;
                end;
                Break;
              end;
          end;
        if not AnyOk then
          Exit(Fail(APath, AName, 'discriminated',
            'no branch matches the tag "' + TagName + '"', ALimits, AErrors));
        Result := CheckAt(Branch, AValue, APath, AName, ADepth + 1, ALimits, AErrors);
      end;

    ctRef:
      begin
        TagName := NodeStr(N);
        Branch := Lookup(TagName);
        if Branch.Kind = ctNever then
          Exit(Fail(APath, AName, 'ref', 'unknown contract ''' + TagName + '''',
            ALimits, AErrors));
        { the referenced contract's name travels down for its errors }
        Result := CheckAt(Branch, AValue, APath, TagName, ADepth + 1, ALimits, AErrors);
      end;

    ctMin:
      begin
        if not CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
          Exit(False);
        Result := True;
        if AValue.Kind = vkInt64 then
          Result := (AValue.Int64Val >= N^.IntVal) or
            Fail(APath, AName, 'min', SysUtils.Format('value %d is below the minimum %d',
              [AValue.Int64Val, N^.IntVal]), ALimits, AErrors)
        else if AValue.Kind = vkDouble then
          Result := (AValue.DoubleVal >= N^.IntVal) or
            Fail(APath, AName, 'min', SysUtils.Format('value %g is below the minimum %d',
              [AValue.DoubleVal, N^.IntVal]), ALimits, AErrors);
      end;

    ctMax:
      begin
        if not CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
          Exit(False);
        Result := True;
        if AValue.Kind = vkInt64 then
          Result := (AValue.Int64Val <= N^.IntVal) or
            Fail(APath, AName, 'max', SysUtils.Format('value %d is above the maximum %d',
              [AValue.Int64Val, N^.IntVal]), ALimits, AErrors)
        else if AValue.Kind = vkDouble then
          Result := (AValue.DoubleVal <= N^.IntVal) or
            Fail(APath, AName, 'max', SysUtils.Format('value %g is above the maximum %d',
              [AValue.DoubleVal, N^.IntVal]), ALimits, AErrors);
      end;

    ctMinLength:
      begin
        if not CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
          Exit(False);
        if ValueIsStringKind(AValue.Kind) then
          Len := AValue.DataLen
        else
          Len := AggregateCount(AValue);
        Result := (Len >= N^.IntVal) or
          Fail(APath, AName, 'minlength', SysUtils.Format('length %d is below the minimum %d',
            [Len, N^.IntVal]), ALimits, AErrors);
      end;

    ctMaxLength:
      begin
        if not CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
          Exit(False);
        if ValueIsStringKind(AValue.Kind) then
          Len := AValue.DataLen
        else
          Len := AggregateCount(AValue);
        Result := (Len <= N^.IntVal) or
          Fail(APath, AName, 'maxlength', SysUtils.Format('length %d is above the maximum %d',
            [Len, N^.IntVal]), ALimits, AErrors);
      end;

    ctFormat:
      begin
        { the operand first: the format is a refinement over it }
        if not CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
          Exit(False);
        { a text value is required }
        if not ValueIsStringKind(AValue.Kind) then
          Exit(Fail(APath, AName, 'format', 'expected text, got ' +
            ValueKindName(AValue.Kind), ALimits, AErrors));
        AText := ValueTextOf(AValue);
        if LowerCase(NodeStr(N)) = 'json' then
        begin
          { the text must PARSE ... }
          FScratch.Reset;
          JR := JsonDecode(SliceOf(PChar(AText), PtrUInt(Length(AText))), @FScratch,
            DefaultJsonLimits, Parsed, Consumed, JErr);
          if JR <> jrComplete then
            Exit(Fail(APath, AName, 'format', 'not JSON: ' + JErr.Detail,
              ALimits, AErrors));
          { ... and if a SUB-CONTRACT is carried, the parsed value must match it }
          if (N^.Count = 2) and (not CheckAt(N^.Kids[1], Parsed, APath, AName,
            ADepth + 1, ALimits, AErrors)) then
            Exit(False);
          Exit(True);
        end;
        if not FormatHolds(NodeStr(N), AText, ADetail) then
          Exit(Fail(APath, AName, 'format', ADetail, ALimits, AErrors));
        Result := True;
      end;

    ctPattern:
      begin
        if not CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
          Exit(False);
        if not ValueIsStringKind(AValue.Kind) then
          Exit(Fail(APath, AName, 'pattern', 'expected text, got ' +
            ValueKindName(AValue.Kind), ALimits, AErrors));
        AText := ValueTextOf(AValue);
        { the bound: a backtracker with no step budget (SPEC decision 7) }
        if (ALimits.MaxPatternInput > 0) and
           (Length(AText) > ALimits.MaxPatternInput) then
          Exit(Fail(APath, AName, 'pattern',
            SysUtils.Format('text is longer than MaxPatternInput (%d)',
              [ALimits.MaxPatternInput]), ALimits, AErrors));
        if not FPatterns[N^.IntVal].Exec(AText) then
          Exit(Fail(APath, AName, 'pattern',
            'text does not match /' + NodeStr(N) + '/', ALimits, AErrors));
        Result := True;
      end;

    ctOptional:
      { a record-field modifier: on a standalone value it is the operand }
      Result := CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors);

    ctNullable:
      begin
        if AValue.Kind = vkNull then
          Exit(True);
        Result := CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors);
      end;

    ctDefault:
      { the operand; a default only fires on Coerce, never on Check }
      Result := CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors);
  end;
end;

function TContractRegistry.CheckField(const AField: TContract;
  const AValue: TSerializable; const APath: TContractPath;
  const AName: string; ADepth: Integer;
  const ALimits: TContractLimits; var AErrors: TContractErrors;
  AOutPresent: Boolean): Boolean;
begin
  Result := AOutPresent;
  if not AOutPresent then
    Exit;
  Result := CheckAt(AField, AValue, APath, AName, ADepth, ALimits, AErrors);
end;

function TContractRegistry.Check(const AC: TContract; const AValue: TSerializable;
  const ALimits: TContractLimits; out AErrors: TContractErrors): Boolean;
var
  P: TContractPath;
begin
  AErrors := nil;
  P := nil;
  FStepCount := 0;      { the LAZY PATH starts empty }
  Result := CheckAt(AC, AValue, P, '', 0, ALimits, AErrors);
end;

function TContractRegistry.CheckToSerializable(const AC: TContract;
  const AValue: TSerializable; AArena: PArena;
  const ALimits: TContractLimits): TSerializable;
var
  Errors: TContractErrors;
  I, J: Integer;
  Arr, Row, PathArr: TSerializable;
  Step: TSerializable;
begin
  Check(AC, AValue, ALimits, Errors);
  Arr := ValueAggregate(vkArray);
  for I := 0 to High(Errors) do
  begin
    Row := ValueAggregate(vkMap);
    ValueAppend(AArena, Row, ValueString(AArena, 'path'));
    PathArr := ValueAggregate(vkArray);
    for J := 0 to High(Errors[I].Path) do
    begin
      Step := ValueString(AArena, Errors[I].Path[J]);
      ValueAppend(AArena, PathArr, Step);
    end;
    ValueAppend(AArena, Row, PathArr);
    ValueAppend(AArena, Row, ValueString(AArena, 'contract'));
    ValueAppend(AArena, Row, ValueString(AArena, Errors[I].Contract));
    ValueAppend(AArena, Row, ValueString(AArena, 'rule'));
    ValueAppend(AArena, Row, ValueString(AArena, Errors[I].Rule));
    ValueAppend(AArena, Row, ValueString(AArena, 'detail'));
    ValueAppend(AArena, Row, ValueString(AArena, Errors[I].Detail));
    ValueAppend(AArena, Arr, Row);
  end;
  Result := Arr;
end;

{ ---- the COERCE (decision 10): a second walk, with one guarantee ----
  If Coerce returns True, Check on the result returns True. Every branch either
  produces a value the contract describes, or fails and leaves AOut alone. }

{ A normalised decimal text: leading '+' dropped; a bare ".5" becomes "0.5" and
  a bare "5." becomes "5". The input is known to be a decimal (the Format check
  has passed). }
function NormaliseDecimal(const AText: string): string;
var
  T: string;
  I: Integer;
begin
  T := AText;
  if (T <> '') and (T[1] = '+') then
    Delete(T, 1, 1);
  if (T <> '') and (T[1] = '.') then
    Insert('0', T, 1);
  { a trailing dot with nothing after it: drop it (it is a number, not a shape) }
  I := Pos('.', T);
  if (I > 0) and (I = Length(T)) then
    Delete(T, I, 1);
  Result := T;
end;

function TContractRegistry.CoerceAt(const AC: TContract;
  const AValue: TSerializable; AArena: PArena; const APath: TContractPath;
  const AName: string; ADepth: Integer; const ALimits: TContractLimits;
  out AOut: TSerializable; var AErrors: TContractErrors): Boolean;
var
  N: PContractNode;
  I, Count: Integer;
  St: PSerializableChunk;
  Idx: Integer;
  Item, Key, Val, Got: TSerializable;
  Err: TContractErrors;
  AnyOk: Boolean;
  Txt2, S: string;
  NumI: Int64;
  NumD: Double;
  Branch: TContract;
  TagName: string;
  TagVal: TSerializable;
  Arr, Map: TSerializable;
  Seen: array of Boolean;
  JErrScratch: TJsonError;
  Consumed: PtrUInt;
begin
  Result := False;
  AOut := AValue;
  N := AC.Node;

  if ADepth > ALimits.MaxDepth then
    Exit(Fail(APath, AName, 'depth', 'contract nesting deeper than MaxDepth', ALimits, AErrors));

  case AC.Kind of
    ctAny: begin
      AOut := AValue;
      Result := True;
    end;

    ctNull: begin
      AOut := AValue;
      Result := (AValue.Kind = vkNull) or
        Fail(APath, AName, 'null', 'cannot coerce to null', ALimits, AErrors);
    end;

    ctNever: Result := Fail(APath, AName, 'never', 'no value matches never', ALimits, AErrors);

    ctBool: begin
      if AValue.Kind = vkBool then
      begin
        AOut := AValue;
        Exit(True);
      end;
      if ValueIsStringKind(AValue.Kind) then
      begin
        S := LowerCase(ValueTextOf(AValue));
        if (S = 'true') or (S = '1') then
        begin
          AOut := ValueBool(True);
          Exit(True);
        end;
        if (S = 'false') or (S = '0') then
        begin
          AOut := ValueBool(False);
          Exit(True);
        end;
      end;
      if (AValue.Kind = vkInt64) and (AValue.Int64Val in [0, 1]) then
      begin
        AOut := ValueBool(AValue.Int64Val = 1);
        Exit(True);
      end;
      Result := Fail(APath, AName, 'bool', 'cannot coerce ' +
        ValueKindName(AValue.Kind) + ' to bool', ALimits, AErrors);
    end;

    ctInt64: begin
      if AValue.Kind = vkInt64 then
      begin
        AOut := AValue;
        Exit(True);
      end;
      if AValue.Kind = vkDouble then
      begin
        { ONLY when exact - a coercion must not round silently }
        if (AValue.DoubleVal >= -9223372036854775808.0) and
           (AValue.DoubleVal < 9223372036854775808.0) and
           (AValue.DoubleVal = Int(AValue.DoubleVal)) then
        begin
          AOut := ValueInt64(Trunc(AValue.DoubleVal));
          Exit(True);
        end;
      end;
      if ValueIsStringKind(AValue.Kind) then
      begin
        if TryStrToInt64(ValueTextOf(AValue), NumI) then
        begin
          AOut := ValueInt64(NumI);
          Exit(True);
        end;
      end;
      Result := Fail(APath, AName, 'int64', 'cannot coerce to int64', ALimits, AErrors);
    end;

    ctDouble: begin
      if AValue.Kind = vkDouble then
      begin
        AOut := AValue;
        Exit(True);
      end;
      if AValue.Kind = vkInt64 then
      begin
        AOut := ValueDouble(AValue.Int64Val);
        Exit(True);
      end;
      if ValueIsStringKind(AValue.Kind) then
      begin
        if TryStrToFloat(ValueTextOf(AValue), NumD) then
        begin
          AOut := ValueDouble(NumD);
          Exit(True);
        end;
      end;
      Result := Fail(APath, AName, 'double', 'cannot coerce to double', ALimits, AErrors);
    end;

    ctText: begin
      if ValueIsStringKind(AValue.Kind) then
      begin
        AOut := ValueCopy(AArena, AValue);
        Exit(True);
      end;
      case AValue.Kind of
        vkInt64: begin AOut := ValueString(AArena, IntToStr(AValue.Int64Val)); Exit(True); end;
        vkDouble: begin AOut := ValueString(AArena, FloatToStr(AValue.DoubleVal)); Exit(True); end;
        vkBool: begin
          if AValue.BoolVal then AOut := ValueString(AArena, 'true')
          else AOut := ValueString(AArena, 'false');
          Exit(True);
        end;
      else
        Result := Fail(APath, AName, 'text', 'cannot coerce ' +
          ValueKindName(AValue.Kind) + ' to text', ALimits, AErrors);
      end;
    end;

    ctBytes: begin
      if AValue.Kind = vkBytes then
      begin
        AOut := ValueCopy(AArena, AValue);
        Exit(True);
      end;
      if ValueIsStringKind(AValue.Kind) then
      begin
        AOut := ValueBytes(AArena, AValue.Data, AValue.DataLen);
        Exit(True);
      end;
      Result := Fail(APath, AName, 'bytes', 'cannot coerce to bytes', ALimits, AErrors);
    end;

    ctLiteral: begin
      { coerces then requires equality; never changes a value to MATCH }
      if ValueEqual(AValue, N^.Lit) then
      begin
        AOut := AValue;
        Exit(True);
      end;
      Result := Fail(APath, AName, 'literal', 'expected the literal value', ALimits, AErrors);
    end;

    ctEnum: begin
      for I := 0 to N^.Count - 1 do
        if ValueEqual(AValue, N^.Kids[I].Node^.Lit) then
        begin
          AOut := AValue;
          Exit(True);
        end;
      Result := Fail(APath, AName, 'enum', 'expected one of the enum values', ALimits, AErrors);
    end;

    ctArray: begin
      if AValue.Kind <> vkArray then
        Exit(Fail(APath, AName, 'array', 'cannot coerce ' +
          ValueKindName(AValue.Kind) + ' to array', ALimits, AErrors));
      Arr := ValueAggregate(vkArray);
      Result := True;
      Count := 0;
      St := nil; Idx := 0;
      while ValueNext(AValue, St, Idx, Item) do
      begin
        PushIndex(Count);
        if not CoerceAt(N^.Kids^, Item, AArena, APath, AName, ADepth + 1, ALimits,
          Got, AErrors) then
          Result := False
        else
          ValueAppend(AArena, Arr, Got);
        PopStep;
        Inc(Count);
      end;
      if Result then
        AOut := Arr;
    end;

    ctTuple: begin
      if AValue.Kind <> vkArray then
        Exit(Fail(APath, AName, 'tuple', 'cannot coerce to tuple', ALimits, AErrors));
      Count := AggregateCount(AValue);
      if Count <> N^.Count then
        Exit(Fail(APath, AName, 'tuple',
          SysUtils.Format('expected %d items, got %d', [N^.Count, Count]), ALimits, AErrors));
      Arr := ValueAggregate(vkArray);
      Result := True;
      I := 0;
      St := nil; Idx := 0;
      while ValueNext(AValue, St, Idx, Item) do
      begin
        PushIndex(I);
        if not CoerceAt(N^.Kids[I], Item, AArena, APath, AName, ADepth + 1, ALimits,
          Got, AErrors) then
          Result := False
        else
          ValueAppend(AArena, Arr, Got);
        PopStep;
        Inc(I);
      end;
      if Result then
        AOut := Arr;
    end;

    ctRecord: begin
      if AValue.Kind <> vkMap then
        Exit(Fail(APath, AName, 'record', 'cannot coerce ' +
          ValueKindName(AValue.Kind) + ' to a record', ALimits, AErrors));
      Map := ValueAggregate(vkMap);
      SetLength(Seen, N^.Count);
      for I := 0 to N^.Count - 1 do
        Seen[I] := False;
      Result := True;
      { ONE PASS over the map (the same fix as CheckAt's record arm). }
      St := nil; Idx := 0;
      while ValueNext(AValue, St, Idx, Key) do
      begin
        if not ValueNext(AValue, St, Idx, Val) then
          Break;
        I := FieldIndex(N, Key);
        if I < 0 then
        begin
          { a key the record does not name is carried through unchanged }
          ValueAppend(AArena, Map, ValueCopy(AArena, Key));
          ValueAppend(AArena, Map, ValueCopy(AArena, Val));
          Continue;
        end;
        Seen[I] := True;
        PushName(N^.Kids[I].Node);
        if not CoerceAt(N^.Kids[I].Node^.Kids^, Val, AArena, APath, AName,
          ADepth + 1, ALimits, Got, AErrors) then
          Result := False
        else
        begin
          ValueAppend(AArena, Map, ValueString(AArena, NodeStr(N^.Kids[I].Node)));
          ValueAppend(AArena, Map, Got);
        end;
        PopStep;
      end;
      { the fields the map did not carry: Optional passes, Default takes its
        value, a required field fails }
      for I := 0 to N^.Count - 1 do
      begin
        if Seen[I] then
          Continue;
        if N^.Kids[I].Node^.Kids^.Kind = ctOptional then
          Continue;
        if N^.Kids[I].Node^.Kids^.Kind = ctDefault then
        begin
          Val := ValueCopy(AArena, N^.Kids[I].Node^.Kids^.Node^.Lit);
          ValueAppend(AArena, Map, ValueString(AArena, NodeStr(N^.Kids[I].Node)));
          ValueAppend(AArena, Map, Val);
          Continue;
        end;
        PushName(N^.Kids[I].Node);
        if not Fail(APath, AName, 'record',
          'required field "' + NodeStr(N^.Kids[I].Node) + '" is absent',
          ALimits, AErrors) then
          Result := False;
        PopStep;
      end;
      if Result then
        AOut := Map;
    end;

    ctMap: begin
      if AValue.Kind <> vkMap then
        Exit(Fail(APath, AName, 'map', 'cannot coerce to a map', ALimits, AErrors));
      Map := ValueAggregate(vkMap);
      Result := True;
      St := nil; Idx := 0;
      while ValueNext(AValue, St, Idx, Key) do
      begin
        if not ValueNext(AValue, St, Idx, Val) then
          Break;
        if not CoerceAt(N^.Kids[0], Key, AArena, APath, AName, ADepth + 1,
          ALimits, Got, AErrors) then
          Result := False
        else
          ValueAppend(AArena, Map, Got);
        if not CoerceAt(N^.Kids[1], Val, AArena, APath, AName, ADepth + 1,
          ALimits, Got, AErrors) then
          Result := False
        else
          ValueAppend(AArena, Map, Got);
      end;
      if Result then
        AOut := Map;
    end;

    ctUnion: begin
      { the FIRST branch that coerces wins }
      for I := 0 to N^.Count - 1 do
      begin
        Err := nil;
        if CoerceAt(N^.Kids[I], AValue, AArena, APath, AName, ADepth + 1,
          ALimits, Got, Err) then
        begin
          AOut := Got;
          Exit(True);
        end;
      end;
      { none did: report the union error and each branch's first failure }
      Fail(APath, AName, 'union', 'no branch matched', ALimits, AErrors);
      for I := 0 to N^.Count - 1 do
      begin
        Err := nil;
        CoerceAt(N^.Kids[I], AValue, AArena, APath, AName, ADepth + 1,
          ALimits, Got, Err);
        if (ALimits.MaxErrors > 0) and (Length(AErrors) >= ALimits.MaxErrors) then
          Break;
        if Length(Err) > 0 then
        begin
          SetLength(AErrors, Length(AErrors) + 1);
          AErrors[High(AErrors)] := Err[0];
          AErrors[High(AErrors)].Rule := 'union/' + Err[0].Rule;
        end;
      end;
      Result := False;
    end;

    ctIntersect, ctComplement: begin
      { pure GATES: no single value to produce - check only }
      Err := nil;
      if CheckAt(AC, AValue, APath, AName, ADepth, ALimits, Err) then
      begin
        AOut := AValue;
        Exit(True);
      end;
      Result := Fail(APath, AName, ContractKindName(AC.Kind),
        'the value does not satisfy the gate', ALimits, AErrors);
    end;

    ctDiscriminated: begin
      if AValue.Kind <> vkMap then
        Exit(Fail(APath, AName, 'discriminated', 'cannot coerce to a discriminated map',
          ALimits, AErrors));
      TagName := NodeStr(N);
      if not MapField(AValue, TagName, TagVal) then
        Exit(Fail(APath, AName, 'discriminated',
          'the tag field "' + TagName + '" is absent', ALimits, AErrors));
      AnyOk := False;
      Branch.Kind := ctNever; Branch.Node := nil;
      for I := 0 to N^.Count - 1 do
        if N^.Kids[I].Kind = ctRecord then
        begin
          for Idx := 0 to N^.Kids[I].Node^.Count - 1 do
            if NodeStr(N^.Kids[I].Node^.Kids[Idx].Node) = TagName then
            begin
              if (N^.Kids[I].Node^.Kids[Idx].Node^.Kids^.Kind = ctLiteral) and
                 ValueEqual(TagVal, N^.Kids[I].Node^.Kids[Idx].Node^.Kids^.Node^.Lit) then
              begin
                Branch := N^.Kids[I];
                AnyOk := True;
              end;
              Break;
            end;
        end;
      if not AnyOk then
        Exit(Fail(APath, AName, 'discriminated',
          'no branch matches the tag "' + TagName + '"', ALimits, AErrors));
      Result := CoerceAt(Branch, AValue, AArena, APath, AName, ADepth + 1,
        ALimits, AOut, AErrors);
    end;

    ctRef: begin
      TagName := NodeStr(N);
      Branch := Lookup(TagName);
      if Branch.Kind = ctNever then
        Exit(Fail(APath, AName, 'ref', 'unknown contract ''' + TagName + '''',
          ALimits, AErrors));
      Result := CoerceAt(Branch, AValue, AArena, APath, TagName, ADepth + 1,
        ALimits, AOut, AErrors);
    end;

    ctFormat: begin
      { a format that CHANGES the kind: Json parses the text to the value its
        sub-contract describes. Everything else normalises TEXT. }
      if LowerCase(NodeStr(N)) = 'json' then
      begin
        if not ValueIsStringKind(AValue.Kind) then
          Exit(Fail(APath, AName, 'format', 'expected text, got ' +
            ValueKindName(AValue.Kind), ALimits, AErrors));
        Txt2 := ValueTextOf(AValue);
        FScratch.Reset;
        if JsonDecode(SliceOf(PChar(Txt2), PtrUInt(Length(Txt2))), @FScratch,
             DefaultJsonLimits, Got, Consumed, JErrScratch) <> jrComplete then
          Exit(Fail(APath, AName, 'format', 'not JSON: ' + JErrScratch.Detail,
            ALimits, AErrors));
        AOut := ValueCopy(AArena, Got);
        if N^.Count = 2 then
        begin
          Err := nil;
          if not CheckAt(N^.Kids[1], AOut, APath, AName, ADepth + 1, ALimits, Err) then
          begin
            if Length(Err) > 0 then
            begin
              SetLength(AErrors, Length(AErrors) + 1);
              AErrors[High(AErrors)] := Err[0];
            end;
            Exit(False);
          end;
        end;
        Exit(True);
      end;
      { a text-normalising format: the operand must be text, and the value is
        the NORMALISED text }
      if not ValueIsStringKind(AValue.Kind) then
        Exit(Fail(APath, AName, 'format', 'expected text, got ' +
          ValueKindName(AValue.Kind), ALimits, AErrors));
      Txt2 := ValueTextOf(AValue);
      if not FormatHolds(NodeStr(N), Txt2, S) then
        Exit(Fail(APath, AName, 'format', S, ALimits, AErrors));
      if LowerCase(NodeStr(N)) = 'decimal' then
        AOut := ValueString(AArena, NormaliseDecimal(Txt2))
      else
        AOut := ValueCopy(AArena, AValue);
      Result := True;
    end;

    ctPattern: begin
      if not CoerceAt(N^.Kids^, AValue, AArena, APath, AName, ADepth + 1,
        ALimits, AOut, AErrors) then
        Exit(False);
      { the refinement is CHECKED on the coerced value }
      Err := nil;
      if not CheckAt(AC, AOut, APath, AName, ADepth, ALimits, Err) then
      begin
        if Length(Err) > 0 then
        begin
          SetLength(AErrors, Length(AErrors) + 1);
          AErrors[High(AErrors)] := Err[0];
        end;
        Exit(False);
      end;
      Result := True;
    end;

    ctMin, ctMax, ctMinLength, ctMaxLength: begin
      { refine: coerce the operand, then CHECK the refinement }
      if not CoerceAt(N^.Kids^, AValue, AArena, APath, AName, ADepth + 1,
        ALimits, Got, AErrors) then
        Exit(False);
      Err := nil;
      if not CheckAt(AC, Got, APath, AName, ADepth, ALimits, Err) then
      begin
        if Length(Err) > 0 then
        begin
          SetLength(AErrors, Length(AErrors) + 1);
          AErrors[High(AErrors)] := Err[0];
        end;
        Exit(False);
      end;
      AOut := Got;
      Result := True;
    end;

    ctOptional: begin
      { identical to the operand; optionality is a record-field property }
      Result := CoerceAt(N^.Kids^, AValue, AArena, APath, AName, ADepth + 1,
        ALimits, AOut, AErrors);
    end;

    ctNullable: begin
      if AValue.Kind = vkNull then
      begin
        AOut := AValue;
        Exit(True);
      end;
      Result := CoerceAt(N^.Kids^, AValue, AArena, APath, AName, ADepth + 1,
        ALimits, AOut, AErrors);
    end;

    ctDefault: begin
      Result := CoerceAt(N^.Kids^, AValue, AArena, APath, AName, ADepth + 1,
        ALimits, AOut, AErrors);
    end;
  end;

  { the POSTCONDITION: a successful coercion must pass Check }
  if Result then
  begin
    Err := nil;
    if not CheckAt(AC, AOut, APath, AName, 0, ALimits, Err) then
    begin
      if Length(Err) > 0 then
      begin
        SetLength(AErrors, Length(AErrors) + 1);
        AErrors[High(AErrors)] := Err[0];
      end;
      AOut := AValue;
      Result := False;
    end;
  end;
end;

function TContractRegistry.Coerce(const AC: TContract; const AValue: TSerializable;
  AArena: PArena; const ALimits: TContractLimits;
  out AOut: TSerializable; out AErrors: TContractErrors): Boolean;
var
  P: TContractPath;
begin
  AErrors := nil;
  P := nil;
  AOut := AValue;
  FStepCount := 0;      { the LAZY PATH starts empty }
  Result := CoerceAt(AC, AValue, AArena, P, '', 0, ALimits, AOut, AErrors);
end;

{ ================= the TEXT FORM (SPEC decision 14) ================= }

function ContractToSerializable(const AC: TContract; AArena: PArena): TSerializable;
var
  N: PContractNode;
  I: Integer;
  Arr, Row: TSerializable;
begin
  Result := ValueAggregate(vkMap);
  ValueAppend(AArena, Result, ValueString(AArena, 'kind'));
  ValueAppend(AArena, Result, ValueString(AArena, ContractKindName(AC.Kind)));
  N := AC.Node;

  case AC.Kind of
    ctAny, ctNull, ctNever, ctBool, ctInt64, ctDouble, ctText, ctBytes:
      ; { a leaf: the kind is the whole contract }

    ctLiteral: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'value'));
      ValueAppend(AArena, Result, ValueCopy(AArena, N^.Lit));
    end;

    ctEnum: begin
      Arr := ValueAggregate(vkArray);
      for I := 0 to N^.Count - 1 do
        ValueAppend(AArena, Arr, ValueCopy(AArena, N^.Kids[I].Node^.Lit));
      ValueAppend(AArena, Result, ValueString(AArena, 'values'));
      ValueAppend(AArena, Result, Arr);
    end;

    ctArray: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'of'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids^, AArena));
    end;

    ctTuple: begin
      Arr := ValueAggregate(vkArray);
      for I := 0 to N^.Count - 1 do
        ValueAppend(AArena, Arr, ContractToSerializable(N^.Kids[I], AArena));
      ValueAppend(AArena, Result, ValueString(AArena, 'items'));
      ValueAppend(AArena, Result, Arr);
    end;

    ctRecord: begin
      Arr := ValueAggregate(vkArray);
      for I := 0 to N^.Count - 1 do
      begin
        Row := ValueAggregate(vkMap);
        ValueAppend(AArena, Row, ValueString(AArena, 'name'));
        ValueAppend(AArena, Row, ValueString(AArena, NodeStr(N^.Kids[I].Node)));
        ValueAppend(AArena, Row, ValueString(AArena, 'contract'));
        ValueAppend(AArena, Row, ContractToSerializable(N^.Kids[I].Node^.Kids^, AArena));
        ValueAppend(AArena, Arr, Row);
      end;
      ValueAppend(AArena, Result, ValueString(AArena, 'fields'));
      ValueAppend(AArena, Result, Arr);
    end;

    ctMap: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'keys'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids[0], AArena));
      ValueAppend(AArena, Result, ValueString(AArena, 'values'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids[1], AArena));
    end;

    ctUnion, ctIntersect: begin
      Arr := ValueAggregate(vkArray);
      for I := 0 to N^.Count - 1 do
        ValueAppend(AArena, Arr, ContractToSerializable(N^.Kids[I], AArena));
      ValueAppend(AArena, Result, ValueString(AArena, 'branches'));
      ValueAppend(AArena, Result, Arr);
    end;

    ctComplement: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'of'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids^, AArena));
    end;

    ctDiscriminated: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'tag'));
      ValueAppend(AArena, Result, ValueString(AArena, NodeStr(N)));
      Arr := ValueAggregate(vkArray);
      for I := 0 to N^.Count - 1 do
        ValueAppend(AArena, Arr, ContractToSerializable(N^.Kids[I], AArena));
      ValueAppend(AArena, Result, ValueString(AArena, 'branches'));
      ValueAppend(AArena, Result, Arr);
    end;

    ctRef: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'name'));
      ValueAppend(AArena, Result, ValueString(AArena, NodeStr(N)));
    end;

    ctMin, ctMax, ctMinLength, ctMaxLength: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'of'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids^, AArena));
      ValueAppend(AArena, Result, ValueString(AArena, 'value'));
      ValueAppend(AArena, Result, ValueInt64(N^.IntVal));
    end;

    ctFormat: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'of'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids[0], AArena));
      ValueAppend(AArena, Result, ValueString(AArena, 'name'));
      ValueAppend(AArena, Result, ValueString(AArena, NodeStr(N)));
      if N^.Count = 2 then
      begin
        { the Json sub-contract }
        ValueAppend(AArena, Result, ValueString(AArena, 'sub'));
        ValueAppend(AArena, Result, ContractToSerializable(N^.Kids[1], AArena));
      end;
    end;

    ctPattern: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'of'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids^, AArena));
      ValueAppend(AArena, Result, ValueString(AArena, 'regex'));
      ValueAppend(AArena, Result, ValueString(AArena, NodeStr(N)));
    end;

    ctOptional, ctNullable: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'of'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids^, AArena));
    end;

    ctDefault: begin
      ValueAppend(AArena, Result, ValueString(AArena, 'of'));
      ValueAppend(AArena, Result, ContractToSerializable(N^.Kids^, AArena));
      ValueAppend(AArena, Result, ValueString(AArena, 'value'));
      ValueAppend(AArena, Result, ValueCopy(AArena, N^.Lit));
    end;
  end;
end;

{ ---- the parse ---- }

function KindFromName(const AName: string; out AKind: TContractKind): Boolean;
begin
  Result := True;
  if AName = 'any' then AKind := ctAny
  else if AName = 'null' then AKind := ctNull
  else if AName = 'never' then AKind := ctNever
  else if AName = 'bool' then AKind := ctBool
  else if AName = 'int64' then AKind := ctInt64
  else if AName = 'double' then AKind := ctDouble
  else if AName = 'text' then AKind := ctText
  else if AName = 'bytes' then AKind := ctBytes
  else if AName = 'literal' then AKind := ctLiteral
  else if AName = 'enum' then AKind := ctEnum
  else if AName = 'array' then AKind := ctArray
  else if AName = 'tuple' then AKind := ctTuple
  else if AName = 'record' then AKind := ctRecord
  else if AName = 'map' then AKind := ctMap
  else if AName = 'union' then AKind := ctUnion
  else if AName = 'intersect' then AKind := ctIntersect
  else if AName = 'complement' then AKind := ctComplement
  else if AName = 'discriminated' then AKind := ctDiscriminated
  else if AName = 'ref' then AKind := ctRef
  else if AName = 'min' then AKind := ctMin
  else if AName = 'max' then AKind := ctMax
  else if AName = 'minlength' then AKind := ctMinLength
  else if AName = 'maxlength' then AKind := ctMaxLength
  else if AName = 'format' then AKind := ctFormat
  else if AName = 'pattern' then AKind := ctPattern
  else if AName = 'optional' then AKind := ctOptional
  else if AName = 'nullable' then AKind := ctNullable
  else if AName = 'default' then AKind := ctDefault
  else
    Result := False;
end;

procedure ParseFail(var AErrors: TContractErrors; const ADetail: string);
var
  N: Integer;
begin
  N := Length(AErrors);
  SetLength(AErrors, N + 1);
  AErrors[N].Path := nil;
  AErrors[N].Contract := '';
  AErrors[N].Rule := 'contract';
  AErrors[N].Detail := ADetail;
end;

function ParseContract(AReg: TContractRegistry; const AVal: TSerializable;
  const ALimits: TContractLimits; ADepth: Integer;
  out AC: TContract; var AErrors: TContractErrors): Boolean;
var
  KindName: string;
  K: TContractKind;
  V, V1, V2: TSerializable;
  Vals: array of TSerializable;
  C1: TContract;
  Kids: array of TContract;
  Fields: array of TContractField;
  St: PSerializableChunk;
  Idx: Integer;
  Item: TSerializable;
begin
  Result := False;
  AC.Kind := ctNever;
  AC.Node := nil;

  if ADepth > ALimits.MaxDepth then
  begin
    ParseFail(AErrors, 'contract nesting deeper than MaxDepth');
    Exit;
  end;
  if AVal.Kind <> vkMap then
  begin
    ParseFail(AErrors, 'a contract must be a map, got ' + ValueKindName(AVal.Kind));
    Exit;
  end;
  if (not MapField(AVal, 'kind', V)) or (not ValueIsStringKind(V.Kind)) then
  begin
    ParseFail(AErrors, 'a contract needs a text "kind"');
    Exit;
  end;
  KindName := ValueTextOf(V);
  if not KindFromName(KindName, K) then
  begin
    ParseFail(AErrors, 'unknown contract kind ''' + KindName + '''');
    Exit;
  end;

  case K of
    ctAny: AC := AReg.Any;
    ctNull: AC := AReg.Null;
    ctNever: AC := AReg.Never;
    ctBool: AC := AReg.Bool;
    ctInt64: AC := AReg.Int64;
    ctDouble: AC := AReg.Double;
    ctText: AC := AReg.Text;
    ctBytes: AC := AReg.Bytes;

    ctLiteral: begin
      if not MapField(AVal, 'value', V) then
      begin
        ParseFail(AErrors, 'a literal contract needs a "value"');
        Exit;
      end;
      AC := AReg.Literal(V);
    end;

    ctEnum: begin
      if (not MapField(AVal, 'values', V)) or (V.Kind <> vkArray) then
      begin
        ParseFail(AErrors, 'an enum contract needs a "values" array');
        Exit;
      end;
      Vals := nil;
      St := nil; Idx := 0;
      while ValueNext(V, St, Idx, Item) do
      begin
        SetLength(Vals, Length(Vals) + 1);
        { Enum COPIES each value into the registry's arena, so the item may
          point into the caller's arena and die afterwards. }
        Vals[High(Vals)] := Item;
      end;
      if Length(Vals) = 0 then
      begin
        ParseFail(AErrors, 'an enum contract needs at least one value');
        Exit;
      end;
      AC := AReg.Enum(Vals);
    end;

    ctArray, ctComplement, ctOptional, ctNullable: begin
      if not MapField(AVal, 'of', V) then
      begin
        ParseFail(AErrors, 'a ''' + KindName + ''' contract needs an "of"');
        Exit;
      end;
      if not ParseContract(AReg, V, ALimits, ADepth + 1, C1, AErrors) then
        Exit;
      { if/else, not `case`: K is a TContractKind and -Sew wants EVERY arm of
        the enum in a case, which this narrow arm cannot honestly claim. }
      if K = ctArray then
        AC := AReg.ArrayOf(C1)
      else if K = ctComplement then
        AC := AReg.Complement(C1)
      else if K = ctOptional then
        AC := AReg.Optional(C1)
      else
        AC := AReg.Nullable(C1);
    end;

    ctTuple: begin
      if (not MapField(AVal, 'items', V)) or (V.Kind <> vkArray) then
      begin
        ParseFail(AErrors, 'a tuple contract needs an "items" array');
        Exit;
      end;
      Kids := nil;
      St := nil; Idx := 0;
      while ValueNext(V, St, Idx, Item) do
      begin
        if not ParseContract(AReg, Item, ALimits, ADepth + 1, C1, AErrors) then
          Exit;
        SetLength(Kids, Length(Kids) + 1);
        Kids[High(Kids)] := C1;
      end;
      if Length(Kids) = 0 then
      begin
        ParseFail(AErrors, 'a tuple contract needs at least one item');
        Exit;
      end;
      AC := AReg.Tuple(Kids);
    end;

    ctRecord: begin
      if (not MapField(AVal, 'fields', V)) or (V.Kind <> vkArray) then
      begin
        ParseFail(AErrors, 'a record contract needs a "fields" array');
        Exit;
      end;
      Fields := nil;
      St := nil; Idx := 0;
      while ValueNext(V, St, Idx, Item) do
      begin
        if (Item.Kind <> vkMap) or (not MapField(Item, 'name', V1)) or
           (not ValueIsStringKind(V1.Kind)) or (not MapField(Item, 'contract', V2)) then
        begin
          ParseFail(AErrors, 'a record field needs a "name" and a "contract"');
          Exit;
        end;
        if not ParseContract(AReg, V2, ALimits, ADepth + 1, C1, AErrors) then
          Exit;
        SetLength(Fields, Length(Fields) + 1);
        Fields[High(Fields)].Name := ValueTextOf(V1);
        Fields[High(Fields)].Contract := C1;
      end;
      if Length(Fields) = 0 then
      begin
        ParseFail(AErrors, 'a record contract needs at least one field');
        Exit;
      end;
      AC := AReg.RecordC(Fields);
    end;

    ctMap: begin
      if (not MapField(AVal, 'keys', V1)) or (not MapField(AVal, 'values', V2)) then
      begin
        ParseFail(AErrors, 'a map contract needs a "keys" and a "values"');
        Exit;
      end;
      if not ParseContract(AReg, V1, ALimits, ADepth + 1, C1, AErrors) then
        Exit;
      if not ParseContract(AReg, V2, ALimits, ADepth + 1, AC, AErrors) then
        Exit;
      AC := AReg.MapOf(C1, AC);
    end;

    ctUnion, ctIntersect: begin
      if (not MapField(AVal, 'branches', V)) or (V.Kind <> vkArray) then
      begin
        ParseFail(AErrors, 'a ''' + KindName + ''' contract needs a "branches" array');
        Exit;
      end;
      Kids := nil;
      St := nil; Idx := 0;
      while ValueNext(V, St, Idx, Item) do
      begin
        if not ParseContract(AReg, Item, ALimits, ADepth + 1, C1, AErrors) then
          Exit;
        SetLength(Kids, Length(Kids) + 1);
        Kids[High(Kids)] := C1;
      end;
      if Length(Kids) = 0 then
      begin
        ParseFail(AErrors, 'a ''' + KindName + ''' contract needs at least one branch');
        Exit;
      end;
      if K = ctUnion then
        AC := AReg.Union(Kids)
      else
        AC := AReg.Intersect(Kids);
    end;

    ctDiscriminated: begin
      if (not MapField(AVal, 'tag', V1)) or (not ValueIsStringKind(V1.Kind)) or
         (not MapField(AVal, 'branches', V)) or (V.Kind <> vkArray) then
      begin
        ParseFail(AErrors, 'a discriminated contract needs a "tag" and a "branches"');
        Exit;
      end;
      Kids := nil;
      St := nil; Idx := 0;
      while ValueNext(V, St, Idx, Item) do
      begin
        if not ParseContract(AReg, Item, ALimits, ADepth + 1, C1, AErrors) then
          Exit;
        SetLength(Kids, Length(Kids) + 1);
        Kids[High(Kids)] := C1;
      end;
      if Length(Kids) = 0 then
      begin
        ParseFail(AErrors, 'a discriminated contract needs at least one branch');
        Exit;
      end;
      AC := AReg.Discriminated(ValueTextOf(V1), Kids);
    end;

    ctRef: begin
      if (not MapField(AVal, 'name', V1)) or (not ValueIsStringKind(V1.Kind)) then
      begin
        ParseFail(AErrors, 'a ref contract needs a "name"');
        Exit;
      end;
      AC := AReg.Ref(ValueTextOf(V1));
    end;

    ctMin, ctMax, ctMinLength, ctMaxLength: begin
      if (not MapField(AVal, 'of', V)) or (not MapField(AVal, 'value', V1)) or
         (V1.Kind <> vkInt64) then
      begin
        ParseFail(AErrors, 'a ''' + KindName + ''' contract needs an "of" and an int "value"');
        Exit;
      end;
      if not ParseContract(AReg, V, ALimits, ADepth + 1, C1, AErrors) then
        Exit;
      if K = ctMin then
        AC := AReg.Min(C1, V1.Int64Val)
      else if K = ctMax then
        AC := AReg.Max(C1, V1.Int64Val)
      else if K = ctMinLength then
        AC := AReg.MinLength(C1, V1.Int64Val)
      else
        AC := AReg.MaxLength(C1, V1.Int64Val);
    end;

    ctFormat: begin
      if (not MapField(AVal, 'of', V)) or (not MapField(AVal, 'name', V1)) or
         (not ValueIsStringKind(V1.Kind)) then
      begin
        ParseFail(AErrors, 'a format contract needs an "of" and a "name"');
        Exit;
      end;
      if not ParseContract(AReg, V, ALimits, ADepth + 1, C1, AErrors) then
        Exit;
      if ValueTextOf(V1) = 'json' then
      begin
        { the Json format carries its sub-contract under "sub" }
        if MapField(AVal, 'sub', V2) then
        begin
          if not ParseContract(AReg, V2, ALimits, ADepth + 1, AC, AErrors) then
            Exit;
          AC := AReg.JsonOf(AC);
        end
        else
          AC := AReg.JsonOf(AReg.Any);
        Exit(True);
      end;
      AC := AReg.Format(C1, ValueTextOf(V1));
    end;

    ctPattern: begin
      if (not MapField(AVal, 'of', V)) or (not MapField(AVal, 'regex', V1)) or
         (not ValueIsStringKind(V1.Kind)) then
      begin
        ParseFail(AErrors, 'a pattern contract needs an "of" and a "regex"');
        Exit;
      end;
      if not ParseContract(AReg, V, ALimits, ADepth + 1, C1, AErrors) then
        Exit;
      try
        AC := AReg.Pattern(C1, ValueTextOf(V1));
      except
        on E: EContract do
        begin
          { a bad regex FAILS the parse (decision 14 rule 2) }
          ParseFail(AErrors, E.Message);
          Exit;
        end;
      end;
    end;

    ctDefault: begin
      if (not MapField(AVal, 'of', V)) or (not MapField(AVal, 'value', V1)) then
      begin
        ParseFail(AErrors, 'a default contract needs an "of" and a "value"');
        Exit;
      end;
      if not ParseContract(AReg, V, ALimits, ADepth + 1, C1, AErrors) then
        Exit;
      AC := AReg.Default(C1, V1);
    end;
  end;

  Result := True;
end;

function ContractFromSerializable(AReg: TContractRegistry;
  const ASerializable: TSerializable; const ALimits: TContractLimits;
  out AContract: TContract; out AErrors: TContractErrors): Boolean;
begin
  AErrors := nil;
  AContract.Kind := ctNever;
  AContract.Node := nil;
  Result := ParseContract(AReg, ASerializable, ALimits, 0, AContract, AErrors);
end;

end.
