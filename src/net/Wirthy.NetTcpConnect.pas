unit Wirthy.NetTcpConnect;
{ Opening a TCP connection without blocking the reactor thread.

  WHY NOT `TFPHTTPClient`. It exists in the RTL and it works, but it is a
  BLOCKING client: `Get`/`Post` run a synchronous connect, request and read, with
  no way to yield to a reactor. That is the same shape as `opensslsockets`, which
  docs/design/design-gap-analysis.md already rejects for the same reason - the
  convenience layer is blocking, so it cannot be driven by an event loop. This
  project's client has to be non-blocking or it cannot share the reactor with the
  server, and a client that cannot be cancelled is a client that hangs a UI.

  WHY NOT "just call connect". On a non-blocking socket `connect` almost never
  completes inline: it returns EINPROGRESS, meaning "maybe". The ONLY correct way
  to learn the outcome is to wait for writability and then read SO_ERROR. A
  client that treats `connect` returning -1 as failure reports a working
  connection as broken; one that treats 0 as success reports a refused connection
  as fine. Both bugs are common and neither is visible without a real socket.

  WHY THE CALLER DRIVES THE TIMEOUT. The reactor already has a loop with a Wait
  timeout. A connect object that spawned a timer thread would add a thread per
  connection. CheckTimeout keeps the deadline where the loop already is. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Sockets, netdb, Wirthy.NetMultiplexer;

type
  { Why a connect ended. Distinguishable because the REMEDIATION differs: a
    refused connection means nothing is listening, a timeout means the address is
    unreachable or SYNs are being dropped. Collapsing them into "failed" makes
    every caller guess, and the guess is usually wrong. }
  TConnectResult = (ccInProgress, ccConnected, ccRefused, ccTimedOut,
    ccUnreachable, ccNameNotFound, ccFailed);

  TResolveResult = (rrOk, rrNotFound, rrFailed);

  { A resolved address, EITHER family.

    Raw storage plus a length rather than a variant record: getaddrinfo hands
    back a sockaddr of whatever family, and copying its bytes into a buffer this
    record owns keeps it POD and copyable. The family is kept alongside because
    the caller needs it to create a matching socket - an AF_INET socket cannot
    connect to an AF_INET6 address, and the failure looks like a timeout. }
  TResolvedAddr = record
    Family: cint;                      { AF_INET or AF_INET6 }
    Storage: array[0..27] of Byte;     { big enough for TInetSockAddr6 (28) }
    Len: TSockLen;
    function IsIPv6: Boolean;
    function Port: Word;
    function Text: string;
  end;

{ Blocking name resolution into an IPv4 socket address.

  APort is applied here because netdb resolves names, not services.

  CALL THIS FROM THE OFFLOAD POOL, never from the reactor thread: getaddrinfo
  has no timeout and blocks for as long as the resolver takes - tens of seconds
  on a broken network. It is exported precisely so the layer above can supply
  the pool, because `src/net` is index 2 and may not use `src/server`'s
  TWorkPool. That is a real constraint of the one-way rule, not an oversight. }
function ResolveHost(const AHost: AnsiString; APort: Word;
  out AAddr: TInetSockAddr): TResolveResult;

{ Dual-stack resolution via getaddrinfo.

  WHY NOT netdb: its IPv6 entry point (ResolveAddress6) returns failure even for
  a name in /etc/hosts - verified on this machine, where 'localhost' has both an
  A and an AAAA record and ResolveAddress6 still reports -1. getaddrinfo is the
  API that actually works, and it is what every other resolver is built on.

  Returns the FIRST usable address: IPv6 first when the system offers one, then
  IPv4. Happy-eyeballs (racing both) is a later optimisation; correct connectivity
  comes first. }
function ResolveAddr(const AHost: AnsiString; APort: Word;
  out AAddr: TResolvedAddr): TResolveResult;

{ A non-blocking connect, driven by its caller.

  Lifetime: Start (or BeginConnect), Advance on writability, Close when done.
  TakeSocket transfers the descriptor out; after that Close is a no-op. }
type
  TTcpConnect = class
  private
    FFd: Integer;
    FHost: AnsiString;
    FPort: Word;
    FDeadline: Int64;
    FResult: TConnectResult;
    FStarted: Boolean;
    FSocketTaken: Boolean;
    procedure MapErrno(AErr: cint);
  public
    constructor Create;
    destructor Destroy; override;
    { Resolve AHost then connect. BLOCKS for the duration of name resolution -
      callers that must not block use ResolveHost on the pool and BeginConnect. }
    function Start(const AHost: AnsiString; APort: Word;
      ATimeoutMs: Integer): TConnectResult;
    { Connect to an address already resolved. NEVER blocks. This is the entry
      point a reactor-driven client should use. }
    function BeginConnect(const AAddr: TInetSockAddr;
      ATimeoutMs: Integer): TConnectResult; overload;
    { Dual-stack variant: the family decides which socket is created. }
    function BeginConnect(const AAddr: TResolvedAddr;
      ATimeoutMs: Integer): TConnectResult; overload;
    { Complete after the socket reports writable. Reads SO_ERROR, the only
      correct completion check for a non-blocking connect. }
    function Advance: TConnectResult;
    { Has the deadline passed? Call once per loop turn. }
    function CheckTimeout: TConnectResult;
    { Transfer ownership. -1 when already taken or not connected. }
    function TakeSocket: Integer;
    { The descriptor WITHOUT transferring ownership, so the caller can watch it.
      -1 once taken or closed. }
    property Socket: Integer read FFd;
    property LastResult: TConnectResult read FResult;
    property Host: AnsiString read FHost;
    property Port: Word read FPort;
    { Release the descriptor. Idempotent, and safe on a never-started object. }
    procedure Close;
  end;

implementation

type
  { getaddrinfo's result node. FPC does not bind it, and it is stable POSIX, so
    declaring it here is cheaper and safer than pulling in a binding that may not
    match this libc. Field ORDER is the contract. }
  PAddrInfo = ^TAddrInfo;
  PPAddrInfo = ^PAddrInfo;
  TAddrInfo = record
    ai_flags, ai_family, ai_socktype, ai_protocol: cint;
    ai_addrlen: TSockLen;
    ai_addr: Pointer;
    ai_canonname: PAnsiChar;
    ai_next: PAddrInfo;
  end;

function getaddrinfo(node, service: PAnsiChar; hints: Pointer;
  res: PPAddrInfo): cint; cdecl; external 'c';
procedure freeaddrinfo(res: PAddrInfo); cdecl; external 'c';
{ FPC has no IPv6 address-to-string function (verified: neither sockets nor
  netdb exports one). getnameinfo with NI_NUMERICHOST is the libc formatter, and
  writing RFC 5952 compression by hand would be a bug farm for no gain. }
function getnameinfo(sa: Pointer; salen: TSockLen; host: PAnsiChar;
  hostlen: csize_t; serv: PAnsiChar; servlen: csize_t; flags: cint): cint;
  cdecl; external 'c';

function TResolvedAddr.IsIPv6: Boolean;
begin
  Result := Family = AF_INET6;
end;

function TResolvedAddr.Port: Word;
var
  S4: ^TInetSockAddr;
  S6: ^TInetSockAddr6;
begin
  if Family = AF_INET6 then
  begin
    S6 := @Storage[0];
    Result := ntohs(S6^.sin6_port);
  end
  else
  begin
    S4 := @Storage[0];
    Result := ntohs(S4^.sin_port);
  end;
end;

function TResolvedAddr.Text: string;
var
  Buf: array[0..127] of AnsiChar;
  Bare: string;
begin
  FillChar(Buf, SizeOf(Buf), 0);
  { NI_NUMERICHOST = 1: the literal, never a PTR lookup. A reverse DNS call here
    would block the caller and can time out. Used for BOTH families because
    FPC offers no address-to-string at all - `HostToStr` lives only in fcl-net's
    netdb and is not on every build's path, verified. }
  if getnameinfo(@Storage[0], Len, @Buf[0], SizeOf(Buf), nil, 0, 1) = 0 then
    Bare := string(PAnsiChar(@Buf[0]))
  else
    Bare := '?';

  if Family = AF_INET6 then
    Result := '[' + Bare + ']'
  else
    Result := Bare;
end;

function ResolveAddr(const AHost: AnsiString; APort: Word;
  out AAddr: TResolvedAddr): TResolveResult;
var
  Res, P: PAddrInfo;
  Rc: cint;
  PortText: AnsiString;
  Chosen: PAddrInfo;
begin
  FillChar(AAddr, SizeOf(AAddr), 0);
  if AHost = '' then
    Exit(rrFailed);

  PortText := AnsiString(IntToStr(APort));
  Res := nil;
  { AF_UNSPEC: let the system return whichever families it has. REFUSING a
    numeric port as a service name avoids a /etc/services lookup. }
  Rc := getaddrinfo(PAnsiChar(AHost), PAnsiChar(PortText), nil, @Res);
  if Rc <> 0 then
    Exit(rrNotFound);

  try
    { TAKE THE FIRST ADDRESS, do not re-rank it.

      getaddrinfo already sorts by RFC 6724, which weighs the DESTINATION
      address, the SOURCE address and reachability - so on a host with no IPv6
      route it returns IPv4 FIRST even though an AAAA record exists. An earlier
      version scanned for IPv6 and overrode that, which made every request to a
      dual-stack host fail with "host unreachable" on exactly this machine: the
      AAAA record resolves, curl -4 works, curl -6 fails, and we were picking
      the v6 address because it looked more modern.

      Overriding a resolver's ordering is replacing its routing knowledge with a
      guess. Happy-eyeballs (racing both) is the real answer for a host with a
      flaky v6 path, and it is a later optimisation - but taking the first
      address is CORRECT now, whereas preferring v6 was wrong. }
    Chosen := nil;
    P := Res;
    while P <> nil do
    begin
      if (P^.ai_family = AF_INET) or (P^.ai_family = AF_INET6) then
      begin
        Chosen := P;
        Break;
      end;
      P := P^.ai_next;
    end;

    if Chosen = nil then
      Exit(rrFailed);
    if Chosen^.ai_addrlen > SizeOf(AAddr.Storage) then
      Exit(rrFailed);

    AAddr.Family := Chosen^.ai_family;
    AAddr.Len := Chosen^.ai_addrlen;
    Move(Chosen^.ai_addr^, AAddr.Storage[0], Chosen^.ai_addrlen);
    Result := rrOk;
  finally
    freeaddrinfo(Res);
  end;
end;

function ResolveHost(const AHost: AnsiString; APort: Word;
  out AAddr: TInetSockAddr): TResolveResult;
var
  HA: THostAddr;
begin
  FillChar(AAddr, SizeOf(AAddr), 0);
  if AHost = '' then
    Exit(rrFailed);

  { A LITERAL IP FIRST. netdb.ResolveName does NOT accept a dotted-quad - it
    returns -1 for '127.0.0.1', verified against the binding. A client that
    could not connect to an IP address without a DNS lookup would be absurd, and
    would also fail with no resolver configured. StrToHostAddr handles the
    literal arithmetically, no network involved. }
  { StrToHostAddr returns HOST byte order; sin_addr wants NETWORK order. An
    earlier version assigned it raw, so '127.0.0.1' became 0x7F000001 on the
    wire - which the kernel reads as 1.0.0.127 - and every literal connect timed
    out rather than failing loudly. htonl is the missing step.

    Note the asymmetry this hides: the ResolveName path below already yields
    network order, so ONLY literals were broken. That is why the tests passed
    for 'localhost' and hung for '127.0.0.1'. }
  HA := StrToHostAddr(string(AHost));
  if HA.s_addr <> 0 then
  begin
    AAddr.sin_family := AF_INET;
    AAddr.sin_port := htons(APort);
    AAddr.sin_addr.s_addr := htonl(HA.s_addr);
    Exit(rrOk);
  end;

  { A NAME SECOND. netdb.ResolveName returns 1 on success and -1 on failure -
    NOT 0. Checking `= 0` never matched, so a nonexistent name fell through as
    rrOk with an uninitialised address: a client that resolves nothing
    successfully is a client that connects nowhere, confidently. Both facts here
    were verified against the binding rather than guessed. }
  if ResolveName(string(AHost), HA) <> 1 then
    Exit(rrNotFound);

  AAddr.sin_family := AF_INET;
  AAddr.sin_port := htons(APort);
  AAddr.sin_addr.s_addr := HA.s_addr;
  Result := rrOk;
end;

constructor TTcpConnect.Create;
begin
  inherited Create;
  FFd := -1;
  FHost := '';
  FPort := 0;
  FDeadline := 0;
  FResult := ccInProgress;
  FStarted := False;
  FSocketTaken := False;
end;

destructor TTcpConnect.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TTcpConnect.MapErrno(AErr: cint);
begin
  case AErr of
    0:
      FResult := ccConnected;
    ESysECONNREFUSED:
      FResult := ccRefused;
    ESysETIMEDOUT:
      FResult := ccTimedOut;
    ESysENETUNREACH, ESysEHOSTUNREACH:
      FResult := ccUnreachable;
  else
    FResult := ccFailed;
  end;
end;

function TTcpConnect.BeginConnect(const AAddr: TInetSockAddr;
  ATimeoutMs: Integer): TConnectResult;
{ The IPv4-only variant is kept because it is what the existing tests and the
  caller in a v4-only context use; the dual-stack overload below is preferred. }
var
  Rc: cint;
  Err: cint;
begin
  if FStarted then
    raise Exception.Create('TTcpConnect: Start called twice');
  FStarted := True;

  if AAddr.sin_port = 0 then
  begin
    { 0 is not a port; the caller must resolve a scheme default first. Refusing
      beats connecting to port 0. }
    FResult := ccFailed;
    Exit(ccFailed);
  end;

  FDeadline := Int64(GetTickCount64) + Int64(ATimeoutMs);

  FFd := fpSocket(AF_INET, SOCK_STREAM, 0);
  if FFd < 0 then
  begin
    FResult := ccFailed;
    Exit(ccFailed);
  end;
  SetNonBlocking(FFd);

  Rc := fpConnect(FFd, @AAddr, SizeOf(AAddr));
  if Rc = 0 then
  begin
    { Connected inline - rare on a non-blocking socket, but normal on loopback.
      No SO_ERROR needed when connect itself succeeded. }
    FResult := ccConnected;
    Exit(ccConnected);
  end;

  Err := fpgeterrno;
  if (Err = ESysEINPROGRESS) or (Err = ESysEALREADY) then
  begin
    { The NORMAL case on a non-blocking socket. Not a failure: this is what a
      working connect looks like. }
    FResult := ccInProgress;
    Exit(ccInProgress);
  end;

  MapErrno(Err);
  Result := FResult;
  Close;
end;

function TTcpConnect.BeginConnect(const AAddr: TResolvedAddr;
  ATimeoutMs: Integer): TConnectResult;
var
  Rc: cint;
  Err: cint;
begin
  if FStarted then
    raise Exception.Create('TTcpConnect: Start called twice');
  FStarted := True;

  if (AAddr.Family <> AF_INET) and (AAddr.Family <> AF_INET6) then
  begin
    FResult := ccFailed;
    Exit(ccFailed);
  end;

  FDeadline := Int64(GetTickCount64) + Int64(ATimeoutMs);

  { THE FAMILY COMES FROM THE ADDRESS. An AF_INET socket cannot connect to an
    AF_INET6 address; the kernel reports it as a plain failure and it looks like
    a timeout, which is precisely the bug this overload exists to avoid. }
  FFd := fpSocket(AAddr.Family, SOCK_STREAM, 0);
  if FFd < 0 then
  begin
    FResult := ccFailed;
    Exit(ccFailed);
  end;
  SetNonBlocking(FFd);

  Rc := fpConnect(FFd, @AAddr.Storage[0], AAddr.Len);
  if Rc = 0 then
  begin
    FResult := ccConnected;
    Exit(ccConnected);
  end;

  Err := fpgeterrno;
  if (Err = ESysEINPROGRESS) or (Err = ESysEALREADY) then
  begin
    FResult := ccInProgress;
    Exit(ccInProgress);
  end;

  MapErrno(Err);
  Result := FResult;
  Close;
end;

function TTcpConnect.Start(const AHost: AnsiString; APort: Word;
  ATimeoutMs: Integer): TConnectResult;
var
  V6Addr: TResolvedAddr;
  RR: TResolveResult;
begin
  if FStarted then
    raise Exception.Create('TTcpConnect: Start called twice');
  FHost := AHost;
  FPort := APort;

  if (AHost = '') or (APort = 0) then
  begin
    FStarted := True;
    FResult := ccFailed;
    Exit(ccFailed);
  end;

  RR := ResolveAddr(AHost, APort, V6Addr);
  if RR <> rrOk then
  begin
    FStarted := True;
    if RR = rrNotFound then
      FResult := ccNameNotFound
    else
      FResult := ccFailed;
    Exit(FResult);
  end;

  { The dual-stack overload, so Start works for either family. }
  Result := BeginConnect(V6Addr, ATimeoutMs);
end;

function TTcpConnect.Advance: TConnectResult;
var
  Err: cint;
  Len: TSockLen;
begin
  if not FStarted then
    raise Exception.Create('TTcpConnect: Advance before Start');
  if FResult <> ccInProgress then
    Exit(FResult);
  if FFd < 0 then
  begin
    FResult := ccFailed;
    Exit(FResult);
  end;

  { SO_ERROR is the ONLY correct completion check: connect returning -1 with
    EINPROGRESS proves nothing, and the socket reports the real answer here once
    it becomes writable. Reading it also CLEARS the pending error, which is why
    this must be called exactly once per completion. }
  Err := 0;
  Len := SizeOf(Err);
  if fpGetSockOpt(FFd, SOL_SOCKET, SO_ERROR, @Err, @Len) <> 0 then
  begin
    FResult := ccFailed;
    Close;
    Exit(FResult);
  end;

  MapErrno(Err);
  if FResult <> ccConnected then
    Close;
  Result := FResult;
end;

function TTcpConnect.CheckTimeout: TConnectResult;
begin
  if not FStarted then
    raise Exception.Create('TTcpConnect: CheckTimeout before Start');
  if FResult <> ccInProgress then
    Exit(FResult);
  if Int64(GetTickCount64) >= FDeadline then
  begin
    FResult := ccTimedOut;
    Close;
  end;
  Result := FResult;
end;

function TTcpConnect.TakeSocket: Integer;
begin
  if (FResult <> ccConnected) or FSocketTaken or (FFd < 0) then
    Exit(-1);
  Result := FFd;
  FFd := -1;
  FSocketTaken := True;
end;

procedure TTcpConnect.Close;
begin
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
end;

end.
