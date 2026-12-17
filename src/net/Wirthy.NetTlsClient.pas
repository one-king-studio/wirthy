unit Wirthy.NetTlsClient;
{ What a TLS CLIENT needs and the shim deliberately does not know: where a trust
  store comes from, and how to drive a non-blocking handshake from a thread that
  is allowed to block - but only until a deadline.

  WHY THIS IS NOT IN NetTls. The shim is a pure step machine: it never polls, so
  it serves a reactor. A client on a worker thread has no reactor, so SOMEBODY has
  to poll, and that somebody must own a deadline or a stalled peer hangs the
  caller forever. Putting the poll here keeps NetTls reusable by both and keeps
  the blocking policy in one place.

  WHY THE TRUST STORE IS SEARCHED, NOT ASSUMED. A hardcoded path is a client that
  only works on one distro. The four candidates below cover Debian/Arch,
  RHEL/Fedora, openSUSE and Alpine/macOS; the first that exists wins. An explicit
  path always overrides.

  WHY A MISSING TRUST STORE IS AN ERROR AND NOT "verify off". A client that
  silently stops verifying has obfuscation, not TLS - and it is the same class of
  failure as a server that advertises encryption and serves plaintext. Refuse. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, BaseUnix, Sockets, Wirthy.NetTls;

const
  { In the order a GNU/Linux box most likely has one. Probed with FileExists,
    never assumed. }
  CaSearchPaths: array[0..3] of string = (
    '/etc/ssl/certs/ca-certificates.crt',   { Debian, Ubuntu, Arch }
    '/etc/pki/tls/certs/ca-bundle.crt',     { RHEL, Fedora, CentOS }
    '/etc/ssl/ca-bundle.pem',               { openSUSE }
    '/etc/ssl/cert.pem');                   { Alpine, macOS, BSD }

  { A CA bundle is ~200 KiB; anything past this is not a bundle and parsing it
    would waste seconds. }
  MaxTrustStoreBytes = 4 * 1024 * 1024;

{ Read a whole file as text. False (with AError) when it is missing, unreadable,
  or implausibly large. }
function ReadTextFile(const APath: string; out AText: string;
  out AError: string): Boolean;

{ Locate a trust store. An explicit APath wins; otherwise the search list is
  probed. ACaPath empty means "search". }
function FindTrustStore(const APath: string; out APem, ASource: string;
  out AError: string): Boolean;

type
  { HOW A CLIENT DECIDES WHAT TO TRUST.

  A POLICY RECORD, not three loose properties on each client, because the next
  consumer of this unit is not HTTP: a database connection, a message broker, a
  cache - anything with a TLS socket and a certificate. Those need the same four
  decisions and none of the HTTP. Keeping the policy here means a second client
  reuses the reasoning instead of re-deriving it, and a fix to it fixes every
  client at once.

  THE THREE MODES, in decreasing order of what they prove:

  1. VerifyChain + VerifyHost (the default). The certificate must chain to a
     trusted root AND its subjectAltName must cover the host asked for. This is
     what "https://" means.

  2. VerifyChain, no VerifyHost. The chain must be trusted but the NAME is not
     checked - for an internal certificate issued without a SAN for the address
     you dial, which is common for a database on a private IP. You still verify
     the peer is the one whose certificate you trusted; you just stop asserting
     which name it carries.

  3. No VerifyChain. ANY certificate is accepted. This is OBFUSCATION, NOT TLS:
     whoever can reach the socket can impersonate the peer. Permitted for a test
     fixture and refused as a default, and it is not a synonym for "self-signed" -
     a self-signed certificate is trusted by PINNING it (CaPem), which keeps mode
     1 or 2 and keeps the assurance. }
  TTlsClientPolicy = record
    { A file to read. Empty means search the usual system locations. }
    CaPath: string;
    { Inline PEM, e.g. a certificate the operator shipped with the app. Wins
      over CaPath, and is how a self-signed peer is PINNED. }
    CaPem: string;
    { The chain must be trusted. Turning this off turns TLS into obfuscation. }
    VerifyChain: Boolean;
    { The name must match. Meaningless without VerifyChain, and refused there. }
    VerifyHost: Boolean;
  end;

{ Full verification: the default, and what every caller should get by saying
  nothing. }
function DefaultTlsClientPolicy: TTlsClientPolicy;

{ Verify the chain, skip the name check. For an internal certificate with no SAN
  for the address dialled. AHost is still used for SNI, so a server hosting many
  certificates presents the right one. }
function ChainOnlyTlsClientPolicy(const ACaPem: string): TTlsClientPolicy;

{ Accept ANY certificate. Named so that it is impossible to reach by accident and
  impossible to miss in review.

  THIS IS NOT HOW A SELF-SIGNED PEER SHOULD BE TRUSTED. A self-signed certificate
  is trusted by PINNING it - DefaultTlsClientPolicy then CaPem - which keeps the
  chain check and therefore the assurance. This function exists for a test whose
  fixture cannot know the certificate in advance, and for nothing else. }
function InsecureTlsClientPolicy: TTlsClientPolicy;

{ Credentials for AHost under APolicy. False with AError when the policy cannot
  be honoured - an unusable CA file, or a name check that has no chain to check
  against. }
function ResolveClientCredentials(const APolicy: TTlsClientPolicy;
  const AHost: string; out ACred: TTlsCredentials;
  out AError: string): Boolean;

{ Is the policy coherent? Checked SEPARATELY so a caller can reject a bad policy
  BEFORE opening a socket: a request that is going to fail on configuration should
  not first spend a connect on it, and the error should name the policy rather than
  whatever the peer happened to say. }
function ValidateTlsClientPolicy(const APolicy: TTlsClientPolicy;
  out AError: string): Boolean;

{ Client credentials for AHost, verifying against ACaPem.

  VerifyPeer is TRUE and is not a parameter: a caller that wants to skip
  verification should say so at the call site that names it, not by omission
  here. }
function ClientCredentials(const AHost, ACaPem: string): TTlsCredentials;

{ Create a client session and begin the handshake. Returns the FIRST step so the
  caller can continue driving it itself - which is what the async exchange does.

  False covers the shim's own refusals (no CA with VerifyPeer, a PEM that does
  not parse), reported as a string rather than an exception because a bad
  certificate is a network outcome, not a programming error. }
