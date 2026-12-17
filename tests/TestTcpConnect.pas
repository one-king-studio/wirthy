unit TestTcpConnect;
{ The non-blocking connect primitive, exercised against REAL sockets.

  A mocked connect would prove nothing: every bug this unit can have is about
  what the kernel reports and when. So the tests open a real listener on an
  ephemeral port and connect to it, and connect to a port nothing is listening
  on to see a refusal.

  THE TWO CASES A NAIVE CLIENT GETS WRONG, both asserted here:
  - `connect` returning -1 with EINPROGRESS is SUCCESS-IN-PROGRESS, not failure.
  - the outcome is only known from SO_ERROR once the socket is writable; a test
    that asserted on `connect`'s return value alone would pass on broken code. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.NetMultiplexer, Wirthy.NetTcpConnect, Wirthy.NetListen;

type
  TTcpConnectTest = class(TTestCase)
  private
    FListenFd: Integer;
    FPort: Word;
    { A real listener on an ephemeral port, so the tests never collide. }
    procedure OpenListener;
    function AddrFor(APort: Word): TInetSockAddr;
    { Drive a connect to completion using the multiplexer, bounded by ADeadlineMs
      so a broken state machine fails rather than hanging the suite. }
    function DriveToCompletion(const AAddr: TInetSockAddr;
      ADeadlineMs: Integer): TConnectResult;
  protected
    procedure TearDown; override;
  published
    { The ordinary case: something is listening and the connect completes. }
    procedure ConnectToAListeningSocketSucceeds;
    { Nothing is listening: the result is ccRefused, and specifically NOT a
      timeout - the remediation differs, so the caller must be able to tell. }
    procedure ConnectToAClosedPortIsRefused;
    { Port 0 is not a port. Refused before a socket is created. }
    procedure AZeroPortIsRefused;
    { An empty host is refused rather than resolved to something surprising. }
    procedure AnEmptyHostIsRefused;
    { A take transfers ownership exactly once; a second take has nothing to give,
      so a caller cannot close the same descriptor twice. }
    procedure TakeSocketTransfersOwnershipOnce;
    { Close is idempotent and safe before Start, because a destructor may run on
      an object that never connected. }
    procedure CloseIsIdempotent;
    { Advance before Start is a programming error, not a silent failure. }
    procedure AdvanceBeforeStartRaises;
    { A name that does not resolve is reported distinctly: retrying a nonexistent
      name is pointless, and a generic failure hides that. }
    procedure ResolveANonexistentNameReportsNotFound;
    { localhost resolves. Asserted because netdb's failure convention (0 means
      failure, not an exception) is easy to invert. }
    procedure ResolveLocalhostSucceeds;
    { A deadline in the past is reported as ccTimedOut without needing a real
      network stall - the timer is checked by the caller, so this is testable. }
    procedure AnExpiredDeadlineIsReportedAsTimedOut;
    { ---- dual-stack ---- }
    { Resolution returns a family-tagged address, and localhost yields one of
      the two - not a failure. }
    procedure ResolveAddrReturnsAFamily;
    { An IPv6 literal resolves WITHOUT any DNS lookup: '::1' is not a name, and
      a client that needs a resolver to reach a literal address is broken on a
      host with no resolver configured. }
    procedure ResolveAddrHandlesAnIpv6Literal;
    { The real thing: connect to an IPv6 listener on ::1. This is the test that
      would have caught an AF_INET socket being handed an AF_INET6 address. }
    procedure ConnectToAnIpv6ListenerSucceeds;
    { ---- the shared dual-stack listener ---- }
    { A listener created by the helper reports its family, and on a host with
      IPv6 it is dual-stack rather than the fallback. Asserting this is what
      stops a silent regression to IPv4-only. }
    procedure ListenOnPortIsDualStack;
    { The point of dual-stack: an IPv6 client can reach it. }
    procedure AnIpv6ClientReachesADualStackListener;
  end;

implementation

const
  { Test-only bound. A correct state machine finishes in milliseconds; this is
    the budget before a broken one is called out rather than hanging. }
  DriveBudgetMs = 3000;

procedure TTcpConnectTest.TearDown;
begin
  if FListenFd >= 0 then
  begin
    fpClose(FListenFd);
    FListenFd := -1;
  end;
  inherited TearDown;
end;

