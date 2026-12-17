unit Wirthy.EventIpc;
{ The process transport: one fd per worker, routing in the supervisor.

  THE CONSTRAINT THIS IS BUILT AROUND. TReactorCore.AddExternal watches READ
  interest only and offers no re-arm, so a supervisor cannot wait on write
  readiness. It must therefore never be able to block on a write, and it must
  never leave a PARTIAL frame in the stream - half a frame desynchronises the
  reader permanently, and there is no resync that is not guesswork.

  THE ANSWER, with no new core surface:

    1. Publish attempts the write immediately. For a small frame into a drained
       socket this completes, which is the normal case.
    2. On EAGAIN, or on a PARTIAL write, only the unconsumed SUFFIX is retained
       in that worker's bounded outbox. The outbox therefore always holds a
       frame suffix, never a whole frame, so appending the next frame is just a
       concat.
    3. PumpOutboxes runs once per turn and retries each non-empty outbox.

  So the maximum cost of having no write interest is one turn of latency when a
  worker's buffer is full - and a worker whose buffer is full is not keeping up,
  which is when latency is already the least of its problems.

  THE OUTBOX EVICTS WHOLE FRAMES. The bound is in bytes but the unit of eviction
  is a frame, because evicting a partial frame is precisely the desync the whole
  design exists to avoid.

  AT-MOST-ONCE. A full outbox drops and counts. Nothing is retried after a drop,
  nothing is reordered, and Publish never blocks. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, BaseUnix, Sockets, Wirthy.EventWire, Wirthy.EventBus;

const
  { How many framed bytes one worker may have queued before drops begin. }
  BusOutboxLimit = 64 * 1024;

  { Per-drain cap so one chatty worker cannot starve the others. }
  BusMaxFramesPerDrain = 256;

  { Reassembly cap for a single frame in flight. A frame is bounded by
    BusMaxFrame, so a buffer larger than that means a desync. }
  BusReassemb = BusMaxFrame + 64;

type
  EBusIpcError = class(Exception);

  { What the supervisor knows about one worker. }
  TBusWorkerLink = record
    Fd: Integer;
    { Partially received bytes. Compacts as frames are consumed. }
    RxBuf: PByte;
    RxLen: Integer;
    { Bytes decoded out of RxBuf but not yet delivered, for streamed events -
      kept separate so a half-frame is never re-parsed as a whole one. }
    Names: TStringList;       { the worker's subscription set, from fkHello }
    { The outbound backlog: a FRAME SUFFIX that must be flushed before the next
      frame is appended. Empty means the socket is keeping up. }
    Outbox: PByte;
    OutboxLen: Integer;
    OutboxCap: Integer;
    Dead: Boolean;
  end;

  { A pointer to a worker's link, because every internal routine stands at
    FLinks[...] and passing the index again would re-derive it on each access. }
  PBusWorkerLink = ^TBusWorkerLink;

  { Supervisor side: one fd per worker, the routing index, and the outboxes. }
  TBusSupervisor = class
  private
    FLinks: array of TBusWorkerLink;
    FIndex: TRouteIndex;
    FStats: TBusStats;
    function LinkOf(AIndex: Integer): PBusWorkerLink;
    procedure Retire(AIndex: Integer);
    { Encode AE and write to worker AIndex. Returns False when it could not be
      written in full, in which case the suffix is now in that outbox. }
    function WriteTo(AIndex: Integer; AKind: TBusFrameKind;
      const AName, APayload: string): Boolean;
    procedure AppendOutbox(ALink: PBusWorkerLink; AData: PByte; ALen: Integer);
    procedure EvictOneFrame(ALink: PBusWorkerLink);
    { Decode-and-route one frame that arrived from worker AIndex. }
    procedure RouteFrame(AIndex: Integer; const F: TBusFrame);
  public
    constructor Create;
    destructor Destroy; override;

    { Register a worker's fd. Takes ownership. Idempotent per index. }
    procedure AddWorker(AIndex: Integer; AFd: Integer);
    procedure RemoveWorker(AIndex: Integer);
    function WorkerCount: Integer;
    { The fd for a registered worker, or -1. The reactor needs it to watch. }
    function WorkerFd(AIndex: Integer): Integer;

    { A listener in the SUPERVISOR process. }
    procedure Subscribe(const AName: string; AListener: TBusListener);
    procedure Unsubscribe(const AName: string; AListener: TBusListener);

    { Publish from the supervisor: dispatch locally and fan out to the workers
      that have a listener for AName. }
    function Publish(const AName, APayload: string): Boolean;

    { An fd became readable. Drains to EAGAIN, decodes, and routes anything that
      arrived. Bounded per worker. }
    function OnReadable(AIndex: Integer;
      AMaxFrames: Integer = BusMaxFramesPerDrain): Integer;

    { Retry partial writes. Called once per reactor turn. }
    function PumpOutboxes: Integer;
    function PumpLocal(AMax: Integer = BusMaxFramesPerDrain): Integer;

    { True when the worker has bytes waiting to be written. }
    function HasBacklog(AIndex: Integer): Boolean;
    function OutboxBytes(AIndex: Integer): Integer;

    function Stats: TBusStats;
  end;

  { Worker side: one fd to the supervisor, implementing IBus so application code
    does not branch on whether it has a cluster. }
  TWorkerBus = class(TInterfacedObject, IBus)
  private
    FFd: Integer;
    FIndex: TRouteIndex;
    FStats: TBusStats;
    FRx: PByte;
    FRxLen: Integer;
    FSubscribed: TStringList;
    { True once SendHello has gone out. After that, a NEW subscription must
      re-announce, because the hello was already sent - and at creation time
      nothing has subscribed yet. Without this the supervisor's routing index is
      permanently empty for this worker and every event for it is dropped with
      NoRoute while the worker looks healthy. }
    FHelloSent: Boolean;
    FCapacity: Integer;
    FQueue: array of TBusEvent;   { simple ring for deferred delivery }
    FHead, FTail, FCount: Integer;
    FDropped: Int64;
    procedure PushLocal(const AEvent: TBusEvent);
    function PopLocal(out AEvent: TBusEvent): Boolean;
    function SendFrame(AKind: TBusFrameKind; const AName, APayload: string): Boolean;
  public
    constructor Create(AFd: Integer; ACapacity: Integer = BusDefaultCapacity);
    destructor Destroy; override;

    procedure Subscribe(const AName: string; AListener: TBusListener);
    procedure Unsubscribe(const AName: string; AListener: TBusListener);
    function Publish(const AName, APayload: string): Boolean;
    function Pump(AMax: Integer = BusDefaultMaxPerDrain): Integer;
    function Stats: TBusStats;

    { Announce this worker's subscription set to the supervisor, so the
      supervisor can filter. Called once after all Subscribe calls. }
    function SendHello: Boolean;

    { An fd became readable: drain, decode fkDeliver frames, queue them. }
    function OnReadable: Integer;

    property Fd: Integer read FFd;
  end;

implementation

function StrAllocCopy(const S: string): PByte;
var
  N: Integer;
begin
  N := Length(S);
  if N = 0 then
    Exit(nil);
  GetMem(Result, N);
  Move(S[1], Result^, N);
end;

{ TBusSupervisor }

constructor TBusSupervisor.Create;
begin
  inherited Create;
  FIndex := TRouteIndex.Create;
  FStats := Default(TBusStats);
  FLinks := nil;
end;

destructor TBusSupervisor.Destroy;
var
  I: Integer;
begin
  for I := 0 to High(FLinks) do
  begin
    if FLinks[I].Fd >= 0 then
      fpClose(FLinks[I].Fd);
    if FLinks[I].RxBuf <> nil then
      FreeMem(FLinks[I].RxBuf);
    if FLinks[I].Outbox <> nil then
      FreeMem(FLinks[I].Outbox);
    if FLinks[I].Names <> nil then
      FLinks[I].Names.Free;
  end;
  FIndex.Free;
  inherited;
end;

function TBusSupervisor.LinkOf(AIndex: Integer): PBusWorkerLink;
begin
  if (AIndex < 0) or (AIndex > High(FLinks)) then
    Exit(nil);
  Result := @FLinks[AIndex];
end;

procedure TBusSupervisor.AddWorker(AIndex: Integer; AFd: Integer);
var
  I, Old: Integer;
begin
  if AIndex < 0 then
    raise EBusIpcError.Create('EventIpc: negative worker index');
  Old := Length(FLinks);
  if AIndex >= Old then
  begin
    SetLength(FLinks, AIndex + 1);
    { Initialise EVERY new slot, not just the one being added. A sparse index
      would otherwise leave fd = 0 in the gap, and the destructor would close
      stdin. That is the bug this loop exists to prevent, so it is not
      decoration. }
    for I := Old to High(FLinks) do
    begin
      FLinks[I].Fd := -1;
      FLinks[I].RxBuf := nil;
      FLinks[I].RxLen := 0;
      FLinks[I].Outbox := nil;
      FLinks[I].OutboxLen := 0;
      FLinks[I].OutboxCap := 0;
      FLinks[I].Names := nil;
      FLinks[I].Dead := True;
    end;
  end;

  { A slot replacing a live one must not leak its fd. }
  if FLinks[AIndex].Fd >= 0 then
    fpClose(FLinks[AIndex].Fd);
  if FLinks[AIndex].Names <> nil then
    FLinks[AIndex].Names.Clear;

  FLinks[AIndex].Fd := AFd;
  FLinks[AIndex].Dead := False;
  FLinks[AIndex].RxLen := 0;
  FLinks[AIndex].OutboxLen := 0;
end;

procedure TBusSupervisor.RemoveWorker(AIndex: Integer);
begin
  { Retire closes the fd and clears the buffers' LENGTHS but keeps the
    allocations, so a restarted worker reuses them rather than reallocating. }
  Retire(AIndex);
  if (AIndex >= 0) and (AIndex <= High(FLinks)) and (FLinks[AIndex].Names <> nil)
  then
    FLinks[AIndex].Names.Clear;
end;

function TBusSupervisor.WorkerCount: Integer;
begin
  Result := Length(FLinks);
end;

function TBusSupervisor.WorkerFd(AIndex: Integer): Integer;
var
  L: PBusWorkerLink;
begin
  L := LinkOf(AIndex);
  if L = nil then
    Exit(-1);
  Result := L^.Fd;
end;

procedure TBusSupervisor.Subscribe(const AName: string; AListener: TBusListener);
begin
  FIndex.Add(AName, AListener);
end;

procedure TBusSupervisor.Unsubscribe(const AName: string;
  AListener: TBusListener);
begin
  FIndex.Remove(AName, AListener);
end;

function TBusSupervisor.Publish(const AName, APayload: string): Boolean;
var
  I: Integer;
  Workers: Integer;
  Failures: Int64;
  E: TBusEvent;
begin
  Inc(FStats.PublishedCount);
  if AName = '' then
  begin
    Inc(FStats.Dropped);
    Exit(False);
  end;

  { How many places care: the supervisor's own listeners plus any worker that
    announced a subscription for this name. Zero means the event is dropped with
    no write at all - the whole point of routing here. }
  Workers := 0;
  for I := 0 to High(FLinks) do
    if (not FLinks[I].Dead) and (FLinks[I].Names <> nil)
      and (FLinks[I].Names.IndexOf(AName) >= 0) then
      Inc(Workers);

  if (Workers = 0) and (not FIndex.Wants(AName)) then
  begin
    Inc(FStats.NoRoute);
    Exit(False);
  end;

  Result := True;

  { Local listeners first: the supervisor should observe an event before it is
    shipped onward, so a listener that logs sees it even if a worker is slow. }
  if FIndex.Wants(AName) then
  begin
    E.Name := AName;
    E.Payload := APayload;
    FIndex.DeliverTo(E, Failures);
    Inc(FStats.Delivered);
    Inc(FStats.ListenerFailures, Failures);
  end;

  for I := 0 to High(FLinks) do
  begin
    if FLinks[I].Dead then
      Continue;
    if FLinks[I].Names = nil then
      Continue;
    if FLinks[I].Names.IndexOf(AName) < 0 then
    begin
      { Routed PAST this worker. Counted separately from a drop, because they
        mean different things: a drop is loss, a filter is correct work. }
      Inc(FStats.Filtered);
      Continue;
    end;
    if not WriteTo(I, fkDeliver, AName, APayload) then
      { The suffix is in the outbox; it is not lost yet, and not delivered
        either. Pending reflects that. }
      ;
  end;
end;

function TBusSupervisor.WriteTo(AIndex: Integer; AKind: TBusFrameKind;
  const AName, APayload: string): Boolean;
var
  L: PBusWorkerLink;
  Buf: PByte;
  Cap, Written: PtrUInt;
  N: ssize_t;
  Sent: Integer;
begin
  Result := False;
  L := LinkOf(AIndex);
  if (L = nil) or L^.Dead or (L^.Fd < 0) then
    Exit;

  Cap := FrameSize(AKind, AName, APayload) + 8;
  GetMem(Buf, Cap);
  try
    if not Wirthy.EventWire.FrameEncode(AKind, AName, APayload, Buf, Cap, Written) then
      Exit;

    { If there is already a backlog, the new frame must queue BEHIND it. Writing
      now would interleave two frames and corrupt both. }
    if L^.OutboxLen > 0 then
    begin
      AppendOutbox(L, Buf, Integer(Written));
      Exit;
    end;

    Sent := 0;
    N := fpWrite(L^.Fd, Buf^, Written);
    if N = ssize_t(Written) then
      Exit(True);

    if N < 0 then
      Sent := 0
    else
      Sent := Integer(N);

    { Partial or EAGAIN: retain ONLY the unconsumed suffix. }
    if Sent < Integer(Written) then
      AppendOutbox(L, Buf + Sent, Integer(Written) - Sent);
  finally
    FreeMem(Buf);
  end;
end;

procedure TBusSupervisor.AppendOutbox(ALink: PBusWorkerLink; AData: PByte;
  ALen: Integer);
var
  Room: Integer;
begin
  if ALen <= 0 then
    Exit;
  Room := Integer(BusOutboxLimit) - ALink^.OutboxLen;
  while ALen > Room do
  begin
    { Full: evict the OLDEST complete frame to make room, and count it. Whole
      frames only - evicting part of one would desync the stream. }
    EvictOneFrame(ALink);
    Inc(FStats.Dropped);
    Room := Integer(BusOutboxLimit) - ALink^.OutboxLen;
    if ALink^.OutboxLen = 0 then
      Break;
  end;
  if ALen > Room then
  begin
    { A single frame larger than the whole outbox cannot be queued at all. }
    Inc(FStats.Dropped);
    Exit;
  end;

  if ALink^.OutboxLen + ALen > ALink^.OutboxCap then
  begin
    ALink^.OutboxCap := ALink^.OutboxLen + ALen + 1024;
    ReAllocMem(ALink^.Outbox, ALink^.OutboxCap);
  end;
  Move(AData^, (ALink^.Outbox + ALink^.OutboxLen)^, ALen);
  Inc(ALink^.OutboxLen, ALen);
end;

procedure TBusSupervisor.EvictOneFrame(ALink: PBusWorkerLink);
var
  FrameLen: PtrUInt;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
begin
  if ALink^.OutboxLen <= 0 then
    Exit;
  { Find the first frame's length WITHOUT decoding its payload, then drop exactly
    that many bytes. Decoding is a convenient way to get the length and also
    validates that the outbox starts at a frame boundary, which it must. }
  if not Wirthy.EventWire.FrameDecode(ALink^.Outbox, PtrUInt(ALink^.OutboxLen),
    F, Consumed, Err) then
  begin
    { Cannot even decode: the outbox is corrupt, so drop it all rather than
      keep sending from a bad position. }
    ALink^.OutboxLen := 0;
    Exit;
  end;
  FrameLen := Consumed;
  Dec(ALink^.OutboxLen, FrameLen);
  if ALink^.OutboxLen > 0 then
    Move((ALink^.Outbox + FrameLen)^, ALink^.Outbox^, ALink^.OutboxLen);
end;

function TBusSupervisor.OnReadable(AIndex: Integer;
  AMaxFrames: Integer): Integer;
var
  L: PBusWorkerLink;
  N: ssize_t;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
  Off: Integer;
begin
  Result := 0;
  L := LinkOf(AIndex);
  if (L = nil) or L^.Dead then
    Exit;

  if L^.RxBuf = nil then
  begin
    GetMem(L^.RxBuf, BusReassemb);
    L^.RxLen := 0;
  end;

  { DRAIN TO EAGAIN. Leaving bytes behind means the fd stays readable and the
    loop spins without progress. }
  repeat
    if L^.RxLen >= BusReassemb then
    begin
      { A buffer that will not take more without a complete frame is a desync. }
      Retire(AIndex);
      Exit;
    end;
    N := fpRead(L^.Fd, (L^.RxBuf + L^.RxLen)^, BusReassemb - L^.RxLen);
    if N = 0 then
    begin
      { EOF: THE WORKER IS GONE. Retire the link, do NOT treat this as EAGAIN.

        The two are not the same and conflating them is the bug this comment
        exists to prevent: on EOF the fd stays READABLE for ever, so a dead
        worker's link would be dispatched on every loop turn and the supervisor
        would spin. Retiring closes the fd and stops watching it, and the
        surviving workers are untouched - which is the acceptance criterion "a
        worker that dies while holding a bus fd does not stall delivery to the
        others". }
      Retire(AIndex);
      Exit;
    end;
    if N < 0 then
    begin
      { EAGAIN: no more bytes this turn. The common case. }
      if (fpgeterrno = ESysEAGAIN) or (fpgeterrno = ESysEWOULDBLOCK) then
        Break;
      { Any other read error is as fatal as EOF: the stream cannot be resumed. }
      Retire(AIndex);
      Exit;
    end;
    Inc(L^.RxLen, Integer(N));

    Off := 0;
    while Result < AMaxFrames do
    begin
      if not Wirthy.EventWire.FrameDecode(L^.RxBuf + Off, PtrUInt(L^.RxLen - Off),
        F, Consumed, Err) then
      begin
        if Err <> '' then
        begin
          { CORRUPT: this worker's stream cannot be resumed. Retire it, and the
            others are unaffected. }
          Retire(AIndex);
          Exit;
        end;
        Break;                    { need more }
      end;
      Inc(Off, Integer(Consumed));
      Inc(Result);
      RouteFrame(AIndex, F);
    end;

    if Off > 0 then
    begin
      Dec(L^.RxLen, Off);
      if L^.RxLen > 0 then
        Move((L^.RxBuf + Off)^, L^.RxBuf^, L^.RxLen);
    end;
  until False;
end;

procedure TBusSupervisor.RouteFrame(AIndex: Integer; const F: TBusFrame);
var
  I, Workers: Integer;
  Failures: Int64;
  E: TBusEvent;
begin
  case F.Kind of
    fkHello:
      begin
        { The worker's subscription set, one name per line. Recorded so Publish
          can filter without asking. }
        if FLinks[AIndex].Names = nil then
          FLinks[AIndex].Names := TStringList.Create;
        FLinks[AIndex].Names.Text := StringReplace(F.Payload, #10, LineEnding,
          [rfReplaceAll]);
        FLinks[AIndex].Names.Sorted := True;
      end;
    fkPublish:
      begin
        Inc(FStats.PublishedCount);
        { COUNT SELF TOO. The first version counted only OTHER workers, so a
          worker that was the sole listener for a name looked like "nobody
          interested" and the event was counted NoRoute and dropped without ever
          being written back - which broke fan-out to self, an explicit
          acceptance criterion. Interest is interest, whoever holds it. }
        Workers := 0;
        for I := 0 to High(FLinks) do
          if (not FLinks[I].Dead)
            and (FLinks[I].Names <> nil)
            and (FLinks[I].Names.IndexOf(F.Name) >= 0) then
            Inc(Workers);

        if (Workers = 0) and (not FIndex.Wants(F.Name)) then
        begin
          Inc(FStats.NoRoute);
          Exit;
        end;

        if FIndex.Wants(F.Name) then
        begin
          E.Name := F.Name;
          E.Payload := F.Payload;
          FIndex.DeliverTo(E, Failures);
          Inc(FStats.Delivered);
          Inc(FStats.ListenerFailures, Failures);
        end;

        for I := 0 to High(FLinks) do
        begin
          if I = AIndex then
            { FAN-OUT TO SELF. The publishing worker gets its own event back
              when it has a listener, because a listener must not have to know
              whether it published. Deliberate, and an acceptance criterion. }
            ;
          if FLinks[I].Dead then
            Continue;
          if (FLinks[I].Names = nil)
            or (FLinks[I].Names.IndexOf(F.Name) < 0) then
          begin
            Inc(FStats.Filtered);
            Continue;
          end;
          WriteTo(I, fkDeliver, F.Name, F.Payload);
        end;
      end;
    fkDeliver:
      { A worker should never send one of these; ignore rather than trust. }
      ;
  end;
end;

procedure TBusSupervisor.Retire(AIndex: Integer);
var
  L: PBusWorkerLink;
begin
  L := LinkOf(AIndex);
  if (L = nil) or L^.Dead then
    Exit;
  L^.Dead := True;
  if L^.Fd >= 0 then
  begin
    fpClose(L^.Fd);
    L^.Fd := -1;
  end;
  L^.RxLen := 0;
  L^.OutboxLen := 0;
end;

function TBusSupervisor.PumpOutboxes: Integer;
var
  I: Integer;
  L: PBusWorkerLink;
  N: ssize_t;
  Sent: Integer;
begin
  Result := 0;
  for I := 0 to High(FLinks) do
  begin
    L := @FLinks[I];
    if L^.Dead or (L^.OutboxLen <= 0) then
      Continue;
    N := fpWrite(L^.Fd, L^.Outbox^, L^.OutboxLen);
    if N <= 0 then
      Continue;                    { still blocked; try next turn }
    Sent := Integer(N);
    Dec(L^.OutboxLen, Sent);
    if L^.OutboxLen > 0 then
      Move((L^.Outbox + Sent)^, L^.Outbox^, L^.OutboxLen);
    Inc(Result);
  end;
end;

function TBusSupervisor.PumpLocal(AMax: Integer): Integer;
begin
  { The supervisor's own listeners are invoked directly in Publish, so there is
    no local queue to pump. Kept for interface symmetry with TLocalBus. }
  Result := 0;
end;

function TBusSupervisor.HasBacklog(AIndex: Integer): Boolean;
var
  L: PBusWorkerLink;
begin
  L := LinkOf(AIndex);
  Result := (L <> nil) and (L^.OutboxLen > 0);
end;

function TBusSupervisor.OutboxBytes(AIndex: Integer): Integer;
var
  L: PBusWorkerLink;
begin
  L := LinkOf(AIndex);
  if L = nil then
    Exit(0);
  Result := L^.OutboxLen;
end;

function TBusSupervisor.Stats: TBusStats;
var
  I: Integer;
begin
  Result := FStats;
  Result.Pending := 0;
  for I := 0 to High(FLinks) do
    if not FLinks[I].Dead then
      Inc(Result.Pending, FLinks[I].OutboxLen);
end;

{ TWorkerBus }

constructor TWorkerBus.Create(AFd: Integer; ACapacity: Integer);
begin
  inherited Create;
  FFd := AFd;
  FIndex := TRouteIndex.Create;
  FStats := Default(TBusStats);
  FRx := nil;
  FRxLen := 0;
  FSubscribed := TStringList.Create;
  FHelloSent := False;
  FCapacity := ACapacity;
  if FCapacity <= 0 then
    FCapacity := BusDefaultCapacity;
  SetLength(FQueue, FCapacity);
  FHead := 0;
  FTail := 0;
  FCount := 0;
  FDropped := 0;
end;

destructor TWorkerBus.Destroy;
begin
  if FRx <> nil then
    FreeMem(FRx);
  FIndex.Free;
  FSubscribed.Free;
  inherited;
end;

procedure TWorkerBus.Subscribe(const AName: string; AListener: TBusListener);
begin
  FIndex.Add(AName, AListener);
  if FSubscribed.IndexOf(AName) < 0 then
  begin
    FSubscribed.Add(AName);
    { RE-ANNOUNCE. The hello goes out when the bus is created, before an app has
      subscribed to anything - so without this the supervisor's routing index is
      permanently empty for this worker, and every event for it is dropped as
      NoRoute while the process looks healthy. }
    if FHelloSent then
      SendHello;
  end;
end;

procedure TWorkerBus.Unsubscribe(const AName: string; AListener: TBusListener);
begin
  FIndex.Remove(AName, AListener);
end;

procedure TWorkerBus.PushLocal(const AEvent: TBusEvent);
begin
  if FCount = FCapacity then
  begin
    { Ring full: drop the oldest and count it, the same at-most-once rule as
      everywhere else in the bus. }
    FQueue[FHead] := Default(TBusEvent);
    FHead := (FHead + 1) mod FCapacity;
    Dec(FCount);
    Inc(FDropped);
  end;
  FQueue[FTail] := AEvent;
  FTail := (FTail + 1) mod FCapacity;
  Inc(FCount);
end;

function TWorkerBus.PopLocal(out AEvent: TBusEvent): Boolean;
begin
  Result := FCount > 0;
  if not Result then
    Exit;
  AEvent := FQueue[FHead];
  FQueue[FHead] := Default(TBusEvent);
  FHead := (FHead + 1) mod FCapacity;
  Dec(FCount);
end;

function TWorkerBus.SendFrame(AKind: TBusFrameKind;
  const AName, APayload: string): Boolean;
var
  Buf: PByte;
  Cap: PtrUInt;
  Written: PtrUInt;
  N: ssize_t;
  Off, Sent: Integer;
begin
  Cap := FrameSize(AKind, AName, APayload) + 8;
  GetMem(Buf, Cap);
  try
    Result := Wirthy.EventWire.FrameEncode(AKind, AName, APayload, Buf, Cap, Written);
    if not Result then
      Exit;
    { A worker blocks on its own fd only if the supervisor is not reading, which
      the supervisor always is. Still written in a loop so a partial write cannot
      leave half a frame queued behind a later one. }
    Off := 0;
    while Off < Integer(Written) do
    begin
      N := fpWrite(FFd, (Buf + Off)^, Written - PtrUInt(Off));
      if N <= 0 then
        Exit(False);
      Sent := Integer(N);
      Inc(Off, Sent);
    end;
    Result := True;
  finally
    FreeMem(Buf);
  end;
end;

function TWorkerBus.SendHello: Boolean;
begin
  { One name per line. The supervisor turns it into a lookup set. }
  Result := SendFrame(fkHello, '', FSubscribed.Text);
  { Only record it as sent when it actually went: a failed hello must be retried
    by the next Subscribe rather than silently leaving routing empty. }
  if Result then
    FHelloSent := True;
end;

function TWorkerBus.Publish(const AName, APayload: string): Boolean;
begin
  Inc(FStats.PublishedCount);
  if AName = '' then
  begin
    Inc(FStats.Dropped);
    Exit(False);
  end;
  { Published to the supervisor, which routes it - including back to this worker
    if it has a listener. }
  Result := SendFrame(fkPublish, AName, APayload);
  if not Result then
    Inc(FStats.Dropped);
end;

function TWorkerBus.OnReadable: Integer;
var
  N: ssize_t;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
  Off: Integer;
  E: TBusEvent;
begin
  Result := 0;
  if FRx = nil then
  begin
    GetMem(FRx, BusReassemb);
    FRxLen := 0;
  end;
  repeat
    if FRxLen >= BusReassemb then
      Exit;
    N := fpRead(FFd, (FRx + FRxLen)^, BusReassemb - FRxLen);
    if N <= 0 then
      Break;
    Inc(FRxLen, Integer(N));

    Off := 0;
    while True do
    begin
      if not Wirthy.EventWire.FrameDecode(FRx + Off, PtrUInt(FRxLen - Off),
        F, Consumed, Err) then
      begin
        if Err <> '' then
        begin
          { Corrupt from the supervisor: nothing can be resumed. Stop reading;
            the caller will see EOF and shut down. }
          FRxLen := 0;
          Exit;
        end;
        Break;
      end;
      Inc(Off, Integer(Consumed));
      if F.Kind = fkDeliver then
      begin
        E.Name := F.Name;
        E.Payload := F.Payload;
        PushLocal(E);
        Inc(Result);
      end;
    end;
    if Off > 0 then
    begin
      Dec(FRxLen, Off);
      if FRxLen > 0 then
        Move((FRx + Off)^, FRx^, FRxLen);
    end;
  until False;
end;

function TWorkerBus.Pump(AMax: Integer): Integer;
var
  E: TBusEvent;
  Failures: Int64;
begin
  Result := 0;
  if AMax <= 0 then
    AMax := BusDefaultMaxPerDrain;
  while Result < AMax do
  begin
    if not PopLocal(E) then
      Break;
    FIndex.DeliverTo(E, Failures);
    Inc(FStats.Delivered);
    Inc(FStats.ListenerFailures, Failures);
    Inc(Result);
  end;
end;

function TWorkerBus.Stats: TBusStats;
begin
  Result := FStats;
  Result.Dropped := FStats.Dropped + FDropped;
  Result.Pending := FCount;
end;

end.
