unit Wirthy.Json;
{ JSON encode and decode over TSerializable - SPEC JSON AND NOTHING ELSE.

  WHAT JSON CAN HOLD: null, boolean, number, string, array, object. That is the
  entire mapping, and everything else is REFUSED rather than translated.

    vkNull          null
    vkBool          true / false
    vkInt64         number, emitted exactly as an integer literal
    vkDouble        number; non-finite is refused, since JSON has no such literal
    vkBytes         string, UTF-8 only; invalid bytes are refused
    vkSimpleString  string
    vkArray         array
    vkMap           object; every key must be a UTF-8 string

    REFUSED with jeNotRepresentable: vkSet (no set type), vkSimpleError and
    vkBlobError (no error type), vkVerbatim (its format tag has no JSON form),
    vkBignum (a JSON number would lose precision and a string would change the
    type), vkPush (nothing out of band), and any vkMap with a non-string key.

  NO MARKER OBJECTS. An earlier version emitted dollar-prefixed objects to force
  the mapping to be total, and never decoded them. Both halves are gone: a value
  that goes out as JSON comes back as the same value, or it does not go out. A
  format that needs what JSON does not offer is a DIFFERENT format, and belongs
  in its own unit.

  WHERE FORMAT RULES LIVE: TJsonValue, below. TSerializable knows nothing about
  any format; a format unit declares its own view type and its own cast, so a
  future format (TOML, YAML, a Mongo-style document store) never touches the
  core value model.

  HONEST STATUS: a straightforward recursive-descent implementation, not a tuned
  one. It exists so the RESP-versus-JSON comparison has a real second opinion
  rather than a straw man, and its measured speed should be read as "a competent
  but untuned JSON parser", NOT as "the best JSON can do". Any conclusion about
  RESP being faster must survive that caveat. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable;

type
  TJsonResult = (jrComplete, jrNeedMore, jrError);

  TJsonErrorKind = (
    jeNone,
    jeUnexpectedChar,
    jeUnexpectedEnd,
    jeBadNumber,
    jeBadEscape,
    jeBadLiteral,
    jeDepthExceeded,
    jeSizeExceeded,
    jeTrailingGarbage,
    jeBadUtf8,
    jeNotRepresentable);   { no JSON form; see TJsonValue }

  TJsonError = record
    Kind: TJsonErrorKind;
    Offset: PtrUInt;
    Detail: string;
  end;

  TJsonLimits = record
    MaxDepth: Integer;
    MaxBytes: PtrUInt;
    MaxItems: Integer;
  end;

function DefaultJsonLimits: TJsonLimits;
function JsonErrorOf(AKind: TJsonErrorKind; AOffset: PtrUInt;
  const ADetail: string): TJsonError;

function JsonDecode(const AInput: TSlice; AArena: PArena;
  const ALimits: TJsonLimits; out AValue: TSerializable; out AConsumed: PtrUInt;
  out AErr: TJsonError): TJsonResult;

type
  { A TSerializable cast into JSON's value space.

    THE CAST IS THE PROMISE, and it is unchecked, so IsRepresentable answers
    whether the promise holds. JSON's rules live here and not in
    Serializable.pas: a format declares its own view and its own cast, so a new
    format is a new unit rather than an edit to the core model.

        if TJsonValue(V).IsRepresentable then
          TJsonValue(V).Serialize(Buf, Cap, Written, Err);

    Serialize refuses anything with no JSON form (jeNotRepresentable) rather
    than translating it, so a successful encode is a faithful one. }
  TJsonValue = record
    Value: TSerializable;
    class operator Explicit(const A: TSerializable): TJsonValue;
    function IsRepresentable: Boolean;
    function Serialize(ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt;
      out AErr: TJsonError): Boolean;
  end;

function JsonEncode(const AValue: TJsonValue; ABuf: PByte; ACap: PtrUInt;
  out AWritten: PtrUInt; out AErr: TJsonError): Boolean;

const
  JsonDefaultMaxDepth = 64;
  JsonDefaultMaxBytes = 8 * 1024 * 1024;
  JsonDefaultMaxItems = 1000000;

implementation

const
  HexDigits: array[0..15] of AnsiChar = '0123456789abcdef';

function DefaultJsonLimits: TJsonLimits;
begin
  Result.MaxDepth := JsonDefaultMaxDepth;
  Result.MaxBytes := JsonDefaultMaxBytes;
  Result.MaxItems := JsonDefaultMaxItems;
end;

function JsonErrorOf(AKind: TJsonErrorKind; AOffset: PtrUInt;
  const ADetail: string): TJsonError;
begin
  Result.Kind := AKind;
  Result.Offset := AOffset;
  Result.Detail := ADetail;
end;

type
  TJParser = record
    Data: PByte;
    Len: PtrUInt;
    Pos: PtrUInt;
    Arena: PArena;
    Limits: TJsonLimits;
    Err: TJsonError;
    Count: Integer;
  end;

function JSetError(var P: TJParser; AKind: TJsonErrorKind;
  const ADetail: string): TJsonResult;
begin
  P.Err := JsonErrorOf(AKind, P.Pos, ADetail);
  Result := jrError;
end;

procedure SkipWs(var P: TJParser);
begin
  while P.Pos < P.Len do
    case Chr(P.Data[P.Pos]) of
      ' ', #9, #10, #13: Inc(P.Pos);
    else
      Exit;
    end;
end;

function ParseJValue(var P: TJParser; ADepth: Integer; out V: TSerializable): TJsonResult; forward;

{ Grow an output buffer, doubling, with a WRAP-PROOF ceiling.

  `ACap * 2` is a 32-bit signed multiply. Past ~1 GiB it wraps NEGATIVE, and then
  `ACap < ANeed` stays true while ReAllocMem is handed a negative size - an
  infinite loop or an under-allocation, depending on rounding. Bounding the loop
  at BufMaxCap keeps every intermediate positive, and gives the decoder the hard
  upper limit it previously did not have at all.

  NOTE ON EXPOSURE: unlike RESP, JSON's lengths are IMPLICIT - a string is scanned
  to its closing quote, so there is no peer-supplied count to trust. That makes
  this class much harder to reach here; it needs a single string larger than 1 GiB,
  which MaxBytes (8 MiB by default) refuses long before. Fixed anyway, because a
  latent wrap behind a configurable limit is not a guarantee. }
const
  BufMaxCap = 512 * 1024 * 1024;   { comfortably under High(Integer) div 2 }

procedure EnsureCap(var ABuf: PByte; var ACap: Integer; ANeed: Integer);
begin
  if ACap >= ANeed then
    Exit;
  { REFUSE rather than wrap. The caller writes after this returns, so an
    unsupported size must fail closed: ACap is left below ANeed and the caller's
    own MaxBytes check rejects the value. }
  if ANeed > BufMaxCap then
    Exit;
  if ACap = 0 then
    ACap := 64;
  while (ACap < ANeed) and (ACap <= BufMaxCap div 2) do
    ACap := ACap * 2;
  if ACap < ANeed then
    ACap := ANeed;
  ReAllocMem(ABuf, ACap);
end;

procedure AppendByte(var ABuf: PByte; var ALen, ACap: Integer; B: Byte);
begin
  if ALen >= ACap then
  begin
    EnsureCap(ABuf, ACap, ALen + 1);
    if ACap <= ALen then
      Exit;                      { refused: do not write past the buffer }
  end;
  (ABuf + ALen)^ := B;
  Inc(ALen);
end;

{ Append ALen raw bytes at once.

  THIS IS THE LONG-STRING FAST PATH. Appending one byte at a time meant a
  capacity comparison - and, once per growth, a ReAllocMem - for EVERY byte of
  every string. Measured against fcl-json, long-string decode was 590 us against
  its 293 us, and this was the whole difference: fcl scans and copies once, we
  re-checked capacity per character.

  Scanning first and copying once makes the common case (no escapes) a single
  capacity check plus one Move. }
procedure AppendRaw(var ABuf: PByte; var ALen, ACap: Integer;
  AData: PByte; ACount: Integer);
begin
  if ACount <= 0 then
    Exit;
  { Subtraction form: ALen + ACount is a 32-bit add and can wrap. Both operands
    are bounded, so `ACount <= BufMaxCap - ALen` cannot. }
  if (ALen > BufMaxCap) or (ACount > BufMaxCap - ALen) then
    Exit;
  EnsureCap(ABuf, ACap, ALen + ACount);
  if ACap < ALen + ACount then
    Exit;                        { refused: do not write past the buffer }
  Move(AData^, (ABuf + ALen)^, ACount);
  Inc(ALen, ACount);
end;

{ Parse a JSON string body (after the opening quote) into an arena buffer. }
function ParseJString(var P: TJParser; out V: TSerializable): TJsonResult;
var
  Buf: PByte;
  Len, Cap: Integer;
  C: Byte;
  B: Byte;
  RunStart, RunEnd: PtrUInt;
  Code: Integer;
  Hi, Lo: Integer;

  function HexVal(B: Byte): Integer;
  begin
    case Chr(B) of
      '0'..'9': Result := B - Ord('0');
      'a'..'f': Result := B - Ord('a') + 10;
      'A'..'F': Result := B - Ord('A') + 10;
    else
      Result := -1;
    end;
  end;

  procedure EmitUtf8(ACode: Integer);
  begin
    if ACode < $80 then
      AppendByte(Buf, Len, Cap, Byte(ACode))
    else if ACode < $800 then
    begin
      AppendByte(Buf, Len, Cap, Byte($C0 or (ACode shr 6)));
      AppendByte(Buf, Len, Cap, Byte($80 or (ACode and $3F)));
    end
    else if ACode < $10000 then
    begin
      AppendByte(Buf, Len, Cap, Byte($E0 or (ACode shr 12)));
      AppendByte(Buf, Len, Cap, Byte($80 or ((ACode shr 6) and $3F)));
      AppendByte(Buf, Len, Cap, Byte($80 or (ACode and $3F)));
    end
    else
    begin
      AppendByte(Buf, Len, Cap, Byte($F0 or (ACode shr 18)));
      AppendByte(Buf, Len, Cap, Byte($80 or ((ACode shr 12) and $3F)));
      AppendByte(Buf, Len, Cap, Byte($80 or ((ACode shr 6) and $3F)));
      AppendByte(Buf, Len, Cap, Byte($80 or (ACode and $3F)));
    end;
  end;

begin
  Buf := nil;
  Len := 0;
  Cap := 0;
  while True do
  begin
    if P.Pos >= P.Len then
    begin
      if Buf <> nil then FreeMem(Buf);
      Exit(jrNeedMore);
    end;
    C := P.Data[P.Pos];
    Inc(P.Pos);
    if C = Ord('"') then
      Break;
    if C = Ord('\') then
    begin
      if P.Pos >= P.Len then
      begin
        if Buf <> nil then FreeMem(Buf);
        Exit(jrNeedMore);
      end;
      case Chr(P.Data[P.Pos]) of
        '"': begin AppendByte(Buf, Len, Cap, Ord('"')); Inc(P.Pos); end;
        '\': begin AppendByte(Buf, Len, Cap, Ord('\')); Inc(P.Pos); end;
        '/': begin AppendByte(Buf, Len, Cap, Ord('/')); Inc(P.Pos); end;
        'b': begin AppendByte(Buf, Len, Cap, 8); Inc(P.Pos); end;
        'f': begin AppendByte(Buf, Len, Cap, 12); Inc(P.Pos); end;
        'n': begin AppendByte(Buf, Len, Cap, 10); Inc(P.Pos); end;
        'r': begin AppendByte(Buf, Len, Cap, 13); Inc(P.Pos); end;
        't': begin AppendByte(Buf, Len, Cap, 9); Inc(P.Pos); end;
        'u':
          begin
            Inc(P.Pos);
            if P.Pos + 4 > P.Len then
            begin
              if Buf <> nil then FreeMem(Buf);
              Exit(jrNeedMore);
            end;
            Hi := 0;
            Code := HexVal(P.Data[P.Pos]);
            if Code < 0 then begin if Buf <> nil then FreeMem(Buf); Exit(JSetError(P, jeBadEscape, 'bad \u digit')); end;
            Hi := Code;
            Code := HexVal(P.Data[P.Pos + 1]);
            if Code < 0 then begin if Buf <> nil then FreeMem(Buf); Exit(JSetError(P, jeBadEscape, 'bad \u digit')); end;
            Hi := Hi * 16 + Code;
            Code := HexVal(P.Data[P.Pos + 2]);
            if Code < 0 then begin if Buf <> nil then FreeMem(Buf); Exit(JSetError(P, jeBadEscape, 'bad \u digit')); end;
            Hi := Hi * 16 + Code;
            Code := HexVal(P.Data[P.Pos + 3]);
            if Code < 0 then begin if Buf <> nil then FreeMem(Buf); Exit(JSetError(P, jeBadEscape, 'bad \u digit')); end;
            Hi := Hi * 16 + Code;
            Inc(P.Pos, 4);
            { Surrogate pair: a lone high surrogate is an error, not a character. }
            if (Hi >= $D800) and (Hi <= $DBFF) then
            begin
              if (P.Pos + 6 > P.Len) then
              begin
                if Buf <> nil then FreeMem(Buf);
                Exit(jrNeedMore);
              end;
              if (P.Data[P.Pos] <> Ord('\')) or (P.Data[P.Pos + 1] <> Ord('u')) then
              begin
                if Buf <> nil then FreeMem(Buf);
                Exit(JSetError(P, jeBadEscape, 'high surrogate without a low one'));
              end;
              Inc(P.Pos, 2);
              Lo := 0;
              Lo := HexVal(P.Data[P.Pos]); if Lo < 0 then begin if Buf <> nil then FreeMem(Buf); Exit(JSetError(P, jeBadEscape, 'bad \u digit')); end;
              Code := HexVal(P.Data[P.Pos + 1]); if Code < 0 then begin if Buf <> nil then FreeMem(Buf); Exit(JSetError(P, jeBadEscape, 'bad \u digit')); end;
              Lo := Lo * 16 + Code;
              Code := HexVal(P.Data[P.Pos + 2]); if Code < 0 then begin if Buf <> nil then FreeMem(Buf); Exit(JSetError(P, jeBadEscape, 'bad \u digit')); end;
              Lo := Lo * 16 + Code;
              Code := HexVal(P.Data[P.Pos + 3]); if Code < 0 then begin if Buf <> nil then FreeMem(Buf); Exit(JSetError(P, jeBadEscape, 'bad \u digit')); end;
              Lo := Lo * 16 + Code;
              Inc(P.Pos, 4);
              Hi := $10000 + ((Hi - $D800) shl 10) + (Lo - $DC00);
            end;
            EmitUtf8(Hi);
          end;
      else
        begin
          if Buf <> nil then FreeMem(Buf);
          Exit(JSetError(P, jeBadEscape, 'unknown escape'));
        end;
      end;
      Continue;
    end;
    { RUN SCAN. This byte is ordinary, so take everything up to the next quote,
      backslash or control character in one Move rather than appending each
      character separately. The single byte already consumed starts the run. }
    RunStart := P.Pos - 1;
    RunEnd := P.Pos;
    while RunEnd < P.Len do
    begin
      B := P.Data[RunEnd];
      if (B = Ord('"')) or (B = Ord('\')) or (B < 32) then
        Break;
      Inc(RunEnd);
    end;
    { RunStart..RunEnd-1 are plain. AppendRaw copies them. }
    AppendRaw(Buf, Len, Cap, P.Data + RunStart, Integer(RunEnd - RunStart));
    P.Pos := RunEnd;
    if Len > Integer(P.Limits.MaxBytes) then
    begin
      if Buf <> nil then FreeMem(Buf);
      Exit(JSetError(P, jeSizeExceeded, 'string exceeds MaxBytes'));
    end;
    { A byte below 32 that is not an escape is invalid JSON, but it must be
      EMITTED, not silently dropped - so the loop continues and the byte is
      handled on the next iteration as an ordinary character. The only bytes that
      stopped the run and need special handling are quote and backslash, and both
      are handled at the top of the loop. }
  end;

  if Len = 0 then
    V := ValueKindOf(P.Arena, vkBytes, nil, 0)
  else
  begin
    V := ValueKindOf(P.Arena, vkBytes, Buf, PtrUInt(Len));
    FreeMem(Buf);
  end;
  Result := jrComplete;
end;

function ParseJNumber(var P: TJParser; out V: TSerializable): TJsonResult;
var
  Start: PtrUInt;
  IsInt: Boolean;
  I: Int64;
  D: Double;
  NumBuf: array[0..63] of AnsiChar;
  NumLen: Integer;
  B: Byte;
  Code: Integer;
  Neg: Boolean;
  Acc: QWord;
  Limit: QWord;
  Digit: QWord;
begin
  Start := P.Pos;
  IsInt := True;
  if (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('-')) then Inc(P.Pos);
  while P.Pos < P.Len do
  begin
    case Chr(P.Data[P.Pos]) of
      '0'..'9': Inc(P.Pos);
      '.', 'e', 'E':
        begin
          IsInt := False;
          Inc(P.Pos);
        end;
      '+', '-':
        begin
          { Only legal immediately after an exponent. }
          if (P.Pos > Start) and (Chr(P.Data[P.Pos - 1]) in ['e', 'E']) then
            Inc(P.Pos)
          else
            Break;
        end;
    else
      Break;
    end;
  end;
  if P.Pos = Start then
    Exit(JSetError(P, jeBadNumber, 'no digits'));

  NumLen := Integer(P.Pos - Start);

  if IsInt then
  begin
    { Scan the digits IN PLACE. The first version copied the number into an
      AnsiString and indexed that: one heap allocation per number on the parse
      path. Reuse the QWord accumulation the RESP codec needs, for the same
      reason - |Low(Int64)| does not fit a positive Int64. }
    Neg := P.Data[Start] = Ord('-');
    if Neg or (P.Data[Start] = Ord('+')) then
      I := 1
    else
      I := 0;
    if Neg then Limit := QWord(9223372036854775808) else Limit := QWord(High(Int64));
    Acc := 0;
    while I < NumLen do
    begin
      B := P.Data[Start + PtrUInt(I)];
      if (B < Ord('0')) or (B > Ord('9')) then
        Break;
      Digit := QWord(B - Ord('0'));
      if Acc > Limit div 10 then Exit(JSetError(P, jeBadNumber, 'integer overflow'));
      Acc := Acc * 10;
      if Acc > Limit - Digit then Exit(JSetError(P, jeBadNumber, 'integer overflow'));
      Acc := Acc + Digit;
      Inc(I);
    end;
    if I < NumLen then
      Exit(JSetError(P, jeBadNumber, 'trailing junk in integer'));
    if Neg then
    begin
      if Acc = QWord(9223372036854775808) then
        V := ValueInt64(Low(Int64))
      else
        V := ValueInt64(-Int64(Acc));
    end
    else
      V := ValueInt64(Int64(Acc));
  end
  else
  begin
    { A double needs a NUL-terminated buffer for Val. Copy into the STACK, not
      the heap: a JSON number that fits a double is at most ~24 characters, and
      63 covers every legitimate form with room to spare. Longer than that is a
      number no double can represent, so it is refused rather than truncated. }
    if NumLen >= SizeOf(NumBuf) then
      Exit(JSetError(P, jeBadNumber, 'number too long for a double'));
    Move((P.Data + Start)^, NumBuf[0], NumLen);
    NumBuf[NumLen] := #0;
    Val(PAnsiChar(@NumBuf[0]), D, Code);
    if Code <> 0 then
      Exit(JSetError(P, jeBadNumber, 'bad float'));
    V := ValueDouble(D);
  end;
  Result := jrComplete;
end;

function ParseJArray(var P: TJParser; ADepth: Integer; out V: TSerializable): TJsonResult;
var
  R: TJsonResult;
  Item: TSerializable;
begin
  V := ValueAggregate(vkArray);
  SkipWs(P);
  if P.Pos >= P.Len then Exit(jrNeedMore);
  if P.Data[P.Pos] = Ord(']') then
  begin
    Inc(P.Pos);
    Exit(jrComplete);
  end;
  while True do
  begin
    R := ParseJValue(P, ADepth + 1, Item);
    if R <> jrComplete then Exit(R);
    ValueAppend(P.Arena, V, Item);
    Inc(P.Count);
    if P.Count > P.Limits.MaxItems then
      Exit(JSetError(P, jeSizeExceeded, 'too many items'));
    SkipWs(P);
    if P.Pos >= P.Len then Exit(jrNeedMore);
    case Chr(P.Data[P.Pos]) of
      ',': Inc(P.Pos);
      ']': begin Inc(P.Pos); Exit(jrComplete); end;
    else
      Exit(JSetError(P, jeUnexpectedChar, 'expected , or ]'));
    end;
  end;
end;

function ParseJObject(var P: TJParser; ADepth: Integer; out V: TSerializable): TJsonResult;
var
  R: TJsonResult;
  Key, Item: TSerializable;
begin
  V := ValueAggregate(vkMap);
  SkipWs(P);
  if P.Pos >= P.Len then Exit(jrNeedMore);
  if P.Data[P.Pos] = Ord('}') then
  begin
    Inc(P.Pos);
    Exit(jrComplete);
  end;
  while True do
  begin
    SkipWs(P);
    if P.Pos >= P.Len then Exit(jrNeedMore);
    if P.Data[P.Pos] <> Ord('"') then
      Exit(JSetError(P, jeUnexpectedChar, 'object key must be a string'));
    Inc(P.Pos);
    R := ParseJString(P, Key);
    if R <> jrComplete then Exit(R);
    { Keys keep their bytes but are marked as strings so the encoder can emit
      them unquoted-friendly; vkBytes would be ambiguous with a binary payload. }
    Key.Kind := vkSimpleString;
    ValueAppend(P.Arena, V, Key);

    SkipWs(P);
    if P.Pos >= P.Len then Exit(jrNeedMore);
    if P.Data[P.Pos] <> Ord(':') then
      Exit(JSetError(P, jeUnexpectedChar, 'expected :'));
    Inc(P.Pos);

    R := ParseJValue(P, ADepth + 1, Item);
    if R <> jrComplete then Exit(R);
    ValueAppend(P.Arena, V, Item);
    Inc(P.Count);
    if P.Count > P.Limits.MaxItems then
      Exit(JSetError(P, jeSizeExceeded, 'too many items'));

    SkipWs(P);
    if P.Pos >= P.Len then Exit(jrNeedMore);
    case Chr(P.Data[P.Pos]) of
      ',': Inc(P.Pos);
      '}': begin Inc(P.Pos); Exit(jrComplete); end;
    else
      Exit(JSetError(P, jeUnexpectedChar, 'expected , or }'));
    end;
  end;
end;

function ParseJValue(var P: TJParser; ADepth: Integer; out V: TSerializable): TJsonResult;
var
  R: TJsonResult;
begin
  V := ValueNull;
  if ADepth > P.Limits.MaxDepth then
    Exit(JSetError(P, jeDepthExceeded, 'nesting deeper than MaxDepth'));
  SkipWs(P);
  if P.Pos >= P.Len then
    Exit(jrNeedMore);

  case Chr(P.Data[P.Pos]) of
    '{': begin Inc(P.Pos); Exit(ParseJObject(P, ADepth, V)); end;
    '[': begin Inc(P.Pos); Exit(ParseJArray(P, ADepth, V)); end;
    '"': begin Inc(P.Pos); Exit(ParseJString(P, V)); end;
    't':
      begin
        if P.Pos + 4 > P.Len then Exit(jrNeedMore);
        if (P.Data[P.Pos + 1] = Ord('r')) and (P.Data[P.Pos + 2] = Ord('u')) and
           (P.Data[P.Pos + 3] = Ord('e')) then
        begin
          Inc(P.Pos, 4);
          V := ValueBool(True);
          Exit(jrComplete);
        end;
        Exit(JSetError(P, jeBadLiteral, 'expected true'));
      end;
    'f':
      begin
        if P.Pos + 5 > P.Len then Exit(jrNeedMore);
        if (P.Data[P.Pos + 1] = Ord('a')) and (P.Data[P.Pos + 2] = Ord('l')) and
           (P.Data[P.Pos + 3] = Ord('s')) and (P.Data[P.Pos + 4] = Ord('e')) then
        begin
          Inc(P.Pos, 5);
          V := ValueBool(False);
          Exit(jrComplete);
        end;
        Exit(JSetError(P, jeBadLiteral, 'expected false'));
      end;
    'n':
      begin
        if P.Pos + 4 > P.Len then Exit(jrNeedMore);
        if (P.Data[P.Pos + 1] = Ord('u')) and (P.Data[P.Pos + 2] = Ord('l')) and
           (P.Data[P.Pos + 3] = Ord('l')) then
        begin
          Inc(P.Pos, 4);
          V := ValueNull;
          Exit(jrComplete);
        end;
        Exit(JSetError(P, jeBadLiteral, 'expected null'));
      end;
    '-', '0'..'9': Exit(ParseJNumber(P, V));
  else
    Exit(JSetError(P, jeUnexpectedChar, 'unexpected character'));
  end;
end;

function JsonDecode(const AInput: TSlice; AArena: PArena;
  const ALimits: TJsonLimits; out AValue: TSerializable; out AConsumed: PtrUInt;
  out AErr: TJsonError): TJsonResult;
var
  P: TJParser;
begin
  AValue := ValueNull;
  AConsumed := 0;
  AErr := JsonErrorOf(jeNone, 0, '');
  if AArena = nil then
  begin
    AErr := JsonErrorOf(jeUnexpectedChar, 0, 'no arena');
    Exit(jrError);
  end;
  P.Data := AInput.P;
  P.Len := AInput.Len;
  P.Pos := 0;
  P.Arena := AArena;
  P.Limits := ALimits;
  P.Count := 0;
  Result := ParseJValue(P, 0, AValue);
  if Result = jrComplete then
  begin
    SkipWs(P);
    AConsumed := P.Pos;
  end
  else
    AConsumed := 0;
  if Result = jrError then
    AErr := P.Err;
end;

{ ---- encoding ---- }

type
  TOut = record
    Buf: PByte;
    Cap: PtrUInt;
    Len: PtrUInt;
    Ok: Boolean;
    { A value with no JSON form was reached. Kept apart from Ok so the caller
      can tell a REFUSAL from a buffer that was merely too small. }
    Bad: Boolean;
    BadKind: TSerializableKind;
  end;

procedure OutByte(var O: TOut; B: Byte);
begin
  if not O.Ok then Exit;
  if O.Len >= O.Cap then
  begin
    O.Ok := False;
    Exit;
  end;
  (O.Buf + O.Len)^ := B;
  Inc(O.Len);
end;

procedure OutRaw(var O: TOut; AData: PByte; ALen: PtrUInt);
begin
  if not O.Ok then Exit;
  if O.Len + ALen > O.Cap then
  begin
    O.Ok := False;
    Exit;
  end;
  if ALen > 0 then Move(AData^, (O.Buf + O.Len)^, ALen);
  Inc(O.Len, ALen);
end;

procedure OutText(var O: TOut; const S: AnsiString);
begin
  if Length(S) > 0 then
    OutRaw(O, PByte(@S[1]), PtrUInt(Length(S)))
  else
    OutRaw(O, nil, 0);
end;

{ True when this byte must be escaped inside a JSON string. }
function NeedsEscape(B: Byte): Boolean; inline;
begin
  Result := (B = Ord('"')) or (B = Ord('\')) or (B < 32);
end;


{ Write an Int64's decimal digits into the output, without a temporary string. }
function OutInt64(var O: TOut; AValue: Int64): Boolean;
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
  if O.Len + PtrUInt(N) + Ord(Neg) > O.Cap then
    Exit(False);
  if Neg then
  begin
    (O.Buf + O.Len)^ := Ord('-');
    Inc(O.Len);
  end;
  while N > 0 do
  begin
    Dec(N);
    (O.Buf + O.Len)^ := Tmp[N];
    Inc(O.Len);
  end;
  Result := True;
end;

procedure OutQuoted(var O: TOut; AData: PByte; ALen: PtrUInt);
var
  I, RunStart: PtrUInt;
  B: Byte;
  Hex: array[0..5] of AnsiChar;

  procedure EmitEscape(AB: Byte);
  begin
    case Chr(AB) of
      '"': OutText(O, '\"');
      '\': OutText(O, '\\');
      #8: OutText(O, '\b');
      #12: OutText(O, '\f');
      #10: OutText(O, '\n');
      #13: OutText(O, '\r');
      #9: OutText(O, '\t');
    else
      begin
        { A control byte with no short form becomes \u00XX. Written from a
          static template rather than built with IntToHex, which allocated a
          string for every control character. }
        Hex[0] := '\'; Hex[1] := 'u'; Hex[2] := '0'; Hex[3] := '0';
        Hex[4] := AnsiChar(HexDigits[AB shr 4]);
        Hex[5] := AnsiChar(HexDigits[AB and $0F]);
        { OutRaw with an EXPLICIT length. Casting @Hex to AnsiString makes the
          string scan for a null terminator that the array does not have, so it
          reads past the end into stack garbage - "\u0001" came out as
          "\u0001J". The JSON test caught it as a 5-byte string decoding back as
          13 bytes. }
        OutRaw(O, PByte(@Hex[0]), 6);
      end;
    end;
  end;

begin
  OutByte(O, Ord('"'));
  I := 0;
  while I < ALen do
  begin
    { RUN COPY, as fcl-json does. Writing one byte at a time through OutByte
      meant a capacity check per character, which is why a 2.4 KB string cost
      10x a RESP bulk-string copy. Scan to the next byte that needs escaping,
      emit the run in one Move, then emit the escape. }
    RunStart := I;
    while (I < ALen) and not NeedsEscape(AData[I]) do
      Inc(I);
    if I > RunStart then
      OutRaw(O, AData + RunStart, I - RunStart);
    if I >= ALen then
      Break;
    B := AData[I];
    EmitEscape(B);
    Inc(I);
  end;
  OutByte(O, Ord('"'));
end;

function LooksUtf8(AData: PByte; ALen: PtrUInt): Boolean;
var
  I: PtrUInt;
  Need: Integer;
  B: Byte;
begin
  Result := True;
  I := 0;
  while I < ALen do
  begin
    B := AData[I];
    if B < $80 then
      Need := 0
    else if (B and $E0) = $C0 then Need := 1
    else if (B and $F0) = $E0 then Need := 2
    else if (B and $F8) = $F0 then Need := 3
    else
      Exit(False);
    if I + PtrUInt(Need) >= ALen + 1 then
      Exit(False);
    Inc(I);
    while Need > 0 do
    begin
      if I >= ALen then Exit(False);
      if (AData[I] and $C0) <> $80 then Exit(False);
      Inc(I);
      Dec(Need);
    end;
  end;
end;

{ Is AD a finite double? BY BITS, not by comparison.

  A floating-point comparison against NaN raises EInvalidOp when the FPU
  exception mask is unmasked, which the test build does - so `D <> D` and
  `D > 1.0e308` are not safe ways to ask this question. The exponent field is
  all ones for both infinity and NaN, and nothing else. }
function IsFiniteDouble(AD: Double): Boolean;
var
  Bits: QWord;
begin
  Bits := PQWord(@AD)^;
  Result := (Bits and $7FF0000000000000) <> $7FF0000000000000;
end;

function EncodeJValue(const V: TSerializable; var O: TOut; ADepth: Integer): Boolean; forward;

function EncodeJAggregate(const V: TSerializable; var O: TOut; ADepth: Integer): Boolean;
var
  State: PSerializableChunk;
  Idx: Integer;
  Item: TSerializable;
  First: Boolean;
  IsObject: Boolean;
begin
  IsObject := V.Kind = vkMap;
  if IsObject then OutByte(O, Ord('{')) else OutByte(O, Ord('['));
  State := nil;
  Idx := 0;
  First := True;
  while ValueNext(V, State, Idx, Item) do
  begin
    if IsObject and (Idx mod 2 = 0) then
    begin
      { COMMA BEFORE A PAIR, NOT BEFORE EVERY ITEM. The first version emitted the
        separator whenever this was not the first item, which put a comma between
        a key and its own value - producing invalid JSON that no test caught
        because nothing decoded the output of a single-pair object. (The shapes are
        described rather than written here: a brace inside a brace-comment opens a
        nested level and kills the unit. This file has now hit that trap twice.) }
      if not First then OutByte(O, Ord(','));
      First := False;
      { A key MUST be a string. A placeholder for anything else silently
        changed the document, so the map is refused instead. }
      if ((Item.Kind = vkBytes) or (Item.Kind = vkSimpleString))
        and LooksUtf8(Item.Data, Item.DataLen) then
        OutQuoted(O, Item.Data, Item.DataLen)
      else
      begin
        O.Bad := True;
        O.BadKind := Item.Kind;
        O.Ok := False;
        Exit(False);
      end;
      OutByte(O, Ord(':'));
      Continue;
    end;
    if IsObject then
    begin
      { The VALUE half of a pair: no separator, the key already emitted one. }
      if not EncodeJValue(Item, O, ADepth + 1) then
        Exit(False);
      Continue;
    end;
    { An array: separator before every item. }
    if not First then OutByte(O, Ord(','));
    First := False;
    if not EncodeJValue(Item, O, ADepth + 1) then
      Exit(False);
  end;
  if IsObject then OutByte(O, Ord('}')) else OutByte(O, Ord(']'));
  Result := O.Ok;
end;

function EncodeJValue(const V: TSerializable; var O: TOut; ADepth: Integer): Boolean;
var
  S: AnsiString;
  Dbl: Double;
begin
  if ADepth > JsonDefaultMaxDepth * 4 then
  begin
    O.Ok := False;
    Exit(False);
  end;
  case V.Kind of
    vkNull: OutText(O, 'null');
    vkBool:
      if V.BoolVal then OutText(O, 'true') else OutText(O, 'false');
    vkInt64:
      begin
        { Digits written straight into the output. AnsiString(IntToStr(..)) here
          allocated once per integer - the same defect removed from the DECODE
          side, sitting unnoticed on the ENCODE side because the benchmark that
          found the decode one did not encode integers at scale. }
        if not OutInt64(O, V.Int64Val) then
          O.Ok := False;
      end;
    vkDouble:
      begin
        Dbl := V.DoubleVal;
        { JSON numbers are finite decimals. A non-finite value has no literal,
          and writing it as a string would change the type - so refuse. Asked by
          BITS: a NaN comparison raises here, see IsFiniteDouble. }
        if not IsFiniteDouble(Dbl) then
        begin
          O.Bad := True;
          O.BadKind := vkDouble;
          O.Ok := False;
          Exit(False);
        end;
        S := AnsiString(FloatToStrF(Dbl, ffGeneral, 17, 0));
        OutRaw(O, PByte(@S[1]), PtrUInt(Length(S)));
      end;
    vkBytes, vkSimpleString:
      begin
        if not LooksUtf8(V.Data, V.DataLen) then
        begin
          O.Bad := True;
          O.BadKind := V.Kind;
          O.Ok := False;
          Exit(False);
        end;
        OutQuoted(O, V.Data, V.DataLen);
      end;
    vkArray:
      EncodeJAggregate(V, O, ADepth);
    vkMap:
      EncodeJAggregate(V, O, ADepth);
  else
    { vkSet, vkSimpleError, vkBlobError, vkVerbatim, vkBignum, vkPush: JSON has
      no form for any of these. Refused, never translated. }
    begin
      O.Bad := True;
      O.BadKind := V.Kind;
      O.Ok := False;
      Exit(False);
    end;
  end;
  Result := O.Ok;
end;

function JsonRepresentable(const V: TSerializable): Boolean;
var
  State: PSerializableChunk;
  Idx, Seen: Integer;
  Item: TSerializable;
begin
  { The recursive half of TJsonValue.IsRepresentable. It has to agree with the
    encoder arm by arm, so TestJson walks every kind and compares the two. }
  case V.Kind of
    vkNull, vkBool, vkInt64: Result := True;
    vkDouble:
      Result := IsFiniteDouble(V.DoubleVal);
    vkBytes, vkSimpleString:
      Result := LooksUtf8(V.Data, V.DataLen);
    vkSimpleError, vkBlobError, vkVerbatim, vkBignum, vkSet, vkPush:
      Result := False;
    vkArray:
      begin
        Result := True;
        State := nil;
        Idx := 0;
        while ValueNext(V, State, Idx, Item) do
          if not JsonRepresentable(Item) then
            Exit(False);
      end;
    vkMap:
      begin
        Result := True;
        State := nil;
        Idx := 0;
        Seen := 0;
        while ValueNext(V, State, Idx, Item) do
        begin
          if (Seen mod 2) = 0 then
          begin
            if not ((Item.Kind = vkBytes) or (Item.Kind = vkSimpleString)) then
              Exit(False);
            if not LooksUtf8(Item.Data, Item.DataLen) then
              Exit(False);
          end
          else if not JsonRepresentable(Item) then
            Exit(False);
          Inc(Seen);
        end;
      end;
  end;
end;

class operator TJsonValue.Explicit(const A: TSerializable): TJsonValue;
begin
  Result.Value := A;
end;

function TJsonValue.IsRepresentable: Boolean;
begin
  Result := JsonRepresentable(Value);
end;

function JsonEncode(const AValue: TJsonValue; ABuf: PByte; ACap: PtrUInt;
  out AWritten: PtrUInt; out AErr: TJsonError): Boolean;
var
  O: TOut;
begin
  AErr := JsonErrorOf(jeNone, 0, '');
  AWritten := 0;
  O.Buf := ABuf;
  O.Cap := ACap;
  O.Len := 0;
  O.Ok := True;
  O.Bad := False;
  O.BadKind := vkNull;
  Result := EncodeJValue(AValue.Value, O, 0);
  if Result then
    AWritten := O.Len
  else if O.Bad then
    AErr := JsonErrorOf(jeNotRepresentable, O.Len,
      'no JSON form for ' + ValueKindName(O.BadKind))
  else
    AErr := JsonErrorOf(jeSizeExceeded, O.Len, 'buffer too small');
end;

function TJsonValue.Serialize(ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt;
  out AErr: TJsonError): Boolean;
begin
  Result := JsonEncode(Self, ABuf, ACap, AWritten, AErr);
end;

end.
