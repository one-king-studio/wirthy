unit Wirthy.NetMultiplexer;
{ The IO multiplexer seam: "which descriptors are ready?" and nothing else.

  Two drivers behind one interface:
    - TEpollMultiplexer  (Linux) O(ready) per wakeup - the fast path
    - TPollMultiplexer   (portable, incl. macOS) O(watched) per wakeup

  The interface is an UPSERT Watch (not add/mod), so the reactor never has to
  know what the driver has cached. It reports BW_IOError and BW_IOHangup
  unconditionally: a driver that drops them makes the reactor spin forever on a
  half-closed socket.

  Verified platform facts (see docs/guidelines/fpc-gotchas.md):
    - epoll_create/ctl/wait ARE bound in FPC's `linux` unit; TEPoll_Event is 12
      bytes on x86-64.
    - EPOLLRDHUP is NOT exported; declared here as $2000 (stable Linux ABI).
    - FpPoll IS bound in BaseUnix and takes a `var` array of TPollFd.
    - FpAccept4 is NOT bound; declared here as an external.

  Linux-first; the poll driver is the portable baseline. }

{$mode delphi}{$H+}{$POINTERMATH ON}

interface

uses
  SysUtils, BaseUnix, Sockets
  {$ifdef linux}, linux{$endif};

type
  { One enum, two sets. FPC cannot declare the same identifier as a member of two
    different set types, which is what broke when the names were renamed. }
  TIoFlag = (BW_IORead, BW_IOWrite, BW_IOError, BW_IOHangup);
  TIoInterest = set of BW_IORead..BW_IOWrite;
  TIoReady = set of TIoFlag;

  TIoEvent = record
    Fd: Integer;
    Tag: PtrUInt;
    Ready: TIoReady;
  end;
  PIoEvent = ^TIoEvent;

  TIoMultiplexer = class
  public
    { Register or update AFd. Idempotent by design. }
    procedure Watch(AFd: Integer; AInterest: TIoInterest; ATag: PtrUInt); virtual; abstract;
    procedure Unwatch(AFd: Integer); virtual; abstract;
    { Block up to ATimeoutMs (-1 = forever, 0 = poll). Returns event count. }
    function Wait(AEvents: PIoEvent; AMaxEvents: Integer; ATimeoutMs: Integer): Integer;
      virtual; abstract;
    procedure Close; virtual; abstract;
  end;

function CreateMultiplexer: TIoMultiplexer;

{ Set O_NONBLOCK. }
function SetNonBlocking(AFd: Integer): Boolean;
{ accept4 with SOCK_NONBLOCK and SOCK_CLOEXEC in one syscall, instead of
  accept + two fcntl calls per connection. Declared here because FPC does not
  bind it (verified). }
function AcceptNonBlocking(AListenFd: Integer): Integer;

{ Zero-copy send of ASize bytes from AInFd to AOutFd, starting at AOffset.
  Returns bytes sent, 0 at EOF, or -1 on error (EAGAIN included).

  This is the right primitive for static files: the kernel moves bytes from the
  page cache to the socket without copying them into user space, so a 64 MiB
  response does NOT cost 64 MiB of process memory the way buffering does.

  Declared here because FPC binds only the syscall NUMBER (syscall_nr_sendfile),
  not the function. Verified callable on this machine. It is a direct libc
  external, so errno afterwards must come from SendFileCErrno, not fpgeterrno -
  the same trap that made the EMFILE branch unreachable. }
function SendFileTo(AOutFd, AInFd: Integer; AOffset, ASize: Int64): Int64;
function SendFileCErrno: cint;

