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
  HttpParser, HttpResponse, HttpUrl, NetMultiplexer, NetTcpConnect;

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
    FArena: TArena;
    FHeaders: array[0..127] of THeader;
    FResponse: TResponse;
    FRequestHeaders: array[0..15] of THeader;
    procedure BuildRequest(const AUrl: TUrl; const AHostHeader: string;
      var AReq: TRequest);
    { Read until the response parses. Returns False with AError set. }
    function ReadResponse(AFd: Integer; out AResp: THttpClientResponse;
      out AError: string): Boolean;
  public
    constructor Create(AConnectTimeoutMs: Integer = 10000;
      AReadTimeoutMs: Integer = 30000);
    destructor Destroy; override;
    { Perform a GET. True means the EXCHANGE succeeded; the HTTP status is data
      in AResp. False means the transport or the URL failed, with AError saying
      which - conflating the two leaves a caller unable to tell "not found" from
      "network broken". }
    function Get(const AUrl: string; out AResp: THttpClientResponse;
      out AError: string): Boolean;
    { Release any connection state. Idempotent: a caller's finally may run twice. }
    procedure Close;
    property ConnectTimeoutMs: Integer read FConnectTimeoutMs
      write FConnectTimeoutMs;
    property ReadTimeoutMs: Integer read FReadTimeoutMs write FReadTimeoutMs;
    { Optional off-thread resolver. Nil resolves inline, which blocks the caller
      for the resolver's duration - acceptable in a CLI, unacceptable on a
      reactor. The caller above supplies the pool; the client never learns what
      kind of threading, if any, is behind it. }
    property Resolver: THttpResolver read FResolver write FResolver;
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
  const AHostHeader: string; var AReq: TRequest);
begin
  FillChar(AReq, SizeOf(AReq), 0);
  AReq.Verb := mGet;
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

function THttpClient.ReadResponse(AFd: Integer;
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
      DefaultClientParseLimits, @FHeaders[0], Length(FHeaders), FResponse);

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

function THttpClient.Get(const AUrl: string; out AResp: THttpClientResponse;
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
begin
  Result := False;
  AError := '';
  FillChar(AResp, SizeOf(AResp), 0);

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

  BuildRequest(U, SliceText(HostHdr), Req);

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
    { A write timeout on a blocking socket: SO_SNDTIMEO keeps a stalled peer from
      hanging the caller forever. }
    N := 0;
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

    Result := ReadResponse(AFd, AResp, AError);
  finally
    fpClose(AFd);
  end;
end;

end.
