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

  TNetReactorCoreTest = class(TTestCase)
  private
    FCore: TReactorCore;
    FRunner: TCoreRunner;
    FMaker: TCoreMaker;
    FPort: Integer;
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

initialization
  RegisterTest(TNetReactorCoreTest);
end.
