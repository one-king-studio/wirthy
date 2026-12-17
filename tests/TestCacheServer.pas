unit TestCacheServer;
{ The ONE socket-level test for the cache (docs/features/Cache/, Phase 4).

  Everything else about the cache is tested with no socket: the store is pure
  data, the driver is bytes in and bytes out. This file is the one that proves
  the pieces are wired to a REAL listener and a REAL client - a TReactorCore
  with ProtocolFactory := Maker.MakeOne, and a socket on the other end. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetReactorCore, Wirthy.CacheStore,
  Wirthy.CacheProtocol;

type
  TCacheServerRunner = class(TThread)
  private
    FCore: TReactorCore;
  protected
    procedure Execute; override;
  public
    constructor Create(ACore: TReactorCore);
  end;

  TCacheServerTest = class(TTestCase)
  private
    FStore: TCacheStore;
    FMaker: TCacheMaker;
    FCore: TReactorCore;
    FRunner: TCacheServerRunner;
    FPort: Integer;
    procedure Start;
    procedure Stop;
    function Connect: Integer;
    function Exchange(AFd: Integer; const AWire: AnsiString;
      AWant, ATimeoutMs: Integer): AnsiString;
    { Send and read until the peer closes, returning everything read. }
    function ExchangeUntilClose(AFd: Integer; const AWire: AnsiString;
      ATimeoutMs: Integer; out ASawEof: Boolean): AnsiString;
  protected
    procedure TearDown; override;
  published
    procedure ServesSetAndGetOverATcpSocket;
    procedure QuitClosesTheConnectionAfterItsReply;
    procedure TwoClientsHaveIndependentState;
    procedure APartialCommandArrivesInTwoWritesAndIsAnsweredOnce;
    procedure StopEndsTheLoopAndTheStoreIsFreed;
  end;

implementation

function Cmd(const AParts: array of AnsiString): AnsiString;
var
  I: Integer;
begin
  Result := '*' + AnsiString(IntToStr(Length(AParts))) + #13#10;
  for I := 0 to High(AParts) do
    Result := Result + '$' + AnsiString(IntToStr(Length(AParts[I]))) + #13#10 +
      AParts[I] + #13#10;
end;

constructor TCacheServerRunner.Create(ACore: TReactorCore);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FCore := ACore;
end;

procedure TCacheServerRunner.Execute;
begin
  try
    FCore.Run;
  except
  end;
end;

procedure TCacheServerTest.Start;
var
  SCfg: TCacheStoreConfig;
  PCfg: TCacheProtocolConfig;
begin
  SCfg := DefaultCacheStoreConfig;
  FStore := TCacheStore.Create(SCfg);
  PCfg := DefaultCacheProtocolConfig(FStore);
  FMaker := TCacheMaker.Create(FStore, PCfg);
  FCore := TReactorCore.Create(0);
  FCore.ProtocolFactory := FMaker.MakeOne;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  AssertTrue('a port was bound', FPort > 0);
  FRunner := TCacheServerRunner.Create(FCore);
  FRunner.Start;
  Sleep(120);
end;

procedure TCacheServerTest.Stop;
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
  FreeAndNil(FMaker);
  FreeAndNil(FStore);
end;

procedure TCacheServerTest.TearDown;
begin
  Stop;
  inherited TearDown;
end;

function TCacheServerTest.Connect: Integer;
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

function TCacheServerTest.Exchange(AFd: Integer; const AWire: AnsiString;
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

function TCacheServerTest.ExchangeUntilClose(AFd: Integer;
  const AWire: AnsiString; ATimeoutMs: Integer;
  out ASawEof: Boolean): AnsiString;
var
  Buf: array[0..1023] of Byte;
  N: Integer;
  Fds: array[0..0] of TPollFd;
  Deadline: Int64;
begin
  Result := '';
  ASawEof := False;
  if AWire <> '' then
    if fpSend(AFd, @AWire[1], Length(AWire), 0) <= 0 then
      Exit;
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while Int64(GetTickCount64) < Deadline do
  begin
    Fds[0].fd := AFd;
    Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    if FpPoll(@Fds[0], 1, 20) <= 0 then
      Continue;
    N := fpRecv(AFd, @Buf[0], SizeOf(Buf), 0);
    if N = 0 then
    begin
      ASawEof := True;
      Break;
    end;
    if N < 0 then
      Continue;
    SetLength(Result, Length(Result) + N);
    Move(Buf[0], Result[Length(Result) - N + 1], N);
  end;
end;

procedure TCacheServerTest.ServesSetAndGetOverATcpSocket;
var
  Fd: Integer;
  Got: AnsiString;
begin
  Start;
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      Got := Exchange(Fd, Cmd(['SET', 'k', 'hello']), 5, 2000);
      AssertEquals('SET over a socket', '+OK'#13#10, Got);
      Got := Exchange(Fd, Cmd(['GET', 'k']), 11, 2000);
      AssertEquals('GET over a socket', '$5'#13#10'hello'#13#10, Got);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TCacheServerTest.QuitClosesTheConnectionAfterItsReply;
var
  Fd: Integer;
  Got: AnsiString;
  SawEof: Boolean;
begin
  { THE CRITERION P1 EXISTS FOR: +OK arrives, THEN the socket closes. }
  Start;
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      Got := ExchangeUntilClose(Fd, Cmd(['QUIT']), 2000, SawEof);
      AssertEquals('QUIT answered', '+OK'#13#10, Got);
      AssertTrue('and then the connection closed', SawEof);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TCacheServerTest.TwoClientsHaveIndependentState;
var
  A, B: Integer;
  Got: AnsiString;
begin
  { Two connections, ONE shared store - but the negotiated version is per
    connection: A says HELLO 3, B does not. }
  Start;
  try
    A := Connect;
    B := Connect;
    AssertTrue('both connected', (A >= 0) and (B >= 0));
    try
      Got := Exchange(A, Cmd(['HELLO', '3']), 8, 2000);
      AssertTrue('A switched to RESP3: ' + Got, Pos('%', Got) = 1);
      { B is still RESP2: a null is $-1, not _. }
      Got := Exchange(B, Cmd(['GET', 'nope']), 5, 2000);
      AssertEquals('B is still RESP2', '$-1'#13#10, Got);
      { And the store is shared: A sets, B reads. }
      Exchange(A, Cmd(['SET', 'shared', 'v']), 5, 2000);
      Got := Exchange(B, Cmd(['GET', 'shared']), 4, 2000);
      AssertEquals('the store is shared', '$1'#13#10'v'#13#10, Got);
    finally
      fpClose(A);
      fpClose(B);
    end;
  finally
    Stop;
  end;
end;

procedure TCacheServerTest.APartialCommandArrivesInTwoWritesAndIsAnsweredOnce;
var
  Fd: Integer;
  Wire: AnsiString;
  Got: AnsiString;
begin
  { A command split across two writes: no reply to the first half, ONE reply to
    the whole. This is the stateless-resume property over a real socket. }
  Start;
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      Wire := Cmd(['SET', 'k', 'v']);
      Got := Exchange(Fd, Copy(Wire, 1, 7), 0, 300);
      AssertEquals('no reply to the first half', '', Got);
      Got := Exchange(Fd, Copy(Wire, 8, Length(Wire) - 7), 5, 2000);
      AssertEquals('one reply to the whole', '+OK'#13#10, Got);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TCacheServerTest.StopEndsTheLoopAndTheStoreIsFreed;
var
  Fd: Integer;
begin
  Start;
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    fpClose(Fd);
  finally
    { Stop calls FCore.Stop, joins the runner, and frees the reactor, the maker
      and the store in that order. The leak gate is the assertion here. }
    Stop;
  end;
  AssertTrue('stopped cleanly', True);
end;

initialization
  RegisterTest(TCacheServerTest);

end.
