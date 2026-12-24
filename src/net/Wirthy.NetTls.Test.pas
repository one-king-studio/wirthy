unit Wirthy.NetTls.Test;
{ Tests for the mbedTLS shim.

  WHY THESE EXIST. Every TLS bug this session was found BY HAND: the missing
  OnReadable guard, the over-broad OnWritable guard, the seven-parameter
  pk_parse_key, the misaligned contexts. None would have survived a test that
  drives a handshake. That is the whole argument for this unit.

  The load-bearing test is HandshakeCompletesOverSocketpair: it runs a real
  server and client session against each other over a socketpair and asserts
  both reach tsDone. It needs the client CA chain, which was previously
  unimplemented and refused outright - wiring it was a prerequisite for testing
  anything at all. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets, ctypes,
  { NetTlsClient for the client trust POLICY: V4 asserts the default is verifying. }
  Wirthy.NetTls, Wirthy.NetTlsClient;

{ system(3). FPC's BaseUnix does not export the C entry point, so declare it:
  openssl is a TEST-time tool only and the framework needs none at build or run
  time. }
function system(command: PAnsiChar): cint; cdecl; external 'c' name 'system';

type
  TNetTlsTest = class(TTestCase)
  private
    { CLASS variables, all three. FHaveCert was a class var while the PEMs were
      instance fields: the first test populated its own copy and set the flag, so
      every LATER test instance saw "already done" and used EMPTY strings - which
      surfaced as "a TLS server needs a certificate". The cache flag and the data
      it guards must live at the same scope. }
    class var FCertPem: string;
    class var FKeyPem: string;
    class var FHaveCert: Boolean;
    class var FHaveRsaKey: Boolean;
    procedure EnsureCert;
    procedure EnsureRsaKey;
    function ServerCred: TTlsCredentials;
    function ClientCred(VerifyPeer: Boolean): TTlsCredentials;
    { Drive a server and client session against each other over AF_UNIX sockets
      until both finish or the step budget runs out. Returns True when both
      reached tsDone. }
    function RunHandshake(AVerifyPeer: Boolean;
      out AServerSteps, AClientSteps: Integer): Boolean;
  published
    procedure LinksAndCallsMbedtls;
    procedure CertificatePemParses;
    procedure GarbagePemIsRejected;
    procedure HandshakeCompletesOverSocketpair;
    procedure HandshakeYieldsRatherThanSpins;
    procedure DataSurvivesTheRoundTrip;
    procedure VerifyingClientWithoutCaRaises;
    { A handshake driven entirely from a NON-MAIN thread: proves the TLS path has
      no thread affinity and that the locks around the process-global DRBG and
      credential cache do not deadlock when taken off the main thread.

      DELIBERATELY ONE WORKER. Concurrency beyond one thread is NOT currently
      safe in this process - see the note on mbedTLS threading in NetTls.pas. A
      test with eight workers crashed the heap on the refcount race that was
      fixed, and then failed handshakes outright on the remaining shared-key
      problem, which cannot be fixed in our code. }

    procedure AHandshakeFromAWorkerThreadSucceeds;
    { C4: credentials are parsed ONCE and shared. Measured at -3.2 KB/conn and
      never asserted, which is the difference between a matrix row and a claim. }
    procedure CredentialsAreParsedOnceNotPerConnection;
    { V4: verification is ON by default, so a caller who says nothing gets a
      verifying client. }
    procedure VerificationIsOnByDefault;

    { THE MEMORY BIO. These are the safety surface, not a convenience: they are
      the specification a memory-mode session must satisfy. Each one fails
      against a naive implementation. }
    procedure AHandshakeCompletesOverMemory;
    procedure DataSurvivesTheRoundTripOverMemory;
    { HAZARD 1, truncation: a bare transport EOF is NOT a clean close. }
    procedure ATransportEofIsNotACleanClose;
    { HAZARD 3/4, backpressure: the buffer refuses rather than growing. }
    procedure TheCarryBufferRefusesPastItsCap;
    { HAZARD 2, borrow vs copy: a slice fed and then overwritten is fine. }
    procedure FeedingCopiesSoTheCallersSliceCanDie;

    { THE RSA-OAEP HELPER. Fails against PKCS#1 v1.5 padding, against a key that
      did not parse, and against a plaintext the modulus cannot hold - so it is
      checked by DECRYPTING with openssl, not by asserting the length. }
    procedure RsaOaepEncryptRoundTripsThroughOpenssl;
    procedure RsaOaepEncryptIsRepeatableAndDiffers;
    procedure RsaOaepEncryptRefusesABadKey;
    procedure RsaOaepEncryptRefusesAnOversizedPlaintext;
  end;

implementation

procedure TNetTlsTest.EnsureRsaKey;
var
  Rc: Integer;
begin
  if FHaveRsaKey then
    Exit;
  Rc := system('mkdir -p build/tls 2>/dev/null && rm -f build/tls/rsa-key.pem ' +
    'build/tls/rsa-pub.pem && ' +
    'openssl genrsa -out build/tls/rsa-key.pem 2048 > /dev/null 2>&1 && ' +
    'openssl rsa -in build/tls/rsa-key.pem -pubout ' +
    '-out build/tls/rsa-pub.pem > /dev/null 2>&1');
  if (Rc <> 0) or (not FileExists('build/tls/rsa-pub.pem')) then
    raise Exception.Create(
      'TestNetTls: could not generate an RSA keypair with openssl');
  FHaveRsaKey := True;
end;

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

procedure TNetTlsTest.EnsureCert;
var
  Rc: Integer;
begin
  if FHaveCert then
    Exit;
  { A throwaway pair in the build tree. openssl is a TEST-time tool only. }
  { system(3) via ctypes: FPC exposes no fpSystem. openssl is a TEST-time tool
    only; the framework needs none at build or run time. }
  { subjectAltName is REQUIRED, not decoration. Modern verification ignores the
    legacy CN entirely and matches only SAN entries, so a CN-only certificate
    fails every verifying client - which looked like a broken handshake for
    several runs. }
  Rc := system('mkdir -p build/tls 2>/dev/null && rm -f build/tls/cert.pem ' +
    'build/tls/key.pem && ' +
    'openssl req -x509 -newkey rsa:2048 -keyout build/tls/key.pem ' +
    '-out build/tls/cert.pem -days 365 -nodes -subj "/CN=localhost" ' +
    '-addext "subjectAltName=DNS:localhost,IP:127.0.0.1" ' +
    '> /dev/null 2>&1');
  if (Rc <> 0) or (not FileExists('build/tls/cert.pem')) then
    raise Exception.Create(
      'TestNetTls: could not generate a test certificate with openssl');
  FCertPem := ReadWholeFile('build/tls/cert.pem');
  FKeyPem := ReadWholeFile('build/tls/key.pem');
  FHaveCert := True;
end;

function TNetTlsTest.ServerCred: TTlsCredentials;
begin
  EnsureCert;
  Result := Default(TTlsCredentials);
  Result.Role := trServer;
  Result.CertPem := FCertPem;
  Result.KeyPem := FKeyPem;
end;

function TNetTlsTest.ClientCred(VerifyPeer: Boolean): TTlsCredentials;
begin
  EnsureCert;
  Result := Default(TTlsCredentials);
  Result.Role := trClient;
  Result.VerifyPeer := VerifyPeer;
  if VerifyPeer then
  begin
    { The server's certificate is self-signed, so the server IS its own CA. }
    Result.CaPem := FCertPem;
    Result.Host := 'localhost';
  end;
end;

function TNetTlsTest.RunHandshake(AVerifyPeer: Boolean;
  out AServerSteps, AClientSteps: Integer): Boolean;
var
  Pair: array[0..1] of cint;
  Srv, Cli: ITlsSession;
  SrvSt, CliSt: TTlsStep;
  I: Integer;
begin
  Result := False;
  AServerSteps := 0;
  AClientSteps := 0;

  if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pair[0]) <> 0 then
    Exit;
  try
    { NON-BLOCKING, because the shim is built for non-blocking sockets: with
      blocking ones the two ends deadlock on the first step waiting for each
      other. That cost an hour of confusion in scratch work. }
    fpFcntl(Pair[0], F_SETFL, fpFcntl(Pair[0], F_GETFL, 0) or O_NONBLOCK);
    fpFcntl(Pair[1], F_SETFL, fpFcntl(Pair[1], F_GETFL, 0) or O_NONBLOCK);

    Srv := NewTlsSession;
    Cli := NewTlsSession;

    SrvSt := Srv.Start(ServerCred, Pair[0]);
    CliSt := Cli.Start(ClientCred(AVerifyPeer), Pair[1]);

    for I := 1 to 200 do
    begin
      if SrvSt <> tsDone then
      begin
        SrvSt := Srv.Step;
        Inc(AServerSteps);
      end;
      if CliSt <> tsDone then
      begin
        CliSt := Cli.Step;
        Inc(AClientSteps);
      end;
      if (SrvSt = tsDone) and (CliSt = tsDone) then
        Exit(True);
      if (SrvSt = tsFailed) or (CliSt = tsFailed) then
        Exit(False);
    end;
  finally
    fpClose(Pair[0]);
    fpClose(Pair[1]);
  end;
end;

procedure TNetTlsTest.LinksAndCallsMbedtls;
begin
  { CALLS the functions, not merely declares them. A program that omits the call
    links cleanly and contains zero mbedTLS symbols - a false positive that
    nearly passed for success during the first link experiment. }
  AssertEquals('mbedTLS version number', Cardinal(50726656), MbedTlsVersionNumber);
  AssertEquals('mbedTLS version text', '3.6.7', MbedTlsVersionText);
end;

procedure TNetTlsTest.CertificatePemParses;
begin
  EnsureCert;
  AssertTrue('a certificate was produced', Length(FCertPem) > 0);
  AssertTrue('and a key', Length(FKeyPem) > 0);
  AssertTrue('it is PEM', Pos('-----BEGIN CERTIFICATE-----', FCertPem) = 1);
  { Parse directly rather than via Start: Start needs a real descriptor, and the
    process-wide credential cache means a second Start would not re-parse at all. }
  AssertEquals('the certificate parses',
    0, TlsParseCertForTest(PAnsiChar(AnsiString(FCertPem)), Length(FCertPem)));
  AssertEquals('the key parses',
    0, TlsParseKeyForTest(PAnsiChar(AnsiString(FKeyPem)), Length(FKeyPem)));
end;

procedure TNetTlsTest.GarbagePemIsRejected;
var
  Cred: TTlsCredentials;
  Raised: Boolean;
begin
  Cred := ServerCred;
  Cred.CertPem := 'not a certificate at all';
  { Parse directly: the credential cache is process-global and parsed once, so
    corrupting a credential and calling Start would exercise the CACHE, not the
    parser. }
  Raised := TlsParseCertForTest(PAnsiChar(AnsiString(Cred.CertPem)),
    Length(Cred.CertPem)) <> 0;
  { Silently accepting a bad certificate would fail at the first handshake
    instead, where the cause is far less obvious. }
  AssertTrue('a non-PEM certificate is rejected by the parser', Raised);
end;

procedure TNetTlsTest.HandshakeCompletesOverSocketpair;
var
  SrvSteps, CliSteps: Integer;
begin
  { THE test. A real server session and a real client session, exchanging real
    records over a socketpair, until both report tsDone. }
  AssertTrue('both sessions reach tsDone',
    RunHandshake(True, SrvSteps, CliSteps));
  AssertTrue('the server took at least one step', SrvSteps >= 1);
  AssertTrue('the client took at least one step', CliSteps >= 1);
end;

procedure TNetTlsTest.HandshakeYieldsRatherThanSpins;
var
  SrvSteps, CliSteps: Integer;
begin
  AssertTrue('handshake completed', RunHandshake(True, SrvSteps, CliSteps));
  { YIELDS, it does not spin. The reference shim loops on handshake() until it
    returns non-want, which on a non-blocking fd is a 100% CPU spin. A step-driven
    handshake finishes in a small, bounded number of calls; a spin would either
    never finish or take orders of magnitude more. Asserting the COUNT rather
    than wall time keeps the test deterministic on a loaded machine. }
  AssertTrue('server steps are bounded, got ' + IntToStr(SrvSteps),
    SrvSteps < 40);
  AssertTrue('client steps are bounded, got ' + IntToStr(CliSteps),
    CliSteps < 40);
end;

procedure TNetTlsTest.DataSurvivesTheRoundTrip;
var
  Pair: array[0..1] of cint;
  Srv, Cli: ITlsSession;
  SrvSt, CliSt: TTlsStep;
  I, N: Integer;
  Plain, Back: array[0..63] of Byte;
  PlainLen: Integer;
  Sent, Got: Integer;
begin
  Plain[0] := Ord('h'); Plain[1] := Ord('i');
  PlainLen := 2;
  Sent := 0;
  Got := 0;

  AssertTrue('socketpair', fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pair[0]) = 0);
  try
    fpFcntl(Pair[0], F_SETFL, fpFcntl(Pair[0], F_GETFL, 0) or O_NONBLOCK);
    fpFcntl(Pair[1], F_SETFL, fpFcntl(Pair[1], F_GETFL, 0) or O_NONBLOCK);
    Srv := NewTlsSession;
    Cli := NewTlsSession;
    SrvSt := Srv.Start(ServerCred, Pair[0]);
    CliSt := Cli.Start(ClientCred(True), Pair[1]);
    for I := 1 to 200 do
    begin
      if SrvSt <> tsDone then SrvSt := Srv.Step;
      if CliSt <> tsDone then CliSt := Cli.Step;
      if (SrvSt = tsDone) and (CliSt = tsDone) then Break;
      if (SrvSt = tsFailed) or (CliSt = tsFailed) then
        Fail('handshake failed before the round trip');
    end;
    AssertTrue('handshake done', (SrvSt = tsDone) and (CliSt = tsDone));

    { Client writes, server reads, both stepping as needed. }
    for I := 1 to 50 do
    begin
      if Sent < PlainLen then
        if Cli.Write(@Plain[Sent], PlainLen - Sent, N) = tsDone then
          Inc(Sent, N);
      if Got < PlainLen then
        if Srv.Read(@Back[Got], SizeOf(Back) - Got, N) = tsDone then
          Inc(Got, N);
      if (Sent >= PlainLen) and (Got >= PlainLen) then
        Break;
      SrvSt := Srv.Step;
      CliSt := Cli.Step;
    end;

    AssertEquals('server received the whole payload', PlainLen, Got);
    AssertEquals('and it matches', Integer(Plain[0]), Integer(Back[0]));
    AssertEquals('byte for byte', Integer(Plain[1]), Integer(Back[1]));
  finally
    fpClose(Pair[0]);
    fpClose(Pair[1]);
  end;