{ The errno of the LAST libc call, not the last FPC RTS call.

  THIS MATTERS: `accept4` below is declared as a direct libc external, and libc's
  errno is a different variable from the one `fpgeterrno` reads. Calling
  `fpgeterrno` after `accept4` therefore returns FPC's stale value, never
  EMFILE - which silently disabled every errno branch in the accept loop and
  left it spinning at 100% CPU. Anything that follows a direct libc call must
  read errno through here. }
{ The errno of the last LIBC call, not the last FPC RTS call.

  This matters. `accept4` below is a direct libc external, and libc's errno is a
  different variable from the one `fpgeterrno` reads. VERIFIED on this machine:
  after `accept4(-1, ...)`, `fpgeterrno` returns 0 while libc's errno is 9
  (EBADF). Any errno check after a direct libc call that uses `fpgeterrno` reads
  a variable the callee never wrote - which silently disabled every errno branch
  in the accept loop and left it spinning at 100% CPU. }
{ The errno of the last `accept` attempt.

  Necessary because `accept4` is a direct libc external, and libc's errno is a
  DIFFERENT variable from the one `fpgeterrno` reads. Verified on this machine:
  after `accept4(-1, ...)`, `fpgeterrno` returns 0 while libc's errno is 9
  (EBADF). An accept loop that checks `fpgeterrno` therefore never sees EMFILE,
  never pauses, and spins at 100% CPU under descriptor pressure.

  The value is captured inside AcceptNonBlocking, immediately after the call, so
  nothing can clobber it before it is read. }
function AcceptErrno: cint;

const
  { FPC's linux unit does not export EPOLLRDHUP. This is the stable Linux ABI
    value; needed to see a half-close while edge-triggered. }
  EpollRdhup = $2000;

implementation

var
  { The errno from the most recent accept, written by AcceptNonBlocking and read
    by AcceptErrno. }
  GAcceptErrno: cint;

{$ifdef linux}
function __errno_location: pcint; cdecl; external 'c' name '__errno_location';

function accept4(sockfd: cint; addr: Pointer; addrlen: Pointer;
  flags: cint): cint; cdecl; external 'c' name 'accept4';
{$endif}

function AcceptErrno: cint;
begin
  Result := GAcceptErrno;
end;

function SetNonBlocking(AFd: Integer): Boolean;
var
  Flags: cint;
begin
  { O_NONBLOCK is 0o4000 = 2048 on Linux x86-64. Same value as SOCK_NONBLOCK for
    the platforms we build for, and FPC does not export O_NONBLOCK from BaseUnix
    on all targets. }
  Flags := FpFcntl(AFd, F_GETFL, 0);
  if Flags < 0 then
    Exit(False);
  Result := FpFcntl(AFd, F_SETFL, Flags or 2048) >= 0;
end;

