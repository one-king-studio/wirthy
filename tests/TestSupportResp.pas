unit TestSupportResp;
{ Tests for the RESP3 codec (docs/features/Serialization/).

  Every test is a byte-array test: no socket, no loop, no thread. That is the
  point of keeping the codec pure - the protocol driver in src/cache is what owns
  connections, and it should be the only part that needs one.

  The three properties that matter most:

    - COMPLETENESS. Every RESP3 type including the streamed forms, because a
      decoder that quietly rejects $? is not RESP3 and real clients send it.
    - RESUMABILITY. A truncated buffer must report "need more" and consume
      nothing, or a caller cannot safely append and retry.
    - BOUNDS. Hostile input must fail cleanly rather than overflow the stack. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  SupportSlice, SupportArena, SupportValue, SupportResp;

type
  TSupportRespTest = class(TTestCase)
  private
    FArena: TArena;
    function Dec(const S: AnsiString; out V: TValue; out R: TDecodeResult;
      out C: PtrUInt): Boolean;
    function DecOk(const S: AnsiString; out V: TValue): Boolean;
    function Enc(const V: TValue; AVersion: TRespVersion = rv3): AnsiString;
    function RoundTrip(const S: AnsiString): AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { Scalars }
    procedure DecodesNull;
    procedure DecodesBooleanTrueAndFalse;
    procedure DecodesIntegerExtremes;
    procedure DecodesDoubleAndInfinity;
    procedure DecodesBignumAsText;
    procedure DecodesSimpleStringAndError;
    procedure DecodesBlobString;
    procedure DecodesEmptyBlob;
    procedure BlobPreservesEmbeddedCRLFAndNUL;
    procedure DecodesVerbatimWithFormatTag;
    procedure EmptyBlobAndNullAreDistinct;

    { Aggregates }
    procedure DecodesArray;
    procedure DecodesSet;
    procedure DecodesMap;
    procedure OddMapCountIsAnError;
    procedure NegativeArrayLengthIsNull;

    { Streaming }
    procedure DecodesStreamedStringFromSpecExample;
    procedure DecodesStreamedStringSingleChunk;
    procedure DecodesStreamedStringEmpty;
    procedure DecodesStreamedArray;
    procedure DecodesStreamedMap;
    procedure StreamedAndPlainProduceTheSameTotal;

    { Push and attributes }
    procedure DecodesPushDistinctFromArray;
    procedure AttributesAreSideChannel;
    procedure ValueIsCleanWhenAttributesPresent;

    { Resumability and bounds }
    procedure TruncationAtEveryOffsetNeedsMore;
    procedure BadPrefixIsAnError;
    procedure DeepNestingFailsCleanly;
    procedure UnterminatedStreamedStringIsNeedMore;
    procedure HugeBlobLengthIsNeedMoreNotACrash;

    { ADVERSARIAL LENGTH HANDLING. Every one of these was a real hole. }
    procedure HugeDeclaredCountDoesNotReserveMemory;
    procedure MapPairCountOverflowIsRejected;
    procedure HugeStreamedChunkIsRejected;
    procedure BlobLengthNearInt64MaxIsNeedMore;
    procedure DeclaredCountBeyondInputDoesNotAllocateByPeerNumber;

    { Encoding }
    procedure EncodesScalarsExactly;
    procedure RoundTripScalars;
    procedure RoundTripAggregate;
    procedure Resp2DegradesNullAndBool;
    procedure Resp2RefusesPush;
    procedure EncodeRespectsCapacity;
  end;

implementation

function ViewOf(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Exit(SliceEmpty);
  Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

procedure TSupportRespTest.SetUp;
begin
  FArena.Init(1 shl 22, False);
end;

procedure TSupportRespTest.TearDown;
begin
  FArena.Done;
end;

function TSupportRespTest.Dec(const S: AnsiString; out V: TValue;
  out R: TDecodeResult; out C: PtrUInt): Boolean;
var
  E: TCodecError;
begin
  R := DecodeResp3(ViewOf(S), @FArena, DefaultDecodeLimits, V, C, E);
  Result := R = drComplete;
end;

function TSupportRespTest.DecOk(const S: AnsiString; out V: TValue): Boolean;
var
  R: TDecodeResult;
  C: PtrUInt;
begin
  Result := Dec(S, V, R, C) and (C = PtrUInt(Length(S)));
  if not Result then
    Fail('expected a complete decode of ' + string(S));
end;

function TSupportRespTest.Enc(const V: TValue; AVersion: TRespVersion): AnsiString;
var
  Buf: array[0..4095] of Byte;
  N: PtrUInt;
  E: TCodecError;
  Opts: TEncodeOptions;
begin
  Opts := DefaultEncodeOptions;
  Opts.Version := AVersion;
  if not RespEncode(V, Opts, @Buf[0], SizeOf(Buf), N, E) then
    Fail('encode failed: ' + E.Detail);
  SetLength(Result, N);
  if N > 0 then
    Move(Buf[0], Result[1], N);
end;

function TSupportRespTest.RoundTrip(const S: AnsiString): AnsiString;
var
  V: TValue;
begin
  if not DecOk(S, V) then
    Exit('');
  Result := Enc(V);
end;

procedure TSupportRespTest.DecodesNull;
var
  V: TValue;
begin
  AssertTrue('decodes', DecOk('_'#13#10, V));
  AssertEquals('kind', Ord(vkNull), Ord(V.Kind));
end;

procedure TSupportRespTest.DecodesBooleanTrueAndFalse;
var
  V: TValue;
begin
  AssertTrue('true', DecOk('#t'#13#10, V));
  AssertTrue('value', V.BoolVal);
  AssertTrue('false', DecOk('#f'#13#10, V));
  AssertFalse('value', V.BoolVal);
end;

procedure TSupportRespTest.DecodesIntegerExtremes;
var
  V: TValue;
begin
  AssertTrue('zero', DecOk(':0'#13#10, V));
  AssertEquals('zero value', 0, V.Int64Val);
  AssertTrue('negative', DecOk(':-42'#13#10, V));
  AssertEquals('negative value', -42, V.Int64Val);
  AssertTrue('max', DecOk(':9223372036854775807'#13#10, V));
  AssertEquals('max value', High(Int64), V.Int64Val);
  AssertTrue('min', DecOk(':-9223372036854775808'#13#10, V));
  AssertEquals('min value', Low(Int64), V.Int64Val);
end;

procedure TSupportRespTest.DecodesDoubleAndInfinity;
var
  V: TValue;
begin
  AssertTrue('simple', DecOk(',1.5'#13#10, V));
  AssertTrue('value', V.DoubleVal = 1.5);
  AssertTrue('integer-valued', DecOk(',10'#13#10, V));
  AssertTrue('value 10', V.DoubleVal = 10.0);
  AssertTrue('inf', DecOk(',inf'#13#10, V));
  AssertTrue('positive infinity', V.DoubleVal > 1.0e308);
  AssertTrue('-inf', DecOk(',-inf'#13#10, V));
  AssertTrue('negative infinity', V.DoubleVal < -1.0e308);
end;

procedure TSupportRespTest.DecodesBignumAsText;
var
  V: TValue;
begin
  { Larger than Int64, so it must stay text or precision is lost. }
  AssertTrue('decodes', DecOk('(3492890328409238509324850943850943825024385'#13#10, V));
  AssertEquals('kind', Ord(vkBignum), Ord(V.Kind));
  AssertEquals('length', PtrUInt(43), V.DataLen);
  AssertEquals('first digit', Ord('3'), V.Data[0]);
end;

procedure TSupportRespTest.DecodesSimpleStringAndError;
var
  V: TValue;
begin
  AssertTrue('simple', DecOk('+OK'#13#10, V));
  AssertEquals('kind', Ord(vkSimpleString), Ord(V.Kind));
  AssertEquals('length', PtrUInt(2), V.DataLen);
  AssertTrue('error', DecOk('-ERR bad thing'#13#10, V));
  AssertEquals('error kind', Ord(vkSimpleError), Ord(V.Kind));
  AssertEquals('error byte', Ord('E'), V.Data[0]);
end;

procedure TSupportRespTest.DecodesBlobString;
var
  V: TValue;
begin
  AssertTrue('decodes', DecOk('$5'#13#10'hello'#13#10, V));
  AssertEquals('kind', Ord(vkBytes), Ord(V.Kind));
  AssertEquals('length', PtrUInt(5), V.DataLen);
  AssertEquals('first', Ord('h'), V.Data[0]);
end;

procedure TSupportRespTest.DecodesEmptyBlob;
var
  V: TValue;
begin
  { Zero is a valid length: an empty string is not null. }
  AssertTrue('decodes', DecOk('$0'#13#10#13#10, V));
  AssertEquals('kind', Ord(vkBytes), Ord(V.Kind));
  AssertEquals('length', PtrUInt(0), V.DataLen);
end;

procedure TSupportRespTest.BlobPreservesEmbeddedCRLFAndNUL;
var
  V: TValue;
  Wire: AnsiString;
begin
  { Length-prefixed means the payload may contain anything, including CRLF and
    NUL. This is why RESP is chosen over a delimiter-scanned format. }
  Wire := '$5'#13#10 + 'a'#0'b'#13#10 + #13#10;
  AssertTrue('decodes', DecOk(Wire, V));
  AssertEquals('length', PtrUInt(5), V.DataLen);
  AssertEquals('NUL kept', 0, V.Data[1]);
  AssertEquals('CR kept', 13, V.Data[3]);
end;

procedure TSupportRespTest.DecodesVerbatimWithFormatTag;
var
  V: TValue;
begin
  AssertTrue('decodes', DecOk('=15'#13#10'txt:Some string'#13#10, V));
  AssertEquals('kind', Ord(vkVerbatim), Ord(V.Kind));
  AssertEquals('total length', PtrUInt(15), V.DataLen);
  { Stored with its prefix, so the encoder is a straight copy. }
  AssertEquals('t', Ord('t'), V.Data[0]);
  AssertEquals('colon', Ord(':'), V.Data[3]);
end;

procedure TSupportRespTest.EmptyBlobAndNullAreDistinct;
var
  A, B: TValue;
begin
  AssertTrue('empty', DecOk('$0'#13#10#13#10, A));
  AssertTrue('null', DecOk('_'#13#10, B));
  AssertEquals('empty is bytes', Ord(vkBytes), Ord(A.Kind));
  AssertEquals('null is null', Ord(vkNull), Ord(B.Kind));
  AssertTrue('and they differ', Ord(A.Kind) <> Ord(B.Kind));
end;

procedure TSupportRespTest.DecodesArray;
var
  V, Item: TValue;
begin
  AssertTrue('decodes', DecOk('*3'#13#10':1'#13#10':2'#13#10':3'#13#10, V));
  AssertEquals('kind', Ord(vkArray), Ord(V.Kind));
  AssertEquals('total', 3, V.Total);
  AssertTrue('first', ValueAt(V, 0, Item));
  AssertEquals('first value', 1, Item.Int64Val);
  AssertTrue('third', ValueAt(V, 2, Item));
  AssertEquals('third value', 3, Item.Int64Val);
end;

procedure TSupportRespTest.DecodesSet;
var
  V: TValue;
begin
  AssertTrue('decodes', DecOk('~2'#13#10'+a'#13#10'+b'#13#10, V));
  AssertEquals('kind is set, not array', Ord(vkSet), Ord(V.Kind));
  AssertEquals('total', 2, V.Total);
end;

procedure TSupportRespTest.DecodesMap;
var
  V, Item: TValue;
begin
  AssertTrue('decodes', DecOk('%2'#13#10'+a'#13#10':1'#13#10'+b'#13#10':2'#13#10, V));
  AssertEquals('kind', Ord(vkMap), Ord(V.Kind));
  AssertEquals('four elements', 4, V.Total);
  { Key at even index, value at odd: the map IS an array with pairing. }
  AssertTrue('key 0', ValueAt(V, 0, Item));
  AssertEquals('key 0 length', PtrUInt(1), Item.DataLen);
  AssertTrue('value 0', ValueAt(V, 1, Item));
  AssertEquals('value 0', 1, Item.Int64Val);
end;

procedure TSupportRespTest.OddMapCountIsAnError;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
begin
  { A COUNTED map's header counts PAIRS, so %1 is one legal pair - not an error.
    This test originally asserted the opposite and was wrong; the decoder is
    right. What IS detectable is a STREAMED map that ends mid-pair, because
    elements arrive one at a time and nothing else enforces pairing. }
  AssertTrue('one pair is legal', DecOk('%1'#13#10'+a'#13#10':1'#13#10, V));
  AssertEquals('two elements', 2, V.Total);

  AssertFalse('half a pair is rejected',
    Dec('%?'#13#10'+a'#13#10'.'#13#10, V, R, C));
  AssertEquals('error kind', Ord(drError), Ord(R));
end;

procedure TSupportRespTest.NegativeArrayLengthIsNull;
var
  V: TValue;
begin
  { RESP2 spells a null array as *-1. Not an error; it is null. }
  AssertTrue('decodes', DecOk('*-1'#13#10, V));
  AssertEquals('kind', Ord(vkNull), Ord(V.Kind));
end;

procedure TSupportRespTest.DecodesStreamedStringFromSpecExample;
var
  V: TValue;
  Wire: AnsiString;
begin
  { The spec's own example, verbatim. Note the PROSE says "Hello world" (11) but
    the chunks spell "Hello word" (4+5+1 = 10) - the spec has a typo, and the
    chunks are authoritative. Asserting 11 would have forced the decoder to drop
    a byte to satisfy a mistake in the document. }
  Wire := '$?'#13#10';4'#13#10'Hell'#13#10';5'#13#10'o wor'#13#10';1'#13#10'd'#13#10';0'#13#10;
  AssertTrue('decodes', DecOk(Wire, V));
  AssertEquals('kind', Ord(vkBytes), Ord(V.Kind));
  AssertEquals('assembled length', PtrUInt(10), V.DataLen);
  AssertEquals('H', Ord('H'), V.Data[0]);
  AssertEquals('d last', Ord('d'), V.Data[9]);
end;

procedure TSupportRespTest.DecodesStreamedStringSingleChunk;
var
  V: TValue;
begin
  AssertTrue('decodes', DecOk('$?'#13#10';3'#13#10'abc'#13#10';0'#13#10, V));
  AssertEquals('length', PtrUInt(3), V.DataLen);
  AssertEquals('a', Ord('a'), V.Data[0]);
end;

procedure TSupportRespTest.DecodesStreamedStringEmpty;
var
  V: TValue;
begin
  AssertTrue('decodes', DecOk('$?'#13#10';0'#13#10, V));
  AssertEquals('kind', Ord(vkBytes), Ord(V.Kind));
  AssertEquals('length', PtrUInt(0), V.DataLen);
end;

procedure TSupportRespTest.DecodesStreamedArray;
var
  V, Item: TValue;
begin
  AssertTrue('decodes', DecOk('*?'#13#10':1'#13#10':2'#13#10':3'#13#10'.'#13#10, V));
  AssertEquals('kind', Ord(vkArray), Ord(V.Kind));
  AssertEquals('total', 3, V.Total);
  AssertTrue('third', ValueAt(V, 2, Item));
  AssertEquals('third value', 3, Item.Int64Val);
end;

procedure TSupportRespTest.DecodesStreamedMap;
var
  V: TValue;
begin
  { The spec's streamed-map example. }
  AssertTrue('decodes',
    DecOk('%?'#13#10'+a'#13#10':1'#13#10'+b'#13#10':2'#13#10'.'#13#10, V));
  AssertEquals('kind', Ord(vkMap), Ord(V.Kind));
  AssertEquals('four elements', 4, V.Total);
end;

procedure TSupportRespTest.StreamedAndPlainProduceTheSameTotal;
var
  A, B: TValue;
begin
  { The caller must not be able to tell how a string arrived except by Kind. }
  AssertTrue('plain', DecOk('$3'#13#10'abc'#13#10, A));
  AssertTrue('streamed', DecOk('$?'#13#10';1'#13#10'a'#13#10';2'#13#10'bc'#13#10';0'#13#10, B));
  AssertEquals('same kind', Ord(A.Kind), Ord(B.Kind));
  AssertEquals('same length', A.DataLen, B.DataLen);
  AssertEquals('same byte', A.Data[0], B.Data[0]);
end;

procedure TSupportRespTest.DecodesPushDistinctFromArray;
var
  V: TValue;
begin
  { A push may arrive interleaved with a reply, so a caller MUST be able to tell
    it from an ordinary array. Kind is the only thing that distinguishes them. }
  AssertTrue('decodes', DecOk('>2'#13#10'+message'#13#10'+hi'#13#10, V));
  AssertEquals('kind is push', Ord(vkPush), Ord(V.Kind));
  AssertEquals('total', 2, V.Total);
end;

procedure TSupportRespTest.AttributesAreSideChannel;
var
  V, Attrs: TValue;
  R: TDecodeResult;
  C: PtrUInt;
  E: TCodecError;
begin
  V := ValueNull;
  Attrs := ValueNull;
  E := CodecError(cekNone, 0, '');
  { An attribute precedes the reply. It must attach to the side, not replace the
    value - a caller that ignores attributes loses nothing. }
  R := DecodeResp3(ViewOf('|1'#13#10'+key'#13#10'+val'#13#10'+OK'#13#10),
    @FArena, DefaultDecodeLimits, V, C, E, Attrs);
  AssertEquals('decoded', Ord(drComplete), Ord(R));
  AssertEquals('value is the reply', Ord(vkSimpleString), Ord(V.Kind));
  AssertEquals('value length', PtrUInt(2), V.DataLen);
  AssertEquals('attributes are a map', Ord(vkMap), Ord(Attrs.Kind));
  AssertEquals('attribute elements', 2, Attrs.Total);
end;

procedure TSupportRespTest.ValueIsCleanWhenAttributesPresent;
var
  V, Attrs: TValue;
  Plain: TValue;
  R: TDecodeResult;
  C: PtrUInt;
  E: TCodecError;
begin
  V := ValueNull;
  Attrs := ValueNull;
  Plain := ValueNull;
  E := CodecError(cekNone, 0, '');
  R := DecodeResp3(ViewOf('|1'#13#10'+k'#13#10'+v'#13#10':42'#13#10),
    @FArena, DefaultDecodeLimits, V, C, E, Attrs);
  AssertEquals('decoded', Ord(drComplete), Ord(R));
  AssertTrue('plain compare', DecOk(':42'#13#10, Plain));
  AssertEquals('same kind as without attributes', Ord(Plain.Kind), Ord(V.Kind));
  AssertEquals('same value', Plain.Int64Val, V.Int64Val);
end;

procedure TSupportRespTest.TruncationAtEveryOffsetNeedsMore;
var
  Full: AnsiString;
  I: Integer;
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
begin
  { THE RESUMABILITY PROPERTY. Every proper prefix must report "need more" and
    consume nothing, so a caller can append and retry from the same offset. An
    error here would mean a slow trickle looks like a corrupt frame. }
  Full := '*2'#13#10':1'#13#10'+hi'#13#10;
  for I := 0 to Length(Full) - 1 do
  begin
    Dec(Copy(Full, 1, I), V, R, C);
    AssertTrue('prefix ' + IntToStr(I) + ' must need more, got ' +
      IntToStr(Ord(R)), R = drNeedMore);
    AssertEquals('prefix ' + IntToStr(I) + ' consumes nothing', PtrUInt(0), C);
  end;
end;

procedure TSupportRespTest.BadPrefixIsAnError;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
begin
  AssertFalse('rejected', Dec('@nonsense'#13#10, V, R, C));
  AssertEquals('error', Ord(drError), Ord(R));
end;

procedure TSupportRespTest.DeepNestingFailsCleanly;
var
  Deep: AnsiString;
  I: Integer;
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
  Limits: TDecodeLimits;
  E: TCodecError;
begin
  { A hostile peer sends 10,000 nested arrays. This must be a depth error, not a
    stack overflow - an exception here would be a remote crash. }
  SetLength(Deep, 20000 + 1);
  for I := 1 to 20000 do
    Deep[I] := '*';
  Deep := '*1'#13#10 + StringReplace(Deep, '*', '*1'#13#10, [rfReplaceAll]);
  Limits := DefaultDecodeLimits;
  R := DecodeResp3(ViewOf(Deep), @FArena, Limits, V, C, E);
  AssertTrue('must fail rather than overflow', R = drError);
  AssertEquals('depth error', Ord(cekDepthExceeded), Ord(E.Kind));
end;

procedure TSupportRespTest.UnterminatedStreamedStringIsNeedMore;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
begin
  { Chunks but no ;0: the value is not finished, so the caller should feed more -
    unless MaxBytes is hit, which the next test covers. }
  AssertFalse('not complete', Dec('$?'#13#10';4'#13#10'Hell'#13#10, V, R, C));
  AssertEquals('needs more', Ord(drNeedMore), Ord(R));
end;

procedure TSupportRespTest.HugeBlobLengthIsNeedMoreNotACrash;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
begin
  { A length claiming more than is present is a truncated frame, not an error. }
  AssertFalse('not complete', Dec('$1000'#13#10'short'#13#10, V, R, C));
  AssertEquals('needs more', Ord(drNeedMore), Ord(R));
end;

procedure TSupportRespTest.EncodesScalarsExactly;
var
  Buf: AnsiString;
  B: array[0..63] of Byte;
  N: PtrUInt;
  E: TCodecError;
begin
  AssertEquals('null', '_'#13#10, Enc(ValueNull));
  AssertEquals('true', '#t'#13#10, Enc(ValueBool(True)));
  AssertEquals('false', '#f'#13#10, Enc(ValueBool(False)));
  AssertEquals('int', ':42'#13#10, Enc(ValueInt64(42)));
  AssertEquals('neg int', ':-7'#13#10, Enc(ValueInt64(-7)));

  { A simple string is a LINE, not a length-prefixed block. }
  Buf := Enc(ValueString(@FArena, 'OK'));
  AssertEquals('simple string', '+OK'#13#10, Buf);

  { Bytes are length-prefixed. }
  Buf := Enc(ValueBytesOf(@FArena, 'hello'));
  AssertEquals('blob', '$5'#13#10'hello'#13#10, Buf);

  { A one-byte buffer cannot hold ':42'+CRLF, so encode must fail and write
    nothing rather than truncate. }
  AssertFalse('too small',
    RespEncode(ValueInt64(42), DefaultEncodeOptions, @B[0], 1, N, E));
  AssertEquals('wrote nothing', PtrUInt(0), N);
end;

procedure TSupportRespTest.RoundTripScalars;
begin
  AssertEquals('null', '_'#13#10, RoundTrip('_'#13#10));
  AssertEquals('true', '#t'#13#10, RoundTrip('#t'#13#10));
  AssertEquals('int', ':42'#13#10, RoundTrip(':42'#13#10));
  AssertEquals('blob', '$5'#13#10'hello'#13#10, RoundTrip('$5'#13#10'hello'#13#10));
  AssertEquals('simple', '+OK'#13#10, RoundTrip('+OK'#13#10));
  AssertEquals('bignum', '(123'#13#10, RoundTrip('(123'#13#10));
end;

procedure TSupportRespTest.RoundTripAggregate;
begin
  AssertEquals('array', '*2'#13#10':1'#13#10':2'#13#10,
    RoundTrip('*2'#13#10':1'#13#10':2'#13#10));
  AssertEquals('set', '~2'#13#10':1'#13#10':2'#13#10,
    RoundTrip('~2'#13#10':1'#13#10':2'#13#10));
  AssertEquals('map', '%1'#13#10'+k'#13#10':9'#13#10,
    RoundTrip('%1'#13#10'+k'#13#10':9'#13#10));
  AssertEquals('push', '>2'#13#10'+a'#13#10'+b'#13#10,
    RoundTrip('>2'#13#10'+a'#13#10'+b'#13#10));
end;

procedure TSupportRespTest.Resp2DegradesNullAndBool;
begin
  { RESP2 has no null type and no boolean: null becomes $-1, bool becomes :1/:0.
    Silent degradation would be wrong; this asserts the documented mapping. }
  AssertEquals('null as $-1', '$-1'#13#10, Enc(ValueNull, rv2));
  AssertEquals('true as :1', ':1'#13#10, Enc(ValueBool(True), rv2));
  AssertEquals('false as :0', ':0'#13#10, Enc(ValueBool(False), rv2));
end;

procedure TSupportRespTest.Resp2RefusesPush;
var
  B: array[0..63] of Byte;
  N: PtrUInt;
  E: TCodecError;
  Opts: TEncodeOptions;
  V: TValue;
begin
  { RESP2 has no out-of-band channel. Emitting a push as an ordinary array would
    interleave into the reply stream and desynchronise the client, so refusing is
    the only honest answer. }
  V := ValueAggregate(vkPush);
  ValueAppend(@FArena, V, ValueInt64(1));
  Opts := DefaultEncodeOptions;
  Opts.Version := rv2;
  AssertFalse('refused',
    RespEncode(V, Opts, @B[0], SizeOf(B), N, E));
  AssertTrue('with a reason', Pos('RESP2', string(E.Detail)) > 0);
end;

procedure TSupportRespTest.EncodeRespectsCapacity;
var
  B: array[0..3] of Byte;
  N: PtrUInt;
  E: TCodecError;
begin
  { Exactly enough for ':42'#13#10 is 5 bytes; 3 is not. }
  AssertFalse('3 bytes is too few',
    RespEncode(ValueInt64(42), DefaultEncodeOptions, @B[0], 3, N, E));
  AssertEquals('nothing written', PtrUInt(0), N);
end;

{ ---- adversarial length handling ---- }

procedure TSupportRespTest.HugeDeclaredCountDoesNotReserveMemory;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
  Before, After: PtrUInt;
begin
  { `*1000000` in ten bytes used to reserve MaxItems x SizeOf(TValue) = ~24 MB
    before parsing a single element. The reservation must be bounded by what
    could actually arrive, which for an incomplete frame is nothing useful. }
  Before := FArena.Used;
  Dec('*1000000'#13#10, V, R, C);
  After := FArena.Used;
  AssertTrue('needs more', R = drNeedMore);
  { One 4-item first chunk at most; nowhere near 24 MB. }
  AssertTrue('reserved ' + IntToStr(After - Before) + ' bytes for 10 of input',
    (After - Before) < 4096);
end;

procedure TSupportRespTest.MapPairCountOverflowIsRejected;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
begin
  { %4611686018427387904 doubles to exactly 2^63, which wraps to NEGATIVE in
    Int64. A negative passes `> MaxItems`, so the loop ran zero times and every
    element stayed in the stream. Bound first, then double. }
  AssertFalse('rejected', Dec('%4611686018427387904'#13#10'+a'#13#10, V, R, C));
  AssertEquals('error, not a silent desync', Ord(drError), Ord(R));
end;

procedure TSupportRespTest.HugeStreamedChunkIsRejected;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
begin
  { A chunk length near Int64Max made `P.Pos + PtrUInt(ChunkLen) + 2` wrap, so
    the bounds check passed and the read ran off the end. }
  AssertFalse('rejected', Dec('$?'#13#10';9223372036854775800'#13#10'xx'#13#10, V, R, C));
  AssertTrue('is not a crash', (R = drError) or (R = drNeedMore));
end;

procedure TSupportRespTest.BlobLengthNearInt64MaxIsNeedMore;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
begin
  { Same wrap in the blob path: `P.Pos + PtrUInt(I64) + 2 > P.Len`. Refused by
    MaxBytes before the addition now, so it cannot reach the arithmetic. }
  AssertFalse('rejected', Dec('$9223372036854775806'#13#10, V, R, C));
  AssertTrue('is an error or needs more', (R = drError) or (R = drNeedMore));
end;

procedure TSupportRespTest.DeclaredCountBeyondInputDoesNotAllocateByPeerNumber;
var
  V: TValue;
  R: TDecodeResult;
  C: PtrUInt;
  Before, After: PtrUInt;
begin
  { A declared count far larger than the remaining input must not drive a
    reservation sized by the peer's number. 100k declared, ~10 bytes present. }
  Before := FArena.Used;
  Dec('*100000'#13#10':1'#13#10, V, R, C);
  After := FArena.Used;
  AssertTrue('needs more', R = drNeedMore);
  AssertTrue('reserved ' + IntToStr(After - Before) + ' bytes, input was 15',
    (After - Before) < 65536);
end;

initialization
  RegisterTest(TSupportRespTest);
end.