end;

procedure TNetTlsTest.VerifyingClientWithoutCaRaises;
var
  Cred: TTlsCredentials;
  Raised: Boolean;
begin
  Cred := Default(TTlsCredentials);
  Cred.Role := trClient;
  Cred.VerifyPeer := True;   { but no CaPem }
  Raised := False;
  try
    NewTlsSession.Start(Cred, -1);
  except
    on E: Exception do
      Raised := True;
  end;
  { Verifying against an EMPTY chain fails every connection, and the error looks
    like a bad server certificate rather than a missing CA. Refuse up front. }
  AssertTrue('a verifying client with no CA raises', Raised);
end;

type
  { One worker thread, doing its own socketpair handshake from given material. }
  THandshakeWorker = class(TThread)
  private
    FCertPem, FKeyPem: string;
  protected
    procedure Execute; override;
  public
    Ok: Boolean;
    FailReason: string;
    constructor Create(const ACertPem, AKeyPem: string);
  end;

constructor THandshakeWorker.Create(const ACertPem, AKeyPem: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FCertPem := ACertPem;
  FKeyPem := AKeyPem;
  Ok := False;
  FailReason := '';
end;

procedure THandshakeWorker.Execute;
var
  Pair: array[0..1] of cint;
  Srv, Cli: ITlsSession;
  SrvCred, CliCred: TTlsCredentials;
  SrvSt, CliSt: TTlsStep;
  I: Integer;
begin
  if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pair[0]) <> 0 then
  begin
    FailReason := 'socketpair failed';
    Exit;
  end;
  fpFcntl(Pair[0], F_SETFL, fpFcntl(Pair[0], F_GETFL, 0) or O_NONBLOCK);
  fpFcntl(Pair[1], F_SETFL, fpFcntl(Pair[1], F_GETFL, 0) or O_NONBLOCK);

  SrvCred := Default(TTlsCredentials);
  SrvCred.Role := trServer;
  SrvCred.CertPem := FCertPem;
  SrvCred.KeyPem := FKeyPem;

  CliCred := Default(TTlsCredentials);
  CliCred.Role := trClient;
  CliCred.VerifyPeer := False;

  Srv := NewTlsSession;
  Cli := NewTlsSession;
  try
    SrvSt := Srv.Start(SrvCred, Pair[0]);
    CliSt := Cli.Start(CliCred, Pair[1]);
    for I := 0 to 400 do
    begin
      if SrvSt <> tsDone then
        SrvSt := Srv.Step;
      if CliSt <> tsDone then
        CliSt := Cli.Step;
      if (SrvSt = tsDone) and (CliSt = tsDone) then
      begin
        Ok := True;
        Exit;
      end;
      if (SrvSt = tsFailed) or (CliSt = tsFailed) then
      begin
        FailReason := 'step failed: ' + Srv.LastError + ' / ' + Cli.LastError;
        Exit;
      end;
    end;
    FailReason := 'step budget exhausted';
  finally
    Srv.Close;
    Cli.Close;
    fpClose(Pair[0]);
    fpClose(Pair[1]);
  end;
