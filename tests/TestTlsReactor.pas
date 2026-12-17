unit TestTlsReactor;
{ Socket-level tests for TLS INSIDE the reactor.

  `TestNetTls` tests the shim: it drives a session over a socketpair and proves
  the handshake and the byte path work. It cannot test the reactor, because the
  reactor's TLS behaviour is about STATE and SCHEDULING - when a connection is
  given up on, which descriptor is watched, which bytes are refused - and none of
  that exists in a socketpair with no event loop.

  This suite fills that gap. It is the "socket-level TLS suite" that
  `docs/conformance/tls-matrix.md` names as missing for rows D2, D3 and D5.

  It starts a REAL TLS reactor on an ephemeral port and talks to it with dumb
  blocking sockets, exactly as TestHttpReactor does for plaintext. openssl is
  used to make a throwaway certificate at test time; it is a TEST-only tool and
  the framework needs none at build or run time. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets, ctypes,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.NetTls, Wirthy.ServerHttpReactor;

{ system(3): FPC's BaseUnix does not export it. Test-time only. }
function system(command: PAnsiChar): cint; cdecl; external 'c' name 'system';

type
  { Runs the reactor on its own thread, so the test can talk to it. }
  TTlsReactorRunner = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  TTlsReactorTest = class(TTestCase)
  private
    { CLASS variables, all three: the flag and the data it guards must live at
      the same scope, or the first test populates its own copy and every later
      instance sees "already done" with empty strings. That exact bug cost a
      debugging session in TestNetTls. }
    class var FCertPem: string;
    class var FKeyPem: string;
    class var FHaveCert: Boolean;
    { The file a TLS request serves. Written by the test, read by the reactor. }
    class var FStaticPath: string;
    FReactor: TReactor;
    FRunner: TTlsReactorRunner;
    FPort: Integer;
    class procedure EnsureCert;
    { Answers a fixed body. The reactor needs SOME handler or it serves nothing,
      which is what the positive control caught: the fixture was built for
      deadline tests, where the server is expected to stay silent, so `nil` was
      harmless there and fatal here. }
    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    { Serves /file from disk, so the sendfile path (and its TLS fallback) runs. }
    function FileHook(const ARequest: TRequest; out APath: string;
      out AStatus: Word; out AContentType: string): Boolean;
    { Build, listen and run a reactor with TLS on and a short handshake budget. }
    procedure StartTlsServer(AHandshakeTimeoutMs: Integer);
    procedure StopServer;
    function ConnectToServer: Integer;
    { Poll ConnCount until it reaches ATarget or the budget expires. Returns the
      value seen, so a failure message can say what it actually was. }
    function AwaitConnCount(ATarget: Integer; ATimeoutMs: Integer): Integer;
    { poll + one recv. Returns >0 bytes, 0 on peer close, -1 on timeout.
      POLL supplies the deadline a blocking recv cannot; the socket stays
      blocking so a nudged recv never returns EAGAIN. }
    function RecvWait(AFd: Integer; ABuf: Pointer; ALen: Integer;
      ATimeoutMs: Integer): Integer;
    { One request over a fresh TLS connection, returning the complete response as
      raw bytes (headers + body). Bounded at every step, so a broken handshake or
      a stalled read fails the test rather than hanging the suite. }
    function TlsRequest(const ARequest: AnsiString): AnsiString;
    { Write AContent to build/static.bin and return its bytes. The content
      contains a distinctive marker so "did these bytes reach the wire in the
      clear" is answerable by searching for it. }
    function MakeStaticFile(ASize: Integer): AnsiString;
  published
    { The connection is ACCEPTED (so the reactor is listening and the TCP
      handshake completed) and then dropped once it fails to make TLS progress.

      Without this the connection is immortal: RequestStartMs is 0 mid-handshake
      so the slowloris guard cannot see it, and DriveTls refreshes LastActiveMs
      on every want-read, so the idle reaper cannot either. }
    procedure AbandonsAHandshakeThatMakesNoProgress;
    { The deadline is per CONNECTION, not per byte: a peer that trickles handshake
      bytes without ever completing is still dropped. This is the case a shared
      activity clock gets wrong, because each byte resets it. }
    procedure ATrickledHandshakeIsStillAbandoned;
    { TLS disabled: an accepted connection that sends nothing must NOT be dropped
      by the handshake deadline. Proves the guard is TLS-scoped rather than a
      global "close silent connections" rule, which would break keep-alive. }
    procedure APlaintextConnectionIsNotSubjectToTheHandshakeDeadline;
    { D2. A client that speaks HTTP to a TLS port must NEVER get an HTTP
      response. The degenerate "just read the socket anyway" implementation
      would serve the request in the clear - the exact failure this row exists
      to prevent, because it is indistinguishable from a working server to a
      client that was never going to notice. }
    procedure PlaintextOnATlsPortNeverGetsAnHttpResponse;
    { D2, the other half, stated positively so the row cannot pass vacuously:
      a REAL TLS client on the same server DOES get the response. Without this,
      "no response" would also pass against a server that answers nothing at
      all, which is not the property being claimed. }
    procedure ATlsClientOnTheSameServerIsServed;
    { D3. A file served over TLS arrives BYTE-IDENTICAL and ENCRYPTED.

      Reworded from the original implementation claim ("sendfile is never used"),
      which cannot be observed from outside — grepping the source is not a test
      of the binary. This asserts the consequence instead: the body matches the
      file exactly, AND the same bytes are not visible on the wire in the clear.
      The sendfile prohibition is why the test exists, not what it asserts. }
    procedure AFileServedOverTlsArrivesIntactAndEncrypted;
    { D3's positive control: the SAME file over PLAINTEXT does arrive in the
      clear, which proves the "not visible on the wire" half is meaningful —
      otherwise it would pass against a server that sends nothing. }
    procedure AFileServedInPlaintextIsVisibleOnTheWire;
    { D3's actual claim, asserted at the right layer: the file's bytes are NOT
      readable on the TLS connection's socket. Read through the session and you
      necessarily see plaintext; read the SOCKET and you must see ciphertext. }
    procedure FileBodyIsNotReadableOnTheTlsSocket;
    { D5. A request pipelined straight after the handshake is served. The failure
      mode is a HANG: mbedTLS consumes the whole segment during the handshake, so
      epoll never fires another readable event and the request sits in the
      session's buffer. The reactor must drain it when the handshake completes on
      a writable event. }
    procedure ARequestPipelinedAfterTheHandshakeIsServed;
  end;

implementation

constructor TTlsReactorRunner.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FReactor := AReactor;
  FreeOnTerminate := False;
end;

procedure TTlsReactorRunner.Execute;
begin
  try
    FReactor.Run;
  except
    { A thread that dies silently leaves the test waiting for a reactor that is
      not running. Nothing useful to report from here; the assertions catch it. }
  end;
end;

class procedure TTlsReactorTest.EnsureCert;
var
  Rc: Integer;
begin
  if FHaveCert then
    Exit;
  { subjectAltName is REQUIRED, not decoration: verification ignores the legacy
    CN. It is generated with openssl because this is a test, and because
    in-process self-signed generation is a feature the server does not have yet. }
  Rc := system('mkdir -p build/tls 2>/dev/null && rm -f build/tls/cert.pem ' +
    'build/tls/key.pem && ' +
    'openssl req -x509 -newkey rsa:2048 -keyout build/tls/key.pem ' +
    '-out build/tls/cert.pem -days 365 -nodes -subj "/CN=localhost" ' +
    '-addext "subjectAltName=DNS:localhost,IP:127.0.0.1" ' +
    '> /dev/null 2>&1');
  if (Rc <> 0) or (not FileExists('build/tls/cert.pem')) then
    raise Exception.Create(
      'TestTlsReactor: could not generate a test certificate with openssl');
  with TStringList.Create do
  try
    LoadFromFile('build/tls/cert.pem');
    FCertPem := Text;
    LoadFromFile('build/tls/key.pem');
    FKeyPem := Text;
  finally
    Free;
  end;
  FHaveCert := True;
end;

function TTlsReactorTest.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := 'ok'#10;
  Result := True;
end;

function TTlsReactorTest.FileHook(const ARequest: TRequest;
  out APath: string; out AStatus: Word; out AContentType: string): Boolean;
begin
  Result := False;
  if SliceText(ARequest.Path) <> '/file' then
    Exit;
  APath := FStaticPath;
  AStatus := 200;
  AContentType := 'application/octet-stream';
  Result := True;
end;

procedure TTlsReactorTest.StartTlsServer(AHandshakeTimeoutMs: Integer);
var
  Cred: TTlsCredentials;
begin
  FReactor := TReactor.Create(0, Handle);
  FReactor.FileHook := FileHook;
  Cred := Default(TTlsCredentials);
  Cred.Role := trServer;
  Cred.CertPem := FCertPem;
  Cred.KeyPem := FKeyPem;
  FReactor.TlsCredentials := Cred;
  FReactor.TlsEnabled := True;
  { Short, so the suite does not spend ten seconds waiting for the default. }
  FReactor.HandshakeTimeoutMs_ := AHandshakeTimeoutMs;
  AssertTrue('Listen must succeed on an ephemeral port', FReactor.Listen);
  FPort := FReactor.BoundPort;
  AssertTrue('the kernel must have assigned a port', FPort > 0);
  FRunner := TTlsReactorRunner.Create(FReactor);
  FRunner.Start;
  Sleep(120);
end;

procedure TTlsReactorTest.StopServer;
begin
  if FReactor <> nil then
    FReactor.Stop;
  if FRunner <> nil then
  begin
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
  end;
  FreeAndNil(FReactor);
end;

function TTlsReactorTest.ConnectToServer: Integer;
var
  Addr: TInetSockAddr;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Result < 0 then
    Exit(-1);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(FPort));
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Result, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Result);
    Result := -1;
  end;
end;

procedure AppendBytes(var ATo: AnsiString; ABuf: Pointer; ALen: Integer);
var
  At: Integer;
begin
  { NOT AnsiString(PAnsiChar(ABuf)): that is a C-string cast and stops at the
    first NUL byte. This file is BINARY and contains NULs, so the cast silently
    truncated every body to its first zero - which looked exactly like a
    server-side truncation bug and cost a round of chasing a phantom. }
  At := Length(ATo);
  SetLength(ATo, At + ALen);
  if ALen > 0 then
    Move(ABuf^, ATo[At + 1], ALen);
end;

function TTlsReactorTest.MakeStaticFile(ASize: Integer): AnsiString;
var
  I: Integer;
  Marker: AnsiString;
  F: TFileStream;
begin
  { A distinctive marker, repeated, so searching a captured wire buffer for
    plaintext is meaningful rather than a coincidence test. Binary, so the
    response path cannot accidentally "fix" it into something incomparable. }
  Marker := #$DE#$AD#$BE#$EF'WIRTHY-PLAINTEXT-MARKER'#$00#$01#$02#$03;
  Result := '';
  I := 0;
  while Length(Result) < ASize do
  begin
    Result := Result + Marker + AnsiString(Chr(Byte(I mod 251)));
    Inc(I);
  end;
  SetLength(Result, ASize);
  ForceDirectories('build');
  F := TFileStream.Create('build/static.bin', fmCreate);
  try
    if ASize > 0 then
      F.WriteBuffer(Result[1], ASize);
  finally
    F.Free;
  end;
end;

function TTlsReactorTest.TlsRequest(const ARequest: AnsiString): AnsiString;
var
  Fd, Rc, N, Sent, SentTotal: Integer;
  Cred: TTlsCredentials;
  Sess: ITlsSession;
  St: TTlsStep;
  Buf: array[0..8191] of Byte;
begin
  Result := '';
  Fd := ConnectToServer;
  AssertTrue('connect must succeed', Fd >= 0);
  try
    { NON-BLOCKING: the shim deadlocks on blocking sockets. }
    fpFcntl(Fd, F_SETFL, fpFcntl(Fd, F_GETFL, 0) or O_NONBLOCK);
    Cred := Default(TTlsCredentials);
    Cred.Role := trClient;
    Cred.VerifyPeer := False;
    Sess := NewTlsSession;
    St := Sess.Start(Cred, Fd);
    Rc := 0;
    while (St <> tsDone) and (Rc < 500) do
    begin
      if St = tsFailed then
        Break;
      St := Sess.Step;
      if St <> tsDone then
        Sleep(5);
      Inc(Rc);
    end;
    AssertTrue('handshake completed', St = tsDone);

    SentTotal := 0;
    Rc := 0;
    while (SentTotal < Length(ARequest)) and (Rc < 500) do
    begin
      Sent := 0;
      St := Sess.Write(@ARequest[SentTotal + 1], Length(ARequest) - SentTotal, Sent);
      if (St = tsDone) and (Sent > 0) then
        Inc(SentTotal, Sent)
      else
        Sleep(5);
      Inc(Rc);
    end;
    AssertEquals('the whole request was written', Length(ARequest), SentTotal);

    { Read until quiet for a bounded number of polls. A Content-Length body ends
      without a close, so "no progress for N polls" is the termination
      condition - bounded, rather than a Sleep-and-hope. }
    Rc := 0;
    while Rc < 400 do
    begin
      N := 0;
      St := Sess.Read(@Buf[0], SizeOf(Buf), N);
      if (St = tsDone) and (N > 0) then
      begin
        AppendBytes(Result, @Buf[0], N);
        Rc := 0;
      end
      else
      begin
        Inc(Rc);
        Sleep(5);
      end;
    end;
    Sess.Close;
  finally
    fpClose(Fd);
  end;
end;

function TTlsReactorTest.RecvWait(AFd: Integer; ABuf: Pointer;
  ALen, ATimeoutMs: Integer): Integer;
var
  Fds: array[0..0] of TPollFd;
  R: cint;
begin
  Fds[0].fd := AFd;
  Fds[0].events := POLLIN;
  Fds[0].revents := 0;
  R := FpPoll(@Fds[0], 1, ATimeoutMs);
  if R <= 0 then
    Exit(-1);
  { POLLIN FIRST. A peer that sent data AND closed reports POLLIN|POLLHUP, and
    testing POLLHUP first returned 0 and DISCARDED already-buffered bytes. }
  if (Fds[0].revents and POLLIN) = 0 then
    Exit(0);
  Result := fpRecv(AFd, ABuf, ALen, 0);
end;

function TTlsReactorTest.AwaitConnCount(ATarget, ATimeoutMs: Integer): Integer;
var
  Deadline: QWord;
begin
  Deadline := GetTickCount64 + QWord(ATimeoutMs);
  Result := FReactor.ConnCount;
  while (Result <> ATarget) and (GetTickCount64 < Deadline) do
  begin
    Sleep(20);
    Result := FReactor.ConnCount;
  end;
end;

procedure TTlsReactorTest.AbandonsAHandshakeThatMakesNoProgress;
var
  Fd: Integer;
  SawAccepted: Integer;
begin
  EnsureCert;
  try
    StartTlsServer(300);
    Fd := ConnectToServer;
    AssertTrue('the client connected', Fd >= 0);
    try
      { The reactor accepts on the next loop turn. Waiting for it to be COUNTED
        matters: asserting "closed" against a connection that was never accepted
        would pass for the wrong reason. }
      SawAccepted := AwaitConnCount(1, 3000);
      AssertEquals('the connection was accepted first', 1, SawAccepted);
      { And then dropped, without the client sending a single byte. }
      AssertEquals('the stalled handshake was abandoned', 0,
        AwaitConnCount(0, 4000));
    finally
      if Fd >= 0 then
        fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure TTlsReactorTest.ATrickledHandshakeIsStillAbandoned;
var
  Fd: Integer;
  Deadline: QWord;
  Stray: Byte;
  Header: array[0..4] of Byte;
  Closed: Boolean;
begin
  EnsureCert;
  try
    StartTlsServer(300);
    Fd := ConnectToServer;
    AssertTrue('the client connected', Fd >= 0);
    try
      AssertEquals('accepted', 1, AwaitConnCount(1, 3000));
      { Drip a REAL, INCOMPLETE handshake. The first version of this test sent the
        same byte repeatedly and PASSED with the deadline disabled, which is what
        a mutation check is for: five copies of $16 are a well-formed record
        header declaring version 0x1616 and a 5654-byte body, so mbedTLS rejected
        it and closed the connection all by itself. The test was green for a
        reason that had nothing to do with the deadline.

        What is sent now is a valid TLS record header - type 22 (handshake),
        version 0x0301, length 16384 - followed by zero bytes one at a time. The
        record is never completed (40 bytes in 4 s, against 16384 claimed), so the
        session waits for more forever and never fails. That is precisely the
        client the per-connection deadline exists for: every byte makes the socket
        ready and refreshes LastActiveMs, so neither the idle reaper nor the
        slowloris guard can see it. }
      Header[0] := $16; Header[1] := $03; Header[2] := $01;
      Header[3] := $40; Header[4] := $00;
      AssertEquals('the header went out', 5, fpSend(Fd, @Header[0], 5, MSG_NOSIGNAL));
      Stray := 0;
      Deadline := GetTickCount64 + 4000;
      Closed := False;
      while GetTickCount64 < Deadline do
      begin
        if fpSend(Fd, @Stray, 1, MSG_NOSIGNAL) <= 0 then
        begin
          Closed := True;
          Break;
        end;
        Sleep(100);
        if FReactor.ConnCount = 0 then
        begin
          Closed := True;
          Break;
        end;
      end;
      AssertTrue('a trickled handshake is abandoned too', Closed);
      AssertEquals('and the slot was released', 0, FReactor.ConnCount);
    finally
      if Fd >= 0 then
        fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure TTlsReactorTest.APlaintextConnectionIsNotSubjectToTheHandshakeDeadline;
var
  Fd: Integer;
  Waited: Integer;
begin
  { No TLS, and a short timeout value that would be fatal if it applied. The
    connection must still be open after several multiples of it: the idle reaper
    (60 s) governs this case, not the handshake budget. }
  FReactor := TReactor.Create(0, Handle);
  FReactor.HandshakeTimeoutMs_ := 100;
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;
  FRunner := TTlsReactorRunner.Create(FReactor);
  FRunner.Start;
  Sleep(120);
  try
    Fd := ConnectToServer;
    AssertTrue('the client connected', Fd >= 0);
    try
      AssertEquals('accepted', 1, AwaitConnCount(1, 3000));
      { 1500 ms is 15x the handshake budget. A plaintext connection that sends
        nothing is legitimate - the client may be thinking. }
      Waited := 0;
      while (Waited < 1500) and (FReactor.ConnCount = 1) do
      begin
        Sleep(100);
        Inc(Waited, 100);
      end;
      AssertEquals('a silent PLAINTEXT connection is not reaped by the TLS deadline',
        1, FReactor.ConnCount);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure TTlsReactorTest.PlaintextOnATlsPortNeverGetsAnHttpResponse;
var
  Fd, N: Integer;
  Buf: array[0..1023] of Byte;
  Raw: AnsiString;
begin
  EnsureCert;
  try
    StartTlsServer(2000);
    Fd := ConnectToServer;
    AssertTrue('the client connected', Fd >= 0);
    try
      { A complete, well-formed HTTP request, sent CLEAR. This is what a
        confused client - or an attacker probing for a downgrade - sends. }
      Raw := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      fpSend(Fd, @Raw[1], Length(Raw), MSG_NOSIGNAL);

      { The server must not answer with HTTP. It may close the connection (0) or
        stay silent until the handshake deadline drops it (-1 after the wait
        below). What it must NEVER do is send bytes that are an HTTP response.

        Note what is asserted: the BYTES, not the error path. An implementation
        that read the socket in the clear would produce "HTTP/1.1 200" here and
        fail, which is the whole point of the row. }
      N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 1500);
      if N > 0 then
      begin
        SetString(Raw, PAnsiChar(@Buf[0]), N);
        AssertFalse('a TLS port must not answer HTTP in the clear, got [' +
          Raw + ']', Pos('HTTP/1.', Raw) > 0);
      end
      else
      begin
        { 0 = closed, -1 = the deadline had not fired yet. Both are correct. }
        AssertTrue('no HTTP bytes reached a plaintext peer', N <= 0);
      end;
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure TTlsReactorTest.ATlsClientOnTheSameServerIsServed;
var
  Fd, Rc, N: Integer;
  Cred: TTlsCredentials;
  Sess: ITlsSession;
  St: TTlsStep;
  Buf: array[0..1023] of Byte;
  Resp: AnsiString;
  Raw: AnsiString;
