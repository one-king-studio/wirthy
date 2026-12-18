program shard_pool_bench;
{$mode delphi}{$H+}
{ K ROUTERS x M WORKERS: the pool the routing decision wants measured.

  Each ROUTER is a reactor thread on its own port. It peeks the frame, hashes
  the key, picks the owner, and forwards the frame over that (router, worker)
  socketpair. It holds NO data, so K routers and M workers are independent: K
  is picked for command rate, M for what you want to cache.

  Each WORKER is a thread with its own store, polling one fd per router. It
  decodes the RESP, executes the command, encodes the reply, sends it back.

  The client connects to a router (round-robin) and either sends ONE command and
  waits (depth 1, the sync-client shape) or a batch of N in one write and waits
  for all N replies (depth N, the pipelining shape).

  USAGE: shard_pool_bench routers workers clients depth seconds }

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
  MaxRouters = 8;
  MaxWorkers = 16;
  MaxPending = 2048;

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

{ ---- THE PEEK: argv[1] and whether the whole frame is present ---- }

function PeekKey(const AData: TSlice; out AKey: TSlice;
  out AConsumed: PtrUInt): Boolean;
var
  P, Limit: PtrUInt;
  Items, I: Integer;
  Len: Int64;
  C: Byte;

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
      Exit;
    if (AData.P[P + PtrUInt(Len)] <> 13) or
       (AData.P[P + PtrUInt(Len) + 1] <> 10) then
      Exit;
    if I = 1 then
      AKey := SliceOf(@AData.P[P], PtrUInt(Len));
    Inc(P, PtrUInt(Len) + 2);
  end;
  AConsumed := P;
  Result := True;
end;

{ ---- GLOBAL POOL STATE ------------------------------------------------- }

