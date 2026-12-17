program bus_bench;
{$mode delphi}{$H+}
{ HYPOTHESIS: one supervisor draining a local unix-socket bus can absorb more
  events than N workers can collectively produce.

  Why this is worth measuring rather than assuming. If the supervisor is slower
  than the sum of its workers, the bus becomes the bottleneck for EVERY
  application built on it, and the whole "baked-in IPC, no third party" premise
  is unsound. If it is much faster, the bus is free headroom and the design is
  safe to build on.

  WHAT THIS MEASURES, precisely: a TReactorCore loop with NO listener, reading
  N socketpairs, parsing length-prefixed frames, and counting them. That is the
  supervisor's per-event cost and nothing else.

  WHAT IT DOES NOT MEASURE: the listener invocation itself (a callback in the
  same loop - same cost class), and cross-server P2P (out of scope).

  The reader is the SUPERVISOR here; the writers are workers. Blocking writes are
  deliberate: if the reader falls behind, the writers block, and total throughput
  drops - which is exactly the failure mode under test.
}
uses
  cthreads, SysUtils, Classes, BaseUnix, Sockets, Wirthy.NetMultiplexer, Wirthy.NetReactorCore;

const
  { 4-byte length prefix + 16-byte payload. Small on purpose: a bus event that
    carries its work inline is the expensive case, so this is the floor. }
  PayloadLen = 16;
  FrameSize  = 4 + PayloadLen;
  ReadBuf    = 65536;

var
  GRunning: Boolean = True;

type
  TWriter = class(TThread)
  private
    FFd: cint;
    FCount: Int64;
  protected
    procedure Execute; override;
  public
    constructor Create(AFd: cint);
    property Count: Int64 read FCount;
  end;

  TSlot = record
    Fd: cint;
    Len: Integer;
    Buf: array[0..ReadBuf - 1] of Byte;
  end;

  TReceiver = class
  private
    FCore: TReactorCore;
    FSlots: array of TSlot;
    FCount: Int64;
    FDeadline: Int64;
  public
    constructor Create;
    function AddReader(AFd: cint): Integer;
    procedure OnExternal(AIndex: Integer);
    function OnTurn: Boolean;
    procedure Start(ASeconds: Integer);
    property Core: TReactorCore read FCore;
    property Count: Int64 read FCount;
  end;

constructor TWriter.Create(AFd: cint);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FFd := AFd;
  FCount := 0;
end;

procedure TWriter.Execute;
var
  Frame: array[0..FrameSize - 1] of Byte;
  N: ssize_t;
begin
  FillChar(Frame, SizeOf(Frame), 7);
  PCardinal(@Frame[0])^ := PayloadLen;
  while GRunning do
  begin
    N := fpWrite(FFd, @Frame[0], FrameSize);
    if N <> FrameSize then
      Break;          { reader closed, or a partial write: stop quietly }
    Inc(FCount);
  end;
end;

constructor TReceiver.Create;
begin
  inherited Create;
  { No Listen call: the supervisor has no listener. FListenFd stays -1, so the
    tag-0 accept branch never fires and the loop only dispatches externals. }
  FCore := TReactorCore.Create(0);
  FCore.OnExternal := OnExternal;
  FCore.OnTurn := OnTurn;
  SetLength(FSlots, CoreMaxExternal);
end;

function TReceiver.AddReader(AFd: cint): Integer;
begin
  Result := FCore.AddExternal(AFd);
  if Result < 0 then
    raise Exception.Create('no external slot free');
  FSlots[Result].Fd := AFd;
  FSlots[Result].Len := 0;
end;

procedure TReceiver.OnExternal(AIndex: Integer);
var
  N: ssize_t;
  P, Consumed: Integer;
  Payload: Cardinal;
