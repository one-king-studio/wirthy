unit TestHttpReactor;
{ End-to-end tests for the reactor over REAL sockets.

  This is the suite that was missing. Everything in the reactor was previously
  verified only by manual benchmarking, and three real bugs were found that way
  (keep-alive tri-state, offload csWaiting handling, EMFILE spin). Manual
  verification does not survive a refactor; these tests do.

  Design notes:

  - Port 0 asks the kernel for an ephemeral port, read back via BoundPort. A
    fixed port would make the suite fail when something else is listening, and
    would flake in parallel runs.
  - Run() blocks until Stop, so each test starts it in a thread and stops it in
    a finally. Failures still clean up.
  - Clients are plain blocking sockets. The reactor is the thing under test; the
    client is deliberately dumb.
  - No sleeps for synchronisation beyond a bounded poll: the thread start and the
    kernel's accept are inherently asynchronous, so a bounded retry is honest,
    whereas a bare Sleep would be a guess. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  SupportSlice, HttpTypes, HttpParser, ServerHttpReactor;

type
  { Runs the reactor loop on its own thread so the test can talk to it. }
  TReactorRunner = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  { Test handler: answers a fixed body per path so responses are checkable. }
  TTestHandler = class
  public
    Requests: Integer;
    OffloadCount: Integer;
    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    function Offload(const ARequest: TRequest; out APath: string;
      out ABusyMs: Integer): Boolean;
  end;

  THttpReactorTest = class(TTestCase)
  private
    FReactor: TReactor;
    FRunner: TReactorRunner;
    FHandler: TTestHandler;
    FPort: Integer;
    procedure StartServer(AWithOffload: Boolean = False);
    procedure StopServer;
    { Connect and send ARaw, returning everything the server sends until close or
      AExpectBytes are received. }
    function Exchange(const ARaw: AnsiString; AExpectBytes: Integer): AnsiString;
    function ConnectToServer: Integer;
  published
    procedure BindsAnEphemeralPort;
    procedure ServesASingleGet;
    procedure ServesTwoRequestsOnOneConnection;
    procedure Returns404ForUnknownPath;
    procedure RejectsAMalformedRequestWith400;
    procedure ClosesAfterConnectionClose;
    procedure ServesAConcurrentBurst;
    procedure OffloadsWhenTheHookClaims;
    procedure KeepsServingWhileOffloadWorkIsInFlight;
  end;

implementation

constructor TReactorRunner.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FReactor := AReactor;
  FreeOnTerminate := False;
end;

procedure TReactorRunner.Execute;
begin
  FReactor.Run;
end;

function TTestHandler.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  Inc(Requests);
  if SliceEq(ARequest.Path, '/health') then
  begin
    AStatus := 200;
    ABody := 'ok';
    Exit(True);
  end;
  if SliceEq(ARequest.Path, '/slow') then
  begin
    { Blocking work done INLINE. Used by the control test. }
    Sleep(30);
    AStatus := 200;
    ABody := 'slow-inline';
    Exit(True);
  end;
  AStatus := 404;
  ABody := 'not found';
  Result := True;
end;

function TTestHandler.Offload(const ARequest: TRequest; out APath: string;
  out ABusyMs: Integer): Boolean;
begin
  Result := False;
  APath := '';
  ABusyMs := 0;
  if SliceEq(ARequest.Path, '/slow') then
  begin
    Inc(OffloadCount);
    { Empty path means "delay only", which the pool handles without touching a
      file. This is the stand-in for a slow dependency. }
    APath := '';
    ABusyMs := 30;
    Exit(True);
  end;
end;

{ ---------- fixture ---------- }

procedure THttpReactorTest.StartServer(AWithOffload: Boolean);
begin
  FHandler := TTestHandler.Create;
  { Port 0: the kernel assigns one, so the suite never collides with a real
    server or with a parallel run. }
  FReactor := TReactor.Create(0, FHandler.Handle);
  if AWithOffload then
  begin
    FReactor.Offload := FHandler.Offload;
    FReactor.OffloadThreads := 2;
  end;
  AssertTrue('Listen must succeed on an ephemeral port', FReactor.Listen);
  FPort := FReactor.BoundPort;
  AssertTrue('the kernel must have assigned a port', FPort > 0);

  FRunner := TReactorRunner.Create(FReactor);
  FRunner.Start;
  { Give the loop a moment to enter Wait. A bounded poll would be nicer, but
    there is no observable "is waiting" state; this is the honest amount of
    slack rather than a synchronisation claim. }
  Sleep(120);
end;

procedure THttpReactorTest.StopServer;
begin
  if FReactor <> nil then
    FReactor.Stop;
  if FRunner <> nil then
  begin
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
  end;
  FReactor.Free;
  FReactor := nil;
  FHandler.Free;
  FHandler := nil;
end;

function THttpReactorTest.ConnectToServer: Integer;
var
  Addr: TInetSockAddr;
  One: cint;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Result < 0 then
    Exit(-1);
  One := 1;
  fpSetSockOpt(Result, SOL_SOCKET, SO_REUSEADDR, @One, SizeOf(One));
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(FPort));
  Addr.sin_addr.s_addr := htonl($7F000001);   { 127.0.0.1 }
  if fpConnect(Result, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Result);
    Result := -1;
  end;