var
  GWorkers: Integer = 4;
  GRouters: Integer = 2;
  GPipeDepth: Integer = 1;
  { One socketpair per (router, worker): router end and worker end. }
  GRouterEnd: array[0..MaxRouters - 1, 0..MaxWorkers - 1] of Integer;
  GWorkerEnd: array[0..MaxRouters - 1, 0..MaxWorkers - 1] of Integer;
  { Per (router, worker) FIFO of client slots waiting for that worker's reply. }
  GPending: array[0..MaxRouters - 1, 0..MaxWorkers - 1,
    0..MaxPending - 1] of Integer;
  GPendHead, GPendTail: array[0..MaxRouters - 1, 0..MaxWorkers - 1] of Integer;
  GLeftOver: array[0..MaxRouters - 1, 0..MaxWorkers - 1] of AnsiString;
  { The worker a router's external fd index refers to. }
  GExtWorker: array[0..MaxRouters - 1, 0..63] of Integer;
  GForwarded: Int64 = 0;
  GReplies: Int64 = 0;

procedure PendPush(AR, AW, ASlot: Integer);
begin
  if GPendTail[AR, AW] - GPendHead[AR, AW] >= MaxPending then
    Exit;
  GPending[AR, AW, GPendTail[AR, AW] mod MaxPending] := ASlot;
  Inc(GPendTail[AR, AW]);
end;

function PendPop(AR, AW: Integer): Integer;
begin
  if GPendHead[AR, AW] >= GPendTail[AR, AW] then
    Exit(-1);
  Result := GPending[AR, AW, GPendHead[AR, AW] mod MaxPending];
  Inc(GPendHead[AR, AW]);
end;

{ ---- THE ROUTER PROTOCOL ---------------------------------------------- }

type
  TRouterProto = class(TInterfacedObject, IConnectionProtocol)
  private
    FBuf: array[0..32767] of Byte;
    FLen, FPos: Integer;
    FRouter: Integer;
    FSlot: Integer;
  public
    constructor Create(ARouter, ASlot: Integer);
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

constructor TRouterProto.Create(ARouter, ASlot: Integer);
begin
  inherited Create;
  FRouter := ARouter;
  FSlot := ASlot;
  FLen := 0;
  FPos := 0;
end;

function TRouterProto.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Take, Room, Owner, J: Integer;
  S, Key: TSlice;
  Consumed: PtrUInt;
  PerOwner: array[0..MaxWorkers - 1] of AnsiString;
begin
  Result := paContinue;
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
      Exit(paClose);
  end;
  Take := Integer(AIncoming.Len);
  if Take > 0 then
  begin
    Move(AIncoming.P^, FBuf[FLen], Take);
    Inc(FLen, Take);
  end;

  for J := 0 to GWorkers - 1 do
    PerOwner[J] := '';

  repeat
    S := SliceOf(@FBuf[FPos], PtrUInt(FLen - FPos));
    if not PeekKey(S, Key, Consumed) then
      Break;
    { ROUTE: the owner is a pure function of the key and the worker count, so
      every router agrees without talking to any other. }
    Owner := CacheOwnerOf(CacheKeyHash(Key), GWorkers);
    Inc(GForwarded);
    PerOwner[Owner] := PerOwner[Owner] +
      AnsiString(PAnsiChar(@FBuf[FPos])[0..Consumed - 1]);
    PendPush(FRouter, Owner, FSlot);
    Inc(FPos, Integer(Consumed));
  until FPos >= FLen;

  { ONE WRITE PER WORKER PER READ, not per command. }
  for J := 0 to GWorkers - 1 do
    if Length(PerOwner[J]) > 0 then
      if fpSend(GRouterEnd[FRouter, J], @PerOwner[J][1],
        Length(PerOwner[J]), 0) <> Length(PerOwner[J]) then
        Exit(paClose);

  if FPos >= FLen then
  begin
    FLen := 0;
    FPos := 0;
  end;
end;

function TRouterProto.TakeOutput: TSlice;
begin
  Result := SliceEmpty;
end;

procedure TRouterProto.OnClosed;
begin
end;

function TRouterProto.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TRouterProto.IsLongLived: Boolean;
begin
  Result := True;
end;

type
  TRouterMaker = class
  public
    RIndex: Integer;
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

function TRouterMaker.MakeOne(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  Result := TRouterProto.Create(RIndex, ASlot);
end;

{ ---- THE WORKER: decodes, executes, replies --------------------------- }

type
  TWorkerThread = class(TThread)
  private
    FIndex: Integer;
  public
    Handled: Int64;
    procedure Execute; override;
  end;

procedure TWorkerThread.Execute;
var
  Fds: array[0..MaxRouters - 1] of TPollFd;
  Buf: array[0..32767] of Byte;
  BufLen, N, J, Ready: Integer;
  A: TArena;
  Limits: TDecodeLimits;
  V, Reply: TSerializable;
  Consumed: PtrUInt;
  Err: TCodecError;
  Res: TDecodeResult;
  OutBuf: array[0..255] of Byte;
  Written: PtrUInt;
  Opts: TEncodeOptions;
  KeyItem, ValItem: TSerializable;
  Key, Val: TSlice;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg);
  A.Init(64 * 1024, False);
  Limits := DefaultDecodeLimits;
  Limits.MaxBytes := 64 * 1024;
  Opts := DefaultEncodeOptions;
  BufLen := 0;
  Handled := 0;
  for J := 0 to GRouters - 1 do
  begin
    Fds[J].fd := GWorkerEnd[J, FIndex];
    Fds[J].events := POLLIN;
    Fds[J].revents := 0;
  end;
  try
    while True do
    begin
      { POLL OVER EVERY ROUTER'S FD: a worker serves K routers, not one. }
      Ready := fpPoll(@Fds[0], GRouters, -1);
      if Ready <= 0 then
        Continue;
      for J := 0 to GRouters - 1 do
      begin
        if (Fds[J].revents and POLLIN) = 0 then
          Continue;
        N := fpRecv(GWorkerEnd[J, FIndex], @Buf[BufLen], 32768 - BufLen, 0);
        if N <= 0 then
          Continue;
        Inc(BufLen, N);
        repeat
          Res := DecodeResp3(SliceOf(@Buf[0], PtrUInt(BufLen)), @A, Limits,
            V, Consumed, Err);
          if Res <> drComplete then
            Break;
          if ValueAt(V, 1, KeyItem) and ValueAt(V, 2, ValItem) then
          begin
            Key := SliceOf(KeyItem.Data, KeyItem.DataLen);
            Val := SliceOf(ValItem.Data, ValItem.DataLen);
            Store.SetValue(Key, Val, 0, False, False);
          end;
          Reply := ValueString(@A, 'OK');
          RespEncode(Reply, Opts, @OutBuf[0], 255, Written, Err);
          if fpSend(GWorkerEnd[J, FIndex], @OutBuf[0], Written, 0) <> Integer(Written) then
            Break;
          Inc(Handled);
          if Consumed >= PtrUInt(BufLen) then
            BufLen := 0
          else
          begin
            Move(Buf[Integer(Consumed)], Buf[0], BufLen - Integer(Consumed));
            Dec(BufLen, Integer(Consumed));
          end;
          A.Reset;
        until BufLen = 0;
      end;
    end;
  finally
    A.Done;
    Store.Free;
  end;
end;

{ ---- ROUTER EXT: a worker replied ------------------------------------- }

type
  TRouter = class
  public
    RIndex: Integer;
    Core: TReactorCore;
    Deadline: Int64;
    procedure OnExternal(AIndex: Integer);
    function OnTurn: Boolean;
  end;

function TRouter.OnTurn: Boolean;
begin
  Result := (Deadline <= 0) or (Int64(GetTickCount64) < Deadline);
end;

procedure TRouter.OnExternal(AIndex: Integer);
var
  Buf: array[0..4095] of Byte;
  N, Off, Slot, Have, W: Integer;
  S: AnsiString;
begin
  { THE REPLY PATH: stream the worker's bytes back to the client that is
    waiting. No decode in the router - it never looks inside. }
  N := fpRecv(GRouterEnd[RIndex, GExtWorker[RIndex, AIndex]], @Buf[0], 4096, 0);
  if N <= 0 then
    Exit;
  W := GExtWorker[RIndex, AIndex];
  S := GLeftOver[RIndex, W];
  S := S + AnsiString(PAnsiChar(@Buf[0])[0..N - 1]);
  Have := Length(S);
  Off := 0;
  while Off + 5 <= Have do
  begin
    Slot := PendPop(RIndex, W);
    if Slot < 0 then
      Break;
    Core.Send(Slot, SliceOf(@S[Off + 1], 5));
    { ARM THE WRITE: Send only queues into the connection's write buffer. }
    Core.WantWrite(Core.ConnectionAt(Slot));
    Inc(GReplies);
    Inc(Off, 5);
  end;
  if Off >= Have then
    S := ''
  else if Off > 0 then
    S := Copy(S, Off + 1, Have - Off);
  GLeftOver[RIndex, W] := S;
end;

{ ---- CLIENT ----------------------------------------------------------- }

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
  Clients, Seconds: Integer;
  Routers: array[0..MaxRouters - 1] of TRouter;
  RouterThs: array[0..MaxRouters - 1] of TThread;
  Workers: array[0..MaxWorkers - 1] of TWorkerThread;
  ClientThs: array of TClientThread;
  Pairs: array[0..1] of cint;
  R, W, C, J: Integer;
  Deadline, T0: Int64;
  Elapsed: Double;
  Total: Int64;

type
  TRouterThread = class(TThread)
  public
    Core: TReactorCore;
    procedure Execute; override;
  end;

procedure TRouterThread.Execute;
begin
  try
    Core.Run;
  except
  end;
end;

begin
  {$ifdef unix}fpSignal(SIGPIPE, SignalHandler(SIG_IGN));{$endif}
  GRouters := StrToIntDef(ParamStr(1), 2);
  GWorkers := StrToIntDef(ParamStr(2), 4);
  Clients := StrToIntDef(ParamStr(3), 32);
  GPipeDepth := StrToIntDef(ParamStr(4), 1);
  Seconds := StrToIntDef(ParamStr(5), 2);
  if GRouters > MaxRouters then GRouters := MaxRouters;
  if GWorkers > MaxWorkers then GWorkers := MaxWorkers;

  WriteLn(Format('wirthy router pool — %d routers x %d workers, %d clients, depth %d, %ds',
    [GRouters, GWorkers, Clients, GPipeDepth, Seconds]));

  { THE PAIRS, BEFORE ANY THREAD: every router can reach every worker, so
    K x M socketpairs - not K + M. }
  for R := 0 to GRouters - 1 do
    for W := 0 to GWorkers - 1 do
    begin
      if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pairs[0]) <> 0 then
      begin
        WriteLn(StdErr, 'socketpair failed');
        Halt(1);
      end;
      GRouterEnd[R, W] := Pairs[0];
      GWorkerEnd[R, W] := Pairs[1];
      GPendHead[R, W] := 0;
      GPendTail[R, W] := 0;
      GLeftOver[R, W] := '';
    end;

  { THE WORKERS: one thread each, polling one fd per router. }
  for W := 0 to GWorkers - 1 do
  begin
    Workers[W] := TWorkerThread.Create(True);
    Workers[W].FIndex := W;
    Workers[W].Start;
  end;

  { THE ROUTERS: one reactor each, on its own ephemeral loopback port. }
  for R := 0 to GRouters - 1 do
  begin
    Routers[R] := TRouter.Create;
    Routers[R].RIndex := R;
    Routers[R].Core := TReactorCore.Create(0);
    with TRouterMaker.Create do
    begin
      RIndex := R;
      Routers[R].Core.ProtocolFactory := MakeOne;
    end;
    Routers[R].Core.Config.BindHost := '127.0.0.1';
    { WITHOUT Nagle DISABLED a reply written as several small segments waits for
      the peer's delayed ACK: exactly 40 ms. This was the depth-16 collapse in
      the first router benchmark. }
    Routers[R].Core.Config.TcpNoDelay := True;
    if not Routers[R].Core.Listen then
    begin
      WriteLn(StdErr, 'router listen failed');
      Halt(1);
    end;
    for W := 0 to GWorkers - 1 do
    begin
      J := Routers[R].Core.AddExternal(GRouterEnd[R, W]);
      GExtWorker[R, J] := W;
    end;
    Routers[R].Core.OnExternal := Routers[R].OnExternal;
    Routers[R].Core.OnTurn := Routers[R].OnTurn;
  end;

  Deadline := Int64(GetTickCount64) + Seconds * 1000;
  for R := 0 to GRouters - 1 do
    Routers[R].Deadline := Deadline;
  for R := 0 to GRouters - 1 do
  begin
    RouterThs[R] := TRouterThread.Create(True);
    TRouterThread(RouterThs[R]).Core := Routers[R].Core;
    RouterThs[R].Start;
  end;
  Sleep(100);

  { CLIENTS: round-robin over the routers, so the K routers share the load. }
  T0 := NowNs;
  SetLength(ClientThs, Clients);
  for C := 0 to Clients - 1 do
  begin
    ClientThs[C] := TClientThread.Create(True);
    ClientThs[C].FPort := Routers[C mod GRouters].Core.BoundPort;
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
  Elapsed := (NowNs - T0) / 1e9;

  WriteLn(Format('  aggregate: %.0f cmd/s   (%.2f us/command, %d commands in %.1fs)',
    [Total / Elapsed, Elapsed * 1e6 / Total, Total, Elapsed]));
  WriteLn(Format('  forwarded=%d replies=%d', [GForwarded, GReplies]));

  for R := 0 to GRouters - 1 do
  begin
    Routers[R].Core.Stop;
    RouterThs[R].WaitFor;
  end;
end.