function StartClientTls(const ACred: TTlsCredentials; AFd: Integer;
  out ASession: ITlsSession; out AInitial: TTlsStep;
  out AError: string): Boolean;

{ Drive the handshake to completion or the deadline, polling the socket. Only for
  a caller allowed to block. AInitial is the step Start returned. }
function DriveHandshakeBlocking(ASession: ITlsSession; AFd, ATimeoutMs: Integer;
  AInitial: TTlsStep; out AError: string): Boolean;

{ Wait for AFd to become readable or writable, bounded by ATimeoutMs.

  Polling in short slices rather than one long poll, because the caller's
  deadline is checked between slices - a single long poll cannot be interrupted
  by anything the caller wants to observe. }
function WaitIo(AFd: Integer; AWrite: Boolean; ATimeoutMs: Integer): Boolean;

{ Write every byte through the session, polling when it wants to wait. }
function TlsSendAll(ASession: ITlsSession; AFd, ATimeoutMs: Integer;
  ABuf: Pointer; ALen: Integer; out AError: string): Boolean;

{ Read once. True with ACount = 0 means the peer closed cleanly. }
function TlsRecv(ASession: ITlsSession; AFd, ATimeoutMs: Integer;
  ABuf: Pointer; ALen: Integer; out ACount: Integer; out AError: string): Boolean;

implementation

function ReadTextFile(const APath: string; out AText: string;
  out AError: string): Boolean;
var
  F: TFileStream;
begin
  Result := False;
  AText := '';
  AError := '';
  if not FileExists(APath) then
  begin
    AError := 'no such file: ' + APath;
    Exit;
  end;
  try
    F := TFileStream.Create(APath, fmOpenRead or fmShareDenyWrite);
  except
    on E: Exception do
    begin
      AError := E.Message;
      Exit;
    end;
  end;
  try
    if F.Size > MaxTrustStoreBytes then
    begin
      AError := 'refusing a trust store larger than ' +
        IntToStr(MaxTrustStoreBytes) + ' bytes: ' + APath;
      Exit;
    end;
    SetLength(AText, F.Size);
    if F.Size > 0 then
      F.ReadBuffer(AText[1], F.Size);
    Result := True;
  finally
    F.Free;
  end;
end;

function FindTrustStore(const APath: string; out APem, ASource: string;
  out AError: string): Boolean;
var
  I: Integer;
  Text, Detail: string;
