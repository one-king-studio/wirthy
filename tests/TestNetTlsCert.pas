unit TestNetTlsCert;
{ Generating a self-signed certificate in process.

  WHY THIS SUITE EXISTS. A generator that returns two non-empty strings passes the
  most obvious assertion and produces material that parses nowhere - the PEM could
  be truncated, the version field could be the wrong encoding, the SAN could be
  malformed. None of that is visible without feeding the result to something that
  actually parses it. So the load-bearing tests are:
    - HandshakeCompletesWithAGeneratedCertificate: a real server session and a
      real client session complete over a socketpair using the generated pair.
    - TheGeneratedCertificateVerifiesAsItsOwnCA: a verifying client pinning the
      certificate succeeds, which proves the SAN and key are coherent.
    - ATwoBitKeyIsRaisedTo2048: the guard that stops us minting certificates no
      current client accepts for a reason that looks nothing like key size.

  openssl is a TEST-time tool only, and here it is used for INSPECTION (decoding
  what we generated), never to generate anything. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets, ctypes,
  Wirthy.HttpTypes, Wirthy.NetTls, Wirthy.NetTlsCert, Wirthy.ServerHttpReactor, Wirthy.HttpClient, Wirthy.NetTlsClient;

function system(command: PAnsiChar): cint; cdecl; external 'c' name 'system';

type
  TNetTlsCertTest = class(TTestCase)
  private
    class var FCert: TSelfSignedCert;
    class var FReady: Boolean;
    class var FError: string;
    procedure EnsureCert;
    { Drive a server and client session against each other over a socketpair.
      Returns True when both reach tsDone. }
    function Handshake(AVerify: Boolean; out ASteps: Integer): Boolean;
  published
    procedure GeneratesBothPemBlocks;
    procedure TheCertificateParsesAsX509;
    procedure TheKeyParsesAsAPrivateKey;
    { The SAN is what a modern client checks; the CN is legacy and ignored. }
    procedure TheCertificateCarriesItsSubjectAltNames;
    { 1024-bit keys are refused by every current TLS stack. }
    procedure ASmallKeyIsRaisedTo2048;
    { The whole point: the generated material actually works. }
    procedure HandshakeCompletesWithAGeneratedCertificate;
    { And it is USABLE for verification, not merely syntactically valid. }
    procedure TheGeneratedCertificateVerifiesAsItsOwnCA;
    { Two generations must differ - a shared key would be a catastrophic bug that
      "both strings are non-empty" would never catch. }
    procedure TwoGenerationsProduceDifferentKeys;
    { A missing common name is refused rather than producing a nameless cert. }
    procedure AnEmptyCommonNameIsRefused;
    { THE DEPLOYMENT CASE: enabling TLS with no certificate must produce a WORKING
      server, not one that accepts sockets and refuses them all. }
    procedure AReactorWithNoCertificateBootsAndServesTls;
    { Listen succeeding is NOT the claim. This is: a real TLS client completes a
      handshake against the GENERATED certificate and gets an HTTP answer. }
    procedure AGeneratedCertificateActuallyServesHttps;
  end;

implementation

function ReadWholeFile(const APath: string): string;
var
  F: TFileStream;
begin
  F := TFileStream.Create(APath, fmOpenRead or fmShareDenyWrite);
  try
    SetLength(Result, F.Size);
    if F.Size > 0 then
      F.ReadBuffer(Result[1], F.Size);
  finally
    F.Free;
  end;
end;

procedure TNetTlsCertTest.EnsureCert;
begin
  if FReady then
    Exit;
  if not GenerateLocalhostCert(FCert, FError) then
    raise Exception.Create('generation failed: ' + FError);
  FReady := True;
end;

procedure TNetTlsCertTest.GeneratesBothPemBlocks;
begin
  EnsureCert;
  AssertTrue('certificate has a PEM header',
    Pos('-----BEGIN CERTIFICATE-----', FCert.CertPem) > 0);
  AssertTrue('certificate has a PEM footer',
    Pos('-----END CERTIFICATE-----', FCert.CertPem) > 0);
  AssertTrue('key has a PEM header', Pos('-----BEGIN', FCert.KeyPem) > 0);
  AssertTrue('key has a PEM footer', Pos('-----END', FCert.KeyPem) > 0);
  { A 2048-bit certificate is ~1 KB of base64; a truncated one would be tiny. }
  AssertTrue('the certificate is a plausible size, was ' +
    IntToStr(Length(FCert.CertPem)), Length(FCert.CertPem) > 700);
  AssertTrue('the key is a plausible size, was ' +
    IntToStr(Length(FCert.KeyPem)), Length(FCert.KeyPem) > 700);
end;

procedure TNetTlsCertTest.TheCertificateParsesAsX509;
var
  Rc: Integer;
  Text: string;
begin
  { OPENSSL IS THE INSPECTOR HERE, not the generator: it decodes what mbedTLS
    wrote, which is the only way to catch a version field or a SAN encoding that
    our own parser might also be lenient about. }
  EnsureCert;
  ForceDirectories('build/tls');
  with TFileStream.Create('build/tls/gen-inspect-cert.pem', fmCreate) do
  try
    WriteBuffer(FCert.CertPem[1], Length(FCert.CertPem));
  finally
    Free;
  end;
  Rc := system('openssl x509 -in build/tls/gen-inspect-cert.pem -noout ' +
    '-text > build/tls/gen-inspect.txt 2>&1');
  AssertEquals('openssl rejects a certificate it cannot parse', 0, Rc);
  Text := ReadWholeFile('build/tls/gen-inspect.txt');
  { Version 3 is required for the SAN extension to be legal. mbedTLS encodes it
    as an index, so passing the human "3" produces an invalid version - this
    asserts the encoding, not just that a file exists. }
  AssertTrue('the certificate is X.509 v3, got: ' +
    Copy(Text, 1, 120), Pos('Version: 3', Text) > 0);
end;

procedure TNetTlsCertTest.TheKeyParsesAsAPrivateKey;
var
  Rc: Integer;
begin
  EnsureCert;
  with TFileStream.Create('build/tls/gen-inspect-key.pem', fmCreate) do
  try
    WriteBuffer(FCert.KeyPem[1], Length(FCert.KeyPem));
  finally
    Free;
  end;
  Rc := system('openssl pkey -in build/tls/gen-inspect-key.pem -noout ' +
    '> build/tls/gen-key.txt 2>&1');
  AssertEquals('openssl rejects a key it cannot parse', 0, Rc);
end;

procedure TNetTlsCertTest.TheCertificateCarriesItsSubjectAltNames;
var
  Text: string;
begin
  EnsureCert;
  Text := ReadWholeFile('build/tls/gen-inspect.txt');
  AssertTrue('DNS:localhost is in the SAN', Pos('DNS:localhost', Text) > 0);
  AssertTrue('IP 127.0.0.1 is in the SAN', Pos('IP Address:127.0.0.1', Text) > 0);
end;

procedure TNetTlsCertTest.ASmallKeyIsRaisedTo2048;
var
  C: TSelfSignedCert;
  Err: string;
  Rc: Integer;
  Text: string;
begin
  Err := '';
  AssertTrue('generation succeeds: ' + Err,
    GenerateSelfSignedCert('tiny', 'DNS:tiny', 512, 30, C, Err));
  with TFileStream.Create('build/tls/gen-tiny.pem', fmCreate) do
  try
    WriteBuffer(C.CertPem[1], Length(C.CertPem));
  finally
    Free;
  end;
  Rc := system('openssl x509 -in build/tls/gen-tiny.pem -noout -text ' +
    '> build/tls/gen-tiny.txt 2>&1');
  AssertEquals('the raised certificate parses', 0, Rc);
  Text := ReadWholeFile('build/tls/gen-tiny.txt');
  { 2048 bits, not 512: a too-small key produces a certificate every current stack
    refuses, and the failure surfaces as an opaque handshake error. }
  AssertTrue('the key was raised to 2048 bits, got: ' +
    Copy(Text, 1, 200), Pos('2048 bit', Text) > 0);
end;

function TNetTlsCertTest.Handshake(AVerify: Boolean; out ASteps: Integer): Boolean;
var
  Pair: array[0..1] of cint;
  Srv, Cli: ITlsSession;
  SrvCred, CliCred: TTlsCredentials;
  SrvSt, CliSt: TTlsStep;
  I: Integer;
begin
  Result := False;
  ASteps := 0;
  EnsureCert;
  AssertTrue('socketpair', fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pair[0]) = 0);

  { NON-BLOCKING, because the shim is built for non-blocking sockets: with blocking
    ones the two ends deadlock on the first step, each waiting for the other. This
    is not a detail - my first version left them blocking and the suite HUNG rather
    than failing, which is the worst way for a test to break. TestNetTls records
    the same hour of confusion. }
  fpFcntl(Pair[0], F_SETFL, fpFcntl(Pair[0], F_GETFL, 0) or O_NONBLOCK);
  fpFcntl(Pair[1], F_SETFL, fpFcntl(Pair[1], F_GETFL, 0) or O_NONBLOCK);

  SrvCred := Default(TTlsCredentials);
  SrvCred.Role := trServer;
  SrvCred.CertPem := FCert.CertPem;
  SrvCred.KeyPem := FCert.KeyPem;

  CliCred := Default(TTlsCredentials);
  CliCred.Role := trClient;
  CliCred.VerifyPeer := AVerify;
  if AVerify then
  begin
    CliCred.CaPem := FCert.CertPem;
    CliCred.Host := 'localhost';
  end;

  Srv := NewTlsSession;
  Cli := NewTlsSession;
  try
    SrvSt := Srv.Start(SrvCred, Pair[0]);
    CliSt := Cli.Start(CliCred, Pair[1]);

    for I := 0 to 200 do
    begin
      if SrvSt <> tsDone then
        SrvSt := Srv.Step;
      if CliSt <> tsDone then
        CliSt := Cli.Step;
      Inc(ASteps);
      if (SrvSt = tsDone) and (CliSt = tsDone) then
        Exit(True);
      if (SrvSt = tsFailed) or (CliSt = tsFailed) then
        Exit(False);
    end;
  finally
    Srv.Close;
    Cli.Close;
    fpClose(Pair[0]);
    fpClose(Pair[1]);
  end;
