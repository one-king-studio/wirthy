unit HttpExchange;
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
  SysUtils, BaseUnix, Sockets, SupportSlice, SupportArena, HttpTypes,
  HttpParser, HttpResponse, HttpUrl, HttpClient, NetTcpConnect;

type
  { Where an exchange is. Only hsDone and hsFailed are terminal. }
  THttpState = (
    { Resolving the host, and connecting. Watch for WRITE. }
    hsConnecting,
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
    FFd: Integer;
    FNeedsWrite: Boolean;
    FRequestHeaders: array[0..7] of THeader;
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
function THttpExchange.Restart: THttpState;
var
  Detail: string;
  HostBuf: array[0..511] of Byte;
  HostHdr: TSlice;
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
  Req.Headers := @FRequestHeaders[0];
  Req.HeaderCount := 3;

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
        FState := hsSending;
        FNeedsWrite := True;
        Result := hsSending;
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
  FState := hsSending;
  FNeedsWrite := True;
  Result := hsSending;
end;

function THttpExchange.StepSending: THttpState;
var
  N: Integer;
begin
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

function THttpExchange.StepReading: THttpState;
var
  Buf: array[0..ReadChunk - 1] of Byte;
  N: Integer;
  Res: TParseResult;
  I: Integer;
  Hdrs: string;
begin
  { Try to parse what we already have BEFORE reading: a response may have been
    complete on the last call, and reading again first would block for no
    reason. }
  if FResponseBuf <> '' then
  begin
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
  end;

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
    hsConnecting: Result := StepConnecting;
    hsSending:    Result := StepSending;
    hsReading:    Result := StepReading;
  else
    Result := FState;
  end;
end;

end.