begin
  Result := False;
  APem := '';
  ASource := '';
  AError := '';

  { An explicit path is a decision, and a missing file there is an error rather
    than a reason to quietly fall back to something else. }
  if APath <> '' then
  begin
    if ReadTextFile(APath, Text, Detail) then
    begin
      APem := Text;
      ASource := APath;
      Exit(True);
    end;
    AError := 'CA bundle unusable: ' + Detail;
    Exit;
  end;

  for I := 0 to Length(CaSearchPaths) - 1 do
    if ReadTextFile(CaSearchPaths[I], Text, Detail) then
    begin
      APem := Text;
      ASource := CaSearchPaths[I];
      Exit(True);
    end;

  AError := 'no CA bundle found in the usual system locations (' +
    CaSearchPaths[0] + ' and 3 others); pass one explicitly';
end;

function ClientCredentials(const AHost, ACaPem: string): TTlsCredentials;
begin
  Result := Default(TTlsCredentials);
  Result.Role := trClient;
  Result.VerifyPeer := True;
  Result.CaPem := ACaPem;
  Result.Host := AHost;
end;

function DefaultTlsClientPolicy: TTlsClientPolicy;
begin
  Result.CaPath := '';
  Result.CaPem := '';
  Result.VerifyChain := True;
  Result.VerifyHost := True;
end;

function ChainOnlyTlsClientPolicy(const ACaPem: string): TTlsClientPolicy;
begin
  Result := DefaultTlsClientPolicy;
  Result.CaPem := ACaPem;
  Result.VerifyHost := False;
end;

function InsecureTlsClientPolicy: TTlsClientPolicy;
begin
  Result := DefaultTlsClientPolicy;
  Result.VerifyChain := False;
  Result.VerifyHost := False;
end;

function ValidateTlsClientPolicy(const APolicy: TTlsClientPolicy;
  out AError: string): Boolean;
begin
  AError := '';
  { A NAME CHECK WITH NO CHAIN IS NOT A WEAKER CHECK, IT IS NO CHECK: "the name
    matches" is a statement about a certificate nobody established was
    trustworthy. Accepting this combination would invite a caller to believe they
    were still verifying something. }
  if APolicy.VerifyHost and (not APolicy.VerifyChain) then
  begin
    AError := 'a TLS policy cannot verify the host without verifying the chain';
    Exit(False);
  end;
  Result := True;
end;

function ResolveClientCredentials(const APolicy: TTlsClientPolicy;
  const AHost: string; out ACred: TTlsCredentials;
  out AError: string): Boolean;
var
  Pem, Source: string;
begin
  Result := False;
  ACred := Default(TTlsCredentials);
  AError := '';
  ACred.Role := trClient;
  ACred.VerifyPeer := APolicy.VerifyChain;

  if not ValidateTlsClientPolicy(APolicy, AError) then
    Exit;

  if APolicy.VerifyChain then
  begin
    if APolicy.CaPem <> '' then
    begin
      Pem := APolicy.CaPem;
      Source := 'inline PEM';
    end
    else if not FindTrustStore(APolicy.CaPath, Pem, Source, AError) then
      Exit;
    ACred.CaPem := Pem;
  end;

  { SNI AND THE NAME CHECK BOTH COME FROM Host, and they are not separable here:
    mbedTLS sends Host as SNI and, when the mode requires it, matches the
    certificate against it. What this caller controls is WHETHER that match is
    required at all, which is what VerifyPeer above decided.

    Empty means "send no SNI", which is correct for an address-only connection to
    a server with a single certificate. }
  ACred.Host := AHost;
  { Negative means "verify the chain, do not compare the name". See
    TTlsCredentials.SkipHostnameCheck for why this is not simply an empty Host. }
  ACred.SkipHostnameCheck := not APolicy.VerifyHost;
  Result := True;
end;

function StartClientTls(const ACred: TTlsCredentials; AFd: Integer;
  out ASession: ITlsSession; out AInitial: TTlsStep;
  out AError: string): Boolean;
begin
  Result := False;
  ASession := nil;
  AInitial := tsFailed;
  AError := '';
  try
    ASession := NewTlsSession;
    AInitial := ASession.Start(ACred, AFd);
    Result := True;
  except
    { The shim raises for a configuration it cannot honour - no CA with
      verification on, a PEM that will not parse. That is a connection outcome,
      so it becomes a message. }
    on E: Exception do
    begin
      AError := E.Message;
      ASession := nil;
    end;
  end;