end;

procedure TNetTlsCertTest.HandshakeCompletesWithAGeneratedCertificate;
var
  Steps: Integer;
begin
  { This is the test that proves the generator works. Everything cheaper - "the
    strings are non-empty", "openssl parses it" - would pass for material that
    cannot handshake because the key does not match the certificate. }
  AssertTrue('a generated certificate completes a handshake',
    Handshake(False, Steps));
  AssertTrue('in a plausible number of steps, was ' + IntToStr(Steps),
    (Steps > 0) and (Steps < 200));
end;

procedure TNetTlsCertTest.TheGeneratedCertificateVerifiesAsItsOwnCA;
var
  Steps: Integer;
begin
  { Verifying, not just handshaking: this proves the SAN and the key are coherent,
    which a non-verifying handshake would not. }
  AssertTrue('the certificate verifies against itself as CA',
    Handshake(True, Steps));
end;

procedure TNetTlsCertTest.TwoGenerationsProduceDifferentKeys;
var
  A, B: TSelfSignedCert;
  Err: string;
begin
  Err := '';
  AssertTrue('first: ' + Err, GenerateLocalhostCert(A, Err));
  AssertTrue('second: ' + Err, GenerateLocalhostCert(B, Err));
  { A shared key across processes would be a catastrophic bug - and one that
    "both strings are non-empty" would never reveal. }
  AssertTrue('keys differ between generations', A.KeyPem <> B.KeyPem);
  AssertTrue('certificates differ between generations', A.CertPem <> B.CertPem);
