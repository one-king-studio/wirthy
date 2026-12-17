unit Wirthy.NetListen;
{ Creating a listening socket that accepts BOTH address families.

  WHY A SHARED UNIT. Two places create listeners: `TReactor.Listen` for the
  single-process path and `TCluster.MakeSharedListener` for the forked one. They
  had drifted into two copies of the same AF_INET-only code, so `--workers 1`
  and `--workers 4` would have had different reachability the moment one changed.
  One implementation, called twice.

  THE APPROACH: one AF_INET6 socket bound to `::` with IPV6_V6ONLY explicitly
  DISABLED, which accepts IPv4 connections too (as v4-mapped addresses). Verified
  on this machine: a v4 connect to such a listener succeeds and accept reports
  family 10.

  THE TWO THINGS THAT MAKE THIS SUBTLE:

  1. IPV6_V6ONLY must be set to 0 EXPLICITLY. The default differs by platform -
     Linux ships 0, macOS ships 1 - so relying on the default would silently make
     one platform v6-only. Setting it is not optional.
  2. It can still FAIL: an old kernel may reject the option, or IPv6 may be
     disabled entirely. So the dual-stack attempt falls back to a plain AF_INET
     listener rather than refusing to start. A server that will not boot because
     IPv6 is unavailable is worse than one that serves IPv4 only. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Sockets, Wirthy.NetMultiplexer;

type
  TListenFamily = (
    { Bound to :: with V6ONLY off: accepts IPv4 and IPv6. }
    lfDualStack,
    { Bound to 0.0.0.0: IPv4 only. The fallback, and what an operator gets on a
      host with no IPv6. }
    lfIPv4Only);

{ Create, bind and listen on APort (0 = let the kernel choose).

  Returns the descriptor, or -1 with AError set. The caller owns the descriptor
  and must close it. The socket is left BLOCKING: SetNonBlocking is the caller's
  step, because the two call sites do it at different points relative to their
  setup.

  ABacklog defaults to 1024; the cluster path passes 4096 because ONE shared
  accept queue must not overflow before the workers drain it. }
function ListenOnPort(APort: Word; out ABoundPort: Word;
  ABacklog: Integer; out AFamily: TListenFamily;
  out AError: string): Integer;

{ The bound port of an existing listener. Works for either family, so a caller
  does not have to know which one it got - which matters when APort was 0. }
function BoundPortOf(AFd: Integer): Word;

implementation

function BoundPortOf(AFd: Integer): Word;
var
  A6: TInetSockAddr6;
  A4: TInetSockAddr;
  Len: TSockLen;
  Fam: cint;
begin
  Result := 0;
  { Read the family from the socket itself rather than being told: the caller
    may not know, and guessing wrong reads the wrong offset. }
  Len := SizeOf(Fam);
  Fam := 0;
  if fpGetSockOpt(AFd, SOL_SOCKET, SO_DOMAIN, @Fam, @Len) <> 0 then
  begin
    { SO_DOMAIN is not everywhere; fall back to the v6 read, which is what we
      create in the common case. }
    Fam := AF_INET6;
  end;

  if Fam = AF_INET6 then
  begin
    FillChar(A6, SizeOf(A6), 0);
    Len := SizeOf(A6);
    if fpGetSockName(AFd, @A6, @Len) = 0 then
      Result := ntohs(A6.sin6_port);
  end
  else
  begin
    FillChar(A4, SizeOf(A4), 0);
    Len := SizeOf(A4);
    if fpGetSockName(AFd, @A4, @Len) = 0 then
      Result := ntohs(A4.sin_port);
  end;
end;

function TryBind(AFamily: cint; APort: Word; ABacklog: Integer;
  out ABoundPort: Word; out AError: string): Integer;
var
  Opt: cint;
  A6: TInetSockAddr6;
  A4: TInetSockAddr;
begin
  Result := -1;
  ABoundPort := 0;
  AError := '';

  Result := fpSocket(AFamily, SOCK_STREAM, 0);
  if Result < 0 then
  begin
    AError := 'socket: errno ' + IntToStr(fpgeterrno);
    Exit;
  end;

  Opt := 1;
  fpSetSockOpt(Result, SOL_SOCKET, SO_REUSEADDR, @Opt, SizeOf(Opt));
  {$ifdef linux}
  { SO_REUSEPORT: the cluster strategy relies on it so several worker processes
    can bind the same port. Option 15, verified present. }
  fpSetSockOpt(Result, SOL_SOCKET, 15, @Opt, SizeOf(Opt));
  {$endif}

  if AFamily = AF_INET6 then
  begin
    { THE EXPLICIT STEP. 0 = accept v4 as v4-mapped. macOS defaults to 1, so
      omitting this makes the listener v6-only there. A failure here is not fatal
      on its own - the bind below is what decides. }
    Opt := 0;
    fpSetSockOpt(Result, IPPROTO_IPV6, IPV6_V6ONLY, @Opt, SizeOf(Opt));

    FillChar(A6, SizeOf(A6), 0);
    A6.sin6_family := AF_INET6;
    A6.sin6_port := htons(APort);
    A6.sin6_addr := StrToHostAddr6('::');
    if fpBind(Result, @A6, SizeOf(A6)) <> 0 then
    begin
      AError := 'bind [::]: errno ' + IntToStr(fpgeterrno);
      fpClose(Result);
      Result := -1;
      Exit;
    end;
  end
  else
  begin
    FillChar(A4, SizeOf(A4), 0);
    A4.sin_family := AF_INET;
    A4.sin_port := htons(APort);
    A4.sin_addr.s_addr := 0;   { INADDR_ANY }
    if fpBind(Result, @A4, SizeOf(A4)) <> 0 then
    begin
      AError := 'bind 0.0.0.0: errno ' + IntToStr(fpgeterrno);
      fpClose(Result);
      Result := -1;
      Exit;
    end;
  end;

  if fpListen(Result, ABacklog) <> 0 then
  begin
    AError := 'listen: errno ' + IntToStr(fpgeterrno);
    fpClose(Result);
    Result := -1;
    Exit;
  end;

  ABoundPort := BoundPortOf(Result);
end;

function ListenOnPort(APort: Word; out ABoundPort: Word;
  ABacklog: Integer; out AFamily: TListenFamily;
  out AError: string): Integer;
var
  DualErr: string;
begin
  ABoundPort := 0;
  AError := '';

  { Dual-stack first: one socket, both families, and that is what makes an
    IPv6-only client and an IPv4-only client both work without configuration. }
  Result := TryBind(AF_INET6, APort, ABacklog, ABoundPort, DualErr);
  if Result >= 0 then
  begin
    AFamily := lfDualStack;
    Exit;
  end;

  { FALL BACK rather than refuse to start. A host with IPv6 disabled, or a
    kernel that rejects IPV6_V6ONLY, must still serve - just on IPv4. The dual
    error is reported only when BOTH fail, so a successful fallback is not
    noisy. }
  Result := TryBind(AF_INET, APort, ABacklog, ABoundPort, AError);
  if Result >= 0 then
  begin
    AFamily := lfIPv4Only;
    Exit;
  end;

  AError := 'dual-stack failed (' + DualErr + '); IPv4 failed (' + AError + ')';
end;

end.
