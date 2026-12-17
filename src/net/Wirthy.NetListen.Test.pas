unit Wirthy.NetListen.Test;
{ Tests for the listening-socket helper (docs/features/Cache/ — prerequisite P3).

  WHY THIS SUITE EXISTS. `ListenOnPort` binds `::` (dual-stack) or `0.0.0.0`
  (the IPv4 fallback) - every interface, always. There was no way to bind
  loopback, and a cache with no authentication that can only listen on every
  interface is unsafe by default. `ListenOnHost` is the way out: an explicit
  host binds exactly that address, and an empty host keeps today's behaviour so
  the HTTP server is untouched. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.NetListen;

type
  TNetListenTest = class(TTestCase)
  published
    { THE ONE THAT MATTERS: 127.0.0.1 binds loopback only. Asserted by reading
      the bound address back off the socket - the wildcard bind this exists to
      replace reports 0.0.0.0 here - and by connecting to it. }
    procedure LoopbackBindIsBoundToLoopback;
    { An empty host is today's behaviour: dual-stack first, IPv4 fallback. This
      is what keeps the HTTP server (which passes '') unchanged. }
    procedure AnEmptyHostKeepsTheWildcardBehaviour;
  end;

implementation

{ The IPv4 address a socket is actually bound to, host order. 0 means the
  wildcard: that is the failure this suite exists to catch. }
function BoundAddr4(AFd: Integer): LongWord;
var
  A4: TInetSockAddr;
  Len: TSockLen;
begin
  Result := 0;
  FillChar(A4, SizeOf(A4), 0);
  Len := SizeOf(A4);
  if fpGetSockName(AFd, @A4, @Len) = 0 then
    Result := ntohl(A4.sin_addr.s_addr);
end;

{ Connect to 127.0.0.1:APort. The loopback address is built arithmetically rather
  than parsed: StrToHostAddr needs netdb, and this suite only ever connects to
  one address. htonl is the step that matters - sin_addr wants NETWORK order. }
function ConnectLoopback(APort: Word): Integer;
var
  Addr: TInetSockAddr;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Result < 0 then
    Exit(-1);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(APort);
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Result, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Result);
    Exit(-1);
  end;
end;

procedure TNetListenTest.LoopbackBindIsBoundToLoopback;
var
  Fd, C: Integer;
  Bound: Word;
  Fam: TListenFamily;
  Err: string;
begin
  Fd := ListenOnHost(0, '127.0.0.1', 16, Bound, Fam, Err);
  AssertTrue('a loopback listener: ' + Err, Fd >= 0);
  try
    AssertTrue('a port was assigned', Bound > 0);
    AssertEquals('the port reads back', Bound, BoundPortOf(Fd));
    { THE ASSERTION: the socket is bound to 127.0.0.1, not 0.0.0.0. A wildcard
      bind would report 0 here, and would be reachable from every interface -
      which is exactly what a cache with no auth must not do by default. }
    AssertEquals('bound to 127.0.0.1, not the wildcard', $7F000001,
      BoundAddr4(Fd));
    AssertTrue('and it reports the IPv4 family', Fam = lfIPv4Only);
    C := ConnectLoopback(Bound);
    AssertTrue('a loopback client connects', C >= 0);
    if C >= 0 then
      fpClose(C);
  finally
    fpClose(Fd);
  end;
end;

procedure TNetListenTest.AnEmptyHostKeepsTheWildcardBehaviour;
var
  Fd: Integer;
  Bound: Word;
  Fam: TListenFamily;
  Err: string;
begin
  Fd := ListenOnHost(0, '', 16, Bound, Fam, Err);
  AssertTrue('a listener: ' + Err, Fd >= 0);
  try
    AssertTrue('a port was assigned', Bound > 0);
    AssertTrue('dual-stack or the IPv4 fallback',
      (Fam = lfDualStack) or (Fam = lfIPv4Only));
    AssertTrue('the port reads back', BoundPortOf(Fd) = Bound);
  finally
    fpClose(Fd);
  end;
end;

initialization
  RegisterTest(TNetListenTest);

end.