end;

procedure TNetTlsCertTest.AnEmptyCommonNameIsRefused;
var
  C: TSelfSignedCert;
  Err: string;
begin
  Err := '';
  AssertFalse('an empty CN is refused',
    GenerateSelfSignedCert('', 'DNS:x', 2048, 30, C, Err));
  AssertTrue('with a reason', Err <> '');
end;

type
  { Runs the reactor so a client has a real TLS listener to talk to. }
  TReactorRunner = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  { TRequestHandler is a method reference (`of object`), so the handler must be a
    method. A standalone function does not satisfy it - and the failure is a type
    error at the Create call, not at the call site a reader would expect. }
  THarnessHandler = class
  public
    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
  end;

constructor TReactorRunner.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FReactor := AReactor;
end;

procedure TReactorRunner.Execute;
begin
  try
    FReactor.Run;
  except
    { A terminating reactor may raise; the assertions are on the client. }
  end;
end;

function THarnessHandler.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := 'generated'#10;
  Result := True;
end;

procedure TNetTlsCertTest.AReactorWithNoCertificateBootsAndServesTls;
var
  R: TReactor;
  H: THarnessHandler;
begin
  { An EMPTY CertPem with TLS on: the reactor must generate at boot. Before this,
    Start raised for every connection and the server accepted then closed - a
    configuration that looks enabled and serves nothing.
    Listen is the assertion: it FAILS when generation fails, and it is where the
    one-off cost is paid, so it is the honest place to test. }
  H := THarnessHandler.Create;
  R := TReactor.Create(0, H.Handle);
  try
    R.TlsEnabled := True;
    { Deliberately left empty. }
    AssertTrue('a reactor with TLS on and no certificate must still listen',
      R.Listen);
    AssertTrue('and it must have minted a port', R.BoundPort > 0);
  finally
    R.Free;
    H.Free;
  end;
