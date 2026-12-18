program shard_peek_bench;
{$mode delphi}{$H+}
{ HOW FAST CAN ONE REACTOR PEEK A KEY OUT OF A RESP FRAME AND HASH IT?

  The number behind the cache's routing decision. A router that sits in the
  accept path must, per connection: find argv[1] in the FIRST RESP frame,
  hash it (CacheKeyHash) and pick the owner (CacheOwnerOf). This measures
  that, in four ways:

    1. PEEK + HASH    the router's per-command cost on a ready frame
    2. HASH alone     just CacheKeyHash, for scale
    3. FULL DECODE    what TCacheProtocol pays today (a DecodeResp3)
    4. ACCEPT PATH    a real single-threaded TReactorCore, K concurrent
                      clients: no-op protocol (baseline) vs peek protocol.
                      The DELTA is the peek's cost at accept - the number
                      that decides whether a router can keep up.

  HONESTY NOTES. The accept figure is a FLOOR on a per-connection router, not a
  claim about reactor capacity: the client is connect/send/close, which is what
  a client actually does to a router. And `PeekKey` validates the WHOLE frame
  (every argument's CRLF), not just argv[1] - a router that classified on a
  truncated or malformed frame would forward garbage.

  USAGE: shard_peek_bench [iterations] [clientthreads] [seconds] }

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, Classes, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Resp, Wirthy.Serializable,
  Wirthy.CacheStore, Wirthy.NetProtocol, Wirthy.NetReactorCore;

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

{ ---- THE PEEK ----------------------------------------------------------

  What a router needs and nothing more: walk ONE complete RESP array of bulk
  strings, return argv[1] as a slice into the buffer (no copy), and say
  whether the WHOLE frame is present.

  Result = True only when every argument of the frame is present and its
  trailing CRLF is there. A router that returned True on a prefix would
  classify a frame it has not received in full - confirmed by test: a frame
  truncated after argv[1] used to answer True, which is the bug this sign
  guards against. }
function PeekKey(const AData: TSlice; out AKey: TSlice;
  out AConsumed: PtrUInt): Boolean;
var
  P, Limit: PtrUInt;
  Items, I: Integer;
  Len: Int64;
  C: Byte;

  { Read one `<digits>\r\n` length into AV. Leaves P past the CRLF. }
  function ReadLen(out AV: Int64): Boolean;
  var
    StartP: PtrUInt;
  begin
    Result := False;
    AV := 0;
    StartP := P;
    while (P < Limit) and (AData.P[P] <> 13) do
    begin
      C := AData.P[P];
      if (C < Ord('0')) or (C > Ord('9')) then
        Exit;
      AV := AV * 10 + Int64(C - Ord('0'));
      Inc(P);
    end;
    if (P >= Limit) or (AData.P[P] <> 13) then
      Exit;
    if P = StartP then
      Exit;
    Inc(P);
    if (P >= Limit) or (AData.P[P] <> 10) then
      Exit;
    Inc(P);
    Result := True;
  end;

begin
  Result := False;
  AKey := SliceEmpty;
  AConsumed := 0;
  P := 0;
  Limit := AData.Len;
  Len := 0;
  if (Limit = 0) or (AData.P[0] <> Ord('*')) then
    Exit;
  Inc(P);
  { Item count. }
  if not ReadLen(Len) then
    Exit;
  if Len <= 0 then
    Exit;
  Items := Integer(Len);
  for I := 0 to Items - 1 do
  begin
    if P >= Limit then
      Exit;
    if AData.P[P] <> Ord('$') then
      Exit;
    Inc(P);
    if not ReadLen(Len) then
      Exit;
    if PtrUInt(Len) + 2 > Limit - P then
      Exit;                                   { need more bytes }
    if (AData.P[P + PtrUInt(Len)] <> 13) or
       (AData.P[P + PtrUInt(Len) + 1] <> 10) then
      Exit;                                   { malformed }
    if I = 1 then
      { argv[1] is the key: a VIEW into the buffer - no copy. }
      AKey := SliceOf(@AData.P[P], PtrUInt(Len));
    Inc(P, PtrUInt(Len) + 2);
  end;
  AConsumed := P;
  Result := True;
end;

{ ---- THE PEEK-ONLY PROTOCOL, ON A REAL REACTOR ------------------------- }

type
  { CLASSIFIES EVERY COMMAND IN THE STREAM, not just the first: a router that
    sits in front of every command has to do it per command, and a router that
    only classifies the first command of a connection is measuring something
    else. Buffers into a FIXED block (a router must bound this), peeks argv[1],
    hashes it, picks the owner, consumes the frame, repeats. No reply. }
  TPeekProto = class(TInterfacedObject, IConnectionProtocol)
  private
    FBuf: array[0..32767] of Byte;
    FLen: Integer;
    FPos: Integer;
  public
    constructor Create;
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

constructor TPeekProto.Create;
begin
  inherited Create;
  FLen := 0;
  FPos := 0;
end;

var
  GWorkers: Integer = 4;
  GClassified: Int64 = 0;
  GDropped: Int64 = 0;

function TPeekProto.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Take, Room: Integer;
  S: TSlice;
  Key: TSlice;
  Consumed: PtrUInt;
  Owner: Integer;
begin
  Result := paContinue;
  { A READ CURSOR, NOT A MEMOVE PER FRAME: compacting on every consumed command
    makes the classify loop O(n^2) in the read and would have inflated the
    number I am trying to measure. The cursor is the shape a real router uses. }
  Room := 32768 - FLen;
  if Room < Integer(AIncoming.Len) then
  begin
    if FPos > 0 then
    begin
      Move(FBuf[FPos], FBuf[0], FLen - FPos);
      Dec(FLen, FPos);
      FPos := 0;
      Room := 32768 - FLen;
    end;
    if Room < Integer(AIncoming.Len) then
    begin
      { A ROUTER MUST NOT SILENTLY DROP BYTES: a dropped byte desynchronises the
        stream and every later frame is garbage. The buffer is 32 KiB - two
        reactor read chunks (DefaultReadChunk is 16 KiB) - so this cannot fire
        in this harness; if it does, say so rather than measure a lie. }
      Inc(GDropped);
      Exit(paClose);
    end;
  end;
  Take := Integer(AIncoming.Len);
  if Take > 0 then
  begin
    Move(AIncoming.P^, FBuf[FLen], Take);
    Inc(FLen, Take);
  end;
  { EVERY COMPLETE FRAME IN THE BUFFER: a pipelined client sends many. }
  repeat
    S := SliceOf(@FBuf[FPos], PtrUInt(FLen - FPos));
    if not PeekKey(S, Key, Consumed) then
      Break;
    Owner := CacheOwnerOf(CacheKeyHash(Key), GWorkers);
    Inc(GClassified);
    if Owner < 0 then
      WriteLn('impossible owner');
    Inc(FPos, Integer(Consumed));
  until FPos >= FLen;
  if FPos >= FLen then
  begin
    FLen := 0;
    FPos := 0;
  end;
end;

function TPeekProto.TakeOutput: TSlice;
begin
  Result := SliceEmpty;
end;

procedure TPeekProto.OnClosed;
begin
end;

function TPeekProto.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TPeekProto.IsLongLived: Boolean;
begin
  Result := True;
end;

type
  TMaker = class
  public
    Baseline: Boolean;
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

function TMaker.MakeOne(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  if Baseline then
    Result := TNullProtocol.Create
  else
    Result := TPeekProto.Create;
end;

{ A PERSISTENT-CONNECTION CLIENT: connects ONCE, then pipelines commands until
  the deadline. This removes the connect/close syscall floor from the accept
  arm and answers the question the accept arm cannot: how many commands per
  second can ONE reactor classify in steady state. }
type
  TPipeClientThread = class(TThread)
  private
    FPort: Integer;
    FDeadline: Int64;
    FW: AnsiString;
  public
    Bytes: Int64;
    procedure Execute; override;
  end;

procedure TPipeClientThread.Execute;
var
  Sock, N: Integer;
  Addr: TInetSockAddr;
begin
  Bytes := 0;
  Sock := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Sock < 0 then
    Exit;
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(FPort));
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Sock, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Sock);
    Exit;
  end;
  while Int64(GetTickCount64) < FDeadline do
  begin
    N := fpSend(Sock, @FW[1], Length(FW), 0);
    if N <= 0 then
      Break;
    Inc(Bytes, N);
  end;
  fpClose(Sock);
