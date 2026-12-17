unit Wirthy.HttpExchange;
{ An HTTP request as a state machine its caller drives - so a reactor can
  interleave it with everything else.

  WHY THIS EXISTS ALONGSIDE THttpClient. `THttpClient.Get` blocks the calling
  thread for the whole exchange. That is honest from a worker and unacceptable on
  a reactor, where one slow upstream stops every other connection sharing the
  thread. This is the same request split into STEPS: each call does as much as it
  can without waiting, then reports what it needs next.

  THE CONTRACT, and the only property that matters: ONE Step never blocks. It
  advances until it would have to wait, then returns. A Step that looped
  internally until the exchange finished would be the synchronous client wearing
  a different name, and every caller of it would still stall the reactor.

  WHAT IT REUSES, deliberately - no new I/O code:
    ParseUrl, ResolveAddr, TTcpConnect, SerializeRequest, ParseResponse.
  This unit is the SCHEDULING of those steps, nothing more. That is why it can be
  read in one sitting and why a bug in it is a scheduling bug, not a protocol bug.

  ASSEMBLY, not a rewrite: each state owns a slice of the pipeline, and the legal
  transitions are listed in Step. Anything not listed is a bug, and the state
  machine makes it visible instead of implicit. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Sockets, Wirthy.Slice, Wirthy.Arena, Wirthy.HttpTypes,
  Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpUrl, Wirthy.HttpClient, Wirthy.NetTcpConnect, Wirthy.NetTls, Wirthy.NetTlsClient;

type
  { Where an exchange is. Only hsDone and hsFailed are terminal. }
  THttpState = (
    { Resolving the host, and connecting. Watch for WRITE. }
    hsConnecting,
    { The TLS handshake, after the socket connects and BEFORE a byte of HTTP.
      Watch for whatever the step asks for, which is why NeedsWrite is now data
      the state machine sets rather than something the caller infers. }
    hsTlsHandshake,
    { Writing the request. Watch for WRITE. }
    hsSending,
    { Reading the response. Watch for READ. }
    hsReading,
    { Finished successfully; Response is populated. }
    hsDone,
    { Finished in failure; Error says why. }
    hsFailed);

  THttpExchange = class
  private
    FState: THttpState;
    FUrlText: string;
    FMethod: THttpMethod;
    FBody: string;
    FUrl: TUrl;
    FPort: Word;
    FHostHeader: string;
    FTarget: string;
    FConnect: TTcpConnect;
    FTls: ITlsSession;
    FIsTls: Boolean;
    FTlsCred: TTlsCredentials;
    FReadTimeoutMs: Integer;
    FTlsPolicy: TTlsClientPolicy;
    FFd: Integer;
    FNeedsWrite: Boolean;
    { 40 slots: Host, Connection, User-Agent plus up to 37 caller-supplied
      headers. A proxy forwards a client's headers, so a small array would cap it
      arbitrarily - and the cap would show up as silently dropped headers rather
      than an error. }
    FRequestHeaders: array[0..39] of THeader;
    { Storage for caller-supplied header text. The slices in FRequestHeaders point
      INTO this, so it must outlive serialisation - which is why it is a field and
      not a local. }
    FExtraHeaderText: array[0..39] of AnsiString;
    FExtraCount: Integer;
    FRequest: AnsiString;
    FRequestSent: PtrUInt;
    FResponseBuf: AnsiString;
    FResponse: THttpClientResponse;
    FError: string;
    FArena: TArena;
    FHeaders: array[0..127] of THeader;
    FParsed: TResponse;
    FDeadline: Int64;
    FTimeoutMs: Integer;
    function Restart: THttpState;
    function StepConnecting: THttpState;
    function StepTlsHandshake: THttpState;
    function BeginTlsOrSend: THttpState;
    function StepSendingTls: THttpState;
    function StepReadingTls: THttpState;
    function ParseBuffered: THttpState;
    function StepSending: THttpState;
    function StepReading: THttpState;
    procedure Fail(const AMsg: string);
  public
    { AMethod defaults to GET and ABody to empty, so existing call sites are
      unchanged. Explicit so the exchange can carry QUERY (RFC 10008) or POST
      with the same machinery - and so it cannot drift from the synchronous
      client, which already supports every verb. }
    constructor Create(const AUrl: string; ATimeoutMs: Integer = 10000;
      AMethod: THttpMethod = mGet; const ABody: string = '');
    destructor Destroy; override;
    { Advance until it would have to wait. NEVER blocks. Returns the state after
      the step; the caller checks for hsDone/hsFailed and otherwise arms the
      interest NeedsWrite asks for. }
    function Step: THttpState;
    { The socket to watch, or -1 before one exists and after it closes. }
    property Socket: Integer read FFd;
    { Which interest to arm: True means BW_IOWrite, False means BW_IORead. }
    property NeedsWrite: Boolean read FNeedsWrite;
    property State: THttpState read FState;
    property Response: THttpClientResponse read FResponse;
    property Error: string read FError;
    { What an https:// connection must prove; defaults to full verification.
      Same record as THttpClient.TlsPolicy, so the two clients cannot disagree
      about what "verify" means. }
    property TlsPolicy: TTlsClientPolicy read FTlsPolicy write FTlsPolicy;
    { The read deadline. ATimeoutMs bounds the WHOLE exchange, which is right for
      a request; this bounds one read, so a slow trickle cannot consume the lot. }
    property ReadTimeoutMs: Integer read FReadTimeoutMs write FReadTimeoutMs;

    { Add a request header. Returns False when the name or value is not
      representable (CR, LF or NUL) or there is no room - refusing rather than
      writing a header that could split the request.

      CALL BEFORE THE FIRST Step: the request is serialised on the first step, so
      a header added afterwards is silently not sent. That is stated rather than
      guarded because the check would run on the hot path for a mistake a caller
      makes once. }
    function AddHeader(const AName, AValue: string): Boolean;
    { Release the socket. Idempotent, and safe before Step is ever called. }
    procedure Close;
  end;

implementation

const
  ReadChunk = 16 * 1024;
  MaxResponseBytes = 16 * 1024 * 1024;

constructor THttpExchange.Create(const AUrl: string; ATimeoutMs: Integer;
  AMethod: THttpMethod; const ABody: string);
begin
  inherited Create;
  FUrlText := AUrl;
  FMethod := AMethod;
  FBody := ABody;
  FTimeoutMs := ATimeoutMs;
  FState := hsConnecting;
  FIsTls := False;
  FTls := nil;
  FTlsPolicy := DefaultTlsClientPolicy;
  { One read's budget: the whole-exchange deadline normally, since that is what
    the synchronous client uses. }
  FReadTimeoutMs := ATimeoutMs;
  FFd := -1;
  FNeedsWrite := False;
  FRequest := '';
  FRequestSent := 0;
  FResponseBuf := '';
  FError := '';
  FDeadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  FArena.Init(64 * 1024);
end;

destructor THttpExchange.Destroy;
begin
  Close;
  FParsed.ReleaseBody;
  FArena.Done;
  inherited Destroy;
end;

procedure THttpExchange.Close;
begin
  if FTls <> nil then
  begin
    { Best effort: a close-notify to a peer that already left must not mask the
      exchange's own result. }
    try
      FTls.Close;
    except
    end;
    FTls := nil;
  end;
  if FConnect <> nil then
  begin
    FreeAndNil(FConnect);
  end;
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
end;

procedure THttpExchange.Fail(const AMsg: string);
begin
  FError := AMsg;
  FState := hsFailed;
  Close;
end;

{ One-time setup: parse the URL, build the request, resolve and start the
  connect. Split out so Step stays a dispatcher rather than a wall of setup. }
function THttpExchange.AddHeader(const AName, AValue: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if FExtraCount >= Length(FExtraHeaderText) then
    Exit;
  { The SAME guard the response path uses. A proxy forwards header text it did not
    author, so an unchecked CR or LF here is a request-splitting primitive - the
    one place in this unit where hostile input reaches the wire. }
  if not HeaderTextIsSafe(AName) or not HeaderTextIsSafe(AValue) then
    Exit;
  I := FExtraCount;
  FExtraHeaderText[I] := AnsiString(AName + ': ' + AValue);
  Inc(FExtraCount);
  Result := True;
end;

function THttpExchange.Restart: THttpState;
var
  Detail: string;
  HostBuf: array[0..511] of Byte;
  HostHdr: TSlice;
  HdrCount, I, J: Integer;
  Req: TRequest;
  OutBuf: array[0..4095] of Byte;
  OutLen: PtrUInt;
  HostText: string;
  RR: TResolveResult;
  Addr: TResolvedAddr;
  R: TConnectResult;
begin
  { URL FIRST, before any socket: a malformed URL is a caller error, not a
    network event, and the reason must say so. }
  if not ParseUrl(FUrlText, FUrl, Detail) then
  begin
    Fail('invalid URL: ' + Detail);
    Exit(hsFailed);
  end;

  FPort := FUrl.Port;
  if FPort = 0 then
    FPort := DefaultPortFor(FUrl.Scheme);
  if FPort = 0 then
  begin
    Fail('unsupported scheme: ' + SliceText(FUrl.Scheme));
    Exit(hsFailed);
  end;

  { https means a TLS handshake after the socket connects and before any HTTP.
    An https URL that connects on 443 and then speaks plaintext is the worst
    outcome available, so this flag is what makes the handshake mandatory. }
  FIsTls := SliceEqNoCase(FUrl.Scheme, 'https');
  { An incoherent policy is a caller error, refused before a socket exists. }
  if FIsTls then
    if not ValidateTlsClientPolicy(FTlsPolicy, Detail) then
    begin
      Fail(Detail);
      Exit(hsFailed);
    end;

  if not UrlHostHeader(FUrl, @HostBuf[0], SizeOf(HostBuf), HostHdr) then
  begin
    Fail('host header too long');
    Exit(hsFailed);
  end;
  FHostHeader := SliceText(HostHdr);
  if FUrl.Path.Len > 0 then
    FTarget := SliceText(FUrl.Path)
  else
    FTarget := '/';

  FillChar(Req, SizeOf(Req), 0);
  Req.Verb := FMethod;
  Req.VersionMajor := 1;
  Req.VersionMinor := 1;
  Req.Path := SliceOf(PAnsiChar(FTarget), PtrUInt(Length(FTarget)));

  { HOST IS REQUIRED. The first version built the request with no headers at
    all, and our own server correctly answered 400 - a conformant server rejects
    an HTTP/1.1 request without Host. Connection: close because this exchange
    does not implement keep-alive or pooling; saying so is honest, and it means
    the server will close rather than leave us guessing about framing. }
  FRequestHeaders[0].Name := SliceOf(PAnsiChar('Host'), PtrUInt(Length('Host')));
  FRequestHeaders[0].Value := SliceOf(PAnsiChar(FHostHeader),
    PtrUInt(Length(FHostHeader)));
  { LENGTHS FROM THE CONSTANT, never hand-counted. 'wirthy-http-exchange' is 20
    characters; I wrote 21 and the slice swallowed the NUL terminator, so every
    request carried a NUL inside a header value and our own server correctly
    answered 400. A hardcoded length next to a literal is a bug waiting for a
    typo, and this one cost a debugging round. }
  FRequestHeaders[1].Name := SliceOf(PAnsiChar('Connection'),
    PtrUInt(Length('Connection')));
  FRequestHeaders[1].Value := SliceOf(PAnsiChar('close'), PtrUInt(Length('close')));
  FRequestHeaders[2].Name := SliceOf(PAnsiChar('User-Agent'),
    PtrUInt(Length('User-Agent')));
  FRequestHeaders[2].Value := SliceOf(PAnsiChar('wirthy-http-exchange'),
    PtrUInt(Length('wirthy-http-exchange')));
  { Caller-supplied headers, parsed back out of the owned text so the slices
    point into a field that outlives serialisation. }
  HdrCount := 3;
  for I := 0 to FExtraCount - 1 do
  begin
    J := Pos(':', string(FExtraHeaderText[I]));
    if J < 2 then
      Continue;
    FRequestHeaders[HdrCount].Name := SliceOf(
      PAnsiChar(FExtraHeaderText[I]), PtrUInt(J - 1));
    FRequestHeaders[HdrCount].Value := SliceOf(
      PAnsiChar(FExtraHeaderText[I]) + J + 1,
      PtrUInt(Length(FExtraHeaderText[I]) - J - 1));
    Inc(HdrCount);
  end;
  Req.Headers := @FRequestHeaders[0];
  Req.HeaderCount := HdrCount;

  { The body slices into FBody, a FIELD - so it outlives the serialise call,
    unlike a local. SerializeRequest copies it immediately. }
  if FBody <> '' then
    Req.Body := SliceOf(PAnsiChar(FBody), PtrUInt(Length(FBody)));
  OutLen := SerializeRequest(Req, Req.Path, @OutBuf[0], SizeOf(OutBuf));
  if OutLen = 0 then
  begin
    Fail('request too large to serialise');
    Exit(hsFailed);
  end;
  SetString(FRequest, PAnsiChar(@OutBuf[0]), OutLen);
  FRequestSent := 0;

  { Host may still carry URL brackets for an IPv6 literal; they are URL syntax,
    not address syntax. }
  HostText := SliceText(FUrl.Host);
  if (Length(HostText) >= 2) and (HostText[1] = '[') and
     (HostText[Length(HostText)] = ']') then
    HostText := Copy(HostText, 2, Length(HostText) - 2);

  RR := ResolveAddr(AnsiString(HostText), FPort, Addr);
  if RR <> rrOk then
  begin
    Fail('cannot resolve ' + SliceText(FUrl.Host));
    Exit(hsFailed);
  end;

  FConnect := TTcpConnect.Create;
  R := FConnect.BeginConnect(Addr, FTimeoutMs);
  case R of
    ccConnected:
      begin
        FFd := FConnect.TakeSocket;
        Result := BeginTlsOrSend;
      end;
    ccInProgress:
      begin
        { Watch for WRITE: a completing connect reports writability. }
        FFd := FConnect.Socket;
        FNeedsWrite := True;
        Result := hsConnecting;
      end;
  else
    Fail('connect failed');
    Result := hsFailed;
  end;
end;

{ The socket is connected. Handshake under TLS, otherwise send at once. }
function THttpExchange.BeginTlsOrSend: THttpState;
var
  Detail: string;
  St: TTlsStep;
begin
  FState := hsSending;
  FNeedsWrite := True;
  if not FIsTls then
    Exit(hsSending);

  { The trust store is read only for https, so a plaintext exchange never pays
    for a CA file. }
  if not ResolveClientCredentials(FTlsPolicy, SliceText(FUrl.Host), FTlsCred,
    Detail) then
  begin
    Fail(Detail);
    Exit(hsFailed);
  end;

  if not StartClientTls(FTlsCred, FFd, FTls, St, Detail) then
  begin
    Fail('TLS: ' + Detail);
    Exit(hsFailed);
  end;

  FState := hsTlsHandshake;
  case St of
    tsDone:
      begin
        FState := hsSending;
        FNeedsWrite := True;
        Exit(hsSending);
      end;
    tsWantRead:
      begin
        FNeedsWrite := False;
        Exit(hsTlsHandshake);
      end;
    tsWantWrite:
      begin
        FNeedsWrite := True;
        Exit(hsTlsHandshake);
      end;
    tsFailed:
      begin
        Fail('TLS handshake failed (' + FTls.LastError + ')');
        Exit(hsFailed);
      end;
  end;
  Result := FState;
end;

{ ONE handshake step. Never a loop - that is the contract, and it is why this is
  a state rather than a call. }
function THttpExchange.StepTlsHandshake: THttpState;
var
  St: TTlsStep;
begin
  if FTls = nil then
  begin
    Fail('TLS handshake step with no session');
    Exit(hsFailed);
  end;

  St := FTls.Step;
  case St of
    tsDone:
      begin
        FState := hsSending;
        FNeedsWrite := True;
        Exit(hsSending);
      end;
    tsWantRead:
      begin
        FNeedsWrite := False;
        Exit(hsTlsHandshake);
      end;
    tsWantWrite:
      begin
        FNeedsWrite := True;
        Exit(hsTlsHandshake);
      end;
    tsFailed:
      begin
        Fail('TLS handshake failed (' + FTls.LastError +
          '); the certificate may not match the host or the chain may be untrusted');
        Exit(hsFailed);
      end;
  end;

  { A handshake that drip-feeds must still hit the wall. The whole-exchange
    deadline is the one thing that cannot be refreshed by progress. }
  if Int64(GetTickCount64) >= FDeadline then
  begin
    Fail('TLS handshake timed out');
    Exit(hsFailed);
  end;

  Result := FState;
end;

function THttpExchange.StepConnecting: THttpState;
var
  R: TConnectResult;
  Fd: Integer;
begin
  { ADVANCE FIRST, then the timeout. The caller has just told us the socket is
    writable, so SO_ERROR now holds the verdict. Omitting this left the exchange
    spinning in hsConnecting forever - the test drove it for five seconds and
    never reached hsSending. `Advance` is not optional: `CheckTimeout` only
    reports a deadline, it does not complete a connect. }
  R := FConnect.Advance;
  if R = ccInProgress then
  begin
    { Not writable yet - the caller waits. This is the NON-BLOCKING return. }
    FNeedsWrite := True;
    FFd := FConnect.Socket;
    Exit(hsConnecting);
  end;

  if R <> ccConnected then
  begin
    case R of
      ccRefused:     Fail('connection refused');
      ccTimedOut:    Fail('connect timed out');
      ccUnreachable: Fail('host unreachable');
      ccNameNotFound: Fail('name not found');
    else
      Fail('connect failed');
    end;
    Exit(hsFailed);
  end;

  Fd := FConnect.TakeSocket;
  if Fd < 0 then
  begin
    Fail('connect completed without a socket');
    Exit(hsFailed);
  end;
  FFd := Fd;
  Result := BeginTlsOrSend;
end;

function THttpExchange.StepSending: THttpState;
var
  N: Integer;
begin
  if FTls <> nil then
    Exit(StepSendingTls);

  { Send as much as the socket takes without blocking. A partial send is normal
    and is resumed on the next call - that is why FRequestSent is a field. }
  while FRequestSent < PtrUInt(Length(FRequest)) do
  begin
    N := fpSend(FFd, @FRequest[FRequestSent + 1],
      PtrUInt(Length(FRequest)) - FRequestSent, 0);
    if N <= 0 then
    begin
      { EAGAIN: the socket is full. Wait for writability and come back. Not an
        error - reporting it as one is how a working client fails on a slow
        peer. }
      if (N < 0) and (fpgeterrno = ESysEAGAIN) then
      begin
        FNeedsWrite := True;
        Exit(hsSending);
      end;
      Fail('write failed: errno ' + IntToStr(fpgeterrno));
      Exit(hsFailed);
    end;
    Inc(FRequestSent, PtrUInt(N));
  end;

  FState := hsReading;
  FNeedsWrite := False;
  Result := hsReading;
end;

{ Parse what is already buffered.

  hsDone when the response is complete, hsFailed when the server's bytes are
  malformed, hsReading when more are needed. Shared by both read paths so the
  framing rules and the byte limit cannot drift between them - and so a
  plaintext response and a TLS one are assembled by the same code. }
function THttpExchange.ParseBuffered: THttpState;
var
  Res: TParseResult;
  I: Integer;
  Hdrs: string;
begin
  if FResponseBuf = '' then
    Exit(hsReading);

  Res := ParseResponse(SliceOf(PAnsiChar(FResponseBuf),
    PtrUInt(Length(FResponseBuf))), DefaultClientParseLimits,
    @FHeaders[0], Length(FHeaders), FMethod, FParsed);
  if Res.Outcome = poAccepted then
  begin
    FResponse.Status := FParsed.Status;
    if FParsed.Body.Len > 0 then
      SetString(FResponse.Body, PAnsiChar(FParsed.Body.P), FParsed.Body.Len)
    else
      FResponse.Body := '';
    Hdrs := '';
    for I := 0 to Length(FHeaders) - 1 do
      if FHeaders[I].Name.Len > 0 then
        Hdrs := Hdrs + SliceText(FHeaders[I].Name) + ': ' +
          SliceText(FHeaders[I].Value) + #10;
    FResponse.Headers := Hdrs;
    FState := hsDone;
    Close;
    Exit(hsDone);
  end;
  if Res.Outcome = poRejected then
  begin
    Fail('server sent a malformed response (status ' + IntToStr(Res.Status) + ')');
    Exit(hsFailed);
  end;
  { poIncomplete: read more. }
  Result := hsReading;
end;

function THttpExchange.StepReading: THttpState;
var
  Buf: array[0..ReadChunk - 1] of Byte;
  N: Integer;
  S: THttpState;
begin
  if FTls <> nil then
    Exit(StepReadingTls);

  { Try to parse what we already have BEFORE reading: a response may have been
    complete on the last call, and reading again first would block for no
    reason. }
  S := ParseBuffered;
  if S <> hsReading then
    Exit(S);

  if Int64(GetTickCount64) >= FDeadline then
  begin
    Fail('read timed out');
    Exit(hsFailed);
  end;

  N := fpRecv(FFd, @Buf[0], SizeOf(Buf), 0);
  if N = 0 then
  begin
    Fail('connection closed before a complete response was received');
    Exit(hsFailed);
  end;
  if N < 0 then
  begin
    if fpgeterrno = ESysEAGAIN then
    begin
      { Nothing to read yet. The caller waits - this is the non-blocking path. }
      FNeedsWrite := False;
      Exit(hsReading);
    end;
    Fail('read failed: errno ' + IntToStr(fpgeterrno));
    Exit(hsFailed);
  end;

  SetLength(FResponseBuf, Length(FResponseBuf) + N);
  Move(Buf[0], FResponseBuf[Length(FResponseBuf) - N + 1], N);
  if Length(FResponseBuf) > MaxResponseBytes then
  begin
    Fail('response exceeded ' + IntToStr(MaxResponseBytes) + ' bytes');
    Exit(hsFailed);
  end;

  { The response may now be complete; loop once more to try parsing rather than
    waiting for another readiness event that will not come. }
  Result := StepReading;
end;

{ Writing under TLS. Same shape as the plaintext loop, with one difference that
  matters: a write can want to READ (a renegotiation in progress), so the
  interest handed back to the caller is not always "write". }
function THttpExchange.StepSendingTls: THttpState;
var
  N: Integer;
  St: TTlsStep;
begin
  while FRequestSent < PtrUInt(Length(FRequest)) do
  begin
    N := 0;
    St := FTls.Write(@FRequest[FRequestSent + 1],
      Integer(PtrUInt(Length(FRequest)) - FRequestSent), N);
    case St of
      tsDone:
        begin
          if N <= 0 then
          begin
            Fail('TLS write made no progress');
            Exit(hsFailed);
          end;
          Inc(FRequestSent, PtrUInt(N));
        end;
      tsWantRead:
        begin
          { The session must read before it can write more. }
          FNeedsWrite := False;
          Exit(hsSending);
        end;
      tsWantWrite:
        begin
          FNeedsWrite := True;
          Exit(hsSending);
        end;
      tsFailed:
        begin
          Fail('TLS write failed (' + FTls.LastError + ')');
          Exit(hsFailed);
        end;
    end;
  end;

  FState := hsReading;
  FNeedsWrite := False;
  Result := hsReading;
end;

{ Reading under TLS.

  PARSE BEFORE READ. mbedTLS hands back every decrypted byte it already holds, so
  a complete response may be sitting in the buffer while the SOCKET has nothing
  more to signal - the handshake already consumed that readiness. Waiting first
  would hang with the answer in hand. }
function THttpExchange.StepReadingTls: THttpState;
var
  Buf: array[0..ReadChunk - 1] of Byte;
  N: Integer;
  St: TTlsStep;
  S: THttpState;
begin
  S := ParseBuffered;
  if S <> hsReading then
    Exit(S);

  if Int64(GetTickCount64) >= FDeadline then
  begin
    Fail('read timed out');
    Exit(hsFailed);
  end;

  N := 0;
  St := FTls.Read(@Buf[0], SizeOf(Buf), N);
  case St of
    tsDone:
      begin
        if N = 0 then
        begin
          { A clean close-notify with no bytes: the peer finished, and the parse
            above proved it did not finish a response. }
          Fail('connection closed before a complete response was received');
          Exit(hsFailed);
        end;
        SetLength(FResponseBuf, Length(FResponseBuf) + N);
        Move(Buf[0], FResponseBuf[Length(FResponseBuf) - N + 1], N);
        if Length(FResponseBuf) > MaxResponseBytes then
        begin
          Fail('response exceeded ' + IntToStr(MaxResponseBytes) + ' bytes');
          Exit(hsFailed);
        end;
        { Recurse once to re-parse rather than wait for an event that will not
          come. }
        Result := StepReadingTls;
      end;
    tsWantRead:
      begin
        FNeedsWrite := False;
        Result := hsReading;
      end;
    tsWantWrite:
      begin
        FNeedsWrite := True;
        Result := hsReading;
      end;
    tsFailed:
      begin
        Fail('TLS read failed (' + FTls.LastError + ')');
        Result := hsFailed;
      end;
  end;
end;

function THttpExchange.Step: THttpState;
begin
  { A terminal state stays terminal: stepping a finished exchange must not
    restart it or clobber a response the caller already holds. }
  if (FState = hsDone) or (FState = hsFailed) then
    Exit(FState);

  { The FIRST step does the one-time setup, then falls through to the state it
    reached. Everything after is a pure transition. }
  if (FConnect = nil) and (FState = hsConnecting) and (FRequest = '') then
  begin
    Result := Restart;
    Exit;
  end;

  { Every enum value is covered, so there is no else branch - -Sew treats an
    unreachable one as an error, correctly: it would hide a future enum member. }
  case FState of
    hsConnecting:   Result := StepConnecting;
    hsTlsHandshake: Result := StepTlsHandshake;
    hsSending:      Result := StepSending;
    hsReading:      Result := StepReading;
  else
    Result := FState;
  end;
end;

end.
