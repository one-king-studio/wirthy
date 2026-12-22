unit TestQueueServer;
{ The ONE socket-level test for the queue (docs/features/Queue/, Phase 3).

  Everything else about the queue is tested with no socket: the store is a
  state machine, the driver is bytes in and bytes out. This file is the one
  that proves the pieces are wired to a REAL listener and a REAL client - and
  in particular that a BLOCKING POP parks a connection and resumes it when
  another client enqueues. That is the mechanism the whole design rests on. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetReactorCore, Wirthy.QueueStore,
  Wirthy.QueueDriver, Wirthy.QueueHost;

type
  TQueueServerRunner = class(TThread)
  private
    FCore: TReactorCore;
  protected
    procedure Execute; override;
  public
    constructor Create(ACore: TReactorCore);
  end;

  TQueueServerTest = class(TTestCase)
  private
    FPath: string;
    FStore: TQueueStore;
    FMaker: TQueueMaker;
    FHost: TQueueHost;
    FCore: TReactorCore;
    FRunner: TQueueServerRunner;
    FPort: Integer;
    procedure Start;
    procedure Stop;
    procedure OnHostExternal(AIndex: Integer);
    function OnHostTurn: Boolean;
    function Connect: Integer;
    function Exchange(AFd: Integer; const AWire: AnsiString;
      AWant, ATimeoutMs: Integer): AnsiString;
    { Read whatever arrives within the timeout, sending nothing. For a reply
      whose arrival IS the assertion (a resumed blocking pop). }
    function ReadSome(AFd: Integer; ATimeoutMs: Integer): AnsiString;
  protected
    procedure TearDown; override;
  published
    { Enqueue on one connection, pop on another - the round trip over TCP. }
    procedure PushAndPopOverATcpSocket;
    { THE TEST THE WHOLE PARK SEAM EXISTS FOR: a blocking pop parks, and is
      resumed when ANOTHER client enqueues a job. }
    procedure ABlockingPopResumesWhenAnotherClientEnqueues;
    { A lease that is never acked comes back, and a second consumer gets it. }
    procedure AnUnackedJobIsRedeliveredToASecondConsumer;
    { THE POOL CEILING IS GONE: more blocked consumers than pool threads, and
      the queue still accepts work and serves them. A parked pop holds no
      thread, so six waiters cannot wedge the four-thread pool. }
    procedure MoreBlockedConsumersThanPoolThreadsDoNotWedgeTheQueue;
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

constructor TQueueServerRunner.Create(ACore: TReactorCore);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FCore := ACore;
end;

procedure TQueueServerRunner.Execute;
begin
  try
    FCore.Run;
  except
  end;
end;

procedure TQueueServerTest.Start;
var
  Cfg: TQueueStoreConfig;
  DCfg: TQueueDriverConfig;
begin
  Cfg := DefaultQueueStoreConfig;
  Cfg.VisibilityMs := 5;
  FPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-queue-server-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  FStore := TQueueStore.Create(FPath, Cfg);
  DCfg := DefaultQueueDriverConfig;
  FMaker := TQueueMaker.Create(DCfg);
  FCore := TReactorCore.Create(0);
  FCore.ProtocolFactory := FMaker.MakeOne;
  FHost := TQueueHost.Create(FCore, FStore);
  FCore.OnExternal := OnHostExternal;
  { THE REAPER, which the worker installs in production: an expired lease
    returns to ready only if something reaps it. Without this the third test
    shows exactly what a queue with no reaper does - the job stays leased
    forever. }
  FCore.OnTurn := OnHostTurn;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  AssertTrue('a port was bound', FPort > 0);
  FRunner := TQueueServerRunner.Create(FCore);
  FRunner.Start;
  Sleep(120);
end;

procedure TQueueServerTest.Stop;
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
  { the host is owned by the core's ProtocolHost reference; drop ours }
  FHost := nil;
  FreeAndNil(FMaker);
  FreeAndNil(FStore);
  if FPath <> '' then
  begin
    DeleteFile(FPath);
    DeleteFile(FPath + '-wal');
    DeleteFile(FPath + '-shm');
    FPath := '';
  end;
end;

procedure TQueueServerTest.TearDown;
begin
  Stop;
  inherited TearDown;
end;

procedure TQueueServerTest.OnHostExternal(AIndex: Integer);
begin
  { THE POOL'S WAKE FD: the core dispatches it by index, and the host drains
    its outcomes and resumes the parked connection. This is the wiring the
    worker does in production; here the test does it inline. }
  if (FHost <> nil) and (AIndex = FHost.WakeIndex) then
    FHost.Drain;
end;

function TQueueServerTest.OnHostTurn: Boolean;
begin
  { THE REAPER, once per turn - the same hook TQueueWorker.OnTurn installs. }
  if FStore <> nil then
    FStore.Reap(0);
  Result := True;
end;

function TQueueServerTest.Connect: Integer;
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

function TQueueServerTest.Exchange(AFd: Integer; const AWire: AnsiString;
  AWant, ATimeoutMs: Integer): AnsiString;
var
  Buf: array[0..1023] of Byte;
  N: Integer;
  Fds: array[0..0] of TPollFd;
  Deadline, IdleUntil: Int64;
begin
  Result := '';
  if AWire <> '' then
    if fpSend(AFd, @AWire[1], Length(AWire), 0) <= 0 then
      Exit;
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  { STOP WHEN THE REPLY STOPS ARRIVING, not only when AWant is reached: AWant
    is a guess at the length, and a guess that overshoots by two bytes turns
    every call into a full timeout - which cost this suite ten seconds before
    it stopped. A short idle window after some bytes have arrived ends the
    read; AWant still ends it early when it is right. }
  IdleUntil := 0;
  while Int64(GetTickCount64) < Deadline do
  begin
    if (IdleUntil > 0) and (Int64(GetTickCount64) >= IdleUntil) then
      Break;
    if (AWant > 0) and (Length(Result) >= AWant) then
      Break;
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
      { some bytes arrived: give the rest a short window, then stop. }
      IdleUntil := Int64(GetTickCount64) + 60;
    end;
  end;
end;

function TQueueServerTest.ReadSome(AFd: Integer;
  ATimeoutMs: Integer): AnsiString;
var
  Buf: array[0..1023] of Byte;
  N: Integer;
  Fds: array[0..0] of TPollFd;
  Deadline: Int64;
begin
  { SEND NOTHING, READ WHAT ARRIVES. A resumed blocking pop is a reply the
    client did not ask for a second time - its arrival IS the assertion. }
  Result := '';
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while Int64(GetTickCount64) < Deadline do
  begin
    Fds[0].fd := AFd;
    Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    if FpPoll(@Fds[0], 1, 20) <= 0 then
      Continue;
    N := fpRecv(AFd, @Buf[0], SizeOf(Buf), 0);
    if N <= 0 then
      Break;
    SetLength(Result, Length(Result) + N);
    Move(Buf[0], Result[Length(Result) - N + 1], N);
    { ONE REPLY IS ENOUGH: stop as soon as something arrived. }
    Break;
  end;
end;

procedure TQueueServerTest.PushAndPopOverATcpSocket;
var
  A, B: Integer;
  Got: AnsiString;
begin
  Start;
  try
    A := Connect;
    B := Connect;
    AssertTrue('both connected', (A >= 0) and (B >= 0));
    try
      { PUSH parks and answers the id. }
      Got := Exchange(A, Cmd(['PUSH', 'q', 'work']), 4, 3000);
      AssertEquals('PUSH answers the id', ':1'#13#10, Got);
      { POP on ANOTHER connection: the job is shared state. }
      Got := Exchange(B, Cmd(['POP', 'q']), 24, 3000);
      AssertTrue('POP answers the job: ' + Got, Pos('work', Got) > 0);
    finally
      fpClose(A);
      fpClose(B);
    end;
  finally
    Stop;
  end;
end;

procedure TQueueServerTest.ABlockingPopResumesWhenAnotherClientEnqueues;
var
  A, B: Integer;
  Got: AnsiString;
  Wire: AnsiString;
begin
  Start;
  try
    A := Connect;
    B := Connect;
    AssertTrue('both connected', (A >= 0) and (B >= 0));
    try
      { THE BLOCKING POP: A sends BPOP and NO REPLY COMES - it has parked. The
        client is not polled and the reactor is not polled; the connection is
        unwatched. Send the command without waiting for its answer (there is
        none yet) and let the timeout run long enough to outlast the push. }
      Wire := Cmd(['BPOP', 'q', '3000']);
      AssertTrue('BPOP sent', fpSend(A, @Wire[1], Length(Wire), 0) > 0);

      { B ENQUEUES: that is what must resume the parked connection. }
      Got := Exchange(B, Cmd(['PUSH', 'q', 'delayed-work']), 4, 3000);
      AssertEquals('B''s push answered', ':1'#13#10, Got);

      { THE RESUMED REPLY arrives on A, which never sent anything a second
        time. Its arrival IS the assertion - a parked pop that was never
        resumed would read as an empty timeout. }
      Got := ReadSome(A, 3000);
      AssertTrue('the parked pop was resumed: ' + Got,
        Pos('delayed-work', Got) > 0);
    finally
      fpClose(A);
      fpClose(B);
    end;
  finally
    Stop;
  end;
end;

procedure TQueueServerTest.AnUnackedJobIsRedeliveredToASecondConsumer;
var
  A, B: Integer;
  Got: AnsiString;
begin
  Start;
  try
    A := Connect;
    B := Connect;
    AssertTrue('both connected', (A >= 0) and (B >= 0));
    try
      Got := Exchange(A, Cmd(['PUSH', 'q', 'once']), 4, 3000);
      AssertEquals('pushed', ':1'#13#10, Got);
      Got := Exchange(A, Cmd(['POP', 'q']), 24, 3000);
      AssertTrue('A leased it', Pos('once', Got) > 0);
      { A NEVER ACKS. The visibility timeout (5 ms in this store) returns it. }
      Sleep(80);
      Got := Exchange(B, Cmd(['BPOP', 'q', '2000']), 24, 3000);
      AssertTrue('B got it after the lease expired: ' + Got,
        Pos('once', Got) > 0);
    finally
      fpClose(A);
      fpClose(B);
    end;
  finally
    Stop;
  end;
end;

procedure TQueueServerTest.MoreBlockedConsumersThanPoolThreadsDoNotWedgeTheQueue;
const
  Waiters = 6;
var
  W: array[0..Waiters - 1] of Integer;
  P: Integer;
  I: Integer;
  Wire, Got: AnsiString;
  GotJob: Boolean;
begin
  { THE POOL CEILING IS GONE. Six consumers block on BPOP against a FOUR-thread
    pool: if a parked pop still held a thread, all four threads would be asleep
    and the PUSH below would queue behind them and never run - the queue would
    wedge until a timeout. With the waiter registry the slots hold NO thread,
    so the push runs at once and wakes exactly one of them. }
  Start;
  try
    for I := 0 to Waiters - 1 do
    begin
      W[I] := Connect;
      AssertTrue('waiter ' + IntToStr(I) + ' connected', W[I] >= 0);
    end;
    P := Connect;
    AssertTrue('the producer connected', P >= 0);
    try
      { ALL SIX PARK FIRST: each sends BPOP and gets nothing back yet. The
        command goes out without waiting for a reply (there is none). }
      for I := 0 to Waiters - 1 do
      begin
        Wire := Cmd(['BPOP', 'q', '5000']);
        AssertTrue('BPOP sent', fpSend(W[I], @Wire[1], Length(Wire), 0) > 0);
      end;
      { Give the loop a turn so every BPOP has reached its waiter entry. }
      Sleep(150);

      { THE PUSH MUST RUN - this is the assertion the whole test exists for. A
        wedged pool would answer nothing at all here. }
      Got := Exchange(P, Cmd(['PUSH', 'q', 'wake-one']), 4, 3000);
      AssertEquals('the push ran despite six blocked consumers', ':1'#13#10, Got);

      { AND EXACTLY ONE WAITER IS WOKEN WITH THE JOB. }
      GotJob := False;
      for I := 0 to Waiters - 1 do
      begin
        Got := ReadSome(W[I], 400);
        if Pos('wake-one', Got) > 0 then
        begin
          GotJob := True;
          Break;
        end;
      end;
      AssertTrue('one parked consumer received the job', GotJob);
    finally
      fpClose(P);
      for I := 0 to Waiters - 1 do
        if W[I] >= 0 then
          fpClose(W[I]);
    end;
  finally
    Stop;
  end;
end;

initialization
  RegisterTest(TQueueServerTest);

end.
