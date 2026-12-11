unit NetTlsClient;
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
  SysUtils, Classes, BaseUnix, Sockets, NetTls;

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