end;

procedure TNetTlsCertTest.AGeneratedCertificateActuallyServesHttps;
var
  R: TReactor;
  H: THarnessHandler;
  Runner: TReactorRunner;
  C: THttpClient;
  Resp: THttpClientResponse;
  Err: string;
begin
  Err := '';
  H := THarnessHandler.Create;
  R := TReactor.Create(0, H.Handle);
  Runner := nil;
  C := nil;
  try
    { TLS ON, certificate EMPTY: the reactor must mint one at boot. }
    R.TlsEnabled := True;
    AssertTrue('Listen', R.Listen);
    AssertTrue('a port was bound', R.BoundPort > 0);

    Runner := TReactorRunner.Create(R);
    Runner.Start;
    Sleep(200);

    C := THttpClient.Create(4000, 4000);
    { Insecure: the generated certificate is ephemeral, so a test cannot pin the
      bytes in advance. What is being proved here is that the generated pair is
      COHERENT ENOUGH TO SERVE - a key that did not match its certificate would
      fail the handshake even with verification off, because the server cannot
      complete CertificateVerify. }
    C.TlsPolicy := InsecureTlsClientPolicy;
    AssertTrue('an https request is answered with the GENERATED certificate: ' + Err,
      C.Get('https://127.0.0.1:' + IntToStr(R.BoundPort) + '/health', Resp, Err));
    AssertEquals('status', 200, Resp.Status);
    AssertEquals('body', 'generated'#10, Resp.Body);
  finally
    C.Free;
    if R <> nil then
      R.Stop;
    if Runner <> nil then
    begin
      Runner.WaitFor;
      Runner.Free;
    end;
    R.Free;
    H.Free;
  end;
end;

initialization
  RegisterTest(TNetTlsCertTest);
end.