end;

procedure TNetTlsTest.AHandshakeFromAWorkerThreadSucceeds;
const
  { One worker, repeated: a handshake per round on a NON-main thread. See the
    comment above for why this is not a concurrency test. }
  Workers = 1;
  Rounds = 5;
var
  Threads: array[0..Workers - 1] of THandshakeWorker;
  I, R, Failed: Integer;
  First: string;
begin
  EnsureCert;
  AssertTrue('TLS linking sanity', MbedTlsVersionNumber > 0);

  { ROUNDS rather than one pass, because this exercises the off-main-thread path
    repeatedly: the failure this would have caught is a DEADLOCK, which one round
    could miss by luck. }
  Failed := 0;
  First := '';
  for R := 1 to Rounds do
  begin
    for I := 0 to Workers - 1 do
      Threads[I] := THandshakeWorker.Create(FCertPem, FKeyPem);
    for I := 0 to Workers - 1 do
      Threads[I].Start;
    for I := 0 to Workers - 1 do
    begin
      Threads[I].WaitFor;
      if not Threads[I].Ok then
      begin
        Inc(Failed);
        if First = '' then
          First := Threads[I].FailReason;
      end;
      Threads[I].Free;
    end;
  end;

  AssertEquals('every thread-driven handshake completed; first failure: ' + First,
    0, Failed);
