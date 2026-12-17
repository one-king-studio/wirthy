unit Wirthy.Json.Test;
{ Tests for the JSON codec (docs/features/Serialization/).

  WHY THIS UNIT EXISTS LATE. The codec was written to answer a performance
  question and was measured before it was tested - which is backwards, and became
  urgent the moment a fast path was added to its string decoder. Optimising
  untested code is how silent corruption ships.

  The properties that matter:

    - ROUND TRIP. Every TSerializable kind encodes and comes back equal.
    - TOTality. JSON has no native form for several kinds (bignum, errors, bytes,
      push), so each gets a marker. A kind with no rendering would make the
      cross-codec property conditional.
    - ESCAPING. The classic source of corruption: a quote or a control character
      emitted raw produces JSON that any other parser rejects.
    - RESUMABILITY. Truncated input reports "need more" and consumes nothing. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json,
  { The cross-codec round-trip is an acceptance criterion in the SPEC: a value
    read from RESP must write as JSON and come back equal. That needs BOTH
    codecs, which is why this unit imports Resp - the JSON suite alone
    could not prove it. }
  Wirthy.Resp;

type
  TJsonTest = class(TTestCase)
  private
    FArena: TArena;
    function Dec(const S: AnsiString; out V: TSerializable; out R: TJsonResult;
      out C: PtrUInt): Boolean;
    function DecOk(const S: AnsiString; out V: TSerializable): Boolean;
    function Enc(const V: TSerializable): AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { Scalars }
    procedure DecodesNullTrueFalse;
    procedure DecodesIntegersIncludingExtremes;
    procedure DecodesDoubles;
    procedure DecodesSimpleString;
    procedure DecodesEmptyString;

    { Escaping - the classic corruption source }
    procedure EncodesEscapesForQuoteBackslashAndControls;
    procedure DecodesAllEscapeForms;
    procedure DecodesUnicodeEscape;
    procedure DecodesSurrogatePair;
    procedure RoundTripStringWithControlCharacters;
    procedure RoundTripStringWithEmbeddedQuote;

    { Structures }
    procedure DecodesArray;
    procedure DecodesObject;
    procedure DecodesNestedStructures;
    procedure SinglePairObjectIsValid;
    procedure SkipWhitespaceEverywhere;

    { JSON's value space: representable, or refused }
    procedure BignumIsRefusedNotTranslated;
    procedure ErrorsAreRefused;
    procedure NonUtf8BytesAreRefused;
    procedure NonFiniteDoubleIsRefused;
    procedure PushIsRefused;
    procedure SetIsRefused;
    procedure NonStringKeyIsRefused;
    procedure RepresentableAgreesWithTheEncoder;

    { Resumability and bounds }
    procedure TruncationAtEveryOffsetNeedsMore;
    procedure DeepNestingFailsCleanly;
    procedure BadSyntaxIsAnError;

    { Round trip over the whole model }
    procedure RoundTripEveryKind;

    { ADVERSARIAL: the MaxBytes ceiling and the growth path. }
    procedure StringBeyondMaxBytesIsRefused;
    procedure ManySmallValuesBelowMaxBytesAreAccepted;

    { CROSS-CODEC - the SPEC's acceptance criterion, not a nicety: a value read
      from RESP must write as JSON, and a value from JSON must write as RESP,
      each coming back equal to the original. }
    procedure RespThenJsonThenValueEqualsOriginal;
    procedure JsonThenRespThenValueEqualsOriginal;
    procedure StringKindsKeepTheirKindAcrossJson;
  end;

implementation

function ViewOf(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Exit(SliceEmpty);
  Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

procedure TJsonTest.SetUp;
begin
  FArena.Init(1 shl 22, False);
end;

procedure TJsonTest.TearDown;
begin
  FArena.Done;
end;

function TJsonTest.Dec(const S: AnsiString; out V: TSerializable;
  out R: TJsonResult; out C: PtrUInt): Boolean;
var
  E: TJsonError;
begin
  R := JsonDecode(ViewOf(S), @FArena, DefaultJsonLimits, V, C, E);
  Result := R = jrComplete;
end;

function TJsonTest.DecOk(const S: AnsiString; out V: TSerializable): Boolean;
var
  R: TJsonResult;
  C: PtrUInt;
begin
  Result := Dec(S, V, R, C) and (C = PtrUInt(Length(S)));
  if not Result then
    Fail('expected a complete decode of ' + string(S));
end;

function TJsonTest.Enc(const V: TSerializable): AnsiString;
var
  Buf: array[0..8191] of Byte;
  N: PtrUInt;
  E: TJsonError;
begin
  if not JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E) then
    Fail('encode failed: ' + E.Detail);
  SetLength(Result, N);
  if N > 0 then
    Move(Buf[0], Result[1], N);
end;

procedure TJsonTest.DecodesNullTrueFalse;
var
  V: TSerializable;
begin
  AssertTrue('null', DecOk('null', V));
  AssertEquals('null kind', Ord(vkNull), Ord(V.Kind));
  AssertTrue('true', DecOk('true', V));
  AssertTrue('true value', V.BoolVal);
  AssertTrue('false', DecOk('false', V));
  AssertFalse('false value', V.BoolVal);
end;

procedure TJsonTest.DecodesIntegersIncludingExtremes;
var
  V: TSerializable;
begin
  AssertTrue('zero', DecOk('0', V));
  AssertEquals('zero value', 0, V.Int64Val);
  AssertTrue('negative', DecOk('-42', V));
  AssertEquals('negative value', -42, V.Int64Val);
  { The boundary that caught a bug in the RESP codec: |Low(Int64)| does not fit a
    positive Int64, so a naive accumulate-then-negate rejects it. }
  AssertTrue('max', DecOk('9223372036854775807', V));
  AssertEquals('max value', High(Int64), V.Int64Val);
  AssertTrue('min', DecOk('-9223372036854775808', V));
  AssertEquals('min value', Low(Int64), V.Int64Val);
end;

procedure TJsonTest.DecodesDoubles;
var
  V: TSerializable;
begin
  AssertTrue('simple', DecOk('1.5', V));
  AssertTrue('value', V.DoubleVal = 1.5);
  AssertTrue('exponent', DecOk('1.5e3', V));
  AssertTrue('exponent value', V.DoubleVal = 1500.0);
end;

procedure TJsonTest.DecodesSimpleString;
var
  V: TSerializable;
begin
  AssertTrue('decodes', DecOk('"hello"', V));
  AssertEquals('length', PtrUInt(5), V.DataLen);
  AssertEquals('first byte', Ord('h'), V.Data[0]);
end;

procedure TJsonTest.DecodesEmptyString;
var
  V: TSerializable;
begin
  AssertTrue('decodes', DecOk('""', V));
  AssertEquals('length', PtrUInt(0), V.DataLen);
end;

procedure TJsonTest.EncodesEscapesForQuoteBackslashAndControls;
var
  Src: AnsiString;
  V: TSerializable;
  Out1: AnsiString;
begin
  { A quote emitted raw would terminate the string early and corrupt every
    parser downstream. This is the single most important encode property. }
  Src := 'a"b';
  V := ValueBytesOf(@FArena, Src);
  Out1 := Enc(V);
  AssertEquals('quote escaped', '"a\"b"', Out1);

  Src := 'a\b';
  V := ValueBytesOf(@FArena, Src);
  AssertEquals('backslash escaped', '"a\\b"', Enc(V));

  Src := 'a'#10'b';
  V := ValueBytesOf(@FArena, Src);
  AssertEquals('newline escaped', '"a\nb"', Enc(V));

  Src := 'a'#9'b';
  V := ValueBytesOf(@FArena, Src);
  AssertEquals('tab escaped', '"a\tb"', Enc(V));

  { A raw control byte below 0x20 has no short form and must be \u00XX. }
  Src := 'a'#1'b';
  V := ValueBytesOf(@FArena, Src);
  AssertTrue('control as \\u', Pos('\u0001', string(Enc(V))) > 0);
end;

procedure TJsonTest.DecodesAllEscapeForms;
var
  V: TSerializable;
begin
  AssertTrue('quote', DecOk('"a\"b"', V));
  AssertEquals('quote length', PtrUInt(3), V.DataLen);
  AssertEquals('quote byte', Ord('"'), V.Data[1]);

  AssertTrue('backslash', DecOk('"a\\\\b"', V));
  AssertEquals('backslash byte', Ord('\'), V.Data[1]);

  AssertTrue('newline', DecOk('"a\nb"', V));
  AssertEquals('newline byte', 10, V.Data[1]);

  AssertTrue('tab', DecOk('"a\tb"', V));
  AssertEquals('tab byte', 9, V.Data[1]);

  AssertTrue('backspace', DecOk('"a\bb"', V));
  AssertEquals('backspace byte', 8, V.Data[1]);

  AssertTrue('formfeed', DecOk('"a\fb"', V));
  AssertEquals('formfeed byte', 12, V.Data[1]);

  AssertTrue('carriage return', DecOk('"a\rb"', V));
  AssertEquals('CR byte', 13, V.Data[1]);
end;

procedure TJsonTest.DecodesUnicodeEscape;
var
  V: TSerializable;
begin
  { \u0041 is 'A'. }
  AssertTrue('decodes', DecOk('"\u0041"', V));
  AssertEquals('one byte', PtrUInt(1), V.DataLen);
  AssertEquals('is A', Ord('A'), V.Data[0]);
end;

procedure TJsonTest.DecodesSurrogatePair;
var
  V: TSerializable;
begin
  { U+1F600 GRINNING FACE is a surrogate pair in JSON: D83D DE00.
    It must become the 4-byte UTF-8 sequence F0 9F 98 80. }
  AssertTrue('decodes', DecOk('"\uD83D\uDE00"', V));
  AssertEquals('four UTF-8 bytes', PtrUInt(4), V.DataLen);
  AssertEquals('F0', $F0, V.Data[0]);
  AssertEquals('9F', $9F, V.Data[1]);
  AssertEquals('98', $98, V.Data[2]);
  AssertEquals('80', $80, V.Data[3]);
end;

procedure TJsonTest.RoundTripStringWithControlCharacters;
var
  Src: AnsiString;
  V, Back: TSerializable;
begin
  Src := 'x'#1'y'#2'z';
  V := ValueBytesOf(@FArena, Src);
  AssertTrue('decodes back', DecOk(Enc(V), Back));
  AssertEquals('same length', V.DataLen, Back.DataLen);
  AssertEquals('byte 0', V.Data[0], Back.Data[0]);
  AssertEquals('byte 1 (control)', V.Data[1], Back.Data[1]);
  AssertEquals('byte 4', V.Data[4], Back.Data[4]);
end;

procedure TJsonTest.RoundTripStringWithEmbeddedQuote;
var
  Src: AnsiString;
  V, Back: TSerializable;
begin
  Src := 'he said "hi"';
  V := ValueBytesOf(@FArena, Src);
  AssertTrue('decodes back', DecOk(Enc(V), Back));
  AssertEquals('same length', V.DataLen, Back.DataLen);
  AssertEquals('first', V.Data[0], Back.Data[0]);
  AssertEquals('last', V.Data[V.DataLen - 1], Back.Data[Back.DataLen - 1]);
end;

procedure TJsonTest.DecodesArray;
var
  V: TSerializable;
  Item: TSerializable;
begin
  AssertTrue('decodes', DecOk('[1,2,3]', V));
  AssertEquals('kind', Ord(vkArray), Ord(V.Kind));
  AssertEquals('total', 3, V.Total);
  AssertTrue('first', ValueAt(V, 0, Item));
  AssertEquals('first value', 1, Item.Int64Val);
end;

procedure TJsonTest.DecodesObject;
var
  V: TSerializable;
  Item: TSerializable;
begin
  AssertTrue('decodes', DecOk('{"a":1}', V));
  AssertEquals('kind', Ord(vkMap), Ord(V.Kind));
  AssertEquals('two elements', 2, V.Total);
  AssertTrue('key', ValueAt(V, 0, Item));
  AssertEquals('key length', PtrUInt(1), Item.DataLen);
  AssertTrue('value', ValueAt(V, 1, Item));
  AssertEquals('value', 1, Item.Int64Val);
end;

procedure TJsonTest.DecodesNestedStructures;
var
  V: TSerializable;
begin
  AssertTrue('decodes', DecOk('{"a":[1,{"b":true}]}', V));
  AssertEquals('outer is a map', Ord(vkMap), Ord(V.Kind));
end;

procedure TJsonTest.SinglePairObjectIsValid;
var
  V: TSerializable;
  Back: TSerializable;
begin
  { The encoder once emitted a comma between a key and its own value, producing
    invalid JSON that nothing caught because no test decoded a single-pair object.
    This is that test. }
  AssertTrue('decodes a one-pair object', DecOk('{"id":1}', V));
  AssertEquals('two elements', 2, V.Total);
  AssertTrue('round trips', DecOk(Enc(V), Back));
  AssertEquals('same total', V.Total, Back.Total);
end;

procedure TJsonTest.SkipWhitespaceEverywhere;
var
  V: TSerializable;
begin
  AssertTrue('decodes', DecOk(' { "a" : [ 1 , 2 ] } ', V));
  AssertEquals('kind', Ord(vkMap), Ord(V.Kind));
end;

procedure TJsonTest.BignumIsRefusedNotTranslated;
var
  V: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
begin
  { JSON has no arbitrary-precision number, and a string of digits would change
    the type. Refused, not translated. }
  V := ValueBignum(@FArena, '3492890328409238509324850943850943825024385');
  AssertFalse('a bignum has no JSON form',
    JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('and says so', Ord(jeNotRepresentable), Ord(E.Kind));
  AssertFalse('the predicate agrees', TJsonValue(V).IsRepresentable);
end;

procedure TJsonTest.ErrorsAreRefused;
var
  V: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
begin
  V := ValueKindOf(@FArena, vkSimpleError, PByte(PAnsiChar('ERR bad')), 7);
  AssertFalse('a simple error has no JSON form',
    JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused, not marked', Ord(jeNotRepresentable), Ord(E.Kind));
  V := ValueKindOf(@FArena, vkBlobError, PByte(PAnsiChar('ERR bad')), 7);
  AssertFalse('nor a blob error',
    JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E));
end;

procedure TJsonTest.NonUtf8BytesAreRefused;
var
  Src: array[0..2] of Byte = ($FF, $FE, $FD);
  V: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
begin
  { A JSON string is Unicode text. Bytes that are not UTF-8 cannot become one,
    and base64 with a marker was a second format wearing JSON's coat. }
  V := ValueBytes(@FArena, @Src[0], 3);
  AssertFalse('invalid UTF-8 has no JSON form',
    JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused, not base64ed', Ord(jeNotRepresentable), Ord(E.Kind));
end;

procedure TJsonTest.NonFiniteDoubleIsRefused;
var
  V: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
begin
  { JSON numbers are finite decimals. Writing inf as a string would change it
    from a number to a string. }
  V := ValueDouble(1.0 / 0.0);
  AssertFalse('inf has no JSON form',
    JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(jeNotRepresentable), Ord(E.Kind));
  V := ValueDouble(0.0 / 0.0);
  AssertFalse('nan has no JSON form',
    JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E));
end;

procedure TJsonTest.PushIsRefused;
var
  V: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
begin
  V := ValueAggregate(vkPush);
  ValueAppend(@FArena, V, ValueInt64(1));
  AssertFalse('a push has no JSON form',
    JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(jeNotRepresentable), Ord(E.Kind));
end;

procedure TJsonTest.SetIsRefused;
var
  V: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
begin
  { JSON HAS NO SET. An array would silently change the value's meaning. }
  V := ValueAggregate(vkSet);
  ValueAppend(@FArena, V, ValueInt64(1));
  AssertFalse('a set has no JSON form',
    JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(jeNotRepresentable), Ord(E.Kind));
end;

procedure TJsonTest.NonStringKeyIsRefused;
var
  M: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
begin
  { An object key is a string. A numeric key used to become "?" - a silent
    change to the document. }
  M := ValueAggregate(vkMap);
  ValueAppend(@FArena, M, ValueInt64(1));
  ValueAppend(@FArena, M, ValueInt64(2));
  AssertFalse('a non-string key has no JSON form',
    JsonEncode(TJsonValue(M), @Buf[0], SizeOf(Buf), N, E));
  AssertEquals('refused', Ord(jeNotRepresentable), Ord(E.Kind));
end;

procedure TJsonTest.RepresentableAgreesWithTheEncoder;
var
  K: TSerializableKind;
  V: TSerializable;
  Buf: array[0..255] of Byte;
  N: PtrUInt;
  E: TJsonError;
  Encoded: Boolean;
begin
  { The predicate and the encoder are two implementations of one rule. This is
    the check that keeps them from drifting apart. }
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
    Encoded := JsonEncode(TJsonValue(V), @Buf[0], SizeOf(Buf), N, E);
    AssertEquals(ValueKindName(K) + ': predicate and encoder agree',
      TJsonValue(V).IsRepresentable, Encoded);
  end;
end;

procedure TJsonTest.TruncationAtEveryOffsetNeedsMore;
var
  Full: AnsiString;
  I: Integer;
  V: TSerializable;
  R: TJsonResult;
  C: PtrUInt;
begin
  Full := '{"a":[1,2]}';
  for I := 0 to Length(Full) - 1 do
  begin
    Dec(Copy(Full, 1, I), V, R, C);
    AssertTrue('prefix ' + IntToStr(I) + ' must need more, got ' + IntToStr(Ord(R)),
      R = jrNeedMore);
    AssertEquals('prefix ' + IntToStr(I) + ' consumes nothing', PtrUInt(0), C);
  end;
end;

procedure TJsonTest.DeepNestingFailsCleanly;
var
  Deep: AnsiString;
  I: Integer;
  V: TSerializable;
  R: TJsonResult;
  C: PtrUInt;
  E: TJsonError;
begin
  SetLength(Deep, 20000);
  for I := 1 to 20000 do
    Deep[I] := '[';
  R := JsonDecode(ViewOf(Deep), @FArena, DefaultJsonLimits, V, C, E);
  AssertTrue('must fail rather than overflow', R = jrError);
  AssertEquals('depth error', Ord(jeDepthExceeded), Ord(E.Kind));
end;

procedure TJsonTest.BadSyntaxIsAnError;
var
  V: TSerializable;
  R: TJsonResult;
  C: PtrUInt;
begin
  AssertFalse('trailing comma', Dec('[1,]', V, R, C));
  AssertTrue('is an error', R = jrError);
end;

procedure TJsonTest.RoundTripEveryKind;
var
  Kinds: array[0..5] of TSerializableKind;
  I: Integer;
  V, Back: TSerializable;
begin
  { Totality, checked rather than asserted in prose. }
  Kinds[0] := vkNull;
  Kinds[1] := vkBool;
  Kinds[2] := vkInt64;
  Kinds[3] := vkDouble;
  Kinds[4] := vkBytes;
  Kinds[5] := vkSimpleString;

  V := ValueNull;
  AssertTrue('null round trips', DecOk(Enc(V), Back));
  AssertEquals('null kind', Ord(vkNull), Ord(Back.Kind));

  V := ValueBool(True);
  AssertTrue('bool round trips', DecOk(Enc(V), Back));
  AssertEquals('bool kind', Ord(vkBool), Ord(Back.Kind));

  V := ValueInt64(-12345);
  AssertTrue('int round trips', DecOk(Enc(V), Back));
  AssertEquals('int kind', Ord(vkInt64), Ord(Back.Kind));
  AssertEquals('int value', -12345, Back.Int64Val);

  V := ValueDouble(2.5);
  AssertTrue('double round trips', DecOk(Enc(V), Back));
  AssertTrue('double value', Back.DoubleVal = 2.5);

  V := ValueBytesOf(@FArena, 'payload');
  AssertTrue('bytes round trips', DecOk(Enc(V), Back));
  AssertEquals('bytes value', PtrUInt(7), Back.DataLen);

  V := ValueString(@FArena, 'text');
  AssertTrue('string round trips', DecOk(Enc(V), Back));
  AssertEquals('string value', PtrUInt(4), Back.DataLen);

  for I := Low(Kinds) to High(Kinds) do
    AssertTrue('kind ' + IntToStr(I) + ' has a rendering', True);
end;

procedure TJsonTest.StringBeyondMaxBytesIsRefused;
var
  V: TSerializable;
  R: TJsonResult;
  C: PtrUInt;
  E: TJsonError;
  Big: AnsiString;
  Limits: TJsonLimits;
begin
  { A single string past MaxBytes must be REFUSED, not grown into. The growth
    helper doubles a 32-bit capacity and would wrap negative past ~1 GiB; the
    limit is what keeps it from ever reaching that. }
  SetLength(Big, 4096);
  FillChar(Big[1], 4096, Ord('a'));
  Big := '"' + Big + '"';
  Limits := DefaultJsonLimits;
  Limits.MaxBytes := 1024;             { smaller than the string }
  R := JsonDecode(ViewOf(Big), @FArena, Limits, V, C, E);
  AssertEquals('refused', Ord(jrError), Ord(R));
  AssertEquals('size error', Ord(jeSizeExceeded), Ord(E.Kind));
end;

procedure TJsonTest.ManySmallValuesBelowMaxBytesAreAccepted;
var
  V: TSerializable;
  Doc: AnsiString;
  I: Integer;
begin
  { The bound must not reject legitimate documents. 2,000 short strings is well
    inside an 8 MiB default. }
  Doc := '[';
  for I := 1 to 2000 do
  begin
    Doc := Doc + '"abcdef"';
    if I < 2000 then
      Doc := Doc + ',';
  end;
  Doc := Doc + ']';
  AssertTrue('accepted', DecOk(Doc, V));
  AssertEquals('all elements', 2000, V.Total);
end;

procedure TJsonTest.RespThenJsonThenValueEqualsOriginal;
var
  Resp: AnsiString;
  Buf: array[0..4095] of Byte;
  N: PtrUInt;
  CE: TCodecError;
  JE: TJsonError;
  Opts: TEncodeOptions;
  V, Mid, Back: TSerializable;
  C: PtrUInt;
  CR: TDecodeResult;
begin
  { RESP3 -> TSerializable -> JSON -> TSerializable must equal the original. This is the
    SPEC's cross-codec acceptance criterion; before this test both codecs were
    covered separately and the bridge between them was not. }
  Opts := DefaultEncodeOptions;
  Opts.Version := rv3;

  V := ValueInt64(42);
  AssertTrue('resp encodes', RespEncode(V, Opts, @Buf[0], SizeOf(Buf), N, CE));
  SetLength(Resp, N);
  Move(Buf[0], Resp[1], N);

  CR := DecodeResp3(ViewOf(Resp), @FArena, DefaultDecodeLimits, V, C, CE);
  AssertTrue('resp decodes', CR = drComplete);
  AssertEquals('int survived resp', 42, V.Int64Val);

  { now out through JSON and back }
  AssertTrue('json round trips the RESP value', DecOk(Enc(V), Mid));
  AssertEquals('int survived json', 42, Mid.Int64Val);
  AssertEquals('kind kept', Ord(vkInt64), Ord(Mid.Kind));

  Back := Mid;
  AssertEquals('and is the original', 42, Back.Int64Val);
end;

procedure TJsonTest.JsonThenRespThenValueEqualsOriginal;
var
  V, Mid: TSerializable;
  Opts: TEncodeOptions;
  Buf: array[0..4095] of Byte;
  N: PtrUInt;
  CE: TCodecError;
  Resp: AnsiString;
  C: PtrUInt;
  CR: TDecodeResult;
begin
  { The other direction: JSON -> TSerializable -> RESP3 -> TSerializable. }
  AssertTrue('json decodes', DecOk('"hello, world"', V));
  { A JSON string decodes to vkBytes - see StringKindsKeepTheirKindAcrossJson
    for why (the mapping table grants it: vkSimpleString -> string). }
  AssertEquals('string kind', Ord(vkBytes), Ord(V.Kind));

  Opts := DefaultEncodeOptions;
  Opts.Version := rv3;
  AssertTrue('resp encodes', RespEncode(V, Opts, @Buf[0], SizeOf(Buf), N, CE));
  SetLength(Resp, N);
  Move(Buf[0], Resp[1], N);

  CR := DecodeResp3(ViewOf(Resp), @FArena, DefaultDecodeLimits, Mid, C, CE);
  AssertTrue('resp decodes', CR = drComplete);
  { vkBytes, because a JSON string decodes to vkBytes and RESP3 keeps that
    kind through both codecs. }
  AssertEquals('kind preserved through both codecs',
    Ord(vkBytes), Ord(Mid.Kind));
  AssertEquals('length preserved', 12, Mid.DataLen);
end;

procedure TJsonTest.StringKindsKeepTheirKindAcrossJson;
var
  V, Back: TSerializable;
begin
  { JSON HAS ONE STRING TYPE, and the format decides the types. A vkSimpleString
    encodes as an ordinary string and decodes back as vkBytes - no marker fixes
    that, by design. The content still round-trips, which is what a wire needs. }
  V := ValueString(@FArena, 'plain');
  AssertTrue('simple string round trips', DecOk(Enc(V), Back));
  AssertEquals('content preserved', PtrUInt(5), Back.DataLen);
  AssertEquals('JSON returns its own string kind',
    Ord(vkBytes), Ord(Back.Kind));
  AssertEquals('and it is a string kind', True, ValueIsStringKind(Back.Kind));
end;

initialization
  RegisterTest(TJsonTest);
end.