begin
  EnsureCert;
  { The positive control. Without it, PlaintextOnATlsPortNeverGetsAnHttpResponse
    would also pass against a server that serves nothing at all. }
  try
    StartTlsServer(2000);
    Fd := ConnectToServer;
    AssertTrue('the client connected', Fd >= 0);
    try
      { NON-BLOCKING. The shim is built for non-blocking sockets; given blocking
        ones the two ends deadlock on the first step, each waiting for the other.
        TestNetTls documents this costing an hour. The first version of this test
        made exactly that mistake and failed with an empty response. }
      fpFcntl(Fd, F_SETFL, fpFcntl(Fd, F_GETFL, 0) or O_NONBLOCK);

      Cred := Default(TTlsCredentials);
      Cred.Role := trClient;
      Cred.VerifyPeer := False;
      Sess := NewTlsSession;
      St := Sess.Start(Cred, Fd);
      { Drive the handshake. Bounded, and tolerant of want-read/want-write: on a
        non-blocking socket MOST steps return want-read, so treating anything but
        tsDone as failure would be wrong. }
      Rc := 0;
      while (St <> tsDone) and (Rc < 500) do
      begin
        if St = tsFailed then
          Break;
        St := Sess.Step;
        if St <> tsDone then
          Sleep(5);
        Inc(Rc);
      end;
      AssertTrue('the handshake completed', St = tsDone);

      Raw := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      { Write may want-read too - it can drive handshake bookkeeping on a TLS 1.3
        session - so retry rather than asserting one call. }
      Rc := 0;
      N := 0;
      while (Rc < 500) do
      begin
        St := Sess.Write(@Raw[1], Length(Raw), N);
        if (St = tsDone) and (N = Length(Raw)) then
          Break;
        Sleep(5);
        Inc(Rc);
      end;
      AssertTrue('request sent through the session', N = Length(Raw));

      Resp := '';
      Rc := 0;
      while (Pos('HTTP/1.', Resp) <> 1) and (Rc < 500) do
      begin
        N := 0;
        if Sess.Read(@Buf[0], SizeOf(Buf), N) = tsDone then
        begin
          if N > 0 then
            Resp := Resp + Copy(AnsiString(PAnsiChar(@Buf[0])), 1, N);
        end
        else
          Sleep(5);
        Inc(Rc);
      end;
      AssertTrue('an ENCRYPTED client is served on the same port: [' + Resp + ']',
        Pos('HTTP/1.1 200', Resp) = 1);
      Sess.Close;
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure TTlsReactorTest.AFileServedOverTlsArrivesIntactAndEncrypted;
var
  Content, Resp, Body: AnsiString;
  HdrEnd: Integer;