end;

{ C4. The counter is process-global, so this asserts a DELTA around several
  handshakes with the SAME material: if credentials were parsed per connection the
  delta would equal the connection count. }
procedure TNetTlsTest.CredentialsAreParsedOnceNotPerConnection;
var
  Before, After: Integer;
  Steps, Dummy: Integer;
  I: Integer;
begin
  EnsureCert;
  { One handshake first, so the parse (if it has not happened yet) is paid
    OUTSIDE the measured window. }
  AssertTrue('warm-up handshake', RunHandshake(False, Steps, Dummy));

  Before := TlsCertParseCount;
  for I := 1 to 5 do
    AssertTrue('handshake ' + IntToStr(I), RunHandshake(False, Steps, Dummy));
  After := TlsCertParseCount;

  { Five more handshakes with identical material must re-parse NOTHING. }
  AssertEquals('credentials were not re-parsed for any of 5 connections',
    Before, After);
end;

{ V4. A default-constructed client must VERIFY - a caller who says nothing about
  TLS policy gets the safe behaviour, not the permissive one. }
procedure TNetTlsTest.VerificationIsOnByDefault;
var
  P: TTlsClientPolicy;
  Cred: TTlsCredentials;
  Err: string;
begin
  EnsureCert;
  Err := '';
  P := DefaultTlsClientPolicy;
  AssertTrue('chain verification is on', P.VerifyChain);
  AssertTrue('host verification is on', P.VerifyHost);

  { And the credentials it produces carry VerifyPeer, which is what mbedTLS
    actually acts on. A policy field nobody reads would pass the assertions above
    and change nothing. }
  AssertTrue('resolves credentials: ' + Err,
    ResolveClientCredentials(P, 'localhost', Cred, Err));
  AssertTrue('the policy reaches VerifyPeer', Cred.VerifyPeer);

  { The explicit escape hatch must be a DIFFERENT constructor, not a default. }
  P := InsecureTlsClientPolicy;
  AssertFalse('insecure is opt-in', P.VerifyChain);
