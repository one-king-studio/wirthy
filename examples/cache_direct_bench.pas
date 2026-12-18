program cache_direct_bench;
{$mode delphi}{$H+}
{ DIRECT MULTI-WORKER: N TCacheWorkers, clients connect straight to one.

  The reference the router pool has to be judged against. No router, no hop,
  no forwarding: each client picks a worker (round-robin here, which is what
  client-side sharding does deterministically) and speaks RESP to it directly.

  SAME CLIENT SHAPE AS THE POOL BENCHMARK so the two are comparable: the same
  SET command, the same depth-1 (one in flight) and depth-N (batch) arms, the
  same pthread client loop, the same 2-second window.

  ONE SEMANTIC DIFFERENCE, stated so the comparison is honest: these are N
  INDEPENDENT caches, not one logical key space. A key lives only on the worker
  its client picked. That is exactly what "client-side sharding" means - and it
  is fine for throughput, which is what this measures.

  USAGE: cache_direct_bench workers clients depth seconds }

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, Classes, BaseUnix, Sockets,
  Wirthy.CacheStore, Wirthy.CacheWorker;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;
  MaxWorkers = 16;

function clock_gettime(clk_id: TClockId; tp: PTimeSpec): cint; cdecl;
  external 'c' name 'clock_gettime';

function NowNs: Int64; inline;
var
  Ts: TTimeSpec;
begin
  if clock_gettime(CLOCK_MONOTONIC, @Ts) <> 0 then
    Exit(Int64(GetTickCount64) * 1000000);
  Result := Ts.tv_sec * 1000000000 + Ts.tv_nsec;
end;

function Cmd(const AParts: array of AnsiString): AnsiString;
var
  I: Integer;
begin
  Result := '*' + AnsiString(IntToStr(Length(AParts))) + #13#10;
  for I := 0 to High(AParts) do
    Result := Result + '$' + AnsiString(IntToStr(Length(AParts[I]))) + #13#10 +
      AParts[I] + #13#10;
end;

{ ---- THE WORKER: a real TCacheWorker on its own ephemeral port --------- }

type
  TWorkerThread = class(TThread)
  public
    W: TCacheWorker;
    procedure Execute; override;
  end;

procedure TWorkerThread.Execute;
begin
  try
    W.Run;
  except
  end;
end;

{ ---- CLIENT: identical to the pool benchmark's client ------------------ }

type
  TClientThread = class(TThread)
  private
    FPort: Integer;
    FDeadline: Int64;
    FDepth: Integer;
    FClientId: Integer;
  public
    Count: Int64;
    procedure Execute; override;
  end;

procedure TClientThread.Execute;
var
  Sock: Integer;
  Addr: TInetSockAddr;
  Wire, Batch: AnsiString;
  Reply: array[0..63] of Byte;
  N, K, Need, Wanted: Integer;
  Tv: TTimeVal;
begin
  Count := 0;
  Sock := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Sock < 0 then
    Exit;
  Tv.tv_sec := 0;
  Tv.tv_usec := 200000;
  fpSetSockOpt(Sock, SOL_SOCKET, SO_RCVTIMEO, @Tv, SizeOf(Tv));
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(FPort));
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Sock, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Sock);
    Exit;
  end;
  Wire := Cmd(['SET', 'session:' + AnsiString(IntToStr(FClientId)), 'a-value']);
  Batch := '';
  for K := 1 to FDepth do
    Batch := Batch + Wire;
  Wanted := 5 * FDepth;
  while Int64(GetTickCount64) < FDeadline do
  begin
    if fpSend(Sock, @Batch[1], Length(Batch), 0) <> Length(Batch) then
      Break;
    Need := 0;
    while Need < Wanted do
    begin
      N := fpRecv(Sock, @Reply[0], 64, 0);
      if N <= 0 then
        Break;
      Inc(Need, N);
    end;
    if Need < Wanted then
      Break;
    Inc(Count, FDepth);
  end;
  fpClose(Sock);
end;

{ ---- HARNESS ---------------------------------------------------------- }

var
  WorkerCount, Clients, Seconds, GPipeDepth: Integer;
  Workers: array[0..MaxWorkers - 1] of TWorkerThread;
  WObjs: array[0..MaxWorkers - 1] of TCacheWorker;
  ClientThs: array of TClientThread;
  SCfg: TCacheStoreConfig;
  W, C: Integer;
  Deadline, T0, T1: Int64;
  Total: Int64;

begin
  {$ifdef unix}fpSignal(SIGPIPE, SignalHandler(SIG_IGN));{$endif}
  WorkerCount := StrToIntDef(ParamStr(1), 4);
  Clients := StrToIntDef(ParamStr(2), 64);
  GPipeDepth := StrToIntDef(ParamStr(3), 1);
  Seconds := StrToIntDef(ParamStr(4), 2);
  if WorkerCount > MaxWorkers then
    WorkerCount := MaxWorkers;

  WriteLn(Format('wirthy direct workers — %d workers, %d clients, depth %d, %ds',
    [WorkerCount, Clients, GPipeDepth, Seconds]));

  SCfg := DefaultCacheStoreConfig;
  for W := 0 to WorkerCount - 1 do
  begin
    WObjs[W] := TCacheWorker.Create(0, SCfg);
    if not WObjs[W].Listen then
    begin
      WriteLn(StdErr, 'worker listen failed');
      Halt(1);
    end;
    Workers[W] := TWorkerThread.Create(True);
    Workers[W].W := WObjs[W];
    Workers[W].Start;
  end;
  Sleep(100);

  Deadline := Int64(GetTickCount64) + Seconds * 1000;
  SetLength(ClientThs, Clients);
  T0 := NowNs;
  for C := 0 to Clients - 1 do
  begin
    ClientThs[C] := TClientThread.Create(True);
    { ROUND-ROBIN, which is what a client that hashes deterministically does:
      each client talks to ONE worker and stays there. }
    ClientThs[C].FPort := WObjs[C mod WorkerCount].BoundPort;
    ClientThs[C].FDeadline := Deadline;
    ClientThs[C].FDepth := GPipeDepth;
    ClientThs[C].FClientId := C;
    ClientThs[C].Start;
  end;

  Total := 0;
  for C := 0 to Clients - 1 do
  begin
    ClientThs[C].WaitFor;
    Inc(Total, ClientThs[C].Count);
  end;
  T1 := NowNs;

  WriteLn(Format('  aggregate: %.0f cmd/s   (%.2f us/command, %d commands in %.1fs)',
    [Total / ((T1 - T0) / 1e9), ((T1 - T0) / 1e3) / Total, Total, (T1 - T0) / 1e9]));

  for W := 0 to WorkerCount - 1 do
  begin
    WObjs[W].Stop;
    Workers[W].WaitFor;
  end;
end.
