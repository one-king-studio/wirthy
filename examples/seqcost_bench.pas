program seqcost_bench;
{$mode delphi}{$H+}
{ Does SOCK_SEQPACKET cost more per event than SOCK_STREAM?

  Context: docs/research/event-bus-ceiling.md measured 675 ns/event on
  SOCK_STREAM pairs with a 4-byte length prefix, parsing to find records.
  SOCK_SEQPACKET removes the prefix and the parse entirely - but it allocates an
  skb per datagram, which may cost MORE than the parse it saves.

  This measures the same receiver loop over both socket types so the comparison
  is like-for-like: same buffer, same drain-to-EAGAIN, same count.

  Also measures the largest datagram that survives a write, because a SEQPACKET
  message is bounded by the socket buffer and an oversized event fails with
  EMSGSIZE rather than being split. That bound IS the max event size.
}
uses
  cthreads, Classes, SysUtils, BaseUnix, Sockets, Wirthy.NetMultiplexer, Wirthy.NetReactorCore;

const
  PayloadLen = 16;
  FrameSize  = 4 + PayloadLen;
  ReadBuf    = 65536;

var
  GRunning: Boolean = True;

type
  TWriter = class(TThread)
  private
    FFd: cint;
    FSize: Integer;
    FCount: Int64;
    FErr: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(AFd: cint; ASize: Integer);
    property Count: Int64 read FCount;
    property Err: Integer read FErr;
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
    FParse: Boolean;
  public
    constructor Create(AParse: Boolean);
    function AddReader(AFd: cint): Integer;
    procedure OnExternal(AIndex: Integer);
    function OnTurn: Boolean;
    procedure Start(ASeconds: Integer);
    property Count: Int64 read FCount;
  end;

constructor TWriter.Create(AFd: cint; ASize: Integer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FFd := AFd;
  FSize := ASize;
  FCount := 0;
  FErr := 0;
end;

procedure TWriter.Execute;
var
  Buf: array[0..ReadBuf - 1] of Byte;
  N: ssize_t;
begin
  FillChar(Buf, SizeOf(Buf), 7);
  PCardinal(@Buf[0])^ := PayloadLen;
  while GRunning do
  begin
    N := fpWrite(FFd, @Buf[0], FSize);
    if N <> FSize then
    begin
      FErr := fpgeterrno;
      Break;
    end;
    Inc(FCount);
  end;
end;

constructor TReceiver.Create(AParse: Boolean);
begin
  inherited Create;
  FParse := AParse;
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
  repeat
    if FParse then
    begin
      N := fpRead(FSlots[AIndex].Fd, @FSlots[AIndex].Buf[FSlots[AIndex].Len],
        ReadBuf - FSlots[AIndex].Len);
      if N <= 0 then Break;
      Inc(FSlots[AIndex].Len, N);
      Consumed := 0;
      while FSlots[AIndex].Len - Consumed >= 4 do
      begin
        Payload := PCardinal(@FSlots[AIndex].Buf[Consumed])^;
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
      if FSlots[AIndex].Len >= ReadBuf then
        FSlots[AIndex].Len := 0;
    end
    else
    begin
      { SEQPACKET: one read is one whole event. No prefix, no scan, no carry. }
      N := fpRead(FSlots[AIndex].Fd, @FSlots[AIndex].Buf[0], ReadBuf);
      if N <= 0 then Break;
      Inc(FCount);
    end;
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

function RunCase(AType: Integer; NPairs, Secs: Integer; AParse: Boolean;
  out Rate: Int64; out WriterErr: Integer): Int64;
var
  R: TReceiver;
  Writers: array of TWriter;
  SpA, SpB: array of cint;
  Pair: array[0..1] of cint;
  I: Integer;
  TotalWriter, Elapsed: Int64;
  T0: Int64;
begin
  R := TReceiver.Create(AParse);
  SetLength(Writers, NPairs);
  SetLength(SpA, NPairs);
  SetLength(SpB, NPairs);
  for I := 0 to NPairs - 1 do
  begin
    if fpSocketPair(AF_UNIX, AType, 0, @Pair[0]) <> 0 then
    begin
      WriteLn('socketpair failed errno=', fpgeterrno);
      Halt(1);
    end;
    SpA[I] := Pair[0];
    SpB[I] := Pair[1];
    SetNonBlocking(SpA[I]);
    R.AddReader(SpA[I]);
  end;

  GRunning := True;
  for I := 0 to NPairs - 1 do
  begin
    Writers[I] := TWriter.Create(SpB[I], FrameSize);
    Writers[I].Start;
  end;

  T0 := Int64(GetTickCount64);
  R.Start(Secs);
  Elapsed := Int64(GetTickCount64) - T0;

  GRunning := False;
  for I := 0 to NPairs - 1 do
    fpClose(SpA[I]);
  TotalWriter := 0;
  WriterErr := 0;
  for I := 0 to NPairs - 1 do
  begin
    Writers[I].WaitFor;
    TotalWriter := TotalWriter + Writers[I].Count;
    if Writers[I].Err <> 0 then WriterErr := Writers[I].Err;
    Writers[I].Free;
    fpClose(SpB[I]);
  end;
  if Elapsed <= 0 then Elapsed := 1;
  Result := R.Count;
  Rate := (R.Count * 1000) div Elapsed;
  R.Free;
end;

var
  N, I: Integer;
  Secs: Integer;
  Rate, Count: Int64;
  WErr: Integer;
  Pairs: array[0..1] of cint;
  Big: array of Byte;
  N2: ssize_t;
begin
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));
  N := StrToIntDef(ParamStr(1), 2);
  Secs := StrToIntDef(ParamStr(2), 3);

  WriteLn('--- SOCK_STREAM, length-prefixed, parsing (the 675ns baseline) ---');
  Count := RunCase(SOCK_STREAM, N, Secs, True, Rate, WErr);
  WriteLn(Format('  count=%d rate=%d/s ns/event=%d',
    [Count, Rate, (1000000000 * Secs) div (Count * Secs div Secs + 1)]));
  WriteLn(Format('  ns/event = %.0f', [Secs * 1e9 / Count]));

  WriteLn('--- SOCK_SEQPACKET, one datagram = one event, no parse ---');
  Count := RunCase(SOCK_SEQPACKET, N, Secs, False, Rate, WErr);
  WriteLn(Format('  count=%d rate=%d/s', [Count, Rate]));
  WriteLn(Format('  ns/event = %.0f', [Secs * 1e9 / Count]));

  { Max datagram: what is the largest event a worker can publish? }
  WriteLn('--- max SEQPACKET datagram ---');
  if fpSocketPair(AF_UNIX, SOCK_SEQPACKET, 0, @Pairs[0]) = 0 then
  begin
    for I := 0 to 30 do
    begin
      SetLength(Big, 1);
      SetLength(Big, 1024 shl 0);
    end;
    SetLength(Big, 200000);
    N2 := fpWrite(Pairs[1], @Big[0], Length(Big));
    WriteLn('  write of 200000 bytes -> ', N2, ' errno=', fpgeterrno);
    SetLength(Big, 65536);
    N2 := fpWrite(Pairs[1], @Big[0], Length(Big));
    WriteLn('  write of 65536 bytes  -> ', N2, ' errno=', fpgeterrno);
    fpClose(Pairs[0]);
    fpClose(Pairs[1]);
  end;
end.