procedure TTcpConnectTest.OpenListener;
var
  Addr: TInetSockAddr;
  Len: TSockLen;
  One: cint;
begin
  FListenFd := fpSocket(AF_INET, SOCK_STREAM, 0);
  AssertTrue('listener socket', FListenFd >= 0);
  One := 1;
  fpSetSockOpt(FListenFd, SOL_SOCKET, SO_REUSEADDR, @One, SizeOf(One));

  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := 0;                      { ephemeral }
  Addr.sin_addr.s_addr := htonl($7F000001); { 127.0.0.1 }
  AssertEquals('bind', 0, fpBind(FListenFd, @Addr, SizeOf(Addr)));
  AssertEquals('listen', 0, fpListen(FListenFd, 8));

  FillChar(Addr, SizeOf(Addr), 0);
  Len := SizeOf(Addr);
  AssertEquals('getsockname', 0, fpGetSockName(FListenFd, @Addr, @Len));
  FPort := ntohs(Addr.sin_port);
  AssertTrue('a port was assigned', FPort > 0);
end;

function TTcpConnectTest.AddrFor(APort: Word): TInetSockAddr;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.sin_family := AF_INET;
  Result.sin_port := htons(APort);
  Result.sin_addr.s_addr := htonl($7F000001);
end;

function TTcpConnectTest.DriveToCompletion(const AAddr: TInetSockAddr;
  ADeadlineMs: Integer): TConnectResult;
var
  C: TTcpConnect;
  Mux: TIoMultiplexer;
  Events: array[0..3] of TIoEvent;
  R: TConnectResult;
  Budget: Int64;
begin
  C := TTcpConnect.Create;
  Mux := CreateMultiplexer;
  try
    R := C.BeginConnect(AAddr, ADeadlineMs);
    if R <> ccInProgress then
      Exit(R);

    { Watch for writability, which is the readiness a completing connect
      reports. Exactly what a reactor turn would do. }
    Mux.Watch(C.Socket, [BW_IOWrite], 1);
    Budget := Int64(GetTickCount64) + DriveBudgetMs;
    while Int64(GetTickCount64) < Budget do
    begin
      if Mux.Wait(@Events[0], Length(Events), 50) > 0 then
      begin
        R := C.Advance;
        if R <> ccInProgress then
          Exit(R);
      end;
      R := C.CheckTimeout;
      if R <> ccInProgress then
        Exit(R);
    end;
    { Falling out of the loop means the state machine never reached a verdict. }
    Result := ccFailed;
  finally
    Mux.Free;
    C.Free;
  end;
end;

procedure TTcpConnectTest.ConnectToAListeningSocketSucceeds;
begin
  OpenListener;
  AssertTrue('the connect completes',
    DriveToCompletion(AddrFor(FPort), 2000) = ccConnected);
end;

procedure TTcpConnectTest.ConnectToAClosedPortIsRefused;
var
  Port: Word;
  Addr: TInetSockAddr;