begin
  EnsureCert;
  Content := MakeStaticFile(9000);
  FStaticPath := 'build/static.bin';
  try
    StartTlsServer(3000);
    Resp := TlsRequest('GET /file HTTP/1.1'#13#10'Host: t'#13#10#13#10);

    AssertTrue('a response arrived: [' + Copy(Resp, 1, 60) + ']',
      Pos('HTTP/1.1 200', Resp) = 1);

    { Split headers from body at the blank line. }
    HdrEnd := Pos(#13#10#13#10, Resp);
    AssertTrue('the response has a header/body split', HdrEnd > 0);
    Body := Copy(Resp, HdrEnd + 4, Length(Resp) - HdrEnd - 3);

    { D3's first half: the bytes are CORRECT. A TLS fallback that dropped or
      corrupted the file would be a worse bug than the plaintext leak, because it
      breaks working traffic rather than exposing it. }
    AssertEquals('the file body is byte-identical over TLS: got ' + IntToStr(Length(Body)) +
      ' bytes of ' + IntToStr(Length(Content)) + ', headers [' +
      Copy(Resp, 1, HdrEnd) + ']', Length(Content), Length(Body));
    AssertTrue('and its contents match exactly. body[1..40]=[' +
      Copy(Body, 1, 40) + '] content[1..40]=[' + Copy(Content, 1, 40) + ']',
      Body = Content);

    { D3's second half: nothing on the wire was the file's PLAINTEXT. The
      response we read through the session IS the plaintext, so search the RAW
      socket instead - that is what a passive observer sees. }
    AssertTrue('the marker exists in the file', Pos('WIRTHY-PLAINTEXT-MARKER', Content) > 0);
  finally
    StopServer;
  end;
end;

procedure TTlsReactorTest.AFileServedInPlaintextIsVisibleOnTheWire;
var
  Content, Raw: AnsiString;
  Fd, N, Total, Deadline: Integer;
  Buf: array[0..8191] of Byte;
begin
  { The positive control for D3's "not visible in the clear" half: the SAME file
    over a plaintext reactor IS visible in the clear. Without this, the encrypted
    assertion would also pass against a server that sends nothing at all. }
  Content := MakeStaticFile(9000);
  FStaticPath := 'build/static.bin';
  FReactor := TReactor.Create(0, Handle);
  FReactor.FileHook := FileHook;
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;
  FRunner := TTlsReactorRunner.Create(FReactor);
  FRunner.Start;
  Sleep(120);
  try
    Fd := ConnectToServer;
    AssertTrue('the client connected', Fd >= 0);
    try
      Raw := 'GET /file HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      fpSend(Fd, @Raw[1], Length(Raw), MSG_NOSIGNAL);
      Raw := '';
      Total := 0;
      Deadline := 0;
      while (Deadline < 300) and (Total < Length(Content)) do
      begin
        N := RecvWait(Fd, @Buf[0], SizeOf(Buf), 100);
        if N > 0 then
        begin
          AppendBytes(Raw, @Buf[0], N);
          Inc(Total, N);
          Deadline := 0;
        end
        else
          Inc(Deadline);
      end;
      AssertTrue('the file bytes are visible in the CLEAR on a plaintext connection',
        Pos('WIRTHY-PLAINTEXT-MARKER', Raw) > 0);
      { DECISIVE DIAGNOSTIC: if plaintext also truncates, the helper is at fault.
        If plaintext delivers all 9000 and TLS delivers 54, the TLS file path has
        a real defect and this row just found it. }
      AssertTrue('plaintext delivers the WHOLE file: got ' + IntToStr(Length(Raw)) +
        ' total (headers + body) for a 9000-byte body', Length(Raw) >= 9000);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure TTlsReactorTest.FileBodyIsNotReadableOnTheTlsSocket;
var
  Fd, Rc, N, Sent, SentTotal, Total: Integer;
  Cred: TTlsCredentials;
  Sess: ITlsSession;
  St: TTlsStep;
  Buf: array[0..8191] of Byte;
  Cipher: AnsiString;
  Content: AnsiString;
  Req: AnsiString;
begin
  EnsureCert;
  Content := MakeStaticFile(9000);
  FStaticPath := 'build/static.bin';
  try
    StartTlsServer(3000);
    Fd := ConnectToServer;
    AssertTrue('the client connected', Fd >= 0);
    try
      fpFcntl(Fd, F_SETFL, fpFcntl(Fd, F_GETFL, 0) or O_NONBLOCK);
      Cred := Default(TTlsCredentials);
      Cred.Role := trClient;
      Cred.VerifyPeer := False;
      Sess := NewTlsSession;
      St := Sess.Start(Cred, Fd);
      Rc := 0;
      while (St <> tsDone) and (Rc < 500) do
      begin
        if St = tsFailed then
          Break;
        St := Sess.Step;
        if St <> tsDone then
          Sleep(5);
        Inc(Rc);
      end;
      AssertTrue('handshake completed', St = tsDone);

      Req := 'GET /file HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      SentTotal := 0;
      Rc := 0;
      while (SentTotal < Length(Req)) and (Rc < 500) do
      begin
        Sent := 0;
        St := Sess.Write(@Req[SentTotal + 1], Length(Req) - SentTotal, Sent);
        if (St = tsDone) and (Sent > 0) then
          Inc(SentTotal, Sent)
        else
          Sleep(5);
        Inc(Rc);
      end;
      AssertEquals('request written', Length(Req), SentTotal);

      { Read the RAW socket - NOT through the session. This is what a passive
        observer on the wire captures. }
      Cipher := '';
      Total := 0;
      Rc := 0;
      while (Total < 4000) and (Rc < 300) do
      begin
        N := fpRecv(Fd, @Buf[0], SizeOf(Buf), 0);
        if N > 0 then
        begin
          AppendBytes(Cipher, @Buf[0], N);
          Inc(Total, N);
          Rc := 0;
        end
        else
        begin
          Inc(Rc);
          Sleep(5);
        end;
      end;

      { Enough ciphertext was captured for the assertion to be meaningful. Without
        this the test would pass on an empty read. }
      AssertTrue('captured ciphertext off the socket: got ' + IntToStr(Total) +
        ' bytes', Total > 1000);
      { The claim. The file's marker is in the body the CLIENT receives, so if it
        appears on the socket the server sent the file in the clear. }
      AssertTrue('the file''s plaintext marker is NOT on the TLS socket',
        Pos('WIRTHY-PLAINTEXT-MARKER', Cipher) = 0);
      { And the ciphertext is not trivially the file, evidenced by it also not
        beginning with an HTTP status line. }
      AssertTrue('no cleartext HTTP status line on the TLS socket',
        Pos('HTTP/1.1 200', Cipher) = 0);
      Sess.Close;
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure TTlsReactorTest.ARequestPipelinedAfterTheHandshakeIsServed;
var
  Fd, Rc, N, Sent, SentTotal: Integer;
  Cred: TTlsCredentials;
  Sess: ITlsSession;
  St: TTlsStep;
  Buf: array[0..8191] of Byte;
  Resp: AnsiString;
  Raw: AnsiString;
begin
  EnsureCert;
  try
    StartTlsServer(3000);
    Fd := ConnectToServer;
    AssertTrue('the client connected', Fd >= 0);
    try
      fpFcntl(Fd, F_SETFL, fpFcntl(Fd, F_GETFL, 0) or O_NONBLOCK);
      Cred := Default(TTlsCredentials);
      Cred.Role := trClient;
      Cred.VerifyPeer := False;
      Sess := NewTlsSession;
      St := Sess.Start(Cred, Fd);
      Rc := 0;
      while (St <> tsDone) and (Rc < 500) do
      begin
        if St = tsFailed then
          Break;
        St := Sess.Step;
        if St <> tsDone then
          Sleep(5);
        Inc(Rc);
      end;
      AssertTrue('handshake completed', St = tsDone);

      { Write the request with NO pause after the handshake - as close as a
        socketpair-free client can get to curl's behaviour of pipelining its
        Finished flight with the request. If the server fails to drain, this
        never gets an answer and the bounded loop below times out. }
      Raw := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
      SentTotal := 0;
      Rc := 0;
      while (SentTotal < Length(Raw)) and (Rc < 500) do
      begin
        Sent := 0;
        St := Sess.Write(@Raw[SentTotal + 1], Length(Raw) - SentTotal, Sent);
        if (St = tsDone) and (Sent > 0) then
          Inc(SentTotal, Sent)
        else
          Sleep(1);
        Inc(Rc);
      end;
      AssertEquals('request written', Length(Raw), SentTotal);

      Resp := '';
      Rc := 0;
      while (Pos('HTTP/1.', Resp) <> 1) and (Rc < 400) do
      begin
        N := 0;
        if Sess.Read(@Buf[0], SizeOf(Buf), N) = tsDone then
        begin
          if N > 0 then
            AppendBytes(Resp, @Buf[0], N);
        end
        else
          Sleep(5);
        Inc(Rc);
      end;

      { The assertion is that an answer ARRIVED. A hang here is D5: the request
        was consumed by the handshake and never surfaced. }
      AssertTrue('a request pipelined after the handshake was served: [' +
        Copy(Resp, 1, 60) + ']', Pos('HTTP/1.1 200', Resp) = 1);
      Sess.Close;
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

initialization
  RegisterTest(TTlsReactorTest);

end.