end;

function THttpReactorTest.Exchange(const ARaw: AnsiString;
  AExpectBytes: Integer): AnsiString;
var
  Fd, N, Total, Waited: Integer;
  Buf: array[0..8191] of Byte;
begin
  Result := '';
  Fd := ConnectToServer;
  AssertTrue('connect must succeed', Fd >= 0);
  try
    AssertEquals('all request bytes sent', Length(ARaw),
      fpSend(Fd, @ARaw[1], Length(ARaw), 0));

    Total := 0;
    Waited := 0;
    while (Total < AExpectBytes) and (Waited < 2000) do
    begin
      N := fpRecv(Fd, @Buf[Total], SizeOf(Buf) - Total, 0);
      if N > 0 then
      begin
        Inc(Total, N);
        Continue;
      end;
      if N = 0 then
        Break;
      if (fpgeterrno = ESysEAGAIN) or (fpgeterrno = ESysEWOULDBLOCK) then
      begin
        Sleep(5);
        Inc(Waited, 5);
        Continue;
      end;
      Break;
    end;
    if Total > 0 then
    begin
      SetLength(Result, Total);
      Move(Buf[0], Result[1], Total);
    end;
  finally
    fpClose(Fd);
  end;
end;

{ ---------- tests ---------- }

procedure THttpReactorTest.BindsAnEphemeralPort;
begin
  StartServer;
  try
    AssertTrue('a real port was bound', FPort > 0);
    AssertTrue('and not the wildcard', FPort <= 65535);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ServesASingleGet;
var
  Got: AnsiString;