end;


{ ---- memory BIO tests ---------------------------------------------------- }

{ Drive two memory sessions until both handshakes complete, shuttling ciphertext
  between them the way a reactor would: feed what the other produced, drain what
  this one produced. Returns True when both reached tsDone. }
function RunMemoryHandshake(const AServerCred,
  AClientCred: TTlsCredentials): Boolean;
var
  Srv, Cli: ITlsMemorySession;
  SrvSt, CliSt: TTlsStep;
  I: Integer;
  Buf: array[0..8191] of Byte;
  N: PtrUInt;
begin
  Result := False;
  Srv := NewTlsMemorySession;
  Cli := NewTlsMemorySession;
  SrvSt := Srv.StartMemory(AServerCred);
  CliSt := Cli.StartMemory(AClientCred);
  for I := 1 to 400 do
  begin
    if SrvSt <> tsDone then
      SrvSt := Srv.Step;
    if CliSt <> tsDone then
      CliSt := Cli.Step;
    { server -> client }
    while Srv.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
      if not Cli.FeedCiphertext(@Buf[0], N) then
        Exit(False);
    { client -> server }
    while Cli.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
      if not Srv.FeedCiphertext(@Buf[0], N) then
        Exit(False);
    if (SrvSt = tsDone) and (CliSt = tsDone) then
      Exit(True);
    if (SrvSt = tsFailed) or (CliSt = tsFailed) then
      Exit(False);
  end;