begin
  { Drain to EAGAIN: the socket is non-blocking, and leaving bytes behind means
    the loop spins on a readable fd without making progress. }
  repeat
    N := fpRead(FSlots[AIndex].Fd, @FSlots[AIndex].Buf[FSlots[AIndex].Len],
      ReadBuf - FSlots[AIndex].Len);
    if N <= 0 then
      Break;
    Inc(FSlots[AIndex].Len, N);

    Consumed := 0;
    while FSlots[AIndex].Len - Consumed >= 4 do
    begin
      Payload := PCardinal(@FSlots[AIndex].Buf[Consumed])^;
      { Sanity: a length beyond the buffer would be a desync, not a big frame. }
      if Payload > ReadBuf then
      begin
        FSlots[AIndex].Len := 0;
        Break;
      end;
      if FSlots[AIndex].Len - Consumed < Integer(4 + Payload) then
        Break;
      Inc(Consumed, 4 + Integer(Payload));
      Inc(FCount);
    end;

    if Consumed > 0 then
    begin
      Move(FSlots[AIndex].Buf[Consumed], FSlots[AIndex].Buf[0],
        FSlots[AIndex].Len - Consumed);
      Dec(FSlots[AIndex].Len, Consumed);
    end;

    { Buffer full and no complete frame: a desync. Drop it rather than loop. }
    if FSlots[AIndex].Len >= ReadBuf then
      FSlots[AIndex].Len := 0;
  until False;
end;

function TReceiver.OnTurn: Boolean;
begin
  Result := Int64(GetTickCount64) < FDeadline;
end;

procedure TReceiver.Start(ASeconds: Integer);
begin
  FDeadline := Int64(GetTickCount64) + Int64(ASeconds) * 1000;
  FCore.Run;
end;

var
  R: TReceiver;
  Writers: array of TWriter;
  SpA, SpB: array of cint;
  Pair: array[0..1] of cint;
  I, N, Secs: Integer;
  TotalWriter, Elapsed: Int64;
  T0: Int64;

begin
  { Closing a socket with an unread frame raises SIGPIPE, which would kill the
    probe and look like a failure of the thing under test. }
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));

  N := StrToIntDef(ParamStr(1), 4);
  Secs := StrToIntDef(ParamStr(2), 5);
  if N > CoreMaxExternal then
  begin
    WriteLn(StdErr, 'max ', CoreMaxExternal, ' external fds');
    Halt(2);
  end;

  R := TReceiver.Create;
  SetLength(Writers, N);
  SetLength(SpA, N);
  SetLength(SpB, N);

  for I := 0 to N - 1 do
  begin
    if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pair[0]) <> 0 then
    begin
      WriteLn(StdErr, 'socketpair failed errno=', fpgeterrno);
      Halt(1);
    end;
    SpA[I] := Pair[0];
    SpB[I] := Pair[1];
    SetNonBlocking(SpA[I]);          { reader side: non-blocking, drained to EAGAIN }
    R.AddReader(SpA[I]);
  end;

  { Start the writers only once every reader is armed, so a worker that starts
    early cannot fill its socket before anything is watching. }
  for I := 0 to N - 1 do
  begin
    Writers[I] := TWriter.Create(SpB[I]);
    Writers[I].Start;
  end;

  T0 := Int64(GetTickCount64);
  R.Start(Secs);
  Elapsed := Int64(GetTickCount64) - T0;

  GRunning := False;
  for I := 0 to N - 1 do
    fpClose(SpA[I]);                 { unblock any writer still in fpWrite }
  TotalWriter := 0;
  for I := 0 to N - 1 do
  begin
    Writers[I].WaitFor;
    TotalWriter := TotalWriter + Writers[I].Count;
    Writers[I].Free;
    fpClose(SpB[I]);
  end;

  if Elapsed <= 0 then
    Elapsed := 1;

  WriteLn('readers     ', N);
  WriteLn('elapsed_ms  ', Elapsed);
  WriteLn('dispatched  ', R.Count);
  WriteLn('published   ', TotalWriter);
  WriteLn('per_sec     ', (R.Count * 1000) div Elapsed);
  WriteLn('per_reader  ', ((R.Count * 1000) div Elapsed) div N);
  R.Free;
end.