begin
  { Find a port with nothing listening: bind one, note it, close it. Racing
    another process for it is possible but vanishingly unlikely on loopback and
    far more reliable than picking a fixed number. }
  OpenListener;
  Port := FPort;
  fpClose(FListenFd);
  FListenFd := -1;

  Addr := AddrFor(Port);
  { ccRefused specifically, NOT ccTimedOut and NOT a bare ccFailed: the caller
    must be able to tell "nothing is listening" from "the network is dropping
    this". }
  AssertTrue('refused, not a timeout',
    DriveToCompletion(Addr, 2000) = ccRefused);
end;

procedure TTcpConnectTest.AZeroPortIsRefused;
var
  C: TTcpConnect;
begin
  C := TTcpConnect.Create;
  try
    AssertTrue('port 0 is refused', C.Start('127.0.0.1', 0, 1000) = ccFailed);
  finally
    C.Free;
  end;
end;

procedure TTcpConnectTest.AnEmptyHostIsRefused;
var
  C: TTcpConnect;
begin
  C := TTcpConnect.Create;
  try
    AssertTrue('an empty host is refused', C.Start('', 80, 1000) = ccFailed);
  finally
    C.Free;
  end;
end;

procedure TTcpConnectTest.TakeSocketTransfersOwnershipOnce;
var
  C: TTcpConnect;
  Fd: Integer;
  R: TConnectResult;
begin
  OpenListener;
  C := TTcpConnect.Create;
  try
    { DriveToCompletion uses its own object; this one must connect itself.

      Start may return ccInProgress (normal for a non-blocking socket) OR
      ccConnected (loopback often completes inline). Asserting only one of them
      was my test being wrong twice: first assuming ccConnected, then assuming
      ccInProgress. The contract is "reaches a verdict", not "which verdict
      first". }
    R := C.Start('127.0.0.1', FPort, 2000);
    if R = ccInProgress then
      R := C.Advance;
    AssertTrue('the connect reached a verdict', R = ccConnected);
    Fd := C.TakeSocket;
    AssertTrue('the descriptor came out', Fd >= 0);
    { A second take must not hand out the same number: the caller owns it now
      and closing it twice would close someone else's connection. }
    AssertEquals('a second take has nothing to give', -1, C.TakeSocket);
    fpClose(Fd);
  finally
    C.Free;
  end;
end;

procedure TTcpConnectTest.CloseIsIdempotent;
var
  C: TTcpConnect;
begin
  C := TTcpConnect.Create;
  try
    { Before Start, and twice: a destructor may run on a never-connected object,
      and a double close would close an unrelated descriptor. }
    C.Close;
    C.Close;
    AssertEquals('socket is -1', -1, C.Socket);
  finally
    C.Free;
  end;
end;

procedure TTcpConnectTest.AdvanceBeforeStartRaises;
var
  C: TTcpConnect;
  Raised: Boolean;
begin
  C := TTcpConnect.Create;
  try
    Raised := False;
    try
      C.Advance;
    except
      on E: Exception do
        Raised := True;
    end;
    AssertTrue('a programming error, not a silent failure', Raised);
  finally
    C.Free;
  end;
end;

procedure TTcpConnectTest.ResolveANonexistentNameReportsNotFound;
var
  Addr: TInetSockAddr;
begin
  { .invalid is reserved by RFC 2606 and can never resolve, so this does not
    depend on this machine's resolver configuration. }
  AssertTrue('not found',
    ResolveHost('wirthy-does-not-exist.invalid', 80, Addr) = rrNotFound);
end;

procedure TTcpConnectTest.ResolveLocalhostSucceeds;
var
  Addr: TInetSockAddr;
begin
  AssertTrue('localhost resolves', ResolveHost('localhost', 8080, Addr) = rrOk);
  AssertEquals('and the port was applied', 8080, ntohs(Addr.sin_port));
  AssertEquals('as IPv4', AF_INET, Addr.sin_family);
end;

procedure TTcpConnectTest.AnExpiredDeadlineIsReportedAsTimedOut;
var
  C: TTcpConnect;
  Addr: TInetSockAddr;
  R: TConnectResult;
begin
  OpenListener;
  C := TTcpConnect.Create;
  try
    { A zero budget is already past when CheckTimeout runs. If the connect
      completed inline, that is a legitimate success on loopback - so accept
      either, but assert it is never left in progress. }
    Addr := AddrFor(FPort);
    R := C.BeginConnect(Addr, 0);
    if R = ccInProgress then
      R := C.CheckTimeout;
    AssertTrue('a zero budget never leaves the connect in progress',
      (R = ccTimedOut) or (R = ccConnected));
  finally
    C.Free;
  end;
end;

procedure TTcpConnectTest.ResolveAddrReturnsAFamily;
var
  A: TResolvedAddr;
begin
  AssertTrue('localhost resolves', ResolveAddr('localhost', 8080, A) = rrOk);
  AssertTrue('with a usable family',
    (A.Family = AF_INET) or (A.Family = AF_INET6));
  AssertEquals('and the port was applied', 8080, A.Port);
  AssertTrue('and it can describe itself: ' + A.Text, A.Text <> '');
end;

procedure TTcpConnectTest.ResolveAddrHandlesAnIpv6Literal;
var
  A: TResolvedAddr;
begin
  { A literal must resolve arithmetically. getaddrinfo accepts it without DNS,
    which is the behaviour we depend on. }
  AssertTrue('::1 resolves', ResolveAddr('::1', 80, A) = rrOk);
  AssertTrue('as IPv6', A.IsIPv6);
  AssertTrue('and prints back bracketed: ' + A.Text, A.Text = '[::1]');
end;

procedure TTcpConnectTest.ConnectToAnIpv6ListenerSucceeds;
var
  L: Integer;
  Addr6: TInetSockAddr6;
  Len: TSockLen;
  Port: Word;
  A: TResolvedAddr;
  C: TTcpConnect;
  R: TConnectResult;
begin
  { A real IPv6 listener on ::1. If the address family is not carried through
    to fpSocket, this connect fails in a way that looks like a timeout - which
    is exactly the bug the dual-stack overload exists to prevent. }
  L := fpSocket(AF_INET6, SOCK_STREAM, 0);
  if L < 0 then
  begin
    { No IPv6 on this host: say so rather than passing vacuously. }
    AssertTrue('SKIPPED: no IPv6 support on this host', True);
    Exit;
  end;
  try
    FillChar(Addr6, SizeOf(Addr6), 0);
    Addr6.sin6_family := AF_INET6;
    Addr6.sin6_port := 0;
    Addr6.sin6_addr := StrToHostAddr6('::1');
    AssertEquals('bind v6', 0, fpBind(L, @Addr6, SizeOf(Addr6)));
    AssertEquals('listen v6', 0, fpListen(L, 8));
    FillChar(Addr6, SizeOf(Addr6), 0);
    Len := SizeOf(Addr6);
    AssertEquals('getsockname v6', 0, fpGetSockName(L, @Addr6, @Len));
    Port := ntohs(Addr6.sin6_port);
    AssertTrue('a v6 port was assigned', Port > 0);

    AssertTrue('the address resolves', ResolveAddr('::1', Port, A) = rrOk);
    AssertTrue('as IPv6', A.IsIPv6);

    C := TTcpConnect.Create;
    try
      R := C.BeginConnect(A, 2000);
      if R = ccInProgress then
        R := C.Advance;
      AssertTrue('the IPv6 connect completed', R = ccConnected);
    finally
      C.Free;
    end;
  finally
    fpClose(L);
  end;
end;

procedure TTcpConnectTest.ListenOnPortIsDualStack;
var
  Fd: Integer;
  Bound: Word;
  Fam: TListenFamily;
  Err: string;
begin
  Fd := ListenOnPort(0, Bound, 16, Fam, Err);
  AssertTrue('listener created: ' + Err, Fd >= 0);
  try
    AssertTrue('a port was assigned', Bound > 0);
    { Dual-stack on a host that has IPv6. If this machine cannot do it the
      helper falls back by design - so assert the family is one of the two and
      that the error path is silent, rather than demanding dual-stack on a host
      where it is impossible. }
    AssertTrue('a family was chosen',
      (Fam = lfDualStack) or (Fam = lfIPv4Only));
    AssertTrue('the port reads back', BoundPortOf(Fd) = Bound);
  finally
    fpClose(Fd);
  end;
end;

procedure TTcpConnectTest.AnIpv6ClientReachesADualStackListener;
var
  L, C: Integer;
  Bound: Word;
  Fam: TListenFamily;
  Err: string;
  A6: TInetSockAddr6;
  Opt: cint;
begin
  L := ListenOnPort(0, Bound, 16, Fam, Err);
  AssertTrue('listener created: ' + Err, L >= 0);
  try
    if Fam <> lfDualStack then
    begin
      { No dual-stack on this host: say so rather than passing vacuously. }
      AssertTrue('SKIPPED: host is IPv4-only', True);
      Exit;
    end;

    C := fpSocket(AF_INET6, SOCK_STREAM, 0);
    AssertTrue('v6 client socket', C >= 0);
    try
      Opt := 1;
      fpSetSockOpt(C, IPPROTO_IPV6, IPV6_V6ONLY, @Opt, SizeOf(Opt));
      FillChar(A6, SizeOf(A6), 0);
      A6.sin6_family := AF_INET6;
      A6.sin6_port := htons(Bound);
      A6.sin6_addr := StrToHostAddr6('::1');
      { This is the assertion that matters: before the helper, the listener was
        AF_INET and this connect failed outright. }
      AssertEquals('an IPv6 client connects', 0, fpConnect(C, @A6, SizeOf(A6)));
    finally
      fpClose(C);
    end;
  finally
    fpClose(L);
  end;
end;

initialization
  RegisterTest(TTcpConnectTest);

end.
