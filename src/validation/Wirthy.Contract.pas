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
  SysUtils, Wirthy.Arena, Wirthy.Serializable;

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

  { The registry: the arena, the namespace, and the interner (SPEC decision 6). }
  TContractRegistry = class
  private
    FArena: TArena;
    FNames: array of record
      Name: string;
      Contract: TContract;
    end;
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
  end;

{ The default bounds: depth 64, no error cap, pattern input 4096. }
function DefaultContractLimits: TContractLimits;

{ The text name of a kind, and back. Used by the text form. }
function ContractKindName(AKind: TContractKind): string;

{ Deep equality of two values: kind AND content, recursively. }
function ValueEqual(const A, B: TSerializable): Boolean;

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
end;

destructor TContractRegistry.Destroy;
begin
  FArena.Done;
  inherited Destroy;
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

function TContractRegistry.Pattern(const AC: TContract; const ARegex: string): TContract;
begin
  { A regex is data. The compile-time check and the compiled pattern are the
    next phase; for now the regex is stored as arena text. }
  Result := Unary(ctPattern, AC);
  ArenaStr(ARegex, Result.Node^.StrData, Result.Node^.StrLen);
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
  AErrors[N].Path := APath;
  AErrors[N].Contract := AContract;
  AErrors[N].Rule := ARule;
  AErrors[N].Detail := ADetail;
end;

function NodeStr(const AN: PContractNode): string;
begin
  if (AN = nil) or (AN^.StrLen = 0) then
    Exit('');
  SetLength(Result, AN^.StrLen);
  Move(AN^.StrData^, Result[1], AN^.StrLen);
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

function TContractRegistry.CheckAt(const AC: TContract; const AValue: TSerializable;
  const APath: TContractPath; const AName: string; ADepth: Integer;
  const ALimits: TContractLimits; var AErrors: TContractErrors): Boolean;
var
  N: PContractNode;
  I: Integer;
  Sub: TContractPath;
  Err: TContractErrors;
  St: PSerializableChunk;
  Idx, Count: Integer;
  Item, Key, Val: TSerializable;
  Branch: TContract;
  Got: TSerializable;
  TagVal: TSerializable;
  TagName: string;
  AnyOk: Boolean;
  Len: Int64;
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
          Sub := Copy(APath);
          SetLength(Sub, Length(Sub) + 1);
          Sub[High(Sub)] := '[' + IntToStr(Count) + ']';
          if not CheckAt(N^.Kids^, Item, Sub, AName, ADepth + 1, ALimits, AErrors) then
            Result := False;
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
          Sub := Copy(APath);
          SetLength(Sub, Length(Sub) + 1);
          Sub[High(Sub)] := '[' + IntToStr(I) + ']';
          if not CheckAt(N^.Kids[I], Item, Sub, AName, ADepth + 1, ALimits, AErrors) then
            Result := False;
          Inc(I);
        end;
      end;

    ctRecord:
      begin
        if AValue.Kind <> vkMap then
          Exit(Fail(APath, AName, 'record', 'expected map, got ' + ValueKindName(AValue.Kind),
            ALimits, AErrors));
        Result := True;
        for I := 0 to N^.Count - 1 do
        begin
          { Kids[I] is a field node: StrData = the field name, Kids[0] = its contract }
          Sub := Copy(APath);
          SetLength(Sub, Length(Sub) + 1);
          Sub[High(Sub)] := NodeStr(N^.Kids[I].Node);
          if MapField(AValue, NodeStr(N^.Kids[I].Node), Got) then
          begin
            if not CheckAt(N^.Kids[I].Node^.Kids^, Got, Sub, AName, ADepth + 1,
              ALimits, AErrors) then
              Result := False;
          end
          else
          begin
            { absent: an Optional field passes; a required field fails }
            if N^.Kids[I].Node^.Kids^.Kind = ctOptional then
              { the Optional contract itself is satisfied by absence }
              Continue;
            if not Fail(Sub, AName, 'record',
              'required field "' + NodeStr(N^.Kids[I].Node) + '" is absent',
              ALimits, AErrors) then
              Result := False;
          end;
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
        if not CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
          Exit(False);
        Result := Fail(APath, AName, 'format',
          'unknown format ''' + NodeStr(N) + '''', ALimits, AErrors);
      end;

    ctPattern:
      begin
        if not CheckAt(N^.Kids^, AValue, APath, AName, ADepth + 1, ALimits, AErrors) then
          Exit(False);
        Result := Fail(APath, AName, 'pattern', 'regex matching is not implemented yet',
          ALimits, AErrors);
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

end.
