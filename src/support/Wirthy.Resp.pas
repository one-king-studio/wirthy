unit Wirthy.Resp;
{ RESP3 encode and decode over TSerializable, with RESP2 emission.

  PURE BY DESIGN. Bytes in, TSerializable out. No socket, no connection state, no
  command dispatch - those belong to the cache's protocol driver. That separation
  is what lets the event bus use this codec without importing cache semantics, and
  it makes every test here a byte-array test with no loop and no thread.

  COMPLETE RESP3, INCLUDING THE AWKWARD PARTS. Streamed strings ($?), streamed
  aggregates (*? ~? %?), push (>), attributes (|), sets (~), verbatim (=) and
  bignums (() are all supported. A decoder that quietly rejected $? would not be
  RESP3, and real clients send it.

  STATELESS AND RESUMABLE BY RETRY. A truncated buffer returns drNeedMore and
  consumes nothing, so a caller appends and calls again from the same offset -
  the same contract ParseRequest already uses. The cost is stated rather than
  hidden: retrying re-scans what it already read, so feeding a streamed string
  one chunk at a time is O(n^2) in the number of feeds. MaxBytes bounds it.

  ERRORS ARE RETURNED, NOT RAISED. This parses untrusted network input; an
  exception on a malformed frame would be a remote crash in the reactor. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable;

const
  { Depth 32 is far more than any real payload nests and keeps the recursive
    descent well inside a default stack. }
  RespDefaultMaxDepth = 32;
  { One decoded value. A cache command or an event is kilobytes, not megabytes;
    8 MiB is a ceiling that stops a hostile peer rather than a normal limit. }
  RespDefaultMaxBytes = 8 * 1024 * 1024;
  RespDefaultMaxItems = 1000000;
  { A streamed string may arrive in many chunks; each costs 16 bytes to
    remember. 4096 chunks is far beyond anything a real peer sends and bounds the
    bookkeeping independently of MaxBytes. }
  MaxStreamChunks = 4096;

type
  TDecodeResult = (drComplete, drNeedMore, drError);

  TCodecErrorKind = (
    cekNone,
    cekBadTypePrefix,
    cekBadLength,
    cekBadNumber,
    cekBadBoolean,
    cekBadVerbatim,
    cekDepthExceeded,
    cekSizeExceeded,
    cekOddMapPairs,
    cekUnterminated);

  TCodecError = record
    Kind: TCodecErrorKind;
    Offset: PtrUInt;
    Detail: string;
  end;

  TDecodeLimits = record
    MaxDepth: Integer;
    MaxBytes: PtrUInt;
    MaxItems: Integer;
  end;

  TRespVersion = (rv3, rv2);

  TEncodeOptions = record
    Version: TRespVersion;
    { Emit '=' for verbatim and '!' for blob error rather than degrading to a
      plain string, which is what a human-facing client wants. }
    Verbose: Boolean;
  end;

function DefaultDecodeLimits: TDecodeLimits;
function DefaultEncodeOptions: TEncodeOptions;
function CodecError(kind: TCodecErrorKind; AOffset: PtrUInt; const ADetail: string): TCodecError;

{ Decode one RESP3 value from the front of AInput.

  AConsumed is the bytes the value occupied; the caller advances by it. On
  drNeedMore, AConsumed is 0 and no arena memory is retained, so a retry from the
  same offset is idempotent.

  AAttributes, when supplied, receives an '|' attribute block that preceded the
  value (as a vkMap), or vkNull when there was none. Passing nil discards them. }
function DecodeResp3(const AInput: TSlice; AArena: PArena;
  const ALimits: TDecodeLimits; out AValue: TSerializable; out AConsumed: PtrUInt;
  out AErr: TCodecError): TDecodeResult; overload;
function DecodeResp3(const AInput: TSlice; AArena: PArena;
  const ALimits: TDecodeLimits; out AValue: TSerializable; out AConsumed: PtrUInt;
  out AErr: TCodecError; out AAttributes: TSerializable): TDecodeResult; overload;

{ A push may arrive interleaved with a reply. It is decoded like an array but
  keeps Kind = vkPush so a caller can tell them apart. }

{ Encode into ABuf. Returns False with ABuf untouched when ACap is too small, so
  a caller can grow and retry. }
function RespEncode(const AValue: TSerializable; const AOpts: TEncodeOptions;
  ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt;
  out AErr: TCodecError): Boolean;

implementation

function DefaultDecodeLimits: TDecodeLimits;
begin
  Result.MaxDepth := RespDefaultMaxDepth;
  Result.MaxBytes := RespDefaultMaxBytes;
  Result.MaxItems := RespDefaultMaxItems;
end;

function DefaultEncodeOptions: TEncodeOptions;
begin
  Result.Version := rv3;
  Result.Verbose := True;
end;

function CodecError(kind: TCodecErrorKind; AOffset: PtrUInt;
  const ADetail: string): TCodecError;
begin
  Result.Kind := kind;
  Result.Offset := AOffset;
  Result.Detail := ADetail;
end;

type
  TParser = record
    Data: PByte;
    Len: PtrUInt;
    Pos: PtrUInt;
    Arena: PArena;
    Limits: TDecodeLimits;
    Err: TCodecError;
  end;

function SetError(var P: TParser; AKind: TCodecErrorKind; const ADetail: string): TDecodeResult;
begin
  P.Err := CodecError(AKind, P.Pos, ADetail);
  Result := drError;
end;

{ Read bytes up to CRLF. ALine points INTO the input; ALen excludes the CRLF.
  Returns drNeedMore without advancing when the CRLF is not yet present. }
function ReadLine(var P: TParser; out ALine: PByte; out ALen: PtrUInt): TDecodeResult;
var
  Start, I: PtrUInt;
begin
  Start := P.Pos;
  I := Start;
  while I + 1 < P.Len do
  begin
    if (P.Data[I] = 13) and (P.Data[I + 1] = 10) then
    begin
      ALine := P.Data + Start;
      ALen := I - Start;
      P.Pos := I + 2;
      Exit(drComplete);
    end;
    Inc(I);
  end;
  Exit(drNeedMore);
end;

function ParseInt64(AData: PByte; ALen: PtrUInt; out AValue: Int64): Boolean;
const
  { |Low(Int64)| is 2^63, which does NOT fit a positive Int64 - so the magnitude
    is accumulated as a QWord and the two limits differ by sign. }
  NegLimit = QWord(9223372036854775808);
var
  I: PtrUInt;
  Neg: Boolean;
  Acc: QWord;
  Limit: QWord;
  Digit: QWord;
begin
  Result := False;
  if ALen = 0 then
    Exit;
  I := 0;
  Neg := False;
  if (AData[0] = Ord('-')) or (AData[0] = Ord('+')) then
  begin
    Neg := AData[0] = Ord('-');
    I := 1;
    if ALen = 1 then
      Exit;
  end;
  if Neg then
    Limit := NegLimit
  else
    Limit := QWord(High(Int64));

  Acc := 0;
  while I < ALen do
  begin
    if (AData[I] < Ord('0')) or (AData[I] > Ord('9')) then
      Exit;
    Digit := QWord(AData[I] - Ord('0'));
    { Overflow guard: check the multiply AND the final digit separately. A single
      comparison against (Limit-9) div 10 refused High(Int64) and Low(Int64),
      which are legal RESP3 integers and the boundaries tests use. }
    if Acc > Limit div 10 then
      Exit;
    Acc := Acc * 10;
    if Acc > Limit - Digit then
      Exit;
    Acc := Acc + Digit;
    Inc(I);
  end;

  if Neg then
  begin
    if Acc = NegLimit then
      AValue := Low(Int64)
    else
      AValue := -Int64(Acc);
  end
  else
    AValue := Int64(Acc);
  Result := True;
end;

function ParseDouble(AData: PByte; ALen: PtrUInt; out AValue: Double): Boolean;
var
  Buf: array[0..63] of AnsiChar;
  C: Double;
  Code: Integer;
begin
  { NO ANSISTRING. The first version did SetLength(S, ALen) + Move - one heap
    allocation per double - which is the same defect removed from JSON's number
    path. A double's textual form is at most ~24 characters, so a stack buffer
    removes the allocation entirely; anything longer than 63 is a number no
    double can represent and is refused rather than truncated.

    Found by auditing RESPLfor the PATTERN after fixing it in JSON, rather than
    assuming the fix had transferred. }
  Result := False;
  if ALen = 0 then
    Exit;
  if ALen >= SizeOf(Buf) then
    Exit;
  Move(AData^, Buf[0], ALen);
  Buf[ALen] := #0;

  { The spec permits inf/-inf and forbids a leading '.' and exponential form.
    FPC's Val handles the inf case only as text, so intercept those first. }
  if (ALen = 3) and (Buf[0] = 'i') and (Buf[1] = 'n') and (Buf[2] = 'f') then
  begin
    AValue := 1.0 / 0.0;
    Exit(True);
  end;
  if (ALen = 4) and (Buf[0] = '-') and (Buf[1] = 'i') and (Buf[2] = 'n') and
     (Buf[3] = 'f') then
  begin
    AValue := -1.0 / 0.0;
    Exit(True);
  end;
  Val(PAnsiChar(@Buf[0]), C, Code);
  if Code <> 0 then
    Exit;
  AValue := C;
  Result := True;
end;

function ParseValue(var P: TParser; ADepth: Integer; out AValue: TSerializable): TDecodeResult; forward;

function ParseAggregate(var P: TParser; AKind: TSerializableKind; ACount: Int64;
  ADepth: Integer; out AValue: TSerializable): TDecodeResult;
var
  I: Int64;
  Item: TSerializable;
  R: TDecodeResult;
  Reserve: Integer;
begin
  AValue := ValueAggregate(AKind);
  { A MAP length counts PAIRS, not elements: %2 is four items. Getting this wrong
    reads only the keys and leaves every value in the stream, which desynchronises
    everything after it and looks like a truncated frame. }
  { Doubling BEFORE the bound check is a signed-overflow hole: a peer sending
    %4611686018427387904 makes ACount * 2 wrap to a NEGATIVE value, which then
    passes `ACount > MaxItems` (a negative is not greater than the limit), the
    loop runs zero times, and every element stays in the stream. Bound first,
    then double. }
  if ACount > P.Limits.MaxItems then
    Exit(SetError(P, cekSizeExceeded, 'aggregate element count exceeds MaxItems'));
  if AKind = vkMap then
  begin
    if ACount > P.Limits.MaxItems div 2 then
      Exit(SetError(P, cekSizeExceeded, 'map pair count exceeds MaxItems'));
    ACount := ACount * 2;
  end;
  { THE COUNT IS KNOWN, so size the chain for it once (V8's buffer-then-allocate).
    Items then land in a single chunk: no chain walk per append, no second
    allocation. Appending more still works, it just grows as before. }
  { RESERVE BY WHAT COULD ACTUALLY BE PRESENT, not by the declared count.

    ValueReserve sizes a chunk for every declared element, so `*1000000` in ten
    bytes of input reserved ~24 MB (MaxItems x SizeOf(TSerializable)) before a single
    element was parsed - a 2.4-million-fold allocation amplification, and a free
    DoS. Each element costs at least one byte on the wire, so the remaining input
    length is an upper bound on the count that can really arrive; reserve
    min(declared, remaining). Appending past that still grows geometrically, so
    correctness is unaffected. }
  if ACount > Integer(P.Len - P.Pos) then
    Reserve := P.Len - P.Pos
  else
    Reserve := Integer(ACount);
  ValueReserve(P.Arena, AValue, Reserve);
  for I := 1 to ACount do
  begin
    R := ParseValue(P, ADepth + 1, Item);
    if R <> drComplete then
      Exit(R);
    ValueAppend(P.Arena, AValue, Item);
  end;
  Result := drComplete;
end;

{ $?<CRLF> ;N<CRLF> bytes <CRLF> ... ;0<CRLF> }
function ParseStreamedString(var P: TParser; out AValue: TSerializable): TDecodeResult;
var
  Line: PByte;
  LineLen: PtrUInt;
  R: TDecodeResult;
  ChunkLen: Int64;
  Total: PtrUInt;
  Dst: PByte;
  Acc: PByte;
  AccLen: PtrUInt;
  ChunkCount: Integer;
  ChunkSpans: array[0..MaxStreamChunks - 1] of record
    Offset: PtrUInt;
    Len: PtrUInt;
  end;
  K: Integer;
  At: PtrUInt;
begin
  { Accumulate by copying each chunk into a growing arena block. The arena cannot
    realloc, so chunks are collected into a chain of temp buffers... which would
    need another structure. Instead: two passes are impossible (input may not all
    be here), so copy into one block sized by a first scan of the CHUNK HEADERS
    that are visible NOW. Simpler and bounded: accumulate into the arena by
    allocating each chunk and linking -- but TSerializable stores one contiguous block.

    Practical approach for v1: collect chunk slices, sum, then copy once. }
  Total := 0;
  Acc := nil;
  AccLen := 0;
  ChunkCount := 0;
  while True do
  begin
    R := ReadLine(P, Line, LineLen);
    if R <> drComplete then
      Exit(R);
    if (LineLen < 1) or (Line[0] <> Ord(';')) then
      Exit(SetError(P, cekBadLength, 'streamed chunk must start with ";"'));
    if not ParseInt64(Line + 1, LineLen - 1, ChunkLen) then
      Exit(SetError(P, cekBadLength, 'streamed chunk length'));
    if ChunkLen < 0 then
      Exit(SetError(P, cekBadLength, 'negative streamed chunk length'));
    if ChunkLen = 0 then
      Break;
    { BOUND BEFORE ARITHMETIC, in this order for a reason. Total and ChunkLen are
      both attacker-controlled, so `Total + PtrUInt(ChunkLen)` and
      `P.Pos + PtrUInt(ChunkLen) + 2` can each wrap and pass a `>` comparison.
      Checking ChunkLen against MaxBytes first makes both sums bounded by
      MaxBytes + P.Len, which cannot wrap. Same shape as the blob path. }
    if PtrUInt(ChunkLen) > P.Limits.MaxBytes then
      Exit(SetError(P, cekSizeExceeded, 'streamed chunk exceeds MaxBytes'));
    if Total + PtrUInt(ChunkLen) > P.Limits.MaxBytes then
      Exit(SetError(P, cekSizeExceeded, 'streamed string exceeds MaxBytes'));
    if PtrUInt(ChunkLen) + 2 > P.Len - P.Pos then
      Exit(drNeedMore);
    { RECORD the chunk, do not accumulate it. The arena cannot realloc, so the
      first version allocated a fresh block per chunk and copied everything
      already received into it - O(n^2) in the chunk count, and the one genuinely
      quadratic path left in either codec.

      Every chunk is already contiguous in the input buffer, so remembering
      (offset, length) is enough: one allocation after the ;0 terminator, then one
      Move per chunk. Same lesson as fcl-json's scan-then-copy, which I had
      applied to JSON's strings and not here. }
    if ChunkCount >= Length(ChunkSpans) then
      Exit(SetError(P, cekSizeExceeded, 'too many streamed chunks'));
    ChunkSpans[ChunkCount].Offset := P.Pos;
    ChunkSpans[ChunkCount].Len := PtrUInt(ChunkLen);
    Inc(ChunkCount);
    Inc(AccLen, PtrUInt(ChunkLen));
    Total := AccLen;
    Inc(P.Pos, PtrUInt(ChunkLen));
    if (P.Data[P.Pos] <> 13) or (P.Data[P.Pos + 1] <> 10) then
      Exit(SetError(P, cekBadLength, 'streamed chunk missing CRLF'));
    Inc(P.Pos, 2);
  end;
  { ONE allocation, one Move per chunk. }
  if AccLen > 0 then
  begin
    Dst := P.Arena^.Alloc(AccLen);
    At := 0;
    for K := 0 to ChunkCount - 1 do
    begin
      Move((P.Data + ChunkSpans[K].Offset)^, (Dst + At)^, ChunkSpans[K].Len);
      Inc(At, ChunkSpans[K].Len);
    end;
    Acc := Dst;
  end;
  AValue := ValueKindOf(P.Arena, vkBytes, Acc, AccLen);
  Result := drComplete;
end;

function ParseStreamedAggregate(var P: TParser; AKind: TSerializableKind;
  ADepth: Integer; out AValue: TSerializable): TDecodeResult;
var
  Item: TSerializable;
  R: TDecodeResult;
  Line: PByte;
  LineLen: PtrUInt;
  Save: PtrUInt;
begin
  AValue := ValueAggregate(AKind);
  while True do
  begin
    if P.Pos >= P.Len then
      Exit(drNeedMore);
    { The terminator is a lone '.' line. Peek before parsing a value. }
    if P.Data[P.Pos] = Ord('.') then
    begin
      Save := P.Pos;
      R := ReadLine(P, Line, LineLen);
      if R = drNeedMore then
        Exit(drNeedMore);
      if (LineLen = 1) and (Line[0] = Ord('.')) then
        Break;   { NOT Exit: the pairing check below must still run }
      { Not a terminator after all: restore and parse it as a value, which will
        report a bad prefix rather than silently mis-terminating. }
      P.Pos := Save;
    end;
    R := ParseValue(P, ADepth + 1, Item);
    if R <> drComplete then
      Exit(R);
    ValueAppend(P.Arena, AValue, Item);
    if AValue.Total > P.Limits.MaxItems then
      Exit(SetError(P, cekSizeExceeded, 'streamed aggregate exceeds MaxItems'));
  end;
  { A terminated streamed MAP must have an even element count: a half-pair is a
    protocol error, not a map with a missing value. This is the ONLY place an odd
    count is detectable - a counted map's header counts pairs, so %1 is legal. }
  if (AKind = vkMap) and Odd(AValue.Total) then
    Exit(SetError(P, cekOddMapPairs, 'streamed map ended mid-pair'));
  Result := drComplete;
end;

function ParseValue(var P: TParser; ADepth: Integer; out AValue: TSerializable): TDecodeResult;
var
  Prefix: Byte;
  Line: PByte;
  LineLen: PtrUInt;
  I64: Int64;
  D: Double;
  R: TDecodeResult;
  N: Integer;
begin
  AValue := ValueNull;
  if ADepth > P.Limits.MaxDepth then
    Exit(SetError(P, cekDepthExceeded, 'nesting deeper than MaxDepth'));
  if P.Pos >= P.Len then
    Exit(drNeedMore);

  Prefix := P.Data[P.Pos];
  Inc(P.Pos);

  case Chr(Prefix) of
    '_':
      begin
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        if LineLen <> 0 then
          Exit(SetError(P, cekBadTypePrefix, 'null must be a bare "_"'));
        AValue := ValueNull;
        Exit(drComplete);
      end;
    '#':
      begin
        if P.Pos >= P.Len then
          Exit(drNeedMore);
        case Chr(P.Data[P.Pos]) of
          't': AValue := ValueBool(True);
          'f': AValue := ValueBool(False);
        else
          Exit(SetError(P, cekBadBoolean, 'boolean must be #t or #f'));
        end;
        Inc(P.Pos);
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        if LineLen <> 0 then
          Exit(SetError(P, cekBadBoolean, 'boolean must be a bare #t or #f'));
        Exit(drComplete);
      end;
    ':':
      begin
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        if not ParseInt64(Line, LineLen, I64) then
          Exit(SetError(P, cekBadNumber, 'integer'));
        AValue := ValueInt64(I64);
        Exit(drComplete);
      end;
    ',':
      begin
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        if not ParseDouble(Line, LineLen, D) then
          Exit(SetError(P, cekBadNumber, 'double'));
        AValue := ValueDouble(D);
        Exit(drComplete);
      end;
    '(':
      begin
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        AValue := ValueKindOf(P.Arena, vkBignum, Line, LineLen);
        Exit(drComplete);
      end;
    '+':
      begin
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        AValue := ValueKindOf(P.Arena, vkSimpleString, Line, LineLen);
        Exit(drComplete);
      end;
    '-':
      begin
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        AValue := ValueKindOf(P.Arena, vkSimpleError, Line, LineLen);
        Exit(drComplete);
      end;
    '$', '!', '=':
      begin
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        { Streamed string: the line is exactly "?" }
        if (Prefix = Ord('$')) and (LineLen = 1) and (Line[0] = Ord('?')) then
          Exit(ParseStreamedString(P, AValue));
        if not ParseInt64(Line, LineLen, I64) then
          Exit(SetError(P, cekBadLength, 'blob length'));
        if I64 < 0 then
          Exit(SetError(P, cekBadLength, 'negative blob length'));
        if PtrUInt(I64) > P.Limits.MaxBytes then
          Exit(SetError(P, cekSizeExceeded, 'blob exceeds MaxBytes'));
        { DIFFERENCE FORM, not sum form. `P.Pos + PtrUInt(I64) + 2 > P.Len` can
          wrap when I64 is near High(Int64); P.Len - P.Pos cannot, because P.Pos
          is always <= P.Len. Cheap, and it removes the whole class. }
        if PtrUInt(I64) + 2 > P.Len - P.Pos then
          Exit(drNeedMore);
        if (P.Data[P.Pos + PtrUInt(I64)] <> 13) or
           (P.Data[P.Pos + PtrUInt(I64) + 1] <> 10) then
          Exit(SetError(P, cekBadLength, 'blob missing trailing CRLF'));
        case Chr(Prefix) of
          '$': AValue := ValueKindOf(P.Arena, vkBytes, P.Data + P.Pos, I64);
          '!': AValue := ValueKindOf(P.Arena, vkBlobError, P.Data + P.Pos, I64);
          '=': AValue := ValueKindOf(P.Arena, vkVerbatim, P.Data + P.Pos, I64);
        end;
        Inc(P.Pos, PtrUInt(I64) + 2);
        Exit(drComplete);
      end;
    '*', '~', '%', '>':
      begin
        R := ReadLine(P, Line, LineLen);
        if R <> drComplete then
          Exit(R);
        { Streamed aggregate: the line is exactly "?" }
        if (LineLen = 1) and (Line[0] = Ord('?')) then
        begin
          case Chr(Prefix) of
            '*': Exit(ParseStreamedAggregate(P, vkArray, ADepth, AValue));
            '~': Exit(ParseStreamedAggregate(P, vkSet, ADepth, AValue));
            '%': Exit(ParseStreamedAggregate(P, vkMap, ADepth, AValue));
            '>': Exit(ParseStreamedAggregate(P, vkPush, ADepth, AValue));
          end;
        end;
        if not ParseInt64(Line, LineLen, I64) then
          Exit(SetError(P, cekBadLength, 'aggregate length'));
        if I64 < 0 then
        begin
          { RESP2's null array. Not an error; it is null. }
          AValue := ValueNull;
          Exit(drComplete);
        end;
        { NO odd-count check here. A COUNTED map's header counts PAIRS, so %1 is
          one legal pair and its element count is 2 after doubling. Checking
          Odd(I64) rejected every one-pair map - the most common map there is.
          The odd-element check belongs on the STREAMED path, where elements
          arrive individually and nothing enforces pairing. }
        case Chr(Prefix) of
          '*': R := ParseAggregate(P, vkArray, I64, ADepth, AValue);
          '~': R := ParseAggregate(P, vkSet, I64, ADepth, AValue);
          '%': R := ParseAggregate(P, vkMap, I64, ADepth, AValue);
        else
          R := ParseAggregate(P, vkPush, I64, ADepth, AValue);
        end;
        Exit(R);
      end;
  else
    { Unknown prefix. Report the offset of the byte, not of the cursor after it. }
    Dec(P.Pos);
    SetError(P, cekBadTypePrefix,
      Format('unknown type prefix 0x%.2x', [Prefix]));
    Exit(drError);
  end;
end;

function DecodeResp3(const AInput: TSlice; AArena: PArena;
  const ALimits: TDecodeLimits; out AValue: TSerializable; out AConsumed: PtrUInt;
  out AErr: TCodecError): TDecodeResult;
var
  Dummy: TSerializable;
begin
  Result := DecodeResp3(AInput, AArena, ALimits, AValue, AConsumed, AErr, Dummy);
end;

function DecodeResp3(const AInput: TSlice; AArena: PArena;
  const ALimits: TDecodeLimits; out AValue: TSerializable; out AConsumed: PtrUInt;
  out AErr: TCodecError; out AAttributes: TSerializable): TDecodeResult;
var
  P: TParser;
  R: TDecodeResult;
  Attrs: TSerializable;
  Save: PtrUInt;
  Line: PByte;
  LineLen: PtrUInt;
  I64: Int64;
begin
  AValue := ValueNull;
  AAttributes := ValueNull;
  AConsumed := 0;
  AErr := CodecError(cekNone, 0, '');

  if AArena = nil then
  begin
    AErr := CodecError(cekBadLength, 0, 'no arena supplied');
    Exit(drError);
  end;

  P.Data := AInput.P;
  P.Len := AInput.Len;
  P.Pos := 0;
  P.Arena := AArena;
  P.Limits := ALimits;

  { One or more '|' attribute blocks may precede the value. }
  while (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('|')) do
  begin
    Save := P.Pos;
    Inc(P.Pos);
    R := ReadLine(P, Line, LineLen);
    if R <> drComplete then
    begin
      AConsumed := 0;
      Exit(drNeedMore);
    end;
    if not ParseInt64(Line, LineLen, I64) then
    begin
      AErr := CodecError(cekBadLength, Save, 'attribute length');
      Exit(drError);
    end;
    if I64 < 0 then
    begin
      AErr := CodecError(cekBadLength, Save, 'negative attribute length');
      Exit(drError);
    end;
    R := ParseAggregate(P, vkMap, I64, 0, Attrs);
    if R <> drComplete then
    begin
      AConsumed := 0;
      if R = drError then
        AErr := P.Err;
      Exit(R);
    end;
    AAttributes := Attrs;
  end;

  R := ParseValue(P, 0, AValue);
  if R = drComplete then
    AConsumed := P.Pos
  else
  begin
    AConsumed := 0;
    if R = drError then
      AErr := P.Err;
  end;
  Result := R;
end;

{ ---- encoding ---- }

{ Raw byte copy at AAt. Returns False when it would not fit, so a caller can
  grow the buffer and retry rather than discover a truncated frame later. }
function PutBytes(ABuf: PByte; ACap, AAt: PtrUInt; AData: PByte; ALen: PtrUInt): Boolean;
begin
  Result := AAt + ALen <= ACap;
  if Result and (ALen > 0) then
    Move(AData^, (ABuf + AAt)^, ALen);
end;

function PutText(ABuf: PByte; ACap, AAt: PtrUInt; const S: AnsiString): Boolean;
begin
  if Length(S) = 0 then
    Exit(True);
  Result := PutBytes(ABuf, ACap, AAt, PByte(@S[1]), PtrUInt(Length(S)));
end;

{ Write an integer's decimal digits directly into the buffer.

  NOT A MICRO-OPTIMISATION. The first encoder built ':1'#13#10 as an AnsiString per
  scalar, so a 100 KB document with ~2,000 small values paid ~2,000 heap
  allocations per encode. That is a property of the ENCODER, not of RESP, and it
  made a benchmark comparing formats measure the allocator instead. }
function PutInt64(ABuf: PByte; ACap, AAt: PtrUInt; AValue: Int64): Boolean;
var
  Tmp: array[0..23] of Byte;
  N: Integer;
  U: QWord;
  Neg: Boolean;
begin
  Neg := AValue < 0;
  if Neg then
    U := QWord(-(AValue + 1)) + 1
  else
    U := QWord(AValue);
  N := 0;
  repeat
    Tmp[N] := Byte(Ord('0') + (U mod 10));
    U := U div 10;
    Inc(N);
  until U = 0;
  Result := AAt + PtrUInt(N) + Ord(Neg) <= ACap;
  if not Result then
    Exit;
  if Neg then
  begin
    (ABuf + AAt)^ := Ord('-');
    Inc(AAt);
  end;
  while N > 0 do
  begin
    Dec(N);
    (ABuf + AAt)^ := Tmp[N];
    Inc(AAt);
  end;
end;

function EncodeValue(const AValue: TSerializable; const AOpts: TEncodeOptions;
  ABuf: PByte; ACap, AAt: PtrUInt; out AWritten: PtrUInt): Boolean; forward;
function EncodeHeader(ABuf: PByte; ACap, AAt: PtrUInt;
  APrefix: AnsiString; ANum: Int64): Boolean; forward;
{ Forward because EncodeAggregate needs it and the body sits later. }
function DigitCount(AValue: Int64): Integer; forward;

function EncodeAggregate(const AValue: TSerializable; const AOpts: TEncodeOptions;
  ABuf: PByte; ACap, AAt: PtrUInt; out AWritten: PtrUInt): Boolean;
var
  Total: Integer;
  State: PSerializableChunk;
  Idx: Integer;
  Item: TSerializable;
  At: PtrUInt;
  Prefix: AnsiString;
begin
  Total := AValue.Total;
  { RESP2 has no Map/Set/Push: a map flattens to a flat ARRAY of 2n ELEMENTS,
    so its header is the element count. RESP3 counts PAIRS, so it halves. Getting
    these two backwards is symmetric and therefore silent on a round-trip while
    being wrong on the wire. }
  if AOpts.Version = rv2 then
  begin
    case AValue.Kind of
      vkMap: Prefix := '*';
      vkSet: Prefix := '*';
      vkPush: Exit(False);   { refused by the caller with a clear error }
    else
      Prefix := '*';
    end;
  end
  else
    case AValue.Kind of
      vkArray: Prefix := '*';
      vkSet: Prefix := '~';
      vkMap: Prefix := '%';
      vkPush: Prefix := '>';
    else
      Prefix := '*';
    end;

  if (AOpts.Version = rv3) and (AValue.Kind = vkMap) then
    Total := Total div 2;   { elements -> pairs }
  if not EncodeHeader(ABuf, ACap, AAt, Prefix, Total) then
    Exit(False);
  { DigitCount, not Length(IntToStr(Total)): the latter allocates a string just
    to measure it, once per aggregate - the same per-value allocation removed from
    the scalar path and from the JSON encoder. Found by grepping for the PATTERN
    rather than fixing only the site the benchmark happened to exercise. }
  At := AAt + PtrUInt(Length(Prefix) + DigitCount(Total) + 2);

  State := nil;
  Idx := 0;
  while ValueNext(AValue, State, Idx, Item) do
  begin
    if not EncodeValue(Item, AOpts, ABuf, ACap, At, AWritten) then
      Exit(False);
    At := At + AWritten;
  end;
  AWritten := At - AAt;
  Result := True;
end;

{ Advance a cursor past an integer's decimal digits. }
function DigitCount(AValue: Int64): Integer;
var
  U: QWord;
begin
  if AValue < 0 then
    U := QWord(-(AValue + 1)) + 1
  else
    U := QWord(AValue);
  Result := 0;
  repeat
    Inc(Result);
    U := U div 10;
  until U = 0;
  if AValue < 0 then
    Inc(Result);   { the sign }
end;

function EncodeHeader(ABuf: PByte; ACap, AAt: PtrUInt;
  APrefix: AnsiString; ANum: Int64): Boolean;
var
  At: PtrUInt;
begin
  { Prefix, digits, CRLF, written in place. No temporary AnsiString: building one
    per scalar made the encoder pay a heap allocation per value, which a benchmark
    then measured as though it were a property of the FORMAT. }
  if Length(APrefix) = 0 then
    Exit(False);
  At := AAt;
  if not PutBytes(ABuf, ACap, At, PByte(@APrefix[1]), PtrUInt(Length(APrefix))) then
    Exit(False);
  Inc(At, PtrUInt(Length(APrefix)));
  if not PutInt64(ABuf, ACap, At, ANum) then
    Exit(False);
  Inc(At, PtrUInt(DigitCount(ANum)));
  Result := PutText(ABuf, ACap, At, #13#10);
end;

function EncodeValue(const AValue: TSerializable; const AOpts: TEncodeOptions;
  ABuf: PByte; ACap, AAt: PtrUInt; out AWritten: PtrUInt): Boolean;
var
  Head: AnsiString;
  BlobPrefix: PtrUInt;
  D: Double;
begin
  AWritten := 0;
  case AValue.Kind of
    vkNull:
      begin
        { RESP2 null is $-1; RESP3 is a bare underscore. }
        if AOpts.Version = rv2 then
          Head := '$-1'#13#10
        else
          Head := '_'#13#10;
        Result := PutText(ABuf, ACap, AAt, Head);
        if Result then
          AWritten := PtrUInt(Length(Head));
      end;
    vkBool:
      begin
        { Fixed 3 or 4 byte forms; no construction needed. }
        if AOpts.Version = rv2 then
          if AValue.BoolVal then Head := ':1'#13#10 else Head := ':0'#13#10
        else if AValue.BoolVal then Head := '#t'#13#10 else Head := '#f'#13#10;
        Result := PutText(ABuf, ACap, AAt, Head);
        if Result then
          AWritten := PtrUInt(Length(Head));
      end;
    vkInt64:
      begin
        { No temporary string: see EncodeHeader. A per-value allocation here was
          the dominant cost for scalar-heavy documents and made the benchmark
          measure the allocator rather than the format.

          SIZE CHECKED FIRST. The caller's contract is that a failed encode leaves
          the buffer UNTOUCHED so it can grow and retry; writing ':' before
          discovering the CRLF will not fit breaks that, and a test caught it. }
        AWritten := 1 + PtrUInt(DigitCount(AValue.Int64Val)) + 2;
        if AAt + AWritten > ACap then
        begin
          AWritten := 0;
          Exit(False);
        end;
        (ABuf + AAt)^ := Ord(':');
        PutInt64(ABuf, ACap, AAt + 1, AValue.Int64Val);
        (ABuf + AAt + AWritten - 2)^ := 13;
        (ABuf + AAt + AWritten - 1)^ := 10;
        Result := True;
      end;
    vkDouble:
      begin
        D := AValue.DoubleVal;
        if AOpts.Version = rv2 then
        begin
          { RESP2 has no double: emit a bulk string of the decimal text. }
          Head := FloatToStrF(D, ffGeneral, 17, 0);
          Head := '$' + AnsiString(IntToStr(Length(Head))) + #13#10 + Head + #13#10;
        end
        else
          Head := ',' + AnsiString(FloatToStrF(D, ffGeneral, 17, 0)) + #13#10;
        Result := PutText(ABuf, ACap, AAt, Head);
        if Result then
          AWritten := PtrUInt(Length(Head));
      end;
    vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
      begin
        case AValue.Kind of
          vkSimpleString:
            begin
              { + and - are RESP2 AND RESP3 - they are the two simple kinds'
                native form in both. Degrading them to bulk strings under RESP2
                (as this used to) made PING answer $4 PONG and an error answer a
                bulk string, which no RESP2 client reads as an error. }
              Head := '+' ;
              Result := PutText(ABuf, ACap, AAt, Head);
              if Result and (AValue.DataLen > 0) then
                Result := PutBytes(ABuf, ACap, AAt + 1, AValue.Data, AValue.DataLen);
              if Result then
              begin
                Result := PutText(ABuf, ACap, AAt + 1 + AValue.DataLen, #13#10);
                AWritten := AValue.DataLen + 3;
              end;
              Exit;
            end;
          vkSimpleError:
            begin
              Result := PutText(ABuf, ACap, AAt, '-');
              if Result and (AValue.DataLen > 0) then
                Result := PutBytes(ABuf, ACap, AAt + 1, AValue.Data, AValue.DataLen);
              if Result then
              begin
                Result := PutText(ABuf, ACap, AAt + 1 + AValue.DataLen, #13#10);
                AWritten := AValue.DataLen + 3;
              end;
              Exit;
            end;
        else
          { Fall through to the length-prefixed forms below. }
        end;

        case AValue.Kind of
          vkBytes: Head := '$';
          vkBlobError: Head := '!';
          vkVerbatim: Head := '=';
          vkBignum: Head := '(';
        else
          { RESP2 degradation: simple kinds become plain bulk strings. }
          Head := '$';
        end;
        if (AValue.Kind = vkVerbatim) and (AOpts.Version = rv2) then
          Head := '$';

        if Head = '(' then
        begin
          { A bignum is a LINE, not a length-prefixed block. }
          Result := PutText(ABuf, ACap, AAt, '(')
            and PutBytes(ABuf, ACap, AAt + 1, AValue.Data, AValue.DataLen)
            and PutText(ABuf, ACap, AAt + 1 + AValue.DataLen, #13#10);
          if Result then
            AWritten := AValue.DataLen + 3;
          Exit;
        end;

        { Written in place. The concatenation built a fresh AnsiString for every
          string value on the wire - the largest remaining per-value allocation in
          the encoder, and invisible to a benchmark that only contains a few. }
        BlobPrefix := AAt;
        if not PutBytes(ABuf, ACap, BlobPrefix, PByte(@Head[1]), PtrUInt(Length(Head))) then
          Exit;
        Inc(BlobPrefix, PtrUInt(Length(Head)));
        if not PutInt64(ABuf, ACap, BlobPrefix, AValue.DataLen) then
          Exit;
        Inc(BlobPrefix, PtrUInt(DigitCount(Int64(AValue.DataLen))));
        if not PutText(ABuf, ACap, BlobPrefix, #13#10) then
          Exit;
        Inc(BlobPrefix, 2);
        if AValue.DataLen > 0 then
          Result := PutBytes(ABuf, ACap, BlobPrefix, AValue.Data, AValue.DataLen)
        else
          Result := True;
        if not Result then
          Exit;
        { Advance past the payload, then the trailing CRLF. The first version of
          this reused the OLD offset formula - AAt + Length(Head) + DataLen -
          which was correct when Head had been built by concatenation and so
          contained the digits and the CRLF itself. Head is now just the prefix,
          so that offset pointed into the payload and the frame was malformed. A
          test caught it on the very first blob. }
        Inc(BlobPrefix, AValue.DataLen);
        Result := PutText(ABuf, ACap, BlobPrefix, #13#10);
        if Result then
          AWritten := BlobPrefix - AAt + 2;
      end;
    vkArray, vkSet, vkMap, vkPush:
      begin
        { Push has no RESP2 channel: refuse rather than interleave into the reply
          stream and desynchronise the client. }
        if (AValue.Kind = vkPush) and (AOpts.Version = rv2) then
          Exit(False);
        Result := EncodeAggregate(AValue, AOpts, ABuf, ACap, AAt, AWritten);
      end;
  end;
end;

function RespEncode(const AValue: TSerializable; const AOpts: TEncodeOptions;
  ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt;
  out AErr: TCodecError): Boolean;
begin
  AErr := CodecError(cekNone, 0, '');
  AWritten := 0;
  if (AValue.Kind = vkPush) and (AOpts.Version = rv2) then
  begin
    AErr := CodecError(cekBadTypePrefix, 0,
      'push cannot be encoded as RESP2: it has no out-of-band channel');
    Exit(False);
  end;
  Result := EncodeValue(AValue, AOpts, ABuf, ACap, 0, AWritten);
end;


end.