end;

function WaitIo(AFd: Integer; AWrite: Boolean; ATimeoutMs: Integer): Boolean;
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
    if Slice <= 0 then
      Slice := 1;
    Fds[0].fd := AFd;
    if AWrite then
      Fds[0].events := POLLOUT
    else
      Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    R := FpPoll(@Fds[0], 1, Slice);
    if R > 0 then
      Exit(True);
    if R < 0 then
      Exit(False);
  end;
end;

function DriveHandshakeBlocking(ASession: ITlsSession; AFd, ATimeoutMs: Integer;
  AInitial: TTlsStep; out AError: string): Boolean;
var
  St: TTlsStep;
  Deadline: Int64;
begin
  Result := False;
  AError := '';
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  St := AInitial;
  while True do
  begin
    case St of
      tsDone:
        Exit(True);
      tsFailed:
        begin
          AError := 'TLS handshake failed (' + ASession.LastError +
            '); the certificate may not match the host or the chain may be ' +
            'untrusted';
          Exit;
        end;
      tsWantRead:
        if not WaitIo(AFd, False, ATimeoutMs) then
        begin
          AError := 'TLS handshake timed out after ' +
            IntToStr(ATimeoutMs) + ' ms';
          Exit;
        end;
      tsWantWrite:
        if not WaitIo(AFd, True, ATimeoutMs) then
        begin
          AError := 'TLS handshake timed out after ' +
            IntToStr(ATimeoutMs) + ' ms';
          Exit;
        end;
    end;

    { A peer that drips bytes forever must still hit the wall: the deadline is
      checked here, not only inside WaitIo, because WaitIo restarts its own
      budget on every call. }
    if Int64(GetTickCount64) >= Deadline then
    begin
      AError := 'TLS handshake timed out after ' + IntToStr(ATimeoutMs) + ' ms';
      Exit;
    end;

    St := ASession.Step;
  end;
end;

function TlsSendAll(ASession: ITlsSession; AFd, ATimeoutMs: Integer;
  ABuf: Pointer; ALen: Integer; out AError: string): Boolean;
var
  Sent, N: Integer;
  St: TTlsStep;
  P: PByte;
  Deadline: Int64;
begin
  Result := False;
  AError := '';
  Sent := 0;
  P := PByte(ABuf);
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while Sent < ALen do
  begin
    if Int64(GetTickCount64) >= Deadline then
    begin
      AError := 'write timed out';
      Exit;
    end;
    N := 0;
    St := ASession.Write(@P[Sent], ALen - Sent, N);
    case St of
      tsDone:
        begin
          if N <= 0 then
          begin
            AError := 'TLS write made no progress';
            Exit;
          end;
          Inc(Sent, N);
        end;
      tsWantRead:
        if not WaitIo(AFd, False, ATimeoutMs) then
        begin
          AError := 'write timed out';
          Exit;
        end;
      tsWantWrite:
        if not WaitIo(AFd, True, ATimeoutMs) then
        begin
          AError := 'write timed out';
          Exit;
        end;
      tsFailed:
        begin
          AError := 'TLS write failed (' + ASession.LastError + ')';
          Exit;
        end;
    end;
  end;
  Result := True;
end;

function TlsRecv(ASession: ITlsSession; AFd, ATimeoutMs: Integer;
  ABuf: Pointer; ALen: Integer; out ACount: Integer; out AError: string): Boolean;
var
  St: TTlsStep;
  Deadline: Int64;
begin
  Result := False;
  ACount := 0;
  AError := '';
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while True do
  begin
    if Int64(GetTickCount64) >= Deadline then
    begin
      AError := 'read timed out';
      Exit;
    end;
    St := ASession.Read(ABuf, ALen, ACount);
    case St of
      { tsDone with a zero count is a clean close-notify: the peer said goodbye.
        The caller distinguishes it from "no data yet", which never reaches here
        because want-read waits instead of returning. }
      tsDone:
        Exit(True);
      tsWantRead:
        if not WaitIo(AFd, False, ATimeoutMs) then
        begin
          AError := 'read timed out';
          Exit;
        end;
      tsWantWrite:
        if not WaitIo(AFd, True, ATimeoutMs) then
        begin
          AError := 'read timed out';
          Exit;
        end;
      tsFailed:
        begin
          AError := 'TLS read failed (' + ASession.LastError + ')';
          Exit;
        end;
    end;
  end;
end;

end.
