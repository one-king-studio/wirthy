unit Wirthy.QueueHost;
{ The queue worker as an IProtocolHost: the park half of the queue's bridge.

  WHY THIS EXISTS. A queue op is SQLite, and docs/research/blocking-io.md is
  the rule: the reactor never blocks. So the operation runs on a work-pool
  thread (TWorkPool.SubmitJob) and the connection PARKS until the outcome is
  ready. The reactor core owns neither the pool nor the outcome table, so it
  asks the app for them through IProtocolHost - the same seam the HTTP reactor
  and the cache host implement.

  THE BLOCKING POP IS A WAITING JOB. `BPOP` parks a connection and its job
  POLLS the store until a ready job appears or the deadline passes, then
  reports it. That is a pool thread spent per blocked consumer, which is a
  REAL CEILING and is stated here rather than discovered later:

    ponytail: a parked pop holds one work-pool thread for the whole wait, so
    the number of CONCURRENT blocked pops is the pool's thread count (4 by
    default). The upgrade path is the one the SPEC sketches: a `ready` signal
    (an eventfd the queue's own PUSH writes) that resumes parked connections on
    the reactor thread, with a turn-based sweep for the timeouts - no thread
    per waiter at all. The wait is `QueuePopPollMs` per check, so a job that
    arrives is seen within that, and the ceiling is honest either way.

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

const
  { How often a waiting pop checks the store. One millisecond: a job that
    arrives is seen promptly, and the check is a single indexed SELECT. }
  QueuePopPollMs = 1;

type
  { A QUEUE OPERATION AS A WORK JOB. Runs on a pool thread and reports a status
    and a body back as a TWorkOutcome - the same shape the cache's disk job has,
    because the seam underneath is the same. }
  TQueueWorkJob = class(TWorkJob)
  private
    FStore: TQueueStore;
    FOp: TQueueOp;
    procedure RunPush;
    procedure RunPop(AWait: Boolean);
    procedure RunAck;
    procedure RunNack;
    procedure RunCount;
  public
    constructor Create(AStore: TQueueStore; const AOp: TQueueOp);
    procedure Run; override;
    property Op: TQueueOp read FOp;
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
    procedure EnsurePool;
    procedure EnsureTable;
  public
    { Attaches itself to ACore as its ProtocolHost. FStore is NOT owned: the
      worker creates it and closes it. }
    constructor Create(ACore: TReactorCore; AStore: TQueueStore);
    destructor Destroy; override;

    { IQueueHost: submit the operation and remember the slot. False when the
      slot is outside the table or the pool refused the job - the driver then
      answers its own refusal rather than parking on nothing. }
    function ParkOnQueueOp(ASlot: Integer; const AOp: TQueueOp): Boolean;

    { Pump the pool: stow each finished outcome by slot and resume the
      protocol. Called from the reactor's OnExternal when the wake fd fires,
      and callable directly by a test. }
    procedure Drain;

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

procedure TQueueWorkJob.RunPop(AWait: Boolean);
var
  Job: TQueueJob;
  Res: TQueueResult;
  Deadline: Int64;
  B: AnsiString;
begin
  Deadline := 0;
  if AWait and (FOp.TimeoutMs > 0) then
    Deadline := FStore.NowMsForHost + FOp.TimeoutMs;
  repeat
    Res := FStore.Pop(FOp.Queue, Integer(FOp.VisibilityMs), Job);
    if Res = qrOk then
      Break;
    if (not AWait) or (FOp.TimeoutMs <= 0) then
      Break;
    if FStore.NowMsForHost >= Deadline then
      Break;
    Sleep(QueuePopPollMs);
  until False;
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
      qoPop:      RunPop(False);
      qoBlockPop: RunPop(True);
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
  for I := 0 to CoreMaxConnections - 1 do
  begin
    FParked[I] := False;
    FParkedReady[I] := False;
    FParkedStatus[I] := 0;
    FParkedBody[I] := '';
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
  Result := True;
end;

procedure TQueueHost.Drain;
var
  Outcome: TWorkOutcome;
begin
  if FPool = nil then
    Exit;
  { Clear the eventfd first: it is level-triggered, so a completion that
    arrives while we drain must re-arm it. }
  FPool.DrainWake;

  while FPool.Take(Outcome) do
  begin
    if (Outcome.Slot < 0) or (Outcome.Slot >= Length(FParkedReady)) then
      Continue;
    if not FParked[Outcome.Slot] then
      Continue;
    FParked[Outcome.Slot] := False;
    FParkedStatus[Outcome.Slot] := Outcome.Status;
    FParkedBody[Outcome.Slot] := Outcome.Body;
    FParkedReady[Outcome.Slot] := True;
    FCore.ResumeProtocol(Outcome.Slot);
  end;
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
