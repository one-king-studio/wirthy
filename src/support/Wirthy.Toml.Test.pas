unit Wirthy.Toml.Test;
{ Tests for Toml — the TOML codec (docs/features/Serialization/).

  THE BATTERY'S OWN TESTS. TOML is a document format an operator writes, so the
  codec must parse what a human would write and refuse what a human would not.

  The load-bearing test is TableHeadersNest: [table] headers used to be parsed
  and then DISCARDED, so every key landed at the root. And a global-index bug
  (ValueNext's Idx is per-chunk) made a >2-pair map mis-resolve its value
  pointer - so the multi-pair cases below are deliberately larger than one
  chunk (4 items = 2 pairs). }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Toml;

type
  TTomlTest = class(TTestCase)
  private
    FArena: TArena;
    function Dec(const S: AnsiString; out V: TSerializable;
      out E: TTomlError): Boolean;
    function DecOk(const S: AnsiString; out V: TSerializable): Boolean;
    function Enc(const V: TSerializable): AnsiString;
    { The map slot for a key, as a by-value copy. }
    function Field(const M: TSerializable; const AKey: string;
      out Val: TSerializable): Boolean;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { Scalars }
    procedure DecodesStringAndInt;
    procedure DecodesFloatsAndBooleans;
    procedure DecodesNegativeAndUnderscoredInts;
    procedure DecodesHexOctalBinary;
    procedure DecodesLiteralString;
    procedure DecodesMultiLineString;

    { Tables — the header bug lives here }
    procedure TableHeadersNest;
    procedure DottedTableHeadersNest;
    procedure NestedTablesInsideNestedTables;
    procedure ManyPairsInOneTable;
    procedure ArraysAndInlineTables;

    { Errors }
    procedure DuplicateKeyIsRefused;
    procedure BadSyntaxIsAnError;
    procedure UnterminatedStringIsAnError;

    { TOML's value space: representable, or refused }
    procedure NullCannotBeEncoded;
    procedure DatetimeIsRefusedNotCarriedAsText;
    procedure SetIsRefused;
    procedure VerbatimIsRefused;
    procedure ErrorsAreRefused;
    procedure BignumIsRefused;
    procedure PushIsRefused;
    procedure RepresentableAgreesWithTheEncoder;

    { Round trip }
    procedure RoundTripsASimpleDocument;
    procedure RoundTripsANestedDocument;
  end;

implementation

function ViewOf(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Exit(SliceEmpty);
  Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

procedure TTomlTest.SetUp;
begin
  FArena.Init(1 shl 22, False);
end;

procedure TTomlTest.TearDown;
begin
  FArena.Done;
end;

function TTomlTest.Dec(const S: AnsiString; out V: TSerializable;
  out E: TTomlError): Boolean;
begin
  Result := TomlDecode(ViewOf(S), @FArena, DefaultTomlLimits, V, E) = ttComplete;
end;

function TTomlTest.DecOk(const S: AnsiString; out V: TSerializable): Boolean;
var
  E: TTomlError;
begin
  Result := Dec(S, V, E);
  if not Result then
    Fail('expected a decode of [' + string(S) + ']: line ' +
      IntToStr(E.Line) + ' ' + E.Detail);
end;

function TTomlTest.Enc(const V: TSerializable): AnsiString;
var
  Buf: array[0..8191] of Byte;
  N: PtrUInt;
  E: TTomlError;
begin
  if not TomlEncode(TTomlValue(V), @Buf[0], SizeOf(Buf), N, E) then
    Fail('encode failed: ' + E.Detail);
  SetLength(Result, N);
  if N > 0 then
    Move(Buf[0], Result[1], N);
end;

function TTomlTest.Field(const M: TSerializable; const AKey: string;
  out Val: TSerializable): Boolean;
var
  State: PSerializableChunk;
  Idx, Seen: Integer;
  Item: TSerializable;
begin
  { A GLOBAL Seen counter, not ValueNext's per-chunk Idx - the same trap the
    codec itself fell into. ValueAt is public and counts globally, so the value
    is found by an absolute position. }
  Val := ValueNull;
  Result := False;
  State := nil;
  Idx := 0;
  Seen := 0;
  while ValueNext(M, State, Idx, Item) do
  begin
    if (Seen mod 2) = 0 then
      if (Item.DataLen = PtrUInt(Length(AKey)))
        and ((Item.DataLen = 0)
          or (CompareByte(Item.Data^, AKey[1], Item.DataLen) = 0)) then
        Exit(ValueAt(M, Seen + 1, Val));
    Inc(Seen);
  end;
end;

procedure TTomlTest.DecodesStringAndInt;
var
  V, F: TSerializable;
begin
  AssertTrue('decodes', DecOk('name = "wirthy"' + #10 + 'port = 8080' + #10, V));
  AssertTrue('has name', Field(V, 'name', F));
  AssertEquals('name is a string kind', True, ValueIsStringKind(F.Kind));
  AssertTrue('has port', Field(V, 'port', F));
  AssertEquals('port value', 8080, F.Int64Val);
end;

procedure TTomlTest.DecodesFloatsAndBooleans;
var
  V, F: TSerializable;
begin
  AssertTrue('decodes', DecOk('pi = 3.14' + #10 + 'on = true' + #10, V));
  AssertTrue('has pi', Field(V, 'pi', F));
  AssertEquals('pi', Ord(vkDouble), Ord(F.Kind));
  AssertTrue('has on', Field(V, 'on', F));
  AssertEquals('on is a bool', Ord(vkBool), Ord(F.Kind));
  AssertTrue('and true', F.BoolVal);
end;

procedure TTomlTest.DecodesNegativeAndUnderscoredInts;
var
  V, F: TSerializable;
begin
  AssertTrue('decodes', DecOk('a = -7' + #10 + 'b = 1_000_000' + #10, V));
  AssertTrue('has a', Field(V, 'a', F));
  AssertEquals('a', -7, F.Int64Val);
  AssertTrue('has b', Field(V, 'b', F));
  AssertEquals('b', 1000000, F.Int64Val);
end;

procedure TTomlTest.DecodesHexOctalBinary;
var
  V, F: TSerializable;
begin
  AssertTrue('decodes',
    DecOk('h = 0x1F' + #10 + 'o = 0o17' + #10 + 'b = 0b101' + #10, V));
  AssertTrue('has h', Field(V, 'h', F));
  AssertEquals('hex', 31, F.Int64Val);
  AssertTrue('has o', Field(V, 'o', F));
  AssertEquals('octal', 15, F.Int64Val);
  AssertTrue('has b', Field(V, 'b', F));
  AssertEquals('binary', 5, F.Int64Val);
end;

procedure TTomlTest.DecodesLiteralString;
var
  V, F: TSerializable;
begin
  { a literal string has NO escapes: a backslash is a backslash }
  AssertTrue('decodes', DecOk('re = ''a\b''' + #10, V));
  AssertTrue('has re', Field(V, 're', F));
  AssertEquals('two bytes of content', PtrUInt(3), F.DataLen);
end;

procedure TTomlTest.DecodesMultiLineString;
var
  V, F: TSerializable;
  S: AnsiString;
begin
  S := 'body = """' + #10 + 'line one' + #10 + 'line two"""' + #10;
  AssertTrue('decodes', DecOk(S, V));
  AssertTrue('has body', Field(V, 'body', F));
  AssertTrue('content present', F.DataLen > 0);
end;

procedure TTomlTest.TableHeadersNest;
var
  V, T, P: TSerializable;
begin
  { THE BUG: [table] headers used to be parsed and then discarded, so 'port'
    landed at the root. Verifies the sub-table now exists AND holds the key. }
  AssertTrue('decodes',
    DecOk('[server]' + #10 + 'port = 8080' + #10, V));
  AssertTrue('a server table exists', Field(V, 'server', T));
  AssertEquals('and it is a map', Ord(vkMap), Ord(T.Kind));
  AssertTrue('holding port', Field(T, 'port', P));
  AssertEquals('port value', 8080, P.Int64Val);
  AssertFalse('port is NOT at the root', Field(V, 'port', P));
end;

procedure TTomlTest.DottedTableHeadersNest;
var
  V, A, B, C: TSerializable;
begin
  AssertTrue('decodes',
    DecOk('[a.b]' + #10 + 'c = 1' + #10, V));
  AssertTrue('has a', Field(V, 'a', A));
  AssertTrue('has a.b', Field(A, 'b', B));
  AssertEquals('b is a map', Ord(vkMap), Ord(B.Kind));
  AssertTrue('has a.b.c', Field(B, 'c', C));
  AssertEquals('c', 1, C.Int64Val);
end;

procedure TTomlTest.NestedTablesInsideNestedTables;
var
  V, A, B, C: TSerializable;
begin
  AssertTrue('decodes',
    DecOk('[a]' + #10 + 'x = 1' + #10 + '[a.b]' + #10 + 'y = 2' + #10 +
      '[c]' + #10 + 'z = 3' + #10, V));
  AssertTrue('has a', Field(V, 'a', A));
  AssertTrue('has a.x', Field(A, 'x', C));
  AssertEquals('x', 1, C.Int64Val);
  AssertTrue('has a.b', Field(A, 'b', B));
  AssertTrue('has a.b.y', Field(B, 'y', C));
  AssertEquals('y', 2, C.Int64Val);
  AssertTrue('has c', Field(V, 'c', A));
  AssertTrue('has c.z', Field(A, 'z', C));
  AssertEquals('z', 3, C.Int64Val);
end;

procedure TTomlTest.ManyPairsInOneTable;
var
  V, F: TSerializable;
  S: AnsiString;
  I: Integer;
begin
  { MORE THAN ONE CHUNK: the first chunk holds 4 items (2 pairs), so six pairs
    crosses a boundary - which is exactly what used to mis-resolve the value
    pointer (EValueNotAggregate, or a silently wrong value). }
  S := '';
  for I := 1 to 12 do
    S := S + 'k' + IntToStr(I) + ' = ' + IntToStr(I) + #10;
  AssertTrue('decodes', DecOk(S, V));
  for I := 1 to 12 do
  begin
    AssertTrue('has k' + IntToStr(I), Field(V, 'k' + IntToStr(I), F));
    AssertEquals('k' + IntToStr(I) + ' value', I, F.Int64Val);
  end;
end;

procedure TTomlTest.ArraysAndInlineTables;
var
  V, F, Item: TSerializable;
begin
  AssertTrue('decodes',
    DecOk('list = [1, 2, 3]' + #10 + 'tbl = {a = 1, b = "x"}' + #10, V));
  AssertTrue('has list', Field(V, 'list', F));
  AssertEquals('list is an array', Ord(vkArray), Ord(F.Kind));
  AssertEquals('three items', 3, F.Total);
  AssertTrue('item 0', ValueAt(F, 0, Item));
  AssertEquals('item 0 value', 1, Item.Int64Val);

  AssertTrue('has tbl', Field(V, 'tbl', F));
  AssertEquals('tbl is a map', Ord(vkMap), Ord(F.Kind));
end;

procedure TTomlTest.DuplicateKeyIsRefused;
var
  V: TSerializable;
  E: TTomlError;
begin
  AssertFalse('a duplicate key is refused',
    Dec('a = 1' + #10 + 'a = 2' + #10, V, E));
  AssertEquals('and it says why', Ord(teDuplicateKey), Ord(E.Kind));
end;

procedure TTomlTest.BadSyntaxIsAnError;
var
  V: TSerializable;
  E: TTomlError;
begin
  AssertFalse('a bare key with no =', Dec('justakey' + #10, V, E));
  AssertFalse('an empty value', Dec('a = ' + #10, V, E));
  AssertFalse('a missing ]', Dec('[table' + #10, V, E));
end;

procedure TTomlTest.UnterminatedStringIsAnError;
var
  V: TSerializable;
  E: TTomlError;
begin
  AssertFalse('a string that never closes', Dec('a = "unterminated' + #10, V, E));
  AssertEquals('reported as a bad string', Ord(teBadString), Ord(E.Kind));
end;

procedure TTomlTest.NullCannotBeEncoded;
var
  M: TSerializable;
  E: TTomlError;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
begin
  { TOML has no null. The choice is to refuse, not to silently omit the key -
    omitting it would change what the document says. }
  M := ValueAggregate(vkMap);
  ValueAppend(@FArena, M, ValueBytesOf(@FArena, 'n'));
  ValueAppend(@FArena, M, ValueNull);
  AssertFalse('encoding vkNull is refused',
    TomlEncode(TTomlValue(M), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('with the not-representable error kind',
    Ord(teNotRepresentable), Ord(E.Kind));
end;

procedure TTomlTest.DatetimeIsRefusedNotCarriedAsText;
var
  V: TSerializable;
  E: TTomlError;
begin
  { TOML HAS datetimes; TSerializable has no date kind. It used to decode to
    vkBytes, which turned a date into a string - a silent change of type. It is
    refused instead, on both sides. }
  AssertFalse('a datetime is refused on decode',
    Dec('when = 1979-05-27T07:32:00Z' + #10, V, E));
  AssertEquals('with the not-representable kind',
    Ord(teNotRepresentable), Ord(E.Kind));
end;

procedure TTomlTest.SetIsRefused;
var
  M, S: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TTomlError;
begin
  { A vkSet used to encode as a TOML array - a set is not an array. }
  S := ValueAggregate(vkSet);
  ValueAppend(@FArena, S, ValueInt64(1));
  M := ValueAggregate(vkMap);
  ValueAppend(@FArena, M, ValueBytesOf(@FArena, 's'));
  ValueAppend(@FArena, M, S);
  AssertFalse('a set has no TOML form',
    TomlEncode(TTomlValue(M), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(teNotRepresentable), Ord(E.Kind));
  AssertFalse('the predicate agrees', TTomlValue(M).IsRepresentable);
end;

procedure TTomlTest.VerbatimIsRefused;
var
  M, W: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TTomlError;
begin
  W := ValueVerbatim(@FArena, 'txt', PByte(PAnsiChar('hi')), 2);
  M := ValueAggregate(vkMap);
  ValueAppend(@FArena, M, ValueBytesOf(@FArena, 'w'));
  ValueAppend(@FArena, M, W);
  AssertFalse('a verbatim has no TOML form',
    TomlEncode(TTomlValue(M), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(teNotRepresentable), Ord(E.Kind));
end;

procedure TTomlTest.ErrorsAreRefused;
var
  M, X: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TTomlError;
begin
  X := ValueKindOf(@FArena, vkSimpleError, PByte(PAnsiChar('ERR x')), 5);
  M := ValueAggregate(vkMap);
  ValueAppend(@FArena, M, ValueBytesOf(@FArena, 'e'));
  ValueAppend(@FArena, M, X);
  AssertFalse('an error has no TOML form',
    TomlEncode(TTomlValue(M), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(teNotRepresentable), Ord(E.Kind));
end;

procedure TTomlTest.BignumIsRefused;
var
  M, B: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TTomlError;
begin
  B := ValueBignum(@FArena, '123456789012345678901234567890');
  M := ValueAggregate(vkMap);
  ValueAppend(@FArena, M, ValueBytesOf(@FArena, 'b'));
  ValueAppend(@FArena, M, B);
  AssertFalse('a bignum has no TOML form',
    TomlEncode(TTomlValue(M), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(teNotRepresentable), Ord(E.Kind));
end;

procedure TTomlTest.PushIsRefused;
var
  M, P: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TTomlError;
begin
  P := ValueAggregate(vkPush);
  ValueAppend(@FArena, P, ValueInt64(1));
  M := ValueAggregate(vkMap);
  ValueAppend(@FArena, M, ValueBytesOf(@FArena, 'p'));
  ValueAppend(@FArena, M, P);
  AssertFalse('a push has no TOML form',
    TomlEncode(TTomlValue(M), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(teNotRepresentable), Ord(E.Kind));
end;

procedure TTomlTest.RepresentableAgreesWithTheEncoder;
var
  K: TSerializableKind;
  V, M: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TTomlError;
  Encoded: Boolean;
begin
  { The predicate and the encoder are two implementations of one rule. The root
    must be a map, so each kind is wrapped in one. }
  for K := Low(TSerializableKind) to High(TSerializableKind) do
  begin
    case K of
      vkNull: V := ValueNull;
      vkBool: V := ValueBool(True);
      vkInt64: V := ValueInt64(1);
      vkDouble: V := ValueDouble(1.5);
      vkBytes: V := ValueBytesOf(@FArena, 'bytes');
      vkSimpleString: V := ValueString(@FArena, 'text');
      vkSimpleError: V := ValueKindOf(@FArena, vkSimpleError,
        PByte(PAnsiChar('ERR x')), 5);
      vkBlobError: V := ValueKindOf(@FArena, vkBlobError,
        PByte(PAnsiChar('ERR x')), 5);
      vkVerbatim: V := ValueVerbatim(@FArena, 'txt', PByte(PAnsiChar('hi')), 2);
      vkBignum: V := ValueBignum(@FArena, '12345');
      vkArray: V := ValueAggregate(vkArray);
      vkSet: V := ValueAggregate(vkSet);
      vkMap: V := ValueAggregate(vkMap);
      vkPush: V := ValueAggregate(vkPush);
    end;
    M := ValueAggregate(vkMap);
    ValueAppend(@FArena, M, ValueBytesOf(@FArena, 'k'));
    ValueAppend(@FArena, M, V);
    Encoded := TomlEncode(TTomlValue(M), @Buf[0], SizeOf(Buf), N, E);
    AssertEquals(ValueKindName(K) + ': predicate and encoder agree',
      TTomlValue(M).IsRepresentable, Encoded);
  end;
end;

procedure TTomlTest.RoundTripsASimpleDocument;
var
  V: TSerializable;
  Out1: AnsiString;
begin
  AssertTrue('decodes', DecOk('name = "wirthy"' + #10 + 'port = 8080' + #10, V));
  Out1 := Enc(V);
  AssertTrue('re-decodes', DecOk(Out1, V));
  AssertEquals('two lines', 2, Length(Out1) - Length(StringReplace(string(Out1),
    #10, '', [rfReplaceAll])));
end;

procedure TTomlTest.RoundTripsANestedDocument;
var
  V, T, P: TSerializable;
  Out1: AnsiString;
begin
  AssertTrue('decodes',
    DecOk('[server]' + #10 + 'port = 8080' + #10 + 'tls = true' + #10, V));
  Out1 := Enc(V);
  AssertTrue('re-decodes', DecOk(Out1, V));
  AssertTrue('server survives', Field(V, 'server', T));
  AssertEquals('as a map', Ord(vkMap), Ord(T.Kind));
  AssertTrue('with port', Field(T, 'port', P));
  AssertEquals('8080', 8080, P.Int64Val);
end;

initialization
  RegisterTest(TTomlTest);
end.
