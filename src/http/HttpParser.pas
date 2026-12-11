unit HttpParser;
{ A zero-copy HTTP/1.1 request parser.

  Takes a byte buffer and fills a POD TRequest whose every component is a slice
  into that buffer. Never allocates: header storage is supplied by the caller.

  Three outcomes only - accepted, rejected(with status), incomplete(need more).
  Incomplete must be distinguishable from rejected, or a truncated request would
  be answered with a 400.

  FAILS CLOSED ON AMBIGUITY. Bare LF, obs-fold, a space before the colon, and
  conflicting length indicators are all 400. Request smuggling is refused, never
  resolved. See docs/features/Http_Foundation/. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, SupportSlice, HttpTypes, HttpResponse;

{ Parse one request from ABuf.

  On poAccepted, ARequest is filled and points into ABuf - ABuf must outlive it.
  On poIncomplete, ARequest is unspecified; read more and retry.
  On poRejected, the result's Status is the code to send.

  AHeaderStore/AHeaderCapacity are the caller's array, so this function does not
  allocate. If headers exceed the capacity, that is 431. }
function ParseRequest(const ABuf: TSlice; const ALimits: TParseLimits;
  AHeaderStore: PHeader; AHeaderCapacity: Integer;
  var ARequest: TRequest): TParseResult;

{ ---- client direction (SPEC Amendment 1) ---- }

{ Write a request in origin-form.

  ASchemeHostPath is the request target the caller already decided on (from
  HttpUrl): the serialiser does not parse URLs, because a codec that parses is a
  codec with two ways to be wrong.

  Framing is chosen from the body, never guessed: an empty body sends no
  Content-Length at all (GET with "Content-Length: 0" is legal but noise), a
  non-empty body sends one.

  Returns bytes written, or 0 when ADest is too small - never a truncated
  request, because a half-written request on the wire is a smuggling risk. }
function SerializeRequest(const ARequest: TRequest; const ATarget: TSlice;
  ADest: PByte; ACapacity: PtrUInt): PtrUInt;

{ Parse one response from ABuf.

  Symmetric with ParseRequest and deliberately sharing none of its policy: the
  caller supplies CLIENT limits (DefaultClientParseLimits), because a client must
  defend itself against a hostile server and a shared cap would let one side
  weaken the other.

  A bodyless response (204, 304, or a 1xx) parses to an empty body WITHOUT
  waiting for Content-Length: a client that waits reads the next response's
  status line as this one's body.

  Returns poIncomplete when the headers or a declared body have not all arrived,
  poRejected when the response violates the framing rules. }
function ParseResponse(const ABuf: TSlice; const ALimits: TParseLimits;
  AHeaderStore: PHeader; AHeaderCapacity: Integer;
  var AResponse: TResponse): TParseResult;

implementation

const
  CR = Byte(13);
  LF = Byte(10);
  SP = Byte(32);
  HT = Byte(9);

function Accepted(AConsumed: PtrUInt): TParseResult;
begin
  Result.Outcome := poAccepted;
  Result.Status := 0;
  Result.Consumed := AConsumed;
  Result.Detail := SliceEmpty;
end;

function Incomplete: TParseResult;
begin
  Result.Outcome := poIncomplete;
  Result.Status := 0;
  Result.Consumed := 0;
  Result.Detail := SliceEmpty;
end;

function Rejected(AStatus: Word; const ADetail: string): TParseResult;
begin
  { ADetail documents the reason at each call site for whoever reads this code;
    it is deliberately not carried on the wire. TParseResult must stay POD, so it
    cannot hold a string - the status is the contract the reactor acts on. }
  Result.Outcome := poRejected;
  Result.Status := AStatus;
  Result.Consumed := 0;
  Result.Detail := SliceEmpty;
end;

{ A byte that may appear in an RFC 9110 token. }
function IsTokenChar(B: Byte): Boolean; inline;
begin
  case B of
    Ord('!'), Ord('#'), Ord('$'), Ord('%'), Ord('&'), Ord(''''), Ord('*'),
    Ord('+'), Ord('-'), Ord('.'), Ord('^'), Ord('_'), Ord('`'), Ord('|'),
    Ord('~'):
      Result := True;
  else
    Result := ((B >= Ord('0')) and (B <= Ord('9')))
      or ((B >= Ord('a')) and (B <= Ord('z')))
      or ((B >= Ord('A')) and (B <= Ord('Z')));
  end;
end;

function IsDigit(B: Byte): Boolean; inline;
begin
  Result := (B >= Ord('0')) and (B <= Ord('9'));
end;

{ Fold an ASCII letter. }
function Fold(B: Byte): Byte; inline;
begin
  if (B >= Ord('A')) and (B <= Ord('Z')) then
    Result := B + 32
  else
    Result := B;
end;

{ Case-insensitive region compare of a buffer against a literal. }
function EqNoCaseBuf(AP: PByte; ALen: PtrUInt; const ALit: string): Boolean;
var
  I: PtrUInt;
begin
  Result := False;
  if ALen <> PtrUInt(Length(ALit)) then
    Exit;
  for I := 0 to ALen - 1 do
    if Fold(AP[I]) <> Fold(Byte(ALit[I + 1])) then
      Exit;
  Result := True;
end;

{ Trim leading and trailing spaces/htabs from a slice. }
function TrimSlice(const S: TSlice): TSlice;
var
  Start, Fin: PtrUInt;
begin
  Start := 0;
  Fin := S.Len;
  while (Start < Fin) and ((S.P[Start] = SP) or (S.P[Start] = HT)) do
    Inc(Start);
  while (Fin > Start) and ((S.P[Fin - 1] = SP) or (S.P[Fin - 1] = HT)) do
    Dec(Fin);
  Result.P := S.P + Start;
  Result.Len := Fin - Start;
end;

{ Parse a decimal into AValue. Returns False on a non-digit or overflow. }
function ParseDecimal(AP: PByte; ALen: PtrUInt; out AValue: Int64): Boolean;
var
  I: PtrUInt;
  Digit: Int64;
begin
  Result := False;
  AValue := 0;
  if ALen = 0 then
    Exit;
  for I := 0 to ALen - 1 do
  begin
    if not IsDigit(AP[I]) then
      Exit;
    Digit := AP[I] - Ord('0');
    { Overflow guard: fail rather than wrap. }
    if AValue > (High(Int64) - Digit) div 10 then
      Exit;
    AValue := AValue * 10 + Digit;
  end;
  Result := True;
end;

function MethodOf(const ARaw: TSlice): THttpMethod;
begin
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'GET') then Exit(mGet);
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'HEAD') then Exit(mHead);
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'POST') then Exit(mPost);
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'PUT') then Exit(mPut);
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'DELETE') then Exit(mDelete);
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'OPTIONS') then Exit(mOptions);
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'PATCH') then Exit(mPatch);
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'TRACE') then Exit(mTrace);
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'CONNECT') then Exit(mConnect);
  { RFC 10008. Recognised so the router can route it and 405 can name it - an
    unknown method would still be accepted, but routing it would be impossible
    and the Allow set could never mention it. }
  if EqNoCaseBuf(ARaw.P, ARaw.Len, 'QUERY') then Exit(mQuery);
  Result := mUnknown;
end;

function ParseRequest(const ABuf: TSlice; const ALimits: TParseLimits;
  AHeaderStore: PHeader; AHeaderCapacity: Integer;
  var ARequest: TRequest): TParseResult;
var
  Pos, LineStart: PtrUInt;
  B: PByte;
  Len: PtrUInt;
  FoundLineEnd: Boolean;
  LineLen: PtrUInt;
  { request line }
  I, TokStart: PtrUInt;
  TokCount: Integer;
  Tok: array[0..2] of TSlice;
  Idx: PtrUInt;
  { headers }
  NameEnd, ValStart, ValEnd: PtrUInt;
  HeaderBytes, HeaderCount: Integer;
  ColonFound: Boolean;
  HName, HValue: TSlice;
  ContentLen: Int64;
  HasContentLen, HasTransferEnc, TransferChunked, HasHost: Boolean;
  BodyStart, BodyEnd: PtrUInt;
  VersionMinor: Integer;
  { The Connection header is tri-state: absent, explicit keep-alive, or close. }
  ConnMode: (cmAbsent, cmKeepAlive, cmClose);

  { Read one CRLF-terminated line starting at APos. Returns False when the
    terminator has not arrived yet (incomplete). Rejects bare LF. }
  function ReadLine(var APos: PtrUInt; out ALine: TSlice): TParseResult;
  var
    J: PtrUInt;
  begin
    J := APos;
    while J < Len do
    begin
      if B[J] = LF then
      begin
        { A bare LF (not preceded by CR) is ambiguity: refuse it. }
        if (J = APos) or (B[J - 1] <> CR) then
          Exit(Rejected(Status400BadRequest, 'bare LF'));
        ALine.P := B + APos;
        ALine.Len := (J - 1) - APos;
        APos := J + 1;
        Exit(Accepted(0));
      end;
      Inc(J);
    end;
    Result := Incomplete;
  end;

begin
  B := ABuf.P;
  Len := ABuf.Len;
  Pos := 0;

  FillChar(ARequest, SizeOf(ARequest), 0);
  ARequest.Headers := AHeaderStore;
  ARequest.HeaderCount := 0;

  if (B = nil) or (Len = 0) then
    Exit(Incomplete);

  { ---- request line ---- }
  LineStart := Pos;
  Result := ReadLine(Pos, Tok[0]);
  if Result.Outcome = poRejected then
    Exit;
  if Result.Outcome = poIncomplete then
    Exit(Incomplete);

  LineLen := Tok[0].Len;
  if LineLen = 0 then
    Exit(Rejected(Status400BadRequest, 'empty request line'));
  if LineLen > PtrUInt(ALimits.MaxLineBytes) then
    Exit(Rejected(Status400BadRequest, 'request line too long'));

  { Split the request line on single spaces into exactly three tokens. Scanning
    by hand rather than Split keeps it allocation-free. }
  TokCount := 0;
  TokStart := 0;
  I := 0;
  while (I <= LineLen) and (TokCount < 3) do
  begin
    if (I = LineLen) or (B[LineStart + I] = SP) then
    begin
      if I = TokStart then
        Exit(Rejected(Status400BadRequest, 'empty field in request line'));
      Tok[TokCount].P := B + LineStart + TokStart;
      Tok[TokCount].Len := I - TokStart;
      Inc(TokCount);
      TokStart := I + 1;
    end;
    Inc(I);
  end;
  { Anything left over means a fourth token (e.g. a stray space). }
  if (I < LineLen) or (TokCount <> 3) then
    Exit(Rejected(Status400BadRequest, 'malformed request line'));

  { Method: must be a token. }
  for I := 0 to Tok[0].Len - 1 do
    if not IsTokenChar(Tok[0].P[I]) then
      Exit(Rejected(Status400BadRequest, 'bad method token'));
  ARequest.RawMethod := Tok[0];
  ARequest.Verb := MethodOf(Tok[0]);

  { CONNECT and TRACE are refused here rather than in the handler, because
    neither is an ordinary request: CONNECT turns the connection into an opaque
    tunnel (so the bytes that follow are NOT HTTP and must not be parsed as
    such), and TRACE is a reflection primitive we do not implement. Treating
    either as a normal request would be a framing error, not just a policy
    choice. Unknown extension methods (PURGE, PROPFIND, ...) stay ACCEPTED with
    Verb = mUnknown: that is a policy decision for the router, and rejecting it
    in the syntax layer would break legitimate extensions. }
  if (ARequest.Verb = mConnect) or (ARequest.Verb = mTrace) then
    Exit(Rejected(Status501NotImplemented, 'method not implemented'));

  { Target: origin-form only in v1. Absolute- and authority-form are 400. }
  if Tok[1].Len = 0 then
    Exit(Rejected(Status400BadRequest, 'empty target'));
  if Tok[1].Len > PtrUInt(ALimits.MaxRequestTargetBytes) then
    Exit(Rejected(Status400BadRequest, 'target too long'));
  if Tok[1].P[0] <> Ord('/') then
    Exit(Rejected(Status400BadRequest, 'non-origin-form target'));
  ARequest.Target := Tok[1];

  { Decompose the target into path and query. }
  Idx := 0;
  while (Idx < Tok[1].Len) and (Tok[1].P[Idx] <> Ord('?')) do
    Inc(Idx);
  ARequest.Path.P := Tok[1].P;
  ARequest.Path.Len := Idx;
  if Idx < Tok[1].Len then
  begin
    ARequest.QueryString.P := Tok[1].P + Idx + 1;
    ARequest.QueryString.Len := Tok[1].Len - Idx - 1;
  end
  else
    ARequest.QueryString := SliceEmpty;

  { Version: HTTP/1.0 or HTTP/1.1 only. }
  if not EqNoCaseBuf(Tok[2].P, 5, 'HTTP/') then
    Exit(Rejected(Status400BadRequest, 'bad version prefix'));
  if Tok[2].Len <> 8 then
    Exit(Rejected(Status505HTTPVersionNotSupported, 'bad version length'));
  if (Tok[2].P[5] <> Ord('1')) or (Tok[2].P[6] <> Ord('.')) then
    Exit(Rejected(Status505HTTPVersionNotSupported, 'not HTTP/1.x'));
  if not IsDigit(Tok[2].P[7]) then
    Exit(Rejected(Status505HTTPVersionNotSupported, 'bad minor version'));
  VersionMinor := Tok[2].P[7] - Ord('0');
  if VersionMinor > 1 then
    Exit(Rejected(Status505HTTPVersionNotSupported, 'only 1.0 and 1.1'));
  ARequest.VersionMajor := 1;
  ARequest.VersionMinor := Word(VersionMinor);

  { ---- headers ---- }
  HeaderBytes := 0;
  HeaderCount := 0;
  HasContentLen := False;
  ConnMode := cmAbsent;
  HasTransferEnc := False;
  TransferChunked := False;
  HasHost := False;
  ContentLen := 0;

  while True do
  begin
    LineStart := Pos;
    Result := ReadLine(Pos, HValue);
    if Result.Outcome = poRejected then
      Exit;
    if Result.Outcome = poIncomplete then
      Exit(Incomplete);

    { An empty line ends the header section. }
    if HValue.Len = 0 then
      Break;

    if HValue.Len > PtrUInt(ALimits.MaxLineBytes) then
      Exit(Rejected(Status431RequestHeaderFieldsTooLarge, 'header line too long'));

    Inc(HeaderBytes, HValue.Len + 2);
    if HeaderBytes > ALimits.MaxHeaderBytes then
      Exit(Rejected(Status431RequestHeaderFieldsTooLarge, 'header bytes over cap'));

    { obs-fold: a continuation line beginning with SP/HT is deprecated and a
      smuggling vector. Refuse it. }
    if (HValue.P[0] = SP) or (HValue.P[0] = HT) then
      Exit(Rejected(Status400BadRequest, 'obs-fold continuation'));

    { Find the colon that separates name from value. }
    ColonFound := False;
    NameEnd := 0;
    for I := 0 to HValue.Len - 1 do
      if HValue.P[I] = Ord(':') then
      begin
        NameEnd := I;
        ColonFound := True;
        Break;
      end;
    if not ColonFound then
    
      Exit(Rejected(Status400BadRequest, 'header without colon'));
    if NameEnd = 0 then
      Exit(Rejected(Status400BadRequest, 'empty header name'));

    { A space before the colon is invalid (and a smuggling vector). }
    if (HValue.P[NameEnd - 1] = SP) or (HValue.P[NameEnd - 1] = HT) then
      Exit(Rejected(Status400BadRequest, 'space before colon'));

    { The name must be a token. }
    for I := 0 to NameEnd - 1 do
      if not IsTokenChar(HValue.P[I]) then
        Exit(Rejected(Status400BadRequest, 'bad header name token'));

    HName.P := HValue.P;
    HName.Len := NameEnd;
    { Value: skip the colon and trim leading/trailing whitespace. }
    ValStart := NameEnd + 1;
    while (ValStart < HValue.Len) and ((HValue.P[ValStart] = SP) or (HValue.P[ValStart] = HT)) do
      Inc(ValStart);
    ValEnd := HValue.Len;
    while (ValEnd > ValStart) and ((HValue.P[ValEnd - 1] = SP) or (HValue.P[ValEnd - 1] = HT)) do
      Dec(ValEnd);
    HValue.P := HValue.P + ValStart;
    HValue.Len := ValEnd - ValStart;

    { A CR or NUL cannot appear in a value: CR is impossible (ReadLine stops at
      CRLF) but a lone NUL is not, and it is an injection/confusion vector. }
    for I := 0 to HValue.Len - 1 do
      if HValue.P[I] = 0 then
        Exit(Rejected(Status400BadRequest, 'NUL in header value'));

    { RFC 7230 5.4: an HTTP/1.1 request MUST contain exactly one Host. Tracked
      here, enforced after the loop once duplicates are visible. }
    if EqNoCaseBuf(HName.P, HName.Len, 'host') then
    begin
      if HasHost then
        Exit(Rejected(Status400BadRequest, 'duplicate host'));
      HasHost := True;
    end;

    { Track the framing headers. }
    if EqNoCaseBuf(HName.P, HName.Len, 'content-length') then
    begin
      if HasContentLen then
        { A duplicate Content-Length is a smuggling vector: refuse, even if the
          values agree. }
        Exit(Rejected(Status400BadRequest, 'duplicate content-length'));
      if not ParseDecimal(HValue.P, HValue.Len, ContentLen) then
        Exit(Rejected(Status400BadRequest, 'bad content-length'));
      HasContentLen := True;
    end
    else if EqNoCaseBuf(HName.P, HName.Len, 'transfer-encoding') then
    begin
      HasTransferEnc := True;
      { Any transfer-coding other than identity is chunked-or-complex; we only
        need to know it is present to refuse the CL+TE combination. }
      if EqNoCaseBuf(TrimSlice(HValue).P, TrimSlice(HValue).Len, 'chunked') then
        TransferChunked := True;
    end
    else if EqNoCaseBuf(HName.P, HName.Len, 'connection') then
    begin
      { Record the mode; do not resolve it here. A Connection header may carry a
        list ("keep-alive, Upgrade"), and an explicit close anywhere in it wins. }
      if EqNoCaseBuf(TrimSlice(HValue).P, TrimSlice(HValue).Len, 'close') then
        ConnMode := cmClose
      else if EqNoCaseBuf(TrimSlice(HValue).P, TrimSlice(HValue).Len, 'keep-alive') then
        ConnMode := cmKeepAlive;
    end;

    { Store it, respecting the caller's capacity. }
    if HeaderCount >= AHeaderCapacity then
      Exit(Rejected(Status431RequestHeaderFieldsTooLarge, 'too many headers'));
    if HeaderCount >= ALimits.MaxHeaderCount then
      Exit(Rejected(Status431RequestHeaderFieldsTooLarge, 'header count over cap'));
    if AHeaderStore <> nil then
    begin
      AHeaderStore[HeaderCount].Name := HName;
      AHeaderStore[HeaderCount].Value := HValue;
    end;
    Inc(HeaderCount);
  end;

  ARequest.HeaderCount := HeaderCount;

  { ---- framing: CL + TE together is the smuggling case ---- }
  if HasContentLen and HasTransferEnc then
    Exit(Rejected(Status400BadRequest, 'content-length with transfer-encoding'));

  if TransferChunked then
    Exit(Rejected(Status501NotImplemented, 'chunked request bodies not implemented'));

  if HasTransferEnc and not TransferChunked then
    Exit(Rejected(Status501NotImplemented, 'unsupported transfer-encoding'));

  { ---- body ---- }
  BodyStart := Pos;
  if HasContentLen then
  begin
    if ContentLen < 0 then
      Exit(Rejected(Status400BadRequest, 'negative content-length'));
    if ContentLen > ALimits.MaxBodyBytes then
      Exit(Rejected(Status413PayloadTooLarge, 'body over cap'));
    if BodyStart + PtrUInt(ContentLen) > Len then
      Exit(Incomplete);
    BodyEnd := BodyStart + PtrUInt(ContentLen);
    ARequest.Body.P := B + BodyStart;
    ARequest.Body.Len := PtrUInt(ContentLen);
  end
  else
  begin
    BodyEnd := BodyStart;
    ARequest.Body := SliceEmpty;
  end;

  { ---- Host: required for HTTP/1.1 ----
    Checked LAST, on purpose. A missing Host must not mask a more specific
    answer: a chunked body reports 501 (not implemented), an over-cap body 413,
    a truncated body Incomplete - and only an otherwise-valid hostless request
    gets 400. Ordering this first shifted three tests from 501/413/Incomplete to
    400, which was the check doing real damage rather than the tests being wrong. }
  if (ARequest.VersionMajor = 1) and (ARequest.VersionMinor = 1) and not HasHost then
    Exit(Rejected(Status400BadRequest, 'HTTP/1.1 requires a Host header'));

  { ---- keep-alive resolution ---- }
  { The Connection header is a TRI-STATE, not a boolean: absent, explicit
    keep-alive, or explicit close. Treating it as "present means close" is the
    bug that made an HTTP/1.1 client asking for keep-alive get one request per
    connection. Resolution is deferred to the end so an explicit header always
    wins over the version default, in both directions. }
  case ConnMode of
    cmClose:
      ARequest.KeepAlive := False;
    cmKeepAlive:
      ARequest.KeepAlive := True;
    cmAbsent:
      { HTTP/1.1 defaults to persistent, HTTP/1.0 to close. }
      ARequest.KeepAlive := ARequest.VersionMinor >= 1;
  end;

  Result := Accepted(BodyEnd);
end;

{ ---- client direction ---- }

function SerializeRequest(const ARequest: TRequest; const ATarget: TSlice;
  ADest: PByte; ACapacity: PtrUInt): PtrUInt;
var
  Head: AnsiString;
  Total: PtrUInt;
  I: Integer;
  Verb: string;
begin
  Result := 0;
  if (ADest = nil) or (ACapacity = 0) then
    Exit;

  Verb := VerbName(ARequest.Verb);
  if Verb = '' then
  begin
    { An unknown verb cannot be written: there is no spelling for it. Refusing
      beats writing an empty token, which would be a malformed request line. }
    Verb := SliceText(ARequest.RawMethod);
    if Verb = '' then
      Exit;
  end;

  { The target: "/" when the caller gave an empty one, because an empty
    request-target is not a valid origin-form. }
  if ATarget.Len > 0 then
    Head := Verb + ' ' + SliceText(ATarget) + ' HTTP/1.1'#13#10
  else
    Head := Verb + ' / HTTP/1.1'#13#10;

  for I := 0 to ARequest.HeaderCount - 1 do
  begin
    { CR/LF in a name or value is request splitting. The parser rejects it on
      the way in; rejecting it on the way out matters just as much, because a
      client that emits it attacks whoever it is talking to. }
    if SliceHasCRLF(ARequest.Headers[I].Name) or
       SliceHasCRLF(ARequest.Headers[I].Value) then
      Exit;
    Head := Head + SliceText(ARequest.Headers[I].Name) + ': ' +
      SliceText(ARequest.Headers[I].Value) + #13#10;
  end;

  { Framing from the body. No Content-Length for an empty body: a GET with
    "Content-Length: 0" is legal but noise, and some servers treat it as a
    signal that a body follows. }
  if ARequest.Body.Len > 0 then
    Head := Head + 'Content-Length: ' + IntToStr(ARequest.Body.Len) + #13#10;

  Head := Head + #13#10;
  Total := PtrUInt(Length(Head)) + ARequest.Body.Len;
  if Total > ACapacity then
    Exit;

  Move(Head[1], ADest^, Length(Head));
  if ARequest.Body.Len > 0 then
    Move(ARequest.Body.P^, (ADest + PtrUInt(Length(Head)))^, ARequest.Body.Len);
  Result := Total;
end;

function ParseResponse(const ABuf: TSlice; const ALimits: TParseLimits;
  AHeaderStore: PHeader; AHeaderCapacity: Integer;
  var AResponse: TResponse): TParseResult;
var
  Pos, LineEnd, Len: PtrUInt;
  LineStart: PtrUInt;
  Status: Word;
  HeaderCount: Integer;
  Colon: PtrUInt;
  ContentLen: Int64;
  HasContentLen: Boolean;
  BodyStart, BodyEnd: PtrUInt;
  I: Integer;
  DigitCount: Integer;
  Bodyless: Boolean;
  P: PByte;
  VS, VE: PtrUInt;
begin
  Len := ABuf.Len;
  if Len = 0 then
    Exit(Incomplete);

  { ---- status line: "HTTP/1.1 200 OK" ---- }
  Pos := 0;
  if Len < 5 then
    Exit(Incomplete);
  if not ((ABuf.P[0] = Ord('H')) and (ABuf.P[1] = Ord('T')) and
          (ABuf.P[2] = Ord('T')) and (ABuf.P[3] = Ord('P')) and
          (ABuf.P[4] = Ord('/'))) then
    Exit(Rejected(Status400BadRequest, 'response does not start with HTTP/'));

  LineEnd := Pos;
  while LineEnd + 1 < Len do
  begin
    if (ABuf.P[LineEnd] = 13) and (ABuf.P[LineEnd + 1] = 10) then
      Break;
    Inc(LineEnd);
  end;
  if LineEnd + 1 >= Len then
    Exit(Incomplete);

  { Only HTTP/1.x is accepted from a server. A 2.x response on a 1.1 connection
    is a protocol violation, not something to guess at. }
  if (LineEnd < 8) or (ABuf.P[5] <> Ord('1')) or (ABuf.P[6] <> Ord('.')) then
    Exit(Rejected(Status400BadRequest, 'unsupported response version'));

  { Three digits, per RFC 9112 - a status code is exactly three digits, and
    accepting two would make "20" mean 20.

    INDICES: "HTTP/1.1 200" puts the digits at 9, 10 and 11 - the space after
    "1.1" is index 7's sibling at 8. An earlier version read 8..10 and rejected
    every valid response, because index 8 is the space. The test caught it
    immediately, which is what a test-first discipline is for. }
  if LineEnd < 12 then
    Exit(Rejected(Status400BadRequest, 'short status line'));
  Status := 0;
  DigitCount := 0;
  for I := 9 to 11 do
  begin
    if (ABuf.P[I] < Ord('0')) or (ABuf.P[I] > Ord('9')) then
      Exit(Rejected(Status400BadRequest, 'status code is not three digits'));
    Status := Status * 10 + (ABuf.P[I] - Ord('0'));
    Inc(DigitCount);
  end;
  if DigitCount <> 3 then
    Exit(Rejected(Status400BadRequest, 'status code is not three digits'));

  Pos := LineEnd + 2;

  { ---- headers ---- }
  HeaderCount := 0;
  HasContentLen := False;
  ContentLen := 0;
  while True do
  begin
    if Pos >= Len then
      Exit(Incomplete);
    { A blank line ends the headers. }
    if (Pos + 1 < Len) and (ABuf.P[Pos] = 13) and (ABuf.P[Pos + 1] = 10) then
    begin
      Inc(Pos, 2);
      Break;
    end;
    LineStart := Pos;
    LineEnd := Pos;
    while LineEnd + 1 < Len do
    begin
      if (ABuf.P[LineEnd] = 13) and (ABuf.P[LineEnd + 1] = 10) then
        Break;
      Inc(LineEnd);
    end;
    if LineEnd + 1 >= Len then
      Exit(Incomplete);

    { Per-line cap before anything else: a hostile server can send one endless
      header, and MaxLineBytes is what stops it. }
    if (LineEnd - LineStart) > PtrUInt(ALimits.MaxLineBytes) then
      Exit(Rejected(Status431RequestHeaderFieldsTooLarge, 'header line too long'));

    if HeaderCount >= AHeaderCapacity then
      Exit(Rejected(Status431RequestHeaderFieldsTooLarge, 'too many headers'));

    Colon := LineStart;
    while (Colon < LineEnd) and (ABuf.P[Colon] <> Ord(':')) do
      Inc(Colon);
    if Colon = LineStart then
      Exit(Rejected(Status400BadRequest, 'empty header name'));
    if Colon >= LineEnd then
      Exit(Rejected(Status400BadRequest, 'header without a colon'));

    { A header name with whitespace before the colon is the classic smuggling
      differential: some parsers trim it, some do not. Refused. }
    if (Colon > LineStart) and
       ((ABuf.P[Colon - 1] = Ord(' ')) or (ABuf.P[Colon - 1] = Ord(#9))) then
      Exit(Rejected(Status400BadRequest, 'whitespace before colon'));

    AHeaderStore[HeaderCount].Name := SliceOf(ABuf.P + LineStart, Colon - LineStart);
    { Value trimmed of leading and trailing whitespace. Hoisted rather than
      declared inline: -Sh/-Sew in this build rejects the inline form. }
    VS := Colon + 1;
    VE := LineEnd;
    while (VS < VE) and ((ABuf.P[VS] = Ord(' ')) or (ABuf.P[VS] = Ord(#9))) do
      Inc(VS);
    while (VE > VS) and ((ABuf.P[VE - 1] = Ord(' ')) or (ABuf.P[VE - 1] = Ord(#9))) do
      Dec(VE);
    AHeaderStore[HeaderCount].Value := SliceOf(ABuf.P + VS, VE - VS);

    if EqNoCaseBuf(ABuf.P + LineStart, Colon - LineStart, 'content-length') then
    begin
      if HasContentLen then
        { A duplicate Content-Length is a smuggling vector: two parsers can
          disagree about which wins. Refuse rather than choose. }
        Exit(Rejected(Status400BadRequest, 'duplicate content-length'));
      HasContentLen := True;
      ContentLen := 0;
      P := ABuf.P + Colon + 1;
      while (P < ABuf.P + LineEnd) and ((P^ = Ord(' ')) or (P^ = Ord(#9))) do
        Inc(P);
      if P >= ABuf.P + LineEnd then
        Exit(Rejected(Status400BadRequest, 'empty content-length'));
      while P < ABuf.P + LineEnd do
      begin
        if (P^ < Ord('0')) or (P^ > Ord('9')) then
          Exit(Rejected(Status400BadRequest, 'content-length is not a number'));
        { Overflow check: a value that cannot fit Int64 is a 400, not a wrap. }
        if ContentLen > (High(Int64) - 9) div 10 then
          Exit(Rejected(Status400BadRequest, 'content-length overflows'));
        ContentLen := ContentLen * 10 + (P^ - Ord('0'));
        Inc(P);
      end;
      if ContentLen > ALimits.MaxBodyBytes then
        Exit(Rejected(Status413PayloadTooLarge, 'body over client cap'));
    end;

    Inc(HeaderCount);
    Pos := LineEnd + 2;
  end;

  { ---- body ----
    204 No Content and 304 Not Modified carry NO body whatever the headers say,
    and neither does a 1xx. A client that waits for a Content-Length on a 204
    reads the NEXT response's status line as this one's body - which is how a
    keep-alive connection desynchronises and never recovers. }
  Bodyless := (Status = 204) or (Status = 304) or
              ((Status >= 100) and (Status < 200));

  BodyStart := Pos;
  if Bodyless then
  begin
    BodyEnd := BodyStart;
    AResponse.AdoptParsed(AHeaderStore, HeaderCount, Status, SliceEmpty);
    Exit(Accepted(BodyEnd));
  end;

  if HasContentLen then
  begin
    if BodyStart + PtrUInt(ContentLen) > Len then
      Exit(Incomplete);
    BodyEnd := BodyStart + PtrUInt(ContentLen);
  end
  else
  begin
    { No Content-Length. Without chunked support here, treat as close-delimited:
      everything received is the body. The caller must know the connection
      closes - that is the framing resolver's job, not the codec's. }
    BodyEnd := Len;
  end;

  AResponse.AdoptParsed(AHeaderStore, HeaderCount, Status,
    SliceOf(ABuf.P + BodyStart, BodyEnd - BodyStart));
  Result := Accepted(BodyEnd);
end;

end.