end;

{ ---- THE HARNESS ------------------------------------------------------- }

function Cmd(const AParts: array of AnsiString): AnsiString;
var
  I: Integer;
begin
  Result := '*' + AnsiString(IntToStr(Length(AParts))) + #13#10;
  for I := 0 to High(AParts) do
    Result := Result + '$' + AnsiString(IntToStr(Length(AParts[I]))) + #13#10 +
      AParts[I] + #13#10;
end;

type
  TReactorThread = class(TThread)
  public
    Core: TReactorCore;
    procedure Execute; override;
  end;

procedure TReactorThread.Execute;
begin
  try
    Core.Run;
  except
    on E: Exception do
      WriteLn(StdErr, 'REACTOR THREAD DIED: ', E.ClassName, ': ', E.Message);
  end;
end;

{ ONE CLIENT THREAD: connect, send one command, close - until the deadline.
  K of these run at once so the reactor is actually being fed, rather than
  being measured against one client's connect/close syscalls. }
type
  TClientThread = class(TThread)
  private
    FPort: Integer;
    FDeadline: Int64;
  public
    Count: Int64;
    procedure Execute; override;
  end;

procedure TClientThread.Execute;
var
  Sock: Integer;
  Addr: TInetSockAddr;
  Wire: AnsiString;
begin
  Count := 0;
  Wire := Cmd(['SET', 'session:7f3a2c', 'a-value']);
  while Int64(GetTickCount64) < FDeadline do
  begin
    Sock := fpSocket(AF_INET, SOCK_STREAM, 0);
    if Sock < 0 then
      Break;
    FillChar(Addr, SizeOf(Addr), 0);
    Addr.sin_family := AF_INET;
    Addr.sin_port := htons(Word(FPort));
    Addr.sin_addr.s_addr := htonl($7F000001);
    if fpConnect(Sock, @Addr, SizeOf(Addr)) <> 0 then
    begin
      fpClose(Sock);
      Break;
    end;
    fpSend(Sock, @Wire[1], Length(Wire), 0);
    { NO RECV: the peek protocol classifies on the arriving bytes and sends
      nothing back, so waiting for a reply would block until the deadline. The
      router classifies at accept, not at reply - that is the point. }
    fpClose(Sock);
    Inc(Count);
  end;
end;

var
  Iterations, ClientThreads, Seconds: Integer;
  Wire: AnsiString;
  S: TSlice;
  Key, OutKey: TSlice;
  Consumed: PtrUInt;
  A: TArena;
  V: TSerializable;
  Err: TCodecError;
  Limits: TDecodeLimits;
  R: TDecodeResult;
  T0, T1: Int64;
  I, Owner: Integer;
  H: QWord;
  Acc: Int64;
  Sink: QWord;
  BaseAcc, PeekAcc: Int64;
  BaseNs, PeekNs: Int64;

  function RunAccept(ABaseline: Boolean; out AClassified, AFirst: Int64;
    out AElapsedNs: Int64): Int64;
  var
    C: TReactorCore;
    M: TMaker;
    RTh: TReactorThread;
    Ths: array of TClientThread;
    K: Integer;
    Dl, StartNs: Int64;
  begin
    M := TMaker.Create;
    M.Baseline := ABaseline;
    C := TReactorCore.Create(0);
    C.ProtocolFactory := M.MakeOne;
    C.Config.BindHost := '127.0.0.1';
    if not C.Listen then
    begin
      WriteLn(StdErr, 'shard_peek_bench: listen failed');
      Halt(1);
    end;
    GClassified := 0;
    GDropped := 0;
    RTh := TReactorThread.Create(True);
    RTh.Core := C;
    RTh.Start;
    Sleep(80);

    { TIME THE CLIENT LOOP ONLY: setup (listen, thread start, the 80 ms
      settle) is not part of the measurement, and including it made the
      per-connection figure look better than it is. }
    Dl := Int64(GetTickCount64) + Seconds * 1000;
    SetLength(Ths, ClientThreads);
    StartNs := NowNs;
    for K := 0 to ClientThreads - 1 do
    begin
      Ths[K] := TClientThread.Create(True);
      Ths[K].FPort := C.BoundPort;
      Ths[K].FDeadline := Dl;
      Ths[K].Start;
    end;
    Result := 0;
    for K := 0 to ClientThreads - 1 do
    begin
      Ths[K].WaitFor;
      Result := Result + Ths[K].Count;
      Ths[K].Free;
    end;
    AElapsedNs := NowNs - StartNs;
    AClassified := GClassified;
    AFirst := 0;

    C.Stop;
    RTh.WaitFor;
    RTh.Free;
    C.Free;
    M.Free;
  end;

  { STEADY STATE: persistent connections, pipelined commands. Returns commands
    classified per second - the number a router's classify loop can be judged
    against, with the connect/close syscall floor removed. }
  function RunSteady(ABaseline: Boolean; out ACmds: Int64;
    out ANs: Int64; out ABytes: Int64): Double;
  var
    C: TReactorCore;
    M: TMaker;
    RTh: TReactorThread;
    Ths: array of TPipeClientThread;
    K: Integer;
    Dl, StartNs: Int64;
  begin
    M := TMaker.Create;
    M.Baseline := ABaseline;
    C := TReactorCore.Create(0);
    C.ProtocolFactory := M.MakeOne;
    C.Config.BindHost := '127.0.0.1';
    if not C.Listen then
    begin
      WriteLn(StdErr, 'shard_peek_bench: listen failed');
      Halt(1);
    end;
    GClassified := 0;
    GDropped := 0;
    RTh := TReactorThread.Create(True);
    RTh.Core := C;
    RTh.Start;
    Sleep(80);

    Dl := Int64(GetTickCount64) + Seconds * 1000;
    SetLength(Ths, ClientThreads);
    StartNs := NowNs;
    for K := 0 to ClientThreads - 1 do
    begin
      Ths[K] := TPipeClientThread.Create(True);
      Ths[K].FPort := C.BoundPort;
      Ths[K].FDeadline := Dl;
      Ths[K].FW := Wire + Wire + Wire + Wire;
      Ths[K].Start;
    end;
    ABytes := 0;
    for K := 0 to ClientThreads - 1 do
    begin
      Ths[K].WaitFor;
      ABytes := ABytes + Ths[K].Bytes;
      Ths[K].Free;
    end;
    ANs := NowNs - StartNs;

    C.Stop;
    RTh.WaitFor;
    RTh.Free;
    C.Free;
    M.Free;

    ACmds := GClassified;
    if ANs > 0 then
      Result := ACmds / (ANs / 1e9)
    else
      Result := 0;
  end;

var
  C1, F1, C2, F2: Int64;
  SteadyCmds, SteadyNs: Int64;
  SteadyRate: Double;
  BaseCmds, SteadyBaseNs: Int64;
  BaseRate: Double;
  BaseBytes, PeekBytes: Int64;

begin
  Iterations := StrToIntDef(ParamStr(1), 2000000);
  ClientThreads := StrToIntDef(ParamStr(2), 8);
  Seconds := StrToIntDef(ParamStr(3), 3);
  Wire := Cmd(['SET', 'session:7f3a2c', 'a-value']);
  S := SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire)));

  WriteLn(Format('wirthy shard peek benchmark — iterations=%d, clients=%d, %ds',
    [Iterations, ClientThreads, Seconds]));
  WriteLn('');

  { ---- sanity: the peek must reject a truncated frame --------------------- }
  H := Length(Wire) - 2;
  S := SliceOf(PAnsiChar(Wire), H);
  if PeekKey(S, OutKey, Consumed) then
  begin
    WriteLn(StdErr, 'FATAL: PeekKey accepted a truncated frame');
    Halt(1);
  end;
  S := SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire)));

  { ---- 1. peek + hash, per command ------------------------------------- }
  Acc := 0;
  T0 := NowNs;
  for I := 1 to Iterations do
  begin
    if PeekKey(S, OutKey, Consumed) then
    begin
      H := CacheKeyHash(OutKey);
      Owner := CacheOwnerOf(H, GWorkers);
      Acc := Acc + Owner;
    end;
  end;
  T1 := NowNs;
  WriteLn(Format('1. peek + hash        %6.1f ns/command   (%.1f M/s)',
    [(T1 - T0) / Iterations, Iterations / ((T1 - T0) / 1e9) / 1e6]));

  { ---- 2. hash alone --------------------------------------------------- }
  PeekKey(S, Key, Consumed);
  Sink := 0;
  T0 := NowNs;
  {$PUSH}{$Q-}{$R-}
  { The accumulator WRAPS on purpose: the build has range and overflow checks
    on (-Crtio), and a sum of 2M hashes overflows an Int64 at once - which is
    EIntOverflow, not a slow hash. Wrapping is what a checksum wants anyway. }
  for I := 1 to Iterations do
    Sink := Sink xor CacheKeyHash(Key);
  {$POP}
  T1 := NowNs;
  WriteLn(Format('2. hash alone         %6.1f ns/command   (sink=%d)',
    [(T1 - T0) / Iterations, Sink]));

  { ---- 3. full decode, for scale --------------------------------------- }
  A.Init(64 * 1024, False);
  Limits := DefaultDecodeLimits;
  Limits.MaxBytes := 64 * 1024;
  T0 := NowNs;
  for I := 1 to Iterations do
  begin
    A.Reset;
    R := DecodeResp3(S, @A, Limits, V, Consumed, Err);
  end;
  T1 := NowNs;
  WriteLn(Format('3. full decode        %6.1f ns/command   (res=%d)',
    [(T1 - T0) / Iterations, Ord(R)]));
  A.Done;

  { ---- 4. the accept path, K concurrent clients ------------------------ }
  WriteLn('');
  BaseAcc := RunAccept(True, C1, F1, BaseNs);
  WriteLn(Format('4. accept, baseline   %6.1f us/conn      (%.0f conns/s, no-op protocol)',
    [BaseNs / 1e3 / BaseAcc, BaseAcc / (BaseNs / 1e9)]));

  PeekAcc := RunAccept(False, C2, F2, PeekNs);
  WriteLn(Format('5. accept, peek       %6.1f us/conn      (%.0f conns/s, %d classified)',
    [PeekNs / 1e3 / PeekAcc, PeekAcc / (PeekNs / 1e9), C2]));

  WriteLn('');
  WriteLn(Format('   peek cost at accept: %.1f us/conn over baseline (%.2f%%), %d classified',
    [(PeekNs - BaseNs) / 1e3 / BaseAcc,
     100.0 * (PeekNs - BaseNs) / BaseNs, C2]));

  { ---- 6. STEADY STATE: persistent conns, pipelined ---------------
    BASELINE FIRST. A no-op protocol has no way to count commands, so the
    baseline is the BYTE rate the reactor drains divided by the command size -
    which is what a router would have to keep up with. }
  WriteLn('');
  BaseRate := RunSteady(True, BaseCmds, SteadyBaseNs, BaseBytes);
  { A NO-OP PROTOCOL COUNTS NO COMMANDS, so its command rate has to come from
    the BYTES the reactor drained over the window and the size of one command.
    That is the ceiling a router's classify loop has to keep up with. }
  BaseCmds := BaseBytes div Length(Wire);
  WriteLn(Format('6. steady, baseline   %6.1f ns/command   (%.2f M commands/s)',
    [SteadyBaseNs / BaseCmds,
     (BaseBytes / (SteadyBaseNs / 1e9)) / Length(Wire) / 1e6]));

  SteadyRate := RunSteady(False, SteadyCmds, SteadyNs, PeekBytes);
  WriteLn(Format('7. steady, classify   %6.1f ns/command   (%.2f M commands/s, %d dropped)',
    [SteadyNs / SteadyCmds, SteadyRate / 1e6, GDropped]));
  WriteLn('');
  WriteLn(Format('   classify overhead: %.1f ns/command (%.1f%%)',
    [SteadyNs / SteadyCmds - SteadyBaseNs / BaseCmds,
     100.0 * (SteadyNs / SteadyCmds - SteadyBaseNs / BaseCmds) /
       (SteadyBaseNs / BaseCmds)]));
end.
