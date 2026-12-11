unit HttpClient;
{ A synchronous HTTP/1.1 client over the native connect primitive.

  WHY SYNCHRONOUS, and what that costs. This blocks the calling thread for the
  whole exchange. That is honest for a client used from a worker or a CLI, and it
  is the smallest thing that works. It is NOT safe on the reactor thread - a
  blocking call there stops every connection sharing it - so the calling
  convention is: use this from an offload worker, never from the reactor.
  `NetTcpConnect` exists precisely so a non-blocking variant is a small follow-on
  rather than a rewrite.

  WHY NOT TFPHTTPClient: it blocks the thread AND cannot be cancelled, and its
  one-connection-one-context shape is the same mismatch that made `fphttpserver`
  (process per connection) unusable server-side. The RTL's parts are used; the
  convenience layer is not.

  WHAT THIS DELIBERATELY DOES NOT DO YET: chunked response decode, redirects,
  connection reuse, TLS. Each is a separate concern with its own failure modes,
  and a client that silently mishandles chunked framing is worse than one that
  refuses it. A chunked response is reported as unframed rather than truncated. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Sockets, SupportSlice, SupportArena, HttpTypes,
  HttpParser, HttpResponse, HttpUrl, NetMultiplexer, NetTcpConnect, NetTls,
  NetTlsClient;

type
  { What a completed exchange produced.

    `Body` is OWNED by this record (a string), not a slice into the receive
    buffer: the caller outlives the connection, so handing out a slice would be a
    dangling read the moment the socket closes. One copy per response is the
    honest price of a safe lifetime. }
  THttpClientResponse = record
    Status: Word;
    Body: string;
    { Every header the server sent, in order, as "Name: value". Parsed into a
      list rather than a lookup so a repeated header (Set-Cookie) is not lost. }
    Headers: string;
  end;

  { How a host becomes an address.

    A SEAM rather than a pool reference, forced by the one-way rule: `src/http`
    is index 15 and may not use `src/server`'s TWorkPool, so the client cannot
    own an offload pool. It can, however, accept one.

    Nil means "resolve inline", which is what every existing caller gets and what
    a CLI process wants. A server wiring this to its work pool turns a blocking
    getaddrinfo call into one that does not stop the reactor - without the client
    knowing what a reactor is. }
  THttpResolver = function(const AHost: AnsiString; APort: Word;
    out AAddr: TResolvedAddr): TResolveResult of object;

  THttpClient = class
  private
    FConnectTimeoutMs: Integer;
    FReadTimeoutMs: Integer;
    FResolver: THttpResolver;
    FMaxResponseBytes: Integer;
    FFollowRedirects: Boolean;
    FMaxRedirects: Integer;
    FCaBundlePath: string;
    FInsecureTls: Boolean;
    FArena: TArena;
    FHeaders: array[0..127] of THeader;
    FResponse: TResponse;
    FRequestHeaders: array[0..15] of THeader;
    procedure BuildRequest(const AUrl: TUrl; const AHostHeader: string;
      AMethod: THttpMethod; const ABody: string; var AReq: TRequest);
    { Read until the response parses. Returns False with AError set. }
    function ReadResponse(AFd: Integer; AMethod: THttpMethod;
      out AResp: THttpClientResponse; out AError: string): Boolean;
    { The same, under TLS. Separate because the wait it arms is different: a TLS
      read that wants to WRITE must be polled for writability, and that interest
      is fixed for the whole connection. }
    function ReadResponseTls(AFd: Integer; ASession: ITlsSession;
      AMethod: THttpMethod; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    { ONE request/response, no redirect handling. The loop lives in Request so
      this stays a straight line and is easy to compare with the async exchange. }
    function RequestOnce(const AUrl: string; AMethod: THttpMethod;
      const ABody: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
  public
    constructor Create(AConnectTimeoutMs: Integer = 10000;
      AReadTimeoutMs: Integer = 30000);
    destructor Destroy; override;
    { Perform a request. True means the EXCHANGE succeeded; the HTTP status is
      data in AResp. False means the transport or the URL failed, with AError
      saying which - conflating the two leaves a caller unable to tell "not
      found" from "network broken".

      AMethod may be any verb the parser recognises, including mQuery (RFC
      10008). mUnknown is refused: there is no spelling to write. }
    function Request(const AUrl: string; AMethod: THttpMethod;
      const ABody: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;

    { The per-verb conveniences. Each is Request with the verb filled in, so
      there is one code path and no opportunity for them to drift apart. }
    function Get(const AUrl: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    { HEAD returns the headers with NO body; the client parses it as bodyless
      regardless of Content-Length, which is the only way not to hang. }
    function Head(const AUrl: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    { QUERY (RFC 10008): safe and idempotent like GET, but with an enclosed body
      describing how the target should process the request. }
    function Query(const AUrl, ABody: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    function Post(const AUrl, ABody: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    function Put(const AUrl, ABody: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    function Patch(const AUrl, ABody: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    function Delete(const AUrl: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    { Release any connection state. Idempotent: a caller's finally may run twice. }
    procedure Close;
    property ConnectTimeoutMs: Integer read FConnectTimeoutMs
      write FConnectTimeoutMs;
    property ReadTimeoutMs: Integer read FReadTimeoutMs write FReadTimeoutMs;
    { Follow 3xx redirects. On by default because that is what a caller wants
      almost always; off when the caller needs to SEE the redirect. }
    property FollowRedirects: Boolean read FFollowRedirects write FFollowRedirects;
    { How many hops before giving up. A loop must terminate, and an unbounded
      follow is a hang. }
    property MaxRedirects: Integer read FMaxRedirects write FMaxRedirects;
    { Optional off-thread resolver. Nil resolves inline, which blocks the caller
      for the resolver's duration - acceptable in a CLI, unacceptable on a
      reactor. The caller above supplies the pool; the client never learns what
      kind of threading, if any, is behind it. }
    property Resolver: THttpResolver read FResolver write FResolver;
    { An explicit CA bundle for https://. Empty means "search the system
      locations" - see NetTlsClient.CaSearchPaths. A path that does not parse is
      an ERROR, never a silent fall back to the search list: a caller that named
      a bundle meant it. }
    property CaBundlePath: string read FCaBundlePath write FCaBundlePath;
    { Skip certificate verification. OFF, and it exists only for a test that
      trusts a self-signed certificate it generated itself.

      A client that does not verify has obfuscation, not TLS, and it is the same
      failure as a server that advertises encryption and serves plaintext: the
      operator believes something is protected that is not. Set this only when you
      can say out loud what you are giving up. }
    property InsecureTLS: Boolean read FInsecureTls write FInsecureTls;
  end;

implementation

const
  { One read's worth. The response may need many of these; the loop in
    ReadResponse is what makes a body larger than this arrive whole. }
  ReadChunk = 16 * 1024;
  MaxResponseBytesDefault = 16 * 1024 * 1024;

constructor THttpClient.Create(AConnectTimeoutMs, AReadTimeoutMs: Integer);
begin
  inherited Create;
  FConnectTimeoutMs := AConnectTimeoutMs;
  FReadTimeoutMs := AReadTimeoutMs;
  FMaxResponseBytes := MaxResponseBytesDefault;
  FFollowRedirects := True;
  FMaxRedirects := 5;
  { Verification ON by default. InsecureTLS is the explicit way out. }
  FInsecureTls := False;
  FCaBundlePath := '';
  FArena.Init(64 * 1024);
end;

destructor THttpClient.Destroy;
begin
  Close;
  FResponse.ReleaseBody;
  FArena.Done;
  inherited Destroy;
end;

procedure THttpClient.Close;
begin
  { Nothing is held between requests today - each exchange opens and closes its
    own connection. Present so a future pooled client has the same surface, and
    so a caller's finally block is already correct. }
end;

procedure THttpClient.BuildRequest(const AUrl: TUrl;
  const AHostHeader: string; AMethod: THttpMethod; const ABody: string;
  var AReq: TRequest);
begin
  FillChar(AReq, SizeOf(AReq), 0);
  AReq.Verb := AMethod;
  AReq.VersionMajor := 1;
  AReq.VersionMinor := 1;
  { Path, or "/" when the URL had none: an empty request-target is not valid
    origin-form. The Query is appended back because HttpUrl splits it off. }
  if AUrl.Path.Len > 0 then
    AReq.Path := AUrl.Path
  else
    AReq.Path := SliceOf(PAnsiChar('/'), 1);

  FRequestHeaders[0].Name := SliceOf(PAnsiChar('Host'), 4);
  FRequestHeaders[0].Value := SliceOf(PAnsiChar(AHostHeader),
    PtrUInt(Length(AHostHeader)));
  FRequestHeaders[1].Name := SliceOf(PAnsiChar('Connection'), 10);
  FRequestHeaders[1].Value := SliceOf(PAnsiChar('close'), 5);
  FRequestHeaders[2].Name := SliceOf(PAnsiChar('User-Agent'), 10);
  FRequestHeaders[2].Value := SliceOf(PAnsiChar('wirthy-http-client'), 17);
  AReq.Headers := @FRequestHeaders[0];
  AReq.HeaderCount := 3;

  { The BODY is a slice into the caller's string, which outlives this call
    because SerializeRequest copies it immediately afterwards. The framing
    (Content-Length or none) is chosen by the serialiser from the length, so an
    empty body adds no header - a GET with "Content-Length: 0" is noise, while a
    POST with an empty body is still correctly frameless. }
  if ABody <> '' then
    AReq.Body := SliceOf(PAnsiChar(ABody), PtrUInt(Length(ABody)));
end;

{ Wait until AFd is readable, bounded by ATimeoutMs. A blocking recv cannot
  express a deadline, and the socket is non-blocking, so this is the mechanism
  that supplies both. }
function WaitReadable(AFd, ATimeoutMs: Integer): Boolean;
var
  Fds: array[0..0] of TPollFd;
  R: cint;
  Deadline: Int64;
  Slice: Integer;
begin
  Result := False;
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while Int64(GetTickCount64) < Deadline do
  begin
    Slice := ATimeoutMs;
    if Slice > 50 then
      Slice := 50;
    Fds[0].fd := AFd;
    Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    R := FpPoll(@Fds[0], 1, Slice);
    if R > 0 then
      Exit(True);
    if R < 0 then
      Exit(False);
  end;
end;

function THttpClient.ReadResponse(AFd: Integer; AMethod: THttpMethod;
  out AResp: THttpClientResponse; out AError: string): Boolean;
var
  Buf: array[0..ReadChunk - 1] of Byte;
  Acc: AnsiString;
  N, Total: Integer;
  Res: TParseResult;
  Deadline: Int64;
  I: Integer;
  Hdrs: string;
begin
  Result := False;
  AError := '';
  FillChar(AResp, SizeOf(AResp), 0);
  Acc := '';
  Total := 0;
  Deadline := Int64(GetTickCount64) + Int64(FReadTimeoutMs);

  while True do
  begin
    if Int64(GetTickCount64) >= Deadline then
    begin
      AError := 'read timed out after ' + IntToStr(FReadTimeoutMs) + ' ms';
      Exit;
    end;

    Res := ParseResponse(SliceOf(PAnsiChar(Acc), PtrUInt(Length(Acc))),
      DefaultClientParseLimits, @FHeaders[0], Length(FHeaders),
      AMethod, FResponse);

    if Res.Outcome = poAccepted then
    begin
      AResp.Status := FResponse.Status;
      if FResponse.Body.Len > 0 then
        SetString(AResp.Body, PAnsiChar(FResponse.Body.P), FResponse.Body.Len)
      else
        AResp.Body := '';
      Hdrs := '';
      for I := 0 to Length(FHeaders) - 1 do
        if FHeaders[I].Name.Len > 0 then
          Hdrs := Hdrs + SliceText(FHeaders[I].Name) + ': ' +
            SliceText(FHeaders[I].Value) + #10;
      AResp.Headers := Hdrs;
      Exit(True);
    end;

    if Res.Outcome = poRejected then
    begin
      AError := 'server sent a malformed response (status ' +
        IntToStr(Res.Status) + ')';
      Exit;
    end;

    { poIncomplete: read more. A single recv is never a whole response on a real
      socket, which is why this is a loop.

    WAIT FOR READABILITY FIRST. The descriptor is still O_NONBLOCK from the
    connect primitive, so a bare recv returns EAGAIN whenever the bytes have not
    arrived yet - which is most of the time on a real socket. Treating that as a
    read error made every request fail with "errno 11" even though the server was
    answering. Polling is also what applies the deadline. }
    if not WaitReadable(AFd, FReadTimeoutMs) then
    begin
      AError := 'read timed out after ' + IntToStr(FReadTimeoutMs) + ' ms';
      Exit;
    end;

    N := fpRecv(AFd, @Buf[0], SizeOf(Buf), 0);
    if N = 0 then
    begin
      { The peer closed. If we already have a complete response the parse above
        would have returned it; reaching here means the framing was close-
        delimited (no Content-Length), which this client does not support. }
      AError := 'connection closed before a complete response was received';
      Exit;
    end;
    if N < 0 then
    begin
      AError := 'read failed: errno ' + IntToStr(fpgeterrno);
      Exit;
    end;

    SetLength(Acc, Length(Acc) + N);
    Move(Buf[0], Acc[Length(Acc) - N + 1], N);
    Inc(Total, N);
    if Total > FMaxResponseBytes then
    begin
      { Fail closed rather than grow without limit: a hostile or broken server
        must not be able to exhaust this process's memory. }
      AError := 'response exceeded ' + IntToStr(FMaxResponseBytes) + ' bytes';
      Exit;
    end;
  end;
end;

{ The response read loop under TLS.

  A SECOND LOOP, not a flag in the first. The plaintext loop is dominated by
  `WaitReadable` plus a bare `fpRecv`; under TLS those two calls become one
  `mbedtls_ssl_read` that may itself want to WRITE (a renegotiation or a
  post-handshake message), so the wait has to be re-armed with a different
  interest. Threading that through the plaintext loop would mean a branch per
  iteration for a case that is fixed for the whole connection, and the parse and
  assembly steps are short enough that duplicating them is the cheaper mistake.

  The framing, the parse, the byte limit and the errors are identical; only the
  source of bytes differs. }
function THttpClient.ReadResponseTls(AFd: Integer; ASession: ITlsSession;
  AMethod: THttpMethod; out AResp: THttpClientResponse;
  out AError: string): Boolean;
var
  Buf: array[0..ReadChunk - 1] of Byte;
  Acc: AnsiString;
  N, Total: Integer;
  Res: TParseResult;
  I: Integer;
  Hdrs: string;
begin
  Result := False;
  AError := '';
  FillChar(AResp, SizeOf(AResp), 0);
  Acc := '';
  Total := 0;

  while True do
  begin
    { Parse BEFORE reading: mbedTLS may already hold decrypted application bytes
      that arrived in a record whose socket-level event was consumed by the
      handshake, so waiting for another readiness event would hang. }
    if Acc <> '' then
    begin
      Res := ParseResponse(SliceOf(PAnsiChar(Acc), PtrUInt(Length(Acc))),
        DefaultClientParseLimits, @FHeaders[0], Length(FHeaders),
        AMethod, FResponse);
      if Res.Outcome = poAccepted then
      begin
        AResp.Status := FResponse.Status;
        if FResponse.Body.Len > 0 then
          SetString(AResp.Body, PAnsiChar(FResponse.Body.P), FResponse.Body.Len)
        else
          AResp.Body := '';
        Hdrs := '';
        for I := 0 to Length(FHeaders) - 1 do
          if FHeaders[I].Name.Len > 0 then
            Hdrs := Hdrs + SliceText(FHeaders[I].Name) + ': ' +
              SliceText(FHeaders[I].Value) + #10;
        AResp.Headers := Hdrs;
        Exit(True);
      end;
      if Res.Outcome = poRejected then
      begin
        AError := 'server sent a malformed response (status ' +
          IntToStr(Res.Status) + ')';
        Exit;
      end;
    end;

    N := 0;
    if not TlsRecv(ASession, AFd, FReadTimeoutMs, @Buf[0], SizeOf(Buf), N,
      AError) then
      Exit;
    if N = 0 then
    begin
      AError := 'connection closed before a complete response was received';
      Exit;
    end;

    SetLength(Acc, Length(Acc) + N);
    Move(Buf[0], Acc[Length(Acc) - N + 1], N);
    Inc(Total, N);
    if Total > FMaxResponseBytes then
    begin
      AError := 'response exceeded ' + IntToStr(FMaxResponseBytes) + ' bytes';
      Exit;
    end;
  end;
end;

{ Resolve a Location value against the URL it came from.

  A server may answer with an absolute URL, a path ("/elsewhere"), or a
  protocol-relative one ("//host/p"). All three are common - a client that only
  understands the absolute form cannot follow most of the web - so all three are
  handled here rather than passed to the caller as an error.

  Does NOT resolve dot-segments ("..") or normalise; a Location containing them
  is rare, and rewriting paths is a separate piece of work with its own edges. }
function ResolveLocation(const ABase, ALocation: string): string;
var
  B: TUrl;
  Detail: string;
begin
  if ALocation = '' then
    Exit('');
  { Absolute: already usable. }
  if Pos('://', ALocation) > 0 then
    Exit(ALocation);
  if not ParseUrl(ABase, B, Detail) then
    Exit('');

  { Protocol-relative: borrow the scheme. }
  if (Length(ALocation) >= 2) and (ALocation[1] = '/') and (ALocation[2] = '/') then
    Exit(SliceText(B.Scheme) + ':' + ALocation);

  { Path-absolute: borrow scheme, host and port. }
  if ALocation[1] = '/' then
  begin
    Result := SliceText(B.Scheme) + '://' + SliceText(B.Host);
    { Port only when it is not the scheme default, matching UrlHostHeader's rule
      - otherwise http://host:80/x would be produced for the default port. }
    if (B.Port <> 0) and (B.Port <> DefaultPortFor(B.Scheme)) then
      Result := Result + ':' + IntToStr(B.Port);
    Exit(Result + ALocation);
  end;

  { Anything else is a relative reference we do not rewrite. Returning empty
    makes the caller report it rather than guess. }
  Result := '';
end;

function THttpClient.Request(const AUrl: string; AMethod: THttpMethod;
  const ABody: string; out AResp: THttpClientResponse;
  out AError: string): Boolean;
var
  Current, Next_: string;
  Hops: Integer;
  Location: string;
  I: Integer;
  Line: string;
begin
  Result := False;
  AError := '';
  FillChar(AResp, SizeOf(AResp), 0);

  { A verb with no spelling cannot be written, and refusing here is clearer
    than a serialiser that returns zero bytes. }
  if VerbName(AMethod) = '' then
  begin
    AError := 'unknown HTTP method';
    Exit;
  end;

  { The BODY is replayed on each hop. That is RIGHT for 307/308, which preserve
    the method and body by definition. For 301/302/303 the traditional behaviour
    is to rewrite the method to GET - this client keeps the method instead, which
    is what RFC 9110 now permits and what curl does by default; a caller that
    needs the rewrite can follow manually with FollowRedirects off. Stated rather
    than silently assumed. }
  Current := AUrl;
  Hops := 0;
  while True do
  begin
    if not RequestOnce(Current, AMethod, ABody, AResp, AError) then
      Exit(False);

    { Not a redirect, or following is off: this is the answer. }
    if (not FFollowRedirects) or
       ((AResp.Status <> 301) and (AResp.Status <> 302) and
        (AResp.Status <> 303) and (AResp.Status <> 307) and
        (AResp.Status <> 308)) then
      Exit(True);

    { Find the Location header. Scanned from the "Name: value" text rather than
      re-parsed so the exchange's own parsing stays the single source of truth
      for what the response contains. }
    Location := '';
    I := 1;
    while I <= Length(AResp.Headers) do
    begin
      Line := '';
      while (I <= Length(AResp.Headers)) and (AResp.Headers[I] <> #10) do
      begin
        Line := Line + AResp.Headers[I];
        Inc(I);
      end;
      Inc(I);
      if (Length(Line) > 9) and
         (LowerCase(Copy(Line, 1, 9)) = 'location:') then
        Location := Trim(Copy(Line, 10, Length(Line)));
    end;

    if Location = '' then
    begin
      { A redirect with no Location is a broken response, but the status is
        still the answer the server gave - return it rather than inventing a
        failure. }
      Exit(True);
    end;

    Inc(Hops);
    if Hops > FMaxRedirects then
    begin
      AError := 'too many redirects (' + IntToStr(FMaxRedirects) + ')';
      Exit(False);
    end;

    Next_ := ResolveLocation(Current, Location);
    if Next_ = '' then
    begin
      AError := 'cannot resolve redirect Location: ' + Location;
      Exit(False);
    end;
    Current := Next_;
  end;
end;

function THttpClient.Get(const AUrl: string; out AResp: THttpClientResponse;
  out AError: string): Boolean;
begin
  Result := Request(AUrl, mGet, '', AResp, AError);
end;

function THttpClient.Head(const AUrl: string; out AResp: THttpClientResponse;
  out AError: string): Boolean;
begin
  Result := Request(AUrl, mHead, '', AResp, AError);
end;

function THttpClient.Query(const AUrl, ABody: string;
  out AResp: THttpClientResponse; out AError: string): Boolean;
begin
  { RFC 10008: safe and idempotent, with an enclosed body. It redirects like
    GET, so the same loop applies. }
  Result := Request(AUrl, mQuery, ABody, AResp, AError);
end;

function THttpClient.Post(const AUrl, ABody: string;
  out AResp: THttpClientResponse; out AError: string): Boolean;
begin
  Result := Request(AUrl, mPost, ABody, AResp, AError);
end;

function THttpClient.Put(const AUrl, ABody: string;
  out AResp: THttpClientResponse; out AError: string): Boolean;
begin
  Result := Request(AUrl, mPut, ABody, AResp, AError);
end;

function THttpClient.Patch(const AUrl, ABody: string;
  out AResp: THttpClientResponse; out AError: string): Boolean;
begin
  Result := Request(AUrl, mPatch, ABody, AResp, AError);
end;

function THttpClient.Delete(const AUrl: string;
  out AResp: THttpClientResponse; out AError: string): Boolean;
begin
  Result := Request(AUrl, mDelete, '', AResp, AError);
end;

function THttpClient.RequestOnce(const AUrl: string; AMethod: THttpMethod;
  const ABody: string; out AResp: THttpClientResponse;
  out AError: string): Boolean;
var
  U: TUrl;
  Detail: string;
  C: TTcpConnect;
  Addr: TResolvedAddr;
  R: TConnectResult;
  Port: Word;
  HostBuf: array[0..511] of Byte;
  HostHdr: TSlice;
  Req: TRequest;
  OutBuf: array[0..4095] of Byte;
  OutLen: PtrUInt;
  Sent, N: Integer;
  Mux: TIoMultiplexer;
  Events: array[0..3] of TIoEvent;
  Deadline: Int64;
  AFd: Integer;
  RR: TResolveResult;
  HostText: string;
  SendTls: ITlsSession;
  St: TTlsStep;
  Cred: TTlsCredentials;
  CaPem, CaSource, TlsErr: string;
begin
  Result := False;
  AError := '';
  FillChar(AResp, SizeOf(AResp), 0);
  SendTls := nil;

  { URL FIRST, before any socket: a malformed URL is a caller error, not a
    network event, and the reason must say so. }
  if not ParseUrl(AUrl, U, Detail) then
  begin
    AError := 'invalid URL: ' + Detail;
    Exit;
  end;

  { The connect primitive does not know about URLs, deliberately; the default
    port for the scheme is resolved here. }
  Port := U.Port;
  if Port = 0 then
    Port := DefaultPortFor(U.Scheme);
  if Port = 0 then
  begin
    AError := 'unsupported scheme: ' + SliceText(U.Scheme);
    Exit;
  end;

  if not UrlHostHeader(U, @HostBuf[0], SizeOf(HostBuf), HostHdr) then
  begin
    AError := 'host header too long';
    Exit;
  end;

  BuildRequest(U, SliceText(HostHdr), AMethod, ABody, Req);

  OutLen := SerializeRequest(Req, Req.Path, @OutBuf[0], SizeOf(OutBuf));
  if OutLen = 0 then
  begin
    AError := 'request too large to serialise';
    Exit;
  end;

  { ---- connect ---- }
  { Host may still carry its URL brackets for an IPv6 literal; they are URL
    syntax, not address syntax, and getaddrinfo will not recognise '[::1]'. }
  HostText := SliceText(U.Host);
  if (Length(HostText) >= 2) and (HostText[1] = '[') and
     (HostText[Length(HostText)] = ']') then
    HostText := Copy(HostText, 2, Length(HostText) - 2);

  { THE SEAM. With a resolver wired, name resolution happens wherever that
    resolver puts it - typically a worker thread - and the caller is not blocked.
    Without one, it is the direct call it always was. }
  if Assigned(FResolver) then
    RR := FResolver(AnsiString(HostText), Port, Addr)
  else
    RR := ResolveAddr(AnsiString(HostText), Port, Addr);
  if RR <> rrOk then
  begin
    AError := 'cannot resolve ' + SliceText(U.Host);
    Exit;
  end;

  C := TTcpConnect.Create;
  Mux := CreateMultiplexer;
  try
    R := C.BeginConnect(Addr, FConnectTimeoutMs);
    if R = ccInProgress then
    begin
      Mux.Watch(C.Socket, [BW_IOWrite], 1);
      Deadline := Int64(GetTickCount64) + Int64(FConnectTimeoutMs);
      while True do
      begin
        if Int64(GetTickCount64) >= Deadline then
        begin
          C.CheckTimeout;
          R := ccTimedOut;
          Break;
        end;
        if Mux.Wait(@Events[0], Length(Events), 50) > 0 then
        begin
          R := C.Advance;
          if R <> ccInProgress then
            Break;
        end;
      end;
    end;

    if R <> ccConnected then
    begin
      case R of
        ccRefused:      AError := 'connection refused';
        ccTimedOut:     AError := 'connect timed out after ' +
                          IntToStr(FConnectTimeoutMs) + ' ms';
        ccUnreachable:  AError := 'host unreachable';
        ccNameNotFound: AError := 'name not found';
      else
        AError := 'connect failed';
      end;
      Exit;
    end;

    AFd := C.TakeSocket;
    if AFd < 0 then
    begin
      AError := 'connect completed without a socket';
      Exit;
    end;
  finally
    Mux.Free;
    C.Free;
  end;

  { From here the descriptor is ours. It is closed on EVERY path - a leak here is
    a file descriptor per failed request, which exhausts the process quickly. }
  try
    { ---- TLS, before a single byte of HTTP ---- }
    { An https:// URL that connects on 443 and then speaks plaintext is the worst
      outcome available: the port says "encrypted", the wire says otherwise, and
      nothing reports a problem. It is the same failure the server was fixed for.
      So the handshake happens FIRST, and any failure to complete it means no
      request is sent at all. }
    if SliceEqNoCase(U.Scheme, 'https') then
    begin
      if FInsecureTls then
      begin
        Cred := Default(TTlsCredentials);
        Cred.Role := trClient;
        Cred.VerifyPeer := False;
        Cred.Host := HostText;
      end
      else
      begin
        { Located LAZILY, only for an https request: a plaintext client must not
          pay a 200 KiB file read, and a machine with no trust store must still
          be able to speak http. }
        if not FindTrustStore(FCaBundlePath, CaPem, CaSource, TlsErr) then
        begin
          AError := TlsErr;
          Exit;
        end;
        Cred := ClientCredentials(HostText, CaPem);
      end;

      if not StartClientTls(Cred, AFd, SendTls, St, TlsErr) then
      begin
        AError := 'TLS: ' + TlsErr;
        Exit;
      end;
      if not DriveHandshakeBlocking(SendTls, AFd, FReadTimeoutMs, St, TlsErr) then
      begin
        AError := TlsErr;
        Exit;
      end;
    end;

    { A write timeout on a blocking socket: SO_SNDTIMEO keeps a stalled peer from
      hanging the caller forever. }
    N := 0;
    if SendTls <> nil then
    begin
      { UNDER TLS the bytes go through the session, never to the descriptor: the
        whole point is that they are encrypted before they reach it. }
      if not TlsSendAll(SendTls, AFd, FReadTimeoutMs, @OutBuf[0],
        Integer(OutLen), TlsErr) then
      begin
        AError := TlsErr;
        Exit;
      end;
    end
    else
    begin
      Deadline := Int64(GetTickCount64) + Int64(FReadTimeoutMs);
      Sent := 0;
      while Sent < Integer(OutLen) do
      begin
        N := fpSend(AFd, @OutBuf[Sent], OutLen - PtrUInt(Sent), 0);
        if N <= 0 then
        begin
          AError := 'write failed: errno ' + IntToStr(fpgeterrno);
          Exit;
        end;
        Inc(Sent, N);
        if Int64(GetTickCount64) >= Deadline then
        begin
          AError := 'write timed out';
          Exit;
        end;
      end;
    end;

    if SendTls <> nil then
      Result := ReadResponseTls(AFd, SendTls, AMethod, AResp, AError)
    else
      Result := ReadResponse(AFd, AMethod, AResp, AError);
  finally
    if SendTls <> nil then
      { Best effort: a close-notify to a peer that already left must not mask the
        exchange's own result. }
      try
        SendTls.Close;
      except
      end;
    fpClose(AFd);
  end;
end;

end.
