program cache_bench;
{$mode delphi}{$H+}
{ What the cache costs: the three numbers the SPEC's Performance Targets ask for.

  LOOPBACK, ONE CONNECTION, ONE WORKER - the configuration the targets name. A
  TCacheWorker runs on an ephemeral port in a thread; this thread is a blocking
  socket client. So the number includes the socket, which is what an operator
  gets; the protocol-only floor is lower.

  THE TARGETS (docs/features/Cache/Cache_v1.SPEC.md, Performance Targets):
    - unpipelined, one connection, one worker:  >= 100,000 commands/s
    - pipelined, 64 per batch:                   >= 500,000 commands/s
    - a GET hit on a 1 KiB value:               <  20 us at p99

  Every number is printed with the harness that produced it, so a regression is
  visible against it. USAGE: cache_bench [seconds] [bind-host] }

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, BaseUnix, Sockets, Classes,
  Wirthy.CacheStore, Wirthy.CacheWorker;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;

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

{ One RESP command, as bytes. }
function Cmd(const AParts: array of AnsiString): AnsiString;
var
  I: Integer;
begin
  Result := '*' + AnsiString(IntToStr(Length(AParts))) + #13#10;
  for I := 0 to High(AParts) do
    Result := Result + '$' + AnsiString(IntToStr(Length(AParts[I]))) + #13#10 +
      AParts[I] + #13#10;
end;

var
  SCfg: TCacheStoreConfig;
  W: TCacheWorker;
  Th: TWorkerThread;
  Sock: Integer;
  Addr: TInetSockAddr;
  Seconds: Integer;
  BindHost: string;
  T0, T1: Int64;
  Sent, Recvd, I: Integer;
  Wire, Buf: AnsiString;
  N: Integer;
  Samples: array of Int64;
  SampleCount: Integer;
  Big: AnsiString;
  Deadline: Int64;
  Cmds: Int64;
  Elapsed: Double;
  P99: Int64;

  procedure SendAll(const AData: AnsiString);
  var
    Off: Integer;
  begin
    Off := 1;
    while Off <= Length(AData) do
    begin
      N := fpSend(Sock, @AData[Off], Length(AData) - Off + 1, 0);
      if N <= 0 then
        raise Exception.Create('send failed');
      Inc(Off, N);
    end;
  end;

  { Read exactly ANeed bytes. }
  function RecvExact(ANeed: Integer): AnsiString;
  var
    Got, K: Integer;
  begin
    SetLength(Result, ANeed);
    Got := 0;
    while Got < ANeed do
    begin
      K := fpRecv(Sock, @Result[Got + 1], ANeed - Got, 0);
      if K <= 0 then
        raise Exception.Create('recv failed');
      Inc(Got, K);
    end;
  end;

  { One unpipelined command: send, read the whole reply. Returns its length. }
  function RoundTrip(const AData: AnsiString): Integer;
  begin
    SendAll(AData);
    { Read the first line, then the payload if it is a bulk string. }
    Result := 0;
    N := fpRecv(Sock, @Buf[1], 64, 0);
    if N <= 0 then
      raise Exception.Create('recv failed');
    if Buf[1] = '$' then
    begin
      { +N\r\n then N bytes then \r\n }
      I := Pos(#13#10, Copy(Buf, 1, N));
      Recvd := StrToInt(Copy(Buf, 2, I - 2));
      if Recvd >= 0 then
        RecvExact(Recvd + 2);
    end;
  end;

begin
  Seconds := StrToIntDef(ParamStr(1), 3);
  BindHost := ParamStr(2);
  if BindHost = '' then
    BindHost := '127.0.0.1';

  SCfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, SCfg);
  W.BindHost := BindHost;
  if not W.Listen then
  begin
    WriteLn(StdErr, 'cache_bench: could not listen');
    Halt(1);
  end;
  Th := TWorkerThread.Create(True);
  Th.W := W;
  Th.Start;
  Sleep(150);

  Sock := fpSocket(AF_INET, SOCK_STREAM, 0);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(W.BoundPort));
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Sock, @Addr, SizeOf(Addr)) <> 0 then
  begin
    WriteLn(StdErr, 'cache_bench: connect failed');
    Halt(1);
  end;
  SetLength(Buf, 65536);

  { ---- 1. unpipelined ---------------------------------------------------- }
  Wire := Cmd(['SET', 'k', 'v']);
  T0 := NowNs;
  Cmds := 0;
  Deadline := GetTickCount64 + Seconds * 1000;
  while Int64(GetTickCount64) < Deadline do
  begin
    SendAll(Wire);
    RecvExact(5);
    Inc(Cmds);
  end;
  Elapsed := (NowNs - T0) / 1e9;
  WriteLn(Format('unpipelined:      %.0f commands/s  (%d cmds in %.2fs)',
    [Cmds / Elapsed, Cmds, Elapsed]));

  { ---- 2. pipelined, 64 per batch --------------------------------------- }
  Wire := '';
  for I := 1 to 64 do
    Wire := Wire + Cmd(['SET', 'k', 'v']);
  T0 := NowNs;
  Cmds := 0;
  Deadline := GetTickCount64 + Seconds * 1000;
  while Int64(GetTickCount64) < Deadline do
  begin
    SendAll(Wire);
    { 64 replies of "+OK\r\n" = 5 bytes each }
    RecvExact(64 * 5);
    Inc(Cmds, 64);
  end;
  Elapsed := (NowNs - T0) / 1e9;
  WriteLn(Format('pipelined (64):   %.0f commands/s  (%d cmds in %.2fs)',
    [Cmds / Elapsed, Cmds, Elapsed]));

  { ---- 3. latency: a GET hit on a 1 KiB value ---------------------------- }
  SetLength(Big, 1024);
  for I := 1 to 1024 do
    Big[I] := Chr(Ord('a') + (I mod 26));
  SendAll(Cmd(['SET', 'big', Big]));
  RecvExact(5);

  Wire := Cmd(['GET', 'big']);
  SampleCount := 20000;
  SetLength(Samples, SampleCount);
  for I := 0 to SampleCount - 1 do
  begin
    T0 := NowNs;
    SendAll(Wire);
    { "$1024\r\n" then 1024 bytes then CRLF }
    RecvExact(7 + 1024 + 2);
    Samples[I] := NowNs - T0;
  end;
  { Sort for the percentiles. }
  for I := 1 to SampleCount - 1 do
  begin
    T1 := Samples[I];
    N := I - 1;
    while (N >= 0) and (Samples[N] > T1) do
    begin
      Samples[N + 1] := Samples[N];
      Dec(N);
    end;
    Samples[N + 1] := T1;
  end;
  P99 := Samples[(SampleCount * 99) div 100];
  WriteLn(Format('GET 1 KiB hit p50: %d us', [Samples[SampleCount div 2] div 1000]));
  WriteLn(Format('GET 1 KiB hit p99: %d us  (target < 20 us)', [P99 div 1000]));

  fpClose(Sock);
  W.Stop;
  Th.WaitFor;
  Th.Free;
  W.Free;
end.