end;

procedure TNetTlsTest.AHandshakeCompletesOverMemory;
begin
  EnsureCert;
  AssertTrue('a handshake completes with no socket at all',
    RunMemoryHandshake(ServerCred, ClientCred(True)));
end;

procedure TNetTlsTest.DataSurvivesTheRoundTripOverMemory;
var
  Srv, Cli: ITlsMemorySession;
  SrvSt, CliSt: TTlsStep;
  I, Sent, Got: Integer;
  Buf: array[0..8191] of Byte;
  N: PtrUInt;
  Plain, Back: array[0..63] of Byte;
begin
  EnsureCert;
  Plain[0] := Ord('h'); Plain[1] := Ord('i');
  Sent := 0; Got := 0;
  Srv := NewTlsMemorySession;
  Cli := NewTlsMemorySession;
  SrvSt := Srv.StartMemory(ServerCred);
  CliSt := Cli.StartMemory(ClientCred(True));
  for I := 1 to 400 do
  begin
    if SrvSt <> tsDone then SrvSt := Srv.Step;
    if CliSt <> tsDone then CliSt := Cli.Step;
    while Srv.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
      if not Cli.FeedCiphertext(@Buf[0], N) then Break;
    while Cli.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
      if not Srv.FeedCiphertext(@Buf[0], N) then Break;
    if (SrvSt = tsDone) and (CliSt = tsDone) then Break;
  end;
  AssertTrue('handshake done', (SrvSt = tsDone) and (CliSt = tsDone));

  for I := 1 to 100 do
  begin
    if Sent < 2 then
      if Cli.Write(@Plain[Sent], 2 - Sent, Got) = tsDone then
        Inc(Sent, Got);
    while Cli.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
      Srv.FeedCiphertext(@Buf[0], N);
    if (Got < 2) and (Srv.Read(@Back[Got], SizeOf(Back) - Got, Got) = tsDone) then
      Got := Got;
    if Sent >= 2 then
    begin
      { read whatever has arrived }
      if Srv.Read(@Back[0], 2, Got) = tsDone then
        Break;
    end;
    SrvSt := Srv.Step;
    CliSt := Cli.Step;
  end;
  AssertTrue('the payload arrived', Got = 2);
  AssertEquals('first byte', Integer(Plain[0]), Integer(Back[0]));
  AssertEquals('second byte', Integer(Plain[1]), Integer(Back[1]));