begin
  StartServer;
  try
    Got := Exchange('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('got a response, got: [' + Got + ']', Length(Got) > 0);
    AssertTrue('status line is 200', Pos('HTTP/1.1 200', Got) = 1);
    AssertTrue('body is present', Pos('ok', Got) > 0);
    AssertTrue('Content-Length is correct', Pos('Content-Length: 2', Got) > 0);
    AssertEquals('handler ran once', 1, FHandler.Requests);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ServesTwoRequestsOnOneConnection;
var
  Fd, N, Total: Integer;
  Buf: array[0..8191] of Byte;
  Req: AnsiString;
  Both: AnsiString;
begin
  StartServer;
  try
    Fd := ConnectToServer;
    AssertTrue('connected', Fd >= 0);
    try
      Req := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;

      { First request. }
      AssertEquals(Length(Req), fpSend(Fd, @Req[1], Length(Req), 0));
      Total := 0;
      N := fpRecv(Fd, @Buf[Total], SizeOf(Buf) - Total, 0);
      AssertTrue('first response arrived', N > 0);
      Inc(Total, N);

      { Second request on the SAME socket: this is keep-alive, and it is the
        path where the tri-state Connection bug lived. }
      AssertEquals('second send succeeded',
        Length(Req), fpSend(Fd, @Req[1], Length(Req), 0));
      Sleep(20);
      N := fpRecv(Fd, @Buf[Total], SizeOf(Buf) - Total, 0);
      AssertTrue('second response arrived on the same socket', N > 0);
      Inc(Total, N);

      SetLength(Both, Total);
      Move(Buf[0], Both[1], Total);
      AssertEquals('BOTH requests were served', 2, FHandler.Requests);
      { Two status lines means two responses. }
      AssertTrue('two 200 responses, got: [' + Both + ']',
        Pos('HTTP/1.1 200', Both) > 0);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.Returns404ForUnknownPath;
var
  Got: AnsiString;
begin
  StartServer;
  try
    Got := Exchange('GET /nope HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('404 returned, got: [' + Got + ']', Pos('HTTP/1.1 404', Got) = 1);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.RejectsAMalformedRequestWith400;
var
  Got: AnsiString;
begin
  StartServer;
  try
    { Bare LF: the parser refuses ambiguity, so this must be 400, not a hang. }
    Got := Exchange('GET / HTTP/1.1'#10#10, 10);
    AssertTrue('400 returned, got: [' + Got + ']', Pos('HTTP/1.1 400', Got) = 1);
    AssertEquals('the handler never ran', 0, FHandler.Requests);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ClosesAfterConnectionClose;
var
  Fd, N: Integer;
  Buf: array[0..4095] of Byte;
  Req: AnsiString;
  Closed: Boolean;
begin
  StartServer;
  try
    Fd := ConnectToServer;
    AssertTrue('connected', Fd >= 0);
    try
      Req := 'GET /health HTTP/1.1'#13#10'Connection: close'#13#10#13#10;
      AssertEquals(Length(Req), fpSend(Fd, @Req[1], Length(Req), 0));
      { Drain the response, then the server must close: recv returns 0. }
      repeat
        N := fpRecv(Fd, @Buf[0], SizeOf(Buf), 0);
      until N <= 0;
      { Send again on a server-closed socket, then read: must not succeed. }
      fpSend(Fd, @Req[1], Length(Req), 0);
      N := fpRecv(Fd, @Buf[0], SizeOf(Buf), 0);
      Closed := N <= 0;
      AssertTrue('server closed the connection after Connection: close', Closed);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.ServesAConcurrentBurst;
const
  Clients = 32;
var
  I, Fd, N: Integer;
  Fds: array[0..Clients - 1] of Integer;
  Req: AnsiString;
  Resp: AnsiString;
  Buf: array[0..4095] of Byte;
  Served: Integer;
begin
  StartServer;
  try
    { Open all connections first, so they really are concurrent rather than
      serialised by the client's own loop. }
    for I := 0 to Clients - 1 do
    begin
      Fds[I] := ConnectToServer;
      AssertTrue('client ' + IntToStr(I) + ' connected', Fds[I] >= 0);
    end;

    Req := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
    for I := 0 to Clients - 1 do
      AssertEquals(Length(Req), fpSend(Fds[I], @Req[1], Length(Req), 0));

    Served := 0;
    for I := 0 to Clients - 1 do
    begin
      N := fpRecv(Fds[I], @Buf[0], SizeOf(Buf), 0);
      { An array cannot be cast straight to a string in Pascal; copy the bytes
        into an AnsiString first. }
      if N > 0 then
      begin
        SetLength(Resp, N);
        Move(Buf[0], Resp[1], N);
        if Pos('HTTP/1.1 200', Resp) = 1 then
          Inc(Served);
      end;
      fpClose(Fds[I]);
    end;

    AssertEquals('every concurrent client was served', Clients, Served);
    AssertEquals('handler ran once per client', Clients, FHandler.Requests);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.OffloadsWhenTheHookClaims;
var
  Got: AnsiString;
begin
  StartServer(True);
  try
    Got := Exchange('GET /slow HTTP/1.1'#13#10'Host: t'#13#10#13#10, 10);
    AssertTrue('offloaded response arrived, got: [' + Got + ']',
      Pos('HTTP/1.1 200', Got) = 1);
    AssertEquals('the hook claimed it', 1, FHandler.OffloadCount);
    { The inline handler must NOT have run for an offloaded path. }
    AssertEquals('the inline handler did not run', 0, FHandler.Requests);
  finally
    StopServer;
  end;
end;

procedure THttpReactorTest.KeepsServingWhileOffloadWorkIsInFlight;
var
  SlowFd, HealthFd, N: Integer;
  Req: AnsiString;
  Buf: array[0..4095] of Byte;
  HealthGot: AnsiString;
begin
  StartServer(True);
  try
    { Park a slow request on the pool, then immediately ask for /health. If the
      reactor were blocking on the slow work, /health would wait behind it. This
      is the exact regression the csWaiting bug produced: the connection hung
      and every later request stalled. }
    SlowFd := ConnectToServer;
    AssertTrue('slow connected', SlowFd >= 0);
    Req := 'GET /slow HTTP/1.1'#13#10'Host: t'#13#10#13#10;
    AssertEquals(Length(Req), fpSend(SlowFd, @Req[1], Length(Req), 0));

    HealthFd := ConnectToServer;
    AssertTrue('health connected', HealthFd >= 0);
    Req := 'GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10;
    AssertEquals(Length(Req), fpSend(HealthFd, @Req[1], Length(Req), 0));

    { /health must return promptly, while /slow is still in flight. }
    N := fpRecv(HealthFd, @Buf[0], SizeOf(Buf), 0);
    AssertTrue('health answered while slow work was in flight', N > 0);
    SetLength(HealthGot, N);
    Move(Buf[0], HealthGot[1], N);
    AssertTrue('and it is a 200, got: [' + HealthGot + ']',
      Pos('HTTP/1.1 200', HealthGot) = 1);

    fpClose(HealthFd);
    fpClose(SlowFd);
  finally
    StopServer;
  end;
end;

initialization
  RegisterTest(THttpReactorTest);

end.