function AcceptNonBlocking(AListenFd: Integer): Integer;
begin
  {$ifdef linux}
  Result := accept4(cint(AListenFd), nil, nil, SOCK_NONBLOCK or SOCK_CLOEXEC);
  { Capture errno HERE, while it still describes this call. This is the whole
    point of the wrapper: the reactor's errno checks must see libc's value, not
    FPC's unrelated one. }
  if Result < 0 then
    GAcceptErrno := __errno_location()^
  else
    GAcceptErrno := 0;
  {$else}
  Result := fpAccept(AListenFd, nil, nil);
  if Result < 0 then
    GAcceptErrno := fpgeterrno
  else
  begin
    GAcceptErrno := 0;
    SetNonBlocking(Result);
  end;
  {$endif}
end;

var
  GSendFileErrno: cint;

function SendFileCErrno: cint;
begin
  Result := GSendFileErrno;
end;

{$ifdef linux}
function sendfile64(out_fd: cint; in_fd: cint; offset: PInt64;
  count: PtrUInt): Int64; cdecl; external 'c' name 'sendfile64';
{$endif}

function SendFileTo(AOutFd, AInFd: Integer; AOffset, ASize: Int64): Int64;
{$ifdef linux}
var
  Off: Int64;
{$endif}
begin
  {$ifdef linux}
  Off := AOffset;
  { sendfile64, not sendfile: the 32-bit variant truncates beyond 2 GiB on some
    ABIs. The offset is passed by pointer so the kernel advances it for us on a
    partial send, which is what makes a retry-on-EAGAIN loop correct. }
  Result := sendfile64(cint(AOutFd), cint(AInFd), @Off, PtrUInt(ASize));
  if Result < 0 then
    GSendFileErrno := __errno_location()^
  else
    GSendFileErrno := 0;
  {$else}
  { Not bound outside Linux; the caller falls back to a buffered write. }
  Result := -1;
  GSendFileErrno := ESysENOSYS;
  {$endif}
end;

{$ifdef linux}

type
  TEpollMultiplexer = class(TIoMultiplexer)
  private
    FEfd: Integer;
    { Sized ONCE at construction. Wait runs on every reactor turn - tens of
      thousands of times a second under load - so allocating a marshalling array
      per call was a heap round-trip on the hottest path. AMaxEvents is fixed by
      the reactor, so a field costs nothing and allocates never. }
    FEvents: array of TEPoll_Event;
    FEventCap: Integer;
    { fd -> "probably already registered" - a HINT, not authority. Its only job
      is to avoid making a failing epoll_ctl the COMMON path for every new
      connection (ADD when unregistered, MOD when registered). It duplicates
      state the kernel already owns, and the kernel drops closed fds from its
      interest list without telling this array, so it WILL go stale. Watch()
      therefore recovers in both directions (ENOENT -> ADD, EEXIST -> MOD), which
      makes a stale entry cost one extra syscall instead of raising and killing
      the reactor thread - which is exactly what it did once. Grows to the highest
      fd seen. }
    FRegistered: array of Boolean;
    procedure EnsureRegisteredCapacity(AFd: Integer);
  public
    constructor Create;
    destructor Destroy; override;
    procedure Watch(AFd: Integer; AInterest: TIoInterest; ATag: PtrUInt); override;
    procedure Unwatch(AFd: Integer); override;
    function Wait(AEvents: PIoEvent; AMaxEvents: Integer;
      ATimeoutMs: Integer): Integer; override;
    procedure Close; override;
  end;

function EpollMask(AInterest: TIoInterest): LongWord;
begin
  Result := 0;
  if BW_IORead in AInterest then
    Result := Result or EPOLLIN;
  if BW_IOWrite in AInterest then
    Result := Result or EPOLLOUT;
  { Level-triggered by contract. EPOLLET is added only once drain-to-EAGAIN is
    tested; a missed drain under ET hangs the connection forever. }
  Result := Result or EpollRdhup;
end;

constructor TEpollMultiplexer.Create;
begin
  inherited Create;
  FEfd := epoll_create1(0);
  if FEfd < 0 then
    raise Exception.CreateFmt('epoll_create1 failed: errno %d', [fpgeterrno]);
  { The reactor's event array is 256; size to match so the field is reused
    without a per-call SetLength. It grows on demand if a caller asks for more. }
  FEventCap := 256;
  SetLength(FEvents, FEventCap);
  SetLength(FRegistered, 256);
end;

destructor TEpollMultiplexer.Destroy;
begin
  Close;
  inherited;
end;

procedure TEpollMultiplexer.EnsureRegisteredCapacity(AFd: Integer);
var
  NewCap: Integer;
begin
  if AFd < Length(FRegistered) then
    Exit;
  NewCap := Length(FRegistered);
  if NewCap < 64 then
    NewCap := 64;
  while NewCap <= AFd do
    NewCap := NewCap * 2;
  SetLength(FRegistered, NewCap);
end;

procedure TEpollMultiplexer.Watch(AFd: Integer; AInterest: TIoInterest;
  ATag: PtrUInt);
var
  Ev: TEPoll_Event;
  R: cint;
  Op: cint;
begin
  FillChar(Ev, SizeOf(Ev), 0);
  Ev.events := EpollMask(AInterest);
  Ev.data.u64 := ATag;

  { ONE epoll_ctl per call. The registration map decides ADD vs MOD, so the
    common path (a new connection) is not a failing MOD first. }
  EnsureRegisteredCapacity(AFd);
  if FRegistered[AFd] then
    Op := EPOLL_CTL_MOD
  else
    Op := EPOLL_CTL_ADD;

  R := epoll_ctl(FEfd, Op, cint(AFd), @Ev);
  { RECOVER IN BOTH DIRECTIONS. This map is a CACHE of kernel state, not a copy
    of it: the kernel drops a closed fd from its interest list on its own, and
    nothing tells this array. So either direction can be stale.

      MOD said registered, but the fd was closed  -> ENOENT -> ADD
      ADD said unregistered, but it is registered -> EEXIST -> MOD

    Both are cheap and rare. Without them the map would be authoritative, and an
    authoritative copy of kernel state is what killed the reactor once: a stale
    `True` produced a failing MOD, raised, and took the thread down. }
  if R < 0 then
  begin
    case fpgeterrno of
      ESysENOENT:
        if Op = EPOLL_CTL_MOD then
        begin
          Op := EPOLL_CTL_ADD;
          R := epoll_ctl(FEfd, Op, cint(AFd), @Ev);
        end;
      ESysEEXIST:
        if Op = EPOLL_CTL_ADD then
        begin
          Op := EPOLL_CTL_MOD;
          R := epoll_ctl(FEfd, Op, cint(AFd), @Ev);
        end;
    else
      { Any other errno is a real failure; fall through to the raise below. }
    end;
  end;
  if R < 0 then
    raise Exception.CreateFmt('epoll_ctl(%d) fd %d failed: errno %d',
      [Op, AFd, fpgeterrno]);
  FRegistered[AFd] := True;
end;

procedure TEpollMultiplexer.Unwatch(AFd: Integer);
var
  Ev: TEPoll_Event;
begin
  FillChar(Ev, SizeOf(Ev), 0);
  epoll_ctl(FEfd, EPOLL_CTL_DEL, cint(AFd), @Ev);
  if (AFd >= 0) and (AFd < Length(FRegistered)) then
    FRegistered[AFd] := False;
end;

function TEpollMultiplexer.Wait(AEvents: PIoEvent; AMaxEvents: Integer;
  ATimeoutMs: Integer): Integer;
var
  N, I: Integer;
  R: TIoReady;
begin
  { Reuse the field: no allocation on the reactor's hottest path. Grows only if a
    caller asks for more events than last time. }
  if AMaxEvents > FEventCap then
  begin
    FEventCap := AMaxEvents;
    SetLength(FEvents, FEventCap);
  end;

  N := epoll_wait(FEfd, @FEvents[0], cint(AMaxEvents), cint(ATimeoutMs));
  if N < 0 then
    N := 0;
  for I := 0 to N - 1 do
  begin
    AEvents[I].Fd := FEvents[I].data.fd;
    AEvents[I].Tag := FEvents[I].data.u64;
    R := [];
    if (FEvents[I].events and (EPOLLIN or EPOLLPRI)) <> 0 then
      Include(R, BW_IORead);
    if (FEvents[I].events and EPOLLOUT) <> 0 then
      Include(R, BW_IOWrite);
    if (FEvents[I].events and EPOLLERR) <> 0 then
      Include(R, BW_IOError);
    if (FEvents[I].events and (EPOLLHUP or EpollRdhup)) <> 0 then
      Include(R, BW_IOHangup);
    { A hangup is also readable: the peer's FIN must be consumed. }
    if BW_IOHangup in R then
      Include(R, BW_IORead);
    AEvents[I].Ready := R;
    { The tag, not the fd, identifies the connection - epoll's data union
      carries it precisely so a closed fd can be reused without confusion. }
  end;
  Result := N;
end;

procedure TEpollMultiplexer.Close;
begin
  if FEfd >= 0 then
  begin
    fpClose(FEfd);
    FEfd := -1;
  end;
end;

{$endif}

type
  TPollMultiplexer = class(TIoMultiplexer)
  private
    FFds: array of TPollFd;
    FKeys: array of PtrUInt;
    { Highest used slot + 1. Poll re-sends the whole set every wait, so the
      array IS the watch set. }
    FCount: Integer;
    function FindSlot(AFd: Integer): Integer;
  public
    constructor Create;
    procedure Watch(AFd: Integer; AInterest: TIoInterest; ATag: PtrUInt); override;
    procedure Unwatch(AFd: Integer); override;
    function Wait(AEvents: PIoEvent; AMaxEvents: Integer;
      ATimeoutMs: Integer): Integer; override;
    procedure Close; override;
  end;

constructor TPollMultiplexer.Create;
begin
  inherited Create;
  SetLength(FFds, 0);
  SetLength(FKeys, 0);
  FCount := 0;
end;

function TPollMultiplexer.FindSlot(AFd: Integer): Integer;
var
  I: Integer;
begin
  for I := 0 to FCount - 1 do
    if FFds[I].fd = AFd then
      Exit(I);
  Result := -1;
end;

procedure TPollMultiplexer.Watch(AFd: Integer; AInterest: TIoInterest;
  ATag: PtrUInt);
var
  Slot: Integer;
  Mask: SmallInt;
begin
  Mask := 0;
  if BW_IORead in AInterest then
    Mask := Mask or POLLIN;
  if BW_IOWrite in AInterest then
    Mask := Mask or POLLOUT;

  Slot := FindSlot(AFd);
  if Slot < 0 then
  begin
    Slot := FCount;
    Inc(FCount);
    SetLength(FFds, FCount);
    SetLength(FKeys, FCount);
  end;
  FFds[Slot].fd := AFd;
  FFds[Slot].events := Mask;
  FFds[Slot].revents := 0;
  FKeys[Slot] := ATag;
end;

procedure TPollMultiplexer.Unwatch(AFd: Integer);
var
  Slot, I: Integer;
begin
  Slot := FindSlot(AFd);
  if Slot < 0 then
    Exit;
  { Compact by moving the last entry into the hole. }
  for I := Slot to FCount - 2 do
  begin
    FFds[I] := FFds[I + 1];
    FKeys[I] := FKeys[I + 1];
  end;
  Dec(FCount);
  SetLength(FFds, FCount);
  SetLength(FKeys, FCount);
end;

function TPollMultiplexer.Wait(AEvents: PIoEvent; AMaxEvents: Integer;
  ATimeoutMs: Integer): Integer;
var
  I, N, Out: Integer;
  R: TIoReady;
begin
  if FCount = 0 then
    Exit(0);
  for I := 0 to FCount - 1 do
    FFds[I].revents := 0;
  { FpPoll takes a POINTER to an array of pollfd, plus a count (verified:
    passing a dynamic array gives "Got Array Of pollfd, expected ppollfd").
    A static array decays to the pointer, which is why the first probe appeared
    to accept the array directly. }
  N := FpPoll(PPollFd(@FFds[0]), cuint(FCount), cint(ATimeoutMs));
  if N <= 0 then
    Exit(0);
  Out := 0;
  for I := 0 to FCount - 1 do
  begin
    if Out >= AMaxEvents then
      Break;
    if FFds[I].revents = 0 then
      Continue;
    R := [];
    if (FFds[I].revents and POLLIN) <> 0 then
      Include(R, BW_IORead);
    if (FFds[I].revents and POLLOUT) <> 0 then
      Include(R, BW_IOWrite);
    if (FFds[I].revents and POLLERR) <> 0 then
      Include(R, BW_IOError);
    if (FFds[I].revents and POLLHUP) <> 0 then
      Include(R, BW_IOHangup);
    AEvents[Out].Fd := FFds[I].fd;
    AEvents[Out].Tag := FKeys[I];
    AEvents[Out].Ready := R;
    Inc(Out);
  end;
  Result := Out;
end;

procedure TPollMultiplexer.Close;
begin
  SetLength(FFds, 0);
  SetLength(FKeys, 0);
  FCount := 0;
end;

function CreateMultiplexer: TIoMultiplexer;
begin
  {$ifdef linux}
  Result := TEpollMultiplexer.Create;
  {$else}
  Result := TPollMultiplexer.Create;
  {$endif}
end;

end.
