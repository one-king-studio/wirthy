unit Wirthy.QueueHost;
{ The queue worker as an IProtocolHost: the park half of the queue's bridge.

  WHY THIS EXISTS. A queue op is SQLite, and docs/research/blocking-io.md is
  the rule: the reactor never blocks. So the operation runs on a work-pool
  thread (TWorkPool.SubmitJob) and the connection PARKS until the outcome is
  ready. The reactor core owns neither the pool nor the outcome table, so it
  asks the app for them through IProtocolHost - the same seam the HTTP reactor
  and the cache host implement.

  THE BLOCKING POP HOLDS NO THREAD. `BPOP` tries one ordinary pop on the pool;
  if the queue is empty the connection is REGISTERED as a waiter and nothing is
  submitted - the slot stays parked, the reactor leaves it alone, and no pool
  thread is occupied at all. A PUSH that lands wakes the waiter (see below) and
  a per-turn sweep answers `QueueOpEmpty` when its deadline passes.

  WHY THIS AND NOT A SLICE. A parked pop used to hold a pool thread for the
  whole wait and poll the store once per millisecond. The pool is FIFO, so four
  blocked consumers occupied ALL four threads: a PUSH queued behind them and
  could not run, so the waiters could not see a job either - the queue wedged
  for up to `timeout_ms`. Bounding the wait (a quantum) would have made it a
  latency instead of a stall; the registry removes the thread, which removes
  the contention entirely. With no thread and no poll, concurrent waiters are
  limited only by the connection table, the wakeup is immediate rather than up
  to a quantum, and the store's writer lock is free for producers.

  WAKEUP IS ON THE REACTOR THREAD, WITH NO SIGNAL. A PUSH completes on a pool
  thread, its outcome is drained on the reactor thread in `Drain`, and Drain
  already knows the queue the push named - so it takes the first waiter for
  that queue and submits a pop job for it, right there. Same thread, same
  moment, no eventfd of our own and no cross-thread race.

  EXPIRY IS A TURN SWEEP, like the cache's TTL sweep: `ExpireWaiters` runs once
  per turn from the worker's OnTurn and answers `QueueOpEmpty` to any waiter
  whose deadline has passed. A connection that CLOSES while waiting is cleaned
  up from the core's OnClose - the slot may be recycled, and a waiter entry for
  a recycled slot would resume a connection that never asked.

  OWNERSHIP: the core is a PLAIN field (the core holds a counted reference to
  this host; a counted back-reference would be a cycle that leaks both). The
  pool and the store are owned elsewhere - the worker owns the store and the
  caller owns the pool - and neither is freed here.

  THE CLOCK IS THE STORE'S. The driver sends RELATIVE times (due_in_ms,
  timeout_ms, retry_in_ms); this host turns them into absolute deadlines
  against the store's own clock, so a test's injected clock and the store's
  leases agree. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.NetProtocol, Wirthy.NetOutbound, Wirthy.NetReactorCore,
  Wirthy.WorkPool, Wirthy.QueueSeam, Wirthy.QueueStore;

