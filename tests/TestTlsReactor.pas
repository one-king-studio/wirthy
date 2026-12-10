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
  HttpTypes, HttpParser, HttpResponse, NetTls, ServerHttpReactor;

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
    FReactor: TReactor;
    FRunner: TTlsReactorRunner;
    FPort: Integer;
    class procedure EnsureCert;
    { Build, listen and run a reactor with TLS on and a short handshake budget. }
    procedure StartTlsServer(AHandshakeTimeoutMs: Integer);
    procedure StopServer;
    function ConnectToServer: Integer;
    { Poll ConnCount until it reaches ATarget or the budget expires. Returns the
      value seen, so a failure message can say what it actually was. }
    function AwaitConnCount(ATarget: Integer; ATimeoutMs: Integer): Integer;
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

procedure TTlsReactorTest.StartTlsServer(AHandshakeTimeoutMs: Integer);
var
  Cred: TTlsCredentials;
begin
  FReactor := TReactor.Create(0, nil);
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
  FReactor := TReactor.Create(0, nil);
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

initialization
  RegisterTest(TTlsReactorTest);

end.