end;

procedure TNetTlsTest.ATransportEofIsNotACleanClose;
var
  Srv, Cli: ITlsMemorySession;
  Buf: array[0..8191] of Byte;
  N: PtrUInt;
  SrvSt, CliSt: TTlsStep;
  I: Integer;
begin
  EnsureCert;
  { Complete a handshake first, then end the transport with NO close_notify. }
  Srv := NewTlsMemorySession;
  Cli := NewTlsMemorySession;
  SrvSt := Srv.StartMemory(ServerCred);
  CliSt := Cli.StartMemory(ClientCred(True));
  for I := 1 to 400 do
  begin
    if SrvSt <> tsDone then SrvSt := Srv.Step;
    if CliSt <> tsDone then CliSt := Cli.Step;
    while Srv.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
      Cli.FeedCiphertext(@Buf[0], N);
    while Cli.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
      Srv.FeedCiphertext(@Buf[0], N);
    if (SrvSt = tsDone) and (CliSt = tsDone) then Break;
  end;
  AssertTrue('handshake done', (SrvSt = tsDone) and (CliSt = tsDone));
  AssertFalse('no peer close yet', Srv.PeerClosedCleanly);

  { The transport dies. This must NOT read as a clean close. }
  Srv.SignalTransportEof;
  AssertFalse('a bare transport EOF is not a clean close', Srv.PeerClosedCleanly);
end;

procedure TNetTlsTest.TheCarryBufferRefusesPastItsCap;
var
  S: ITlsMemorySession;
  Chunk: array[0..4095] of Byte;
  Refused: Boolean;
  I: Integer;
