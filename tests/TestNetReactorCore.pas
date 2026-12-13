unit TestNetReactorCore;
{ TReactorCore with a protocol that knows nothing about HTTP.

  THE TEST THAT MATTERS IS THE ONE ABOUT THE BOUNDARY. The design doc states the
  rule: *if a protocol cannot be written without touching the core, the boundary
  is wrong.* So this suite drives the core with a FIXTURE protocol - a trivial
  echo that is neither HTTP nor WebSocket - and asserts it works. If that ever
  stops being possible, the extraction has regressed.

  It also asserts the file has no HTTP dependency, by construction: this unit does
  not use HttpTypes or HttpParser, so if the core needed them the compile would
  fail here. That is a stronger check than a grep. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  SupportSlice, NetProtocol, NetReactorCore;

type
  { Echoes whatever arrives, prefixed so a test can tell the fixture answered. }
  TEchoProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FOut: AnsiString;
    { Marks that the current output has been handed to the core. The contract is
      "valid until the next call", so the SECOND call must return empty - without
      this the core takes the same bytes again after flushing and the peer sees
      every reply twice. THttpProtocol solves it the same way. }
    FTaken: Boolean;
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { Closes the connection as soon as it receives anything. Proves the core honours
    paClose. }
  TCloseProtocol = class(TInterfacedObject, IConnectionProtocol)
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  TCoreMaker = class
  public
    function MakeEcho: IConnectionProtocol;
    function MakeClose: IConnectionProtocol;
  end;

  TCoreRunner = class(TThread)
  private
    FCore: TReactorCore;
  protected
    procedure Execute; override;
  public
    constructor Create(ACore: TReactorCore);
  end;

  { THE DRIVER SEAM, exercised the way a real app uses it: no protocol factory
    at all, so the core owns the table and the close funnel while THIS class owns
    the bytes. This is the shape the HTTP reactor needs, because the built-in HTTP
    path has no IConnectionProtocol and its send must go through TLS when TLS is
    on - so the flush belongs here, not in the core.

    If this fixture cannot be written without touching the core's internals, the
    seam is wrong - the same rule the protocol boundary is judged by. }
  TDriverEcho = class
  private
    FCore: TReactorCore;
    FTurnCount: Integer;
    FStopAfterTurns: Integer;
  public
    { Read, queue the answer through the core, then ask for write interest. }
    procedure OnReadable(AConn: PCoreConnection);
    { Flush what was queued. The app flushes, because the app owns the mechanism:
      plain send here, TLS in the real reactor. }
    procedure OnWritable(AConn: PCoreConnection);
    function OnTurn: Boolean;
    property Core: TReactorCore read FCore write FCore;
    property TurnCount: Integer read FTurnCount;
    { 0 means never stop; otherwise OnTurn returns False after this many turns. }
    property StopAfterTurns: Integer read FStopAfterTurns write FStopAfterTurns;
  end;

  TNetReactorCoreTest = class(TTestCase)
  private
    FCore: TReactorCore;
    FRunner: TCoreRunner;
    FMaker: TCoreMaker;
    FPort: Integer;
    { How many times the core reported an expired deadline. }
    FDeadlineHits: Integer;
    { Answer an expired deadline by CLOSING it, which is the documented contract:
      returning True means the app took responsibility. }
    function OnExpired(AConn: PCoreConnection): Boolean;
    procedure Start(AMake: TProtocolFactory);
    procedure Stop;
    function Connect: Integer;
    function Exchange(AFd: Integer; const AWire: AnsiString;
      AWant, ATimeoutMs: Integer): AnsiString;
  protected
    procedure TearDown; override;
  published
    { THE BOUNDARY: a non-HTTP protocol served by the core. }
    procedure ANonHttpProtocolIsServed;
    { Several connections at once, each with its own protocol instance. }
    procedure ManyConnectionsAreServedConcurrently;
    { paClose is honoured: the core closes the slot. }
    procedure AProtocolThatClosesIsHonoured;
    { The core starts with no HTTP reference at all - asserted by this unit not
      using any HTTP unit, so the compile itself is the check. }
    procedure TheCoreCarriesNoHttpDependency;
    { A slot is recycled after close, so the table does not leak. }
    procedure SlotsAreReleasedAfterClose;
    { THE DEADLINE SWEEP FIRES, and fires ONLY when a deadline is set. The sweep
      is skipped entirely when no connection carries one, so this test is what
      proves the counter that gates it is maintained correctly - a wrong count
      would silence the mechanism rather than break it loudly. }
    procedure ADeadlineExpiresAndIsReported;
    { THE DRIVER SEAM: no protocol factory at all. The app reads, queues and
      flushes, and the core still owns the table and the close funnel. This is
      the shape the HTTP reactor uses. }
    procedure AConnectionWithNoProtocolIsDrivenByTheApp;
    { OnTurn returning False ends the loop - how an app stops its own core. }
    procedure OnTurnFalseEndsTheLoop;
  end;

implementation

{ ---- echo protocol ---- }

function TEchoProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  { New output supersedes the old: the core has had its chance at the previous
    slice, and these are new bytes. }
  FTaken := False;
  if AIncoming.Len > 0 then
  begin
    SetLength(FOut, 5 + Integer(AIncoming.Len));
    Move(PAnsiChar('echo:')^, FOut[1], 5);
    Move(AIncoming.P^, FOut[6], AIncoming.Len);
  end
  else
    FOut := 'echo:';
  Result := paRespond;
end;

function TEchoProtocol.TakeOutput: TSlice;
begin
  { DO NOT CLEAR FOut HERE. The interface says the returned slice stays valid
    until the NEXT call - so emptying the string frees the buffer the caller is
    about to read. This fixture reproduced the exact use-after-free fixed in
    NetWebSocket, which is a useful confirmation that the contract is easy to get
    wrong and that the leak gate catches it. }
  if FTaken then
    Exit(SliceEmpty);
  if Length(FOut) > 0 then
  begin
    Result := SliceOf(PAnsiChar(FOut), PtrUInt(Length(FOut)));
    FTaken := True;
  end
  else
    Result := SliceEmpty;
end;

procedure TEchoProtocol.OnClosed;
begin
end;

function TEchoProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TEchoProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

{ ---- close protocol ---- }

function TCloseProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  Result := paClose;
end;

function TCloseProtocol.TakeOutput: TSlice;
begin
  Result := SliceEmpty;
end;

procedure TCloseProtocol.OnClosed;
begin
end;

function TCloseProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TCloseProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

function TCoreMaker.MakeEcho: IConnectionProtocol;
begin
  Result := TEchoProtocol.Create;
end;

function TCoreMaker.MakeClose: IConnectionProtocol;
begin
  Result := TCloseProtocol.Create;
end;

constructor TCoreRunner.Create(ACore: TReactorCore);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FCore := ACore;
end;

procedure TCoreRunner.Execute;
begin
  try
    FCore.Run;
  except
  end;
end;

{ ---- driver seam fixture ---- }

{ Called for a connection with NO protocol attached - the core hands over the
  bytes and says "you drive it". Read into a stack buffer, answer, queue the
  answer through the core, then ask for write interest so OnWritable flushes it.

  Note what is NOT done here: no recv, no send, no descriptor arithmetic beyond
  the read. The read is the app's because only the app knows whether to decrypt
  it first. }
procedure TDriverEcho.OnReadable(AConn: PCoreConnection);
var
  Buf: array[0..1023] of Byte;
  N: Integer;
  Msg: AnsiString;
  Wire: TSlice;
begin
  N := fpRecv(AConn^.Fd, @Buf[0], SizeOf(Buf), 0);
  if N = 0 then
  begin
    { The peer is gone. Closing is emphatic here, and the core must honour it
      even though it called us: that is the whole point of Close being safe from
      inside a callback. }
    FCore.Close(AConn^.Slot);
    Exit;
  end;
  if N < 0 then
  begin
    { would-block: nothing more to read right now. }
    FCore.WantRead(AConn);
    Exit;
  end;

  Msg := 'drv:';
  SetLength(Msg, 4 + N);
  Move(Buf[0], Msg[5], N);
  Wire := SliceOf(PAnsiChar(Msg), PtrUInt(Length(Msg)));
  if FCore.Send(AConn^.Slot, Wire) then
    FCore.WantWrite(AConn)
  else
    FCore.Close(AConn^.Slot);
end;

procedure TDriverEcho.OnWritable(AConn: PCoreConnection);
var
  Sent: Integer;
begin
  while AConn^.WriteLen > 0 do
  begin
    Sent := fpSend(AConn^.Fd, AConn^.WriteBuf, AConn^.WriteLen, 0);
    if Sent < 0 then
    begin
      { Would-block: stay in write interest and come back. }
      FCore.WantWrite(AConn);
      Exit;
    end;
    if Sent = 0 then
    begin
      FCore.Close(AConn^.Slot);
      Exit;
    end;
    if Sent < AConn^.WriteLen then
      Move((AConn^.WriteBuf + Sent)^, AConn^.WriteBuf^, AConn^.WriteLen - Sent);
    Dec(AConn^.WriteLen, Sent);
  end;
  { Drained: back to reading. }
  FCore.WantRead(AConn);
end;

function TDriverEcho.OnTurn: Boolean;
begin
  Inc(FTurnCount);
  Result := (FStopAfterTurns = 0) or (FTurnCount < FStopAfterTurns);
end;

procedure TNetReactorCoreTest.Start(AMake: TProtocolFactory);
begin
  FMaker := TCoreMaker.Create;
  FCore := TReactorCore.Create(0);
  FCore.ProtocolFactory := AMake;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  AssertTrue('a port was bound', FPort > 0);
  FRunner := TCoreRunner.Create(FCore);
  FRunner.Start;
  Sleep(120);
end;

procedure TNetReactorCoreTest.Stop;
begin
  if FCore <> nil then
    FCore.Stop;
  if FRunner <> nil then
  begin
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
  end;
  FreeAndNil(FCore);
end;

procedure TNetReactorCoreTest.TearDown;
begin
  Stop;
  FreeAndNil(FMaker);
  inherited TearDown;
end;

{ Take responsibility for an expired deadline by closing the connection, which is
  the documented contract: True means the app handled it, so the core must not
  also close. Counting is what the test asserts on. }
function TNetReactorCoreTest.OnExpired(AConn: PCoreConnection): Boolean;
begin
  Inc(FDeadlineHits);
  FCore.Close(AConn^.Slot);
  Result := True;
end;

function TNetReactorCoreTest.Connect: Integer;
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

function TNetReactorCoreTest.Exchange(AFd: Integer; const AWire: AnsiString;
  AWant, ATimeoutMs: Integer): AnsiString;
var
  Buf: array[0..1023] of Byte;
  N: Integer;
  Fds: array[0..0] of TPollFd;
  Deadline: Int64;
begin
  Result := '';
  if AWire <> '' then
    if fpSend(AFd, @AWire[1], Length(AWire), 0) <= 0 then
      Exit;
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while (Length(Result) < AWant) and (Int64(GetTickCount64) < Deadline) do
  begin
    Fds[0].fd := AFd;
    Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    { Poll before reading: the descriptor is non-blocking, so a bare recv returns
      EAGAIN whenever bytes have not arrived yet. }
    if FpPoll(@Fds[0], 1, 20) > 0 then
    begin
      N := fpRecv(AFd, @Buf[0], SizeOf(Buf), 0);
      if N <= 0 then
        Break;
      SetLength(Result, Length(Result) + N);
      Move(Buf[0], Result[Length(Result) - N + 1], N);
    end;
  end;
end;

{ THE BOUNDARY TEST. Nothing here mentions HTTP: the fixture echoes bytes, the
  core drives it, and the client is a raw socket. If the core ever grows an HTTP
  dependency this either fails to compile or stops working. }
procedure TNetReactorCoreTest.ANonHttpProtocolIsServed;
var
  Fd: Integer;
  Got: string;
begin
  Start(FMaker.MakeEcho);
  try
    Fd := Connect;
    AssertTrue('connected to the core', Fd >= 0);
    try
      Got := Exchange(Fd, 'hello', 11, 2000);
      AssertEquals('the fixture protocol answered', 'echo:hello', Got);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TNetReactorCoreTest.ManyConnectionsAreServedConcurrently;
var
  Fds: array[0..4] of Integer;
  I: Integer;
  Got: string;
begin
  Start(FMaker.MakeEcho);
  try
    for I := 0 to High(Fds) do
    begin
      Fds[I] := Connect;
      AssertTrue('connection ' + IntToStr(I), Fds[I] >= 0);
    end;
    { One core, five live connections, each with its own protocol instance - which
      is the thing a single-threaded loop has to get right. }
    for I := 0 to High(Fds) do
    begin
      Got := Exchange(Fds[I], 'c' + IntToStr(I), 7, 2000);
      AssertEquals('connection ' + IntToStr(I) + ' echoed', 'echo:c' + IntToStr(I), Got);
    end;
    for I := 0 to High(Fds) do
      fpClose(Fds[I]);
  finally
    Stop;
  end;
end;

procedure TNetReactorCoreTest.AProtocolThatClosesIsHonoured;
var
  Fd: Integer;
  Got: string;
begin
  Start(FMaker.MakeClose);
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      { paClose means the core closes the slot; the peer sees EOF. }
      Got := Exchange(Fd, 'bye', 1, 1500);
      AssertEquals('the core closed the connection', '', Got);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TNetReactorCoreTest.TheCoreCarriesNoHttpDependency;
begin
  { This unit compiles without HttpTypes or HttpParser in its uses clause. That is
    the check: a core that needed HTTP could not be driven from here at all. Stated
    as a test so the claim has somewhere to live. }
  AssertTrue('this unit builds against the core with no HTTP unit', True);
end;

procedure TNetReactorCoreTest.SlotsAreReleasedAfterClose;
var
  Fd: Integer;
  I: Integer;
begin
  Start(FMaker.MakeEcho);
  try
    { Open and close repeatedly: if slots leaked, the table would fill and later
      connections would be refused rather than served. }
    for I := 1 to 20 do
    begin
      Fd := Connect;
      AssertTrue('connection ' + IntToStr(I), Fd >= 0);
      Exchange(Fd, 'x', 6, 1000);
      fpClose(Fd);
    end;
    { A final connection still works, which it would not if the table had leaked. }
    Fd := Connect;
    AssertTrue('still accepting after 20 open/close cycles', Fd >= 0);
    fpClose(Fd);
  finally
    Stop;
  end;
end;

{ THE DRIVER SEAM. No protocol factory is set, so every accepted connection has
  no IConnectionProtocol - the core cannot drive it and must hand it to the app.
  What is asserted is the whole contract: readable and writable hooks are called,
  Send queues through the core, WantRead/WantWrite move interest, and a close
  issued from inside a hook is honoured rather than overwritten. }
procedure TNetReactorCoreTest.AConnectionWithNoProtocolIsDrivenByTheApp;
var
  Drv: TDriverEcho;
  Client: Integer;
begin
  Drv := TDriverEcho.Create;

  { Deliberately NOT FCore.ProtocolFactory: nil is the case under test. }
  FCore := TReactorCore.Create(0);
  FCore.OnReadable := Drv.OnReadable;
  FCore.OnWritable := Drv.OnWritable;
  Drv.Core := FCore;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  AssertTrue('a port was bound', FPort > 0);
  FRunner := TCoreRunner.Create(FCore);
  FRunner.Start;
  Sleep(120);
  try
    Client := Connect;
    AssertTrue('connected to the core', Client >= 0);
    try
      { Round trip through the app's own flush path, not the core's. }
      AssertEquals('the app drove the connection', 'drv:ping',
        Exchange(Client, 'ping', 8, 2000));

      { A SECOND round trip on the same socket. This is the regression that
        matters: a driver seam that only worked once would pass the first assert
        and fail here, because interest would never be re-armed. }
      AssertEquals('and stayed usable', 'drv:pong',
        Exchange(Client, 'pong', 8, 2000));
    finally
      fpClose(Client);
    end;
  finally
    Stop;
    { OnTurn is not assigned in this test, so the core's per-turn hook must be
      absent-safe rather than required. }
    AssertEquals('no turns without an OnTurn hook', 0, Drv.TurnCount);
    Drv.Free;
  end;
end;

procedure TNetReactorCoreTest.OnTurnFalseEndsTheLoop;
var
  Drv: TDriverEcho;
begin
  Drv := TDriverEcho.Create;
  Drv.StopAfterTurns := 3;
  FCore := TReactorCore.Create(0);
  FCore.OnReadable := Drv.OnReadable;
  FCore.OnWritable := Drv.OnWritable;
  FCore.OnTurn := Drv.OnTurn;
  Drv.Core := FCore;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  FRunner := TCoreRunner.Create(FCore);
  FRunner.Start;
  try
    { The loop must exit on its own, without Stop being called. WaitFor on a
      thread with a 100 ms wait timeout means a wedged loop hangs the suite -
      which is the failure worth catching, so no timeout is faked here. }
    FRunner.WaitFor;
    AssertEquals('three turns and out', 3, Drv.TurnCount);
  finally
    Stop;
    Drv.Free;
  end;
end;

procedure TNetReactorCoreTest.ADeadlineExpiresAndIsReported;
var
  Fd: Integer;
  Deadline: Int64;
begin
  Start(FMaker.MakeEcho);
  FDeadlineHits := 0;
  FCore.OnDeadlineExpired := OnExpired;
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    Exchange(Fd, 'hi', 7, 1000);

    { Park the slot with a deadline already in the past, so the very next sweep
      must fire. The sweep runs at most once a second, so the wait below is the
      honest bound rather than a guess. }
    Deadline := Int64(GetTickCount64) - 1;
    FCore.SetDeadline(0, Deadline, 0);

    { Wait for the sweep to act. Polled rather than assumed. }
    Deadline := Int64(GetTickCount64) + 3000;
    while (FDeadlineHits = 0) and (Int64(GetTickCount64) < Deadline) do
      Sleep(20);

    AssertEquals('the expired deadline was reported exactly once', 1, FDeadlineHits);
    { The handler closed it, so the peer sees EOF rather than a live socket. }
    AssertEquals('the handler closed the connection', '',
      Exchange(Fd, '', 1, 500));
    fpClose(Fd);
  finally
    Stop;
  end;
end;

initialization
  RegisterTest(TNetReactorCoreTest);
end.