type
  { A QUEUE OPERATION AS A WORK JOB. Runs on a pool thread and reports a status
    and a body back as a TWorkOutcome - the same shape the cache's disk job has,
    because the seam underneath is the same. }
  TQueueWorkJob = class(TWorkJob)
  private
    FStore: TQueueStore;
    FOp: TQueueOp;
    procedure RunPush;
    procedure RunPop;
    procedure RunAck;
    procedure RunNack;
    procedure RunCount;
  public
    constructor Create(AStore: TQueueStore; const AOp: TQueueOp);
    procedure Run; override;
    property Op: TQueueOp read FOp;
  end;

  { A SLOT WAITING FOR WORK: it holds no thread and does not poll. The queue
    name is kept so a PUSH can find its first waiter; the deadline is absolute
    on the store's clock, so the turn sweep can answer it. }
  TQueueWaiter = record
    Slot: Integer;
    Queue: string;
    DeadlineMs: Int64;
    VisibilityMs: Integer;
  end;

  { ONE QUEUE'S PUSH COUNT, for the lost-wakeup guard. A push that lands while
    a BPOP's one-shot pop is in flight increments this; the empty pop outcome
    then sees that the count moved and re-submits instead of parking a waiter
    for a job that is already there. }
  TQueueGen = record
    Queue: string;
    Gen: Int64;
  end;

  { THE QUEUE HOST: an IProtocolHost and an IQueueHost over one work pool. }
  TQueueHost = class(TInterfacedObject, IProtocolHost, IQueueHost)
  private
    FCore: TReactorCore;
    FStore: TQueueStore;
    FPool: TWorkPool;
    FWakeIndex: Integer;
    FPoolThreads: Integer;
    { THE OUTCOME TABLE, keyed by slot and allocated on first park. }
    FParked: array of Boolean;
    FParkedReady: array of Boolean;
    FParkedStatus: array of Word;
    FParkedBody: array of string;
    { WHAT EACH PARKED SLOT ASKED FOR. OnResume sees only a status and a body,
      so the wake-up (which needs the queue a push named) and the expiry sweep
      (which needs the deadline) read them from here. }
    FSlotOpKind: array of TQueueOpKind;
    FSlotQueue: array of string;
    FSlotDeadline: array of Int64;
    FSlotVisibility: array of Integer;
    { THE WAITER REGISTRY: slots parked on an empty queue, in arrival order.
      Nobody waits for a thread, so the list can be as long as the connection
      table. FIFO: the first waiter for a queue is the one a push wakes. }
    FWaiters: array of TQueueWaiter;
    FWaiterCount: Integer;
    { THE LOST-WAKEUP GUARD. A push can land while a BPOP's one-shot pop is in
      flight: the pop answered Empty, the push's outcome then drains and finds
      NO waiter registered yet, and the waiter that registers a moment later
      waits its whole timeout for a job that is already there. Counting pushes
      PER QUEUE closes it: a BPOP records the count at submission, and an empty
      outcome whose queue has been pushed since is re-submitted rather than
      registered. Both sides run on the reactor thread, so the count is a plain
      field. }
    FQueueGen: array of TQueueGen;
    FQueueGenCount: Integer;
    FSlotGen: array of Int64;
    { ONE REAP IN FLIGHT AT A TIME. The reaper is a SQLite write, so it runs on
      the pool like every other store call - and a turn that fires every
      millisecond must not queue a reap behind every other job. Cleared when
      the reap's outcome is drained. }
    FReapInFlight: Boolean;
    procedure EnsurePool;
    procedure EnsureTable;
    procedure AddWaiter(const AWaiter: TQueueWaiter);
    procedure RemoveWaiter(AIndex: Integer);
    { The first waiter for AQueue, or -1. }
    function FirstWaiterOf(const AQueue: string): Integer;
    { ONE QUEUE'S PUSH COUNT - the lost-wakeup guard. Reading returns the
      current count; Bump records that a push landed. }
    function QueueGenOf(const AQueue: string): Int64;
    procedure BumpQueueGen(const AQueue: string);
    { Answer a waiting slot "nothing arrived" and resume it. }
    procedure AnswerWaiter(ASlot: Integer);
    { One push landed on AQueue: count it and wake the first waiter for it.
      Shared by the parked and the synchronous push paths. }
    procedure WakeWaiterFor(const AQueue: string);
    { The pop job a woken waiter is handed. }
    function BlockPopOp(const AQueue: string;
      AVisibilityMs: Integer): TQueueOp;
    { RESUME ONLY A SLOT THAT IS STILL PARKED. A connection can close while its
      operation is in flight, and the slot is then recycled: resuming it would
      answer a connection that never asked. The core refuses a ccFree slot
      itself, but the slot may already belong to a NEW connection by the time
      the outcome is drained - so the state is checked here, before the resume,
      and a slot that is not ccWaiting is dropped silently. }
    procedure ResumeIfParked(ASlot: Integer);
  public
    { Attaches itself to ACore as its ProtocolHost. FStore is NOT owned: the
      worker creates it and closes it. }
    constructor Create(ACore: TReactorCore; AStore: TQueueStore);
    destructor Destroy; override;

    { IQueueHost: run the operation on the pool and remember the slot. False
      when the slot is outside the table or the pool refused the job - the
      driver then answers its own refusal rather than parking on nothing.

      A BLOCKING POP IS NOT SUBMITTED TO THE POOL. It is tried once (a BPOP
      with a job already waiting must answer at once); if the queue is empty
      the connection is registered in the waiter table instead, holding no
      thread. That is what removes the pool ceiling. }
    function ParkOnQueueOp(ASlot: Integer; const AOp: TQueueOp): Boolean;

    { RUN AN OPERATION NOW, on the caller's thread, and report its outcome.
      Every op except a WAITING BPOP is synchronous: with synchronous=NORMAL an
      operation is ~30 us on a real disk (141 measured at NORMAL vs 2,446 at
      FULL), cheap enough for the reactor thread - and it removes the two
      thread hand-offs a park costs. BPOP tries a plain pop here first and only
      parks when there is nothing to take. }
    function RunQueueOpNow(const AOp: TQueueOp; out AStatus: Word;
      out ABody: string): Boolean;

    { Pump the pool: stow each finished outcome by slot and resume the
      protocol. Called from the reactor's OnExternal when the wake fd fires,
      and callable directly by a test. A PUSH outcome also WAKES the first
      waiter for its queue. }
    procedure Drain;

    { THE TIMEOUT SWEEP: answer QueueOpEmpty to every waiter whose deadline has
      passed. Called once per turn by the worker's OnTurn, like the cache's
      TTL sweep. Returns how many it answered. }
    function ExpireWaiters: Integer;

    { A connection CLOSED while it was registered: drop its entry, or a waiter
      for a recycled slot would resume a connection that never asked. }
    procedure ForgetSlot(ASlot: Integer);

    property WaiterCount: Integer read FWaiterCount;

    { SUBMIT A REAP ON THE POOL - the reaper is a SQLite write, so it must not
      run on the reactor thread (docs/research/blocking-io.md, the same rule
      every other store call obeys). Call it once per turn: it refuses while a
      reap is already in flight, so a fast turn cannot queue reaps without
      limit, and it answers how many rows it touched to nobody - only the side
      effect matters. True when a reap was submitted. }
    function SubmitReap: Boolean;

    { IProtocolHost. ParkOnWork and ParkOnOutbound are the HTTP shapes: a queue
      derives no file and makes no outbound call. }
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;

    property WakeIndex: Integer read FWakeIndex;
    property Pool: TWorkPool read FPool;
    property PoolThreads: Integer read FPoolThreads write FPoolThreads;
    property Store: TQueueStore read FStore;
  end;

implementation

const
  QueueHostDefaultThreads = 4;
  { THE REAP'S SLOT. The reaper is a pool job with no connection behind it, so
    its outcome is tagged with a slot number that is NOT a valid connection -
    -1 can never reach the park table's bounds check unguarded, and Drain
    recognises it before it looks at the table at all. }
  QueueReapSlot = -1;
  { The outcome body's prefix: id, then attempts - the driver's own
    QueueJobPrefixBytes, restated here because this unit does not import the
    driver (the driver is the connection's; this is the pool's). }
  QueueHostJobPrefix = 16;

{ ---- TQueueWorkJob ----------------------------------------------------------- }

constructor TQueueWorkJob.Create(AStore: TQueueStore; const AOp: TQueueOp);
begin
  inherited Create;
  if AStore = nil then
    raise Exception.Create('TQueueWorkJob: a nil queue store');
  FStore := AStore;
  FOp := AOp;
  Status := QueueOpOk;
  Body := '';
end;

procedure TQueueWorkJob.RunPush;
var
  Job: TQueueJob;
  Res: TQueueResult;
  Id: Int64;
begin
  Job := Default(TQueueJob);
  Job.Queue := FOp.Queue;
  Job.Payload := FOp.Payload;
  Job.Headers := FOp.Headers;
  { RELATIVE IN, ABSOLUTE STORED: the store's clock decides, so a test's
    injected clock and the store's leases agree. }
  if FOp.DueAtMs > 0 then
    Job.DueAtMs := FStore.NowMsForHost + FOp.DueAtMs
  else
    Job.DueAtMs := 0;
  Res := FStore.Push(Job, Id);
  case Res of
    qrOk:   begin Status := QueueOpOk; Body := IntToStr(Id); end;
    qrFull: Status := QueueOpFull;
  else
    Status := QueueOpError;
    Body := 'push: unexpected result';
  end;
end;

procedure TQueueWorkJob.RunPop;
var
  Job: TQueueJob;
  Res: TQueueResult;
  B: AnsiString;
begin
  { ONE POP, NO WAITING. A blocking pop is not a waiting job any more: the
    host tries this once and, if the queue is empty, parks the connection in
    its WAITER REGISTRY - which holds no thread and does not poll at all. A
    job that polled here would hold a pool thread for the whole wait, and four
    of those wedged the queue. }
  Res := FStore.Pop(FOp.Queue, Integer(FOp.VisibilityMs), Job);
  if Res <> qrOk then
  begin
    Status := QueueOpEmpty;
    Exit;
  end;
  { THE BODY: id, attempts, then the payload. A fixed prefix, so a payload may
    contain anything. }
  SetLength(B, QueueHostJobPrefix + Length(Job.Payload));
  Move(Job.Id, B[1], 8);
  Move(Job.Attempts, B[9], 8);
  if Length(Job.Payload) > 0 then
    Move(Job.Payload[1], B[17], Length(Job.Payload));
  Body := B;
end;

procedure TQueueWorkJob.RunAck;
begin
  if FStore.Ack(FOp.Id) = qrOk then
    Body := '1'
  else
  begin
    Status := QueueOpEmpty;
    Body := '0';
  end;
end;

procedure TQueueWorkJob.RunNack;
var
  Due: Int64;
  Res: TQueueResult;
begin
  if FOp.RetryAtMs > 0 then
    Due := FStore.NowMsForHost + FOp.RetryAtMs
  else
    Due := 0;
  Res := FStore.Nack(FOp.Id, Due);
  case Res of
    qrOk:   Body := '1';
    qrDead: Status := QueueOpDead;
  else
    Status := QueueOpEmpty;
    Body := '0';
  end;
end;

procedure TQueueWorkJob.RunCount;
begin
  Body := IntToStr(FStore.CountOfQueue(FOp.Queue));
end;

procedure TQueueWorkJob.Run;
begin
  { ON A POOL THREAD. Blocking here is the point; the exception boundary keeps
    a failure a reported 500 with the engine's message rather than a dead
    worker. }
  try
    case FOp.Kind of
      qoPush:     RunPush;
      qoPop:      RunPop;
      qoBlockPop: RunPop;
      qoAck:      RunAck;
      qoNack:     RunNack;
      qoCount:    RunCount;
      qoReap:     Body := IntToStr(FStore.Reap(0));
    end;
  except
    on E: Exception do
    begin
      Status := QueueOpError;
      Body := E.Message;
    end;
  end;
end;

{ ---- TQueueHost --------------------------------------------------------- }

constructor TQueueHost.Create(ACore: TReactorCore; AStore: TQueueStore);
begin
  inherited Create;
  if ACore = nil then
    raise Exception.Create('TQueueHost: a nil reactor core');
  if AStore = nil then
    raise Exception.Create('TQueueHost: a nil queue store');
  FCore := ACore;
  FStore := AStore;
  FWakeIndex := -1;
  FPoolThreads := QueueHostDefaultThreads;
  { ATTACHED HERE, not left to the caller: a worker that forgot the assignment
    would hand every protocol a nil host and turn each park into a stall. }
  FCore.ProtocolHost := Self;
end;

destructor TQueueHost.Destroy;
begin
  { The pool before the core: its wake fd is registered with the core. The
    STORE is not freed here - the worker owns it and closes it. }
  FreeAndNil(FPool);
  FCore := nil;
  FStore := nil;
  inherited;
end;

procedure TQueueHost.EnsurePool;
begin
  if FPool <> nil then
    Exit;
  FPool := TWorkPool.Create(FPoolThreads);
  FWakeIndex := FCore.AddExternal(FPool.WakeFd);
end;

procedure TQueueHost.EnsureTable;
var
  I: Integer;
begin
  if Length(FParked) > 0 then
    Exit;
  SetLength(FParked, CoreMaxConnections);
  SetLength(FParkedReady, CoreMaxConnections);
  SetLength(FParkedStatus, CoreMaxConnections);
  SetLength(FParkedBody, CoreMaxConnections);
  SetLength(FSlotOpKind, CoreMaxConnections);
  SetLength(FSlotQueue, CoreMaxConnections);
  SetLength(FSlotDeadline, CoreMaxConnections);
  SetLength(FSlotVisibility, CoreMaxConnections);
  SetLength(FSlotGen, CoreMaxConnections);
  for I := 0 to CoreMaxConnections - 1 do
  begin
    FParked[I] := False;
    FParkedReady[I] := False;
    FParkedStatus[I] := 0;
    FParkedBody[I] := '';
    FSlotOpKind[I] := qoPush;
    FSlotQueue[I] := '';
    FSlotDeadline[I] := 0;
    FSlotVisibility[I] := 0;
    FSlotGen[I] := 0;
  end;
end;

function TQueueHost.ParkOnQueueOp(ASlot: Integer;
  const AOp: TQueueOp): Boolean;
var
  Job: TQueueWorkJob;
begin
  Result := False;
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit;
  EnsurePool;
  EnsureTable;
  Job := TQueueWorkJob.Create(FStore, AOp);
  if not FPool.SubmitJob(ASlot, Job) then
  begin
    { The queue is full: the job is OURS to free - the pool only takes
      ownership on True. }
    Job.Free;
    Exit;
  end;
  FParked[ASlot] := True;
  FParkedReady[ASlot] := False;
  FParkedStatus[ASlot] := 0;
  FParkedBody[ASlot] := '';
  { WHAT THIS SLOT ASKED FOR, remembered so Drain can tell a push that must
    wake a waiter from any other outcome - OnResume only sees a status and a
    body, and the wake-up needs the QUEUE name. }
  FSlotOpKind[ASlot] := AOp.Kind;
  FSlotQueue[ASlot] := AOp.Queue;
  { A BLOCKING POP IS NOT A WAITING JOB: it tries once on the pool, and Drain
    registers it as a WAITER if the queue was empty. So the pool never holds a
    thread for a wait, and four blocked consumers cannot wedge the queue. }
  FSlotVisibility[ASlot] := Integer(AOp.VisibilityMs);
  FSlotDeadline[ASlot] := 0;
  if (AOp.Kind = qoBlockPop) and (AOp.TimeoutMs > 0) then
    FSlotDeadline[ASlot] := FStore.NowMsForHost + AOp.TimeoutMs;
  { THE LOST-WAKEUP GUARD: record this queue's push count at submission, so an
    EMPTY outcome can tell whether a push landed while the pop was in flight. }
  if AOp.Kind = qoBlockPop then
    FSlotGen[ASlot] := QueueGenOf(AOp.Queue);
  Result := True;
end;

function TQueueHost.RunQueueOpNow(const AOp: TQueueOp; out AStatus: Word;
  out ABody: string): Boolean;
var
  Job: TQueueWorkJob;
begin
  { SYNCHRONOUS, ON THE CALLER'S THREAD. One object, one Run, the status and
    body read straight back - the same TQueueWorkJob.Run the pool would have
    called, so the operation's meaning is identical either way. With
    synchronous=NORMAL that Run is ~30 us on a real disk. }
  AStatus := 0;
  ABody := '';
  Result := False;
  if FStore = nil then
    Exit;
  Job := TQueueWorkJob.Create(FStore, AOp);
  try
    Job.Run;
    AStatus := Job.Status;
    ABody := Job.Body;
  finally
    Job.Free;
  end;
  { A SYNCHRONOUS PUSH MUST WAKE A WAITER TOO. The parked path woke from
    Drain; here the push already landed, so wake now - otherwise a consumer
    parked on BPOP waits for its timeout while the job sits in the store. }
  if (AOp.Kind = qoPush) and (AStatus = QueueOpOk) and (Length(AOp.Queue) > 0)
  then
    WakeWaiterFor(AOp.Queue);
  Result := True;
end;

function TQueueHost.SubmitReap: Boolean;
var
  Op: TQueueOp;
  Job: TQueueWorkJob;
begin
  { THE REAPER, OFF THE REACTOR THREAD. It is a SQLite write - the same rule
    every other store call obeys - and it used to run inline from the worker's
    OnTurn, taking the store lock the pollers and producers were after. Now it
    is a pool job like everything else.
    ONE AT A TIME: a turn fires many times a second, so a reap is refused while
    one is already in flight. The result is nobody's business - the reaped rows
    are a side effect - so the outcome only clears the flag. }
  Result := False;
  if FReapInFlight then
    Exit;
  EnsurePool;
  Op := Default(TQueueOp);
  Op.Kind := qoReap;
  Job := TQueueWorkJob.Create(FStore, Op);
  if not FPool.SubmitJob(QueueReapSlot, Job) then
  begin
    { The pool refused: the job is OURS to free - it takes ownership on True. }
    Job.Free;
    Exit;
  end;
  FReapInFlight := True;
  Result := True;
end;

procedure TQueueHost.Drain;
var
  Outcome: TWorkOutcome;
  Slot, W: Integer;
  Waiter: TQueueWaiter;
  Job: TQueueWorkJob;
begin
  if FPool = nil then
    Exit;
  { Clear the eventfd first: it is level-triggered, so a completion that
    arrives while we drain must re-arm it. }
  FPool.DrainWake;

  while FPool.Take(Outcome) do
  begin
    { A REAP'S OUTCOME: it belongs to no connection, so it only clears the
      in-flight flag and is done. Checked BEFORE the slot bounds, because the
      reap uses a sentinel slot that is not a connection at all. }
    if Outcome.Slot = QueueReapSlot then
    begin
      FReapInFlight := False;
      Continue;
    end;
    Slot := Outcome.Slot;
    if (Slot < 0) or (Slot >= Length(FParkedReady)) then
      Continue;
    if not FParked[Slot] then
      Continue;

    { A BLOCKING POP THAT FOUND NOTHING BECOMES A WAITER. The slot stays
      parked and holds no thread: the driver is waiting for paPark to become a
      reply, and nothing is submitted. A timeout answers it later (see
      ExpireWaiters) and a push wakes it (below). }
    if (FSlotOpKind[Slot] = qoBlockPop) and (Outcome.Status = QueueOpEmpty) then
    begin
      { THE LOST-WAKEUP GUARD. A push may have landed while this pop was in
        flight: its outcome drained and found no waiter yet, and this outcome
        then parks one for a job that is already there - it would wait its
        whole timeout. If the queue's push count moved since submission, try
        again rather than register. Both sides run on this thread, so the
        count is a plain field and there is no race. }
      if QueueGenOf(FSlotQueue[Slot]) <> FSlotGen[Slot] then
      begin
        { A PUSH LANDED: re-submit the pop rather than park a waiter. The
          deadline is the one this slot already has, so the timeout is not
          extended. }
        FSlotGen[Slot] := QueueGenOf(FSlotQueue[Slot]);
        Job := TQueueWorkJob.Create(FStore,
          BlockPopOp(FSlotQueue[Slot], FSlotVisibility[Slot]));
        if not FPool.SubmitJob(Slot, Job) then
        begin
          { The pool refused: the job is OURS to free, and answer "nothing"
            rather than leave it parked. }
          Job.Free;
          AnswerWaiter(Slot);
        end;
        Continue;
      end;
      Waiter.Slot := Slot;
      Waiter.Queue := FSlotQueue[Slot];
      Waiter.DeadlineMs := FSlotDeadline[Slot];
      Waiter.VisibilityMs := FSlotVisibility[Slot];
      AddWaiter(Waiter);
      Continue;
    end;

    FParked[Slot] := False;
    FParkedStatus[Slot] := Outcome.Status;
    FParkedBody[Slot] := Outcome.Body;
    FParkedReady[Slot] := True;

    { A PUSH THAT LANDED WAKES THE FIRST WAITER FOR ITS QUEUE - the same call
      the synchronous path makes, so both routes wake a waiter identically. }
    if (FSlotOpKind[Slot] = qoPush) and (Outcome.Status = QueueOpOk)
      and (Length(FSlotQueue[Slot]) > 0) then
      WakeWaiterFor(FSlotQueue[Slot]);

    ResumeIfParked(Slot);
  end;
end;

procedure TQueueHost.WakeWaiterFor(const AQueue: string);
var
  W: Integer;
  Waiter: TQueueWaiter;
  Job: TQueueWorkJob;
begin
  { ONE PUSH, ONE WAITER. COUNT THE PUSH FIRST: a BPOP whose one-shot pop is
    still in flight reads this count and re-submits instead of parking a waiter
    for the job just written (the lost-wakeup guard). }
  BumpQueueGen(AQueue);
  W := FirstWaiterOf(AQueue);
  if W < 0 then
    Exit;
  Waiter := FWaiters[W];
  RemoveWaiter(W);
  { THE WAITER'S DEADLINE IS NOT RESET: it is restored to its own absolute
    deadline, so a woken waiter that finds the job gone (another consumer took
    it) waits only for the REMAINDER, never a fresh timeout. }
  if (Waiter.DeadlineMs > 0) and (FStore.NowMsForHost >= Waiter.DeadlineMs) then
  begin
    AnswerWaiter(Waiter.Slot);
    Exit;
  end;
  FSlotDeadline[Waiter.Slot] := Waiter.DeadlineMs;
  Job := TQueueWorkJob.Create(FStore, BlockPopOp(Waiter.Queue,
    Waiter.VisibilityMs));
  if not FPool.SubmitJob(Waiter.Slot, Job) then
  begin
    { The pool refused: the job is ours to free. }
    Job.Free;
    AnswerWaiter(Waiter.Slot);
  end;
end;

function TQueueHost.ExpireWaiters: Integer;
var
  I, Slot: Integer;
  Now: Int64;
begin
  { THE TIMEOUT HALF, once per turn: the same contract as the cache's TTL
    sweep. A waiter whose deadline has passed is answered "nothing" - it never
    saw a thread and it never polled. }
  Result := 0;
  if FWaiterCount = 0 then
    Exit;
  Now := FStore.NowMsForHost;
  I := 0;
  while I < FWaiterCount do
  begin
    { A deadline of 0 means "no timeout given" (a BPOP with none set) and is
      NOT expired: the caller asked to wait until a job comes. }
    if (FWaiters[I].DeadlineMs > 0) and (Now >= FWaiters[I].DeadlineMs) then
    begin
      Slot := FWaiters[I].Slot;
      RemoveWaiter(I);
      AnswerWaiter(Slot);
      Inc(Result);
      Continue;
    end;
    Inc(I);
  end;
end;

procedure TQueueHost.ResumeIfParked(ASlot: Integer);
var
  P: PCoreConnection;
begin
  { A CONNECTION CAN CLOSE WHILE ITS OPERATION IS IN FLIGHT, and the slot is
    then recycled. The core refuses a ccFree slot itself, but a slot that has
    already been handed to a NEW connection is not free - so resuming it would
    answer a connection that never asked. The state check is the only thing
    that distinguishes the two. }
  P := FCore.ConnectionAt(ASlot);
  if P = nil then
    Exit;
  if P^.State <> ccWaiting then
    { not parked by us any more: the outcome is dropped, not delivered. }
    Exit;
  FCore.ResumeProtocol(ASlot);
end;

procedure TQueueHost.AnswerWaiter(ASlot: Integer);
begin
  { "Nothing arrived" - the driver renders QueueOpEmpty as a nil array. }
  if (ASlot < 0) or (ASlot >= Length(FParkedReady)) then
    Exit;
  FParked[ASlot] := False;
  FParkedStatus[ASlot] := QueueOpEmpty;
  FParkedBody[ASlot] := '';
  FParkedReady[ASlot] := True;
  ResumeIfParked(ASlot);
end;

procedure TQueueHost.ForgetSlot(ASlot: Integer);
var
  I: Integer;
begin
  { A connection that CLOSED while it was a waiter: drop the entry. The slot
    may be recycled, and a waiter for a recycled slot would resume a
    connection that never asked. }
  I := 0;
  while I < FWaiterCount do
    if FWaiters[I].Slot = ASlot then
      RemoveWaiter(I)
    else
      Inc(I);
end;

procedure TQueueHost.AddWaiter(const AWaiter: TQueueWaiter);
begin
  if FWaiterCount >= Length(FWaiters) then
    SetLength(FWaiters, FWaiterCount + 16);
  FWaiters[FWaiterCount] := AWaiter;
  Inc(FWaiterCount);
end;

procedure TQueueHost.RemoveWaiter(AIndex: Integer);
var
  I: Integer;
begin
  if (AIndex < 0) or (AIndex >= FWaiterCount) then
    Exit;
  for I := AIndex to FWaiterCount - 2 do
    FWaiters[I] := FWaiters[I + 1];
  Dec(FWaiterCount);
  FWaiters[FWaiterCount] := Default(TQueueWaiter);
end;

function TQueueHost.FirstWaiterOf(const AQueue: string): Integer;
var
  I: Integer;
begin
  { FIFO: the first waiter for a queue is the one a push wakes, which is the
    same "fair" answer a queue should give. }
  for I := 0 to FWaiterCount - 1 do
    if FWaiters[I].Queue = AQueue then
      Exit(I);
  Result := -1;
end;

function TQueueHost.QueueGenOf(const AQueue: string): Int64;
var
  I: Integer;
begin
  { THE PUSH COUNT for this queue. Absent means 0 - a queue nobody has pushed
    to has had no push land since anything. }
  for I := 0 to FQueueGenCount - 1 do
    if FQueueGen[I].Queue = AQueue then
      Exit(FQueueGen[I].Gen);
  Result := 0;
end;

procedure TQueueHost.BumpQueueGen(const AQueue: string);
var
  I: Integer;
begin
  for I := 0 to FQueueGenCount - 1 do
    if FQueueGen[I].Queue = AQueue then
    begin
      Inc(FQueueGen[I].Gen);
      Exit;
    end;
  if FQueueGenCount >= Length(FQueueGen) then
    SetLength(FQueueGen, FQueueGenCount + 16);
  FQueueGen[FQueueGenCount].Queue := AQueue;
  FQueueGen[FQueueGenCount].Gen := 1;
  Inc(FQueueGenCount);
end;

function TQueueHost.BlockPopOp(const AQueue: string;
  AVisibilityMs: Integer): TQueueOp;
begin
  Result := Default(TQueueOp);
  Result.Kind := qoBlockPop;
  Result.Queue := AQueue;
  Result.VisibilityMs := AVisibilityMs;
end;

function TQueueHost.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
begin
  Result := False;
end;

function TQueueHost.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
begin
  Result := False;
end;

function TQueueHost.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  { ONE TAKE PER PARK. }
  AStatus := 0;
  ABody := '';
  Result := False;
  if (ASlot < 0) or (ASlot >= Length(FParkedReady)) then
    Exit;
  if not FParkedReady[ASlot] then
    Exit;
  FParkedReady[ASlot] := False;
  AStatus := FParkedStatus[ASlot];
  ABody := FParkedBody[ASlot];
  FParkedBody[ASlot] := '';
  Result := True;
end;

procedure TQueueHost.CountRequest(ASlot: Integer; ARejected: Boolean);
begin
end;

procedure TQueueHost.NoteHandlerFailure;
begin
end;

end.