begin
  EnsureCert;
  FillChar(Chunk[0], SizeOf(Chunk), $AB);
  S := NewTlsMemorySession;
  { Feed without ever draining: the cap must stop it. This is the replacement
    for the kernel socket buffer's backpressure. }
  Refused := False;
  for I := 1 to 200 do
    if not S.FeedCiphertext(@Chunk[0], SizeOf(Chunk)) then
    begin
      Refused := True;
      Break;
    end;
  AssertTrue('the carry buffer refuses past its cap', Refused);
end;

procedure TNetTlsTest.FeedingCopiesSoTheCallersSliceCanDie;
var
  Srv, Cli: ITlsMemorySession;
  SrvSt, CliSt: TTlsStep;
  I: Integer;
  Buf: array[0..8191] of Byte;
  N: PtrUInt;
begin
  EnsureCert;
  { THE PROPERTY: a memory session COPIES what it is fed, so the caller's buffer
    is free to be reused the moment FeedCiphertext returns. An
    IConnectionProtocol's OnData slice is valid only for that call, so a BIO
    that retained the POINTER would read garbage later - a dangling read, not a
    crash. This drives a whole handshake while SCRUBBING the buffer immediately
    after every feed: if the session had kept the pointer the handshake could
    not complete. }
  Srv := NewTlsMemorySession;
  Cli := NewTlsMemorySession;
  SrvSt := Srv.StartMemory(ServerCred);
  CliSt := Cli.StartMemory(ClientCred(True));
  for I := 1 to 400 do
  begin
    if SrvSt <> tsDone then SrvSt := Srv.Step;
    if CliSt <> tsDone then CliSt := Cli.Step;
    while Srv.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
    begin
      AssertTrue('client accepts it', Cli.FeedCiphertext(@Buf[0], N));
      FillChar(Buf[0], SizeOf(Buf), 0);   { scrub: the feed must have copied }
    end;
    while Cli.TakeCiphertext(@Buf[0], SizeOf(Buf), N) do
    begin
      AssertTrue('server accepts it', Srv.FeedCiphertext(@Buf[0], N));
      FillChar(Buf[0], SizeOf(Buf), 0);
    end;
    if (SrvSt = tsDone) and (CliSt = tsDone) then
      Break;
    if (SrvSt = tsFailed) or (CliSt = tsFailed) then
      Fail('the handshake failed - a fed slice was not copied');
  end;
  AssertTrue('the handshake completed despite every slice being scrubbed',
    (SrvSt = tsDone) and (CliSt = tsDone));
end;

procedure TNetTlsTest.RsaOaepEncryptRoundTripsThroughOpenssl;
var
  PubPem, Cipher, Files: string;
  Err: string;
  Rc: Integer;
  F: TFileStream;
begin
  { THE LOAD-BEARING TEST. OAEP with the WRONG hash, or PKCS#1 v1.5 padding,
    produces 256 bytes of ciphertext that decrypts to garbage - asserting the
    length would pass for all three. So the ciphertext is DECRYPTED by openssl
    with the matching private key and compared with what went in. }
  EnsureRsaKey;
  PubPem := ReadWholeFile('build/tls/rsa-pub.pem');
  AssertTrue('encrypts', TlsRsaOaepEncryptSha1(PubPem,
    'the quick brown fox', Cipher, Err));
  AssertEquals('one modulus worth of ciphertext', 256, Length(Cipher));
  AssertTrue('ciphertext is not the plaintext',
    Pos('the quick brown fox', Cipher) = 0);

  { openssl decrypts a FILE, so the ciphertext goes through one. }
  F := TFileStream.Create('build/tls/rsa-cipher.bin', fmCreate);
  try
    F.WriteBuffer(PAnsiChar(Cipher)^, Length(Cipher));
  finally
    F.Free;
  end;
  Files := 'build/tls/rsa-plain.bin';
  DeleteFile(Files);
  Rc := system(PAnsiChar(AnsiString(
    'openssl pkeyutl -decrypt -inkey build/tls/rsa-key.pem ' +
    '-in build/tls/rsa-cipher.bin ' + '-out ' + Files + ' ' +
    '-pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha1 ' +
    '-pkeyopt rsa_mgf1_md:sha1 > /dev/null 2>&1')));
  AssertEquals('openssl decrypted it', 0, Rc);
  AssertEquals('and got the plaintext back', 'the quick brown fox',
    ReadWholeFile(Files));
end;

procedure TNetTlsTest.RsaOaepEncryptIsRepeatableAndDiffers;
var
  PubPem, C1, C2, Err: string;
begin
  { OAEP DRAWS A RANDOM SEED, so two encryptions of the same plaintext MUST
    differ. Equal ciphertexts would mean the seed is not random, which is the
    failure mode that makes the encryption deterministic and breakable - and it
    is invisible to a round-trip test. }
  EnsureRsaKey;
  PubPem := ReadWholeFile('build/tls/rsa-pub.pem');
  AssertTrue('first', TlsRsaOaepEncryptSha1(PubPem, 'pencil', C1, Err));
  AssertTrue('second', TlsRsaOaepEncryptSha1(PubPem, 'pencil', C2, Err));
  AssertTrue('same length', Length(C1) = Length(C2));
  AssertTrue('but different bytes', C1 <> C2);
end;

procedure TNetTlsTest.RsaOaepEncryptRefusesABadKey;
var
  C: AnsiString;
  Err: string;
begin
  { A PEM that is not a public key, and an empty one. Both must refuse with a
    reason rather than reaching mbedTLS with a half-parsed context. }
  AssertFalse('garbage key', TlsRsaOaepEncryptSha1('not a pem at all',
    'pencil', C, Err));
  AssertTrue('with a reason', Err <> '');
  Err := '';
  AssertFalse('empty key', TlsRsaOaepEncryptSha1('', 'pencil', C, Err));
  AssertTrue('with a reason', Err <> '');
end;

procedure TNetTlsTest.RsaOaepEncryptRefusesAnOversizedPlaintext;
var
  PubPem, C, Err: string;
begin
  { A 2048-bit modulus holds at most keysize - 2*20 - 2 = 214 bytes under
    OAEP/SHA-1. A longer plaintext must be REFUSED, not truncated to fit -
    truncating would send half a password and look like a wrong password. }
  EnsureRsaKey;
  PubPem := ReadWholeFile('build/tls/rsa-pub.pem');
  AssertFalse('300 bytes will not fit', TlsRsaOaepEncryptSha1(PubPem,
    StringOfChar('A', 300), C, Err));
  AssertTrue('with a reason', Err <> '');
end;

initialization
  RegisterTest(TNetTlsTest);

end.
