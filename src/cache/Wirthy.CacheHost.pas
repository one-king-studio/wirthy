unit Wirthy.CacheHost;
{ The cache worker as an IProtocolHost: the park half of the SQLite bridge
  (Cache_v1.SPEC § Storage modes: "SQLite is imported as a NON-BLOCKING
  service").

  WHY THIS EXISTS. A sqlite3 call is synchronous wherever it runs, so it must
  not run on the reactor thread. TWorkPool runs it off-thread (SubmitJob); the
  connection then has to PARK until the outcome is ready, and be RESUMED with
  it. The reactor core owns neither the pool nor the outcome table, so it asks
  the app for them through IProtocolHost - the same seam the HTTP reactor
  implements with TReactorHost
  (src/server/Wirthy.ServerHttpReactor.pas). This is that host for a cache
  worker, which may not use src/server at all.

  THE SHAPE, copied from TReactorHost because the seam is the same:
    - a TWorkPool, created on FIRST PARK and not in the constructor - a worker
      serving the memory store must not pay for a pool of threads;
    - the pool's wake fd registered with the core through AddExternal, so a
      completion arrives as ordinary readiness on the reactor thread and no
      worker thread ever touches reactor state;
    - Drain stows outcomes BY SLOT and calls Core.ResumeProtocol, so the reply
      is framed by the protocol's own serialiser rather than built here.

  TWO OF THE FIVE IProtocolHost METHODS ARE NO-OPS, ON PURPOSE. ParkOnWork (a
  file path to derive) and ParkOnOutbound (an upstream call) are the HTTP
  shapes; a cache has neither. They answer False, which the seam documents as
  "the host cannot take it". The cache's own park is ParkOnJob, which takes
  the generic TWorkJob - so this unit speaks to the pool, not to SQLite.

  OWNERSHIP: the core is a PLAIN field. The core holds a counted reference to
  this host (ProtocolHost), and a counted back-reference would be a cycle that
  leaks both. The pool is owned here and freed here. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.NetProtocol, Wirthy.NetOutbound, Wirthy.NetReactorCore,
  Wirthy.WorkPool, Wirthy.CacheDisk, Wirthy.CacheDiskJob, Wirthy.CacheDiskSeam;

type
  TCacheHost = class(TInterfacedObject, IProtocolHost, ICacheDiskHost)
  private
    FCore: TReactorCore;
    FPool: TWorkPool;
    { THE DISK TIER, when a deployment attached one. NOT owned here: a worker
      creates it (it outlives every connection) and closes it. Nil means "no
      disk tier", and a disk-mode park then refuses rather than parking on
      nothing. }
    FDisk: TCacheDisk;
    { The core's index for the pool's wake fd. -1 until the pool exists. }
    FWakeIndex: Integer;
    FPoolThreads: Integer;
    { THE OUTCOME TABLE, keyed by slot and allocated on first park: a worker
      in memory mode parks nothing and pays nothing. }
    FParked: array of Boolean;
    FParkedReady: array of Boolean;
    FParkedStatus: array of Word;
    FParkedBody: array of string;
    procedure EnsurePool;
    procedure EnsureTable;
    { RESUME ONLY A SLOT THAT IS STILL PARKED. A connection can close while its
      operation is in flight, and the slot is then recycled: the core refuses a
      ccFree slot itself, but a slot already handed to a NEW connection is not
      free - so resuming it would answer a connection that never asked. }
    procedure ResumeIfParked(ASlot: Integer);
  public
    { Attaches itself to ACore as its ProtocolHost. A host with no core has
      nothing to resume and nothing to register a wake fd with, so the core is
      required rather than optional. }
    constructor Create(ACore: TReactorCore);
    destructor Destroy; override;

    { THE CACHE'S PARK: hand a TWorkJob to the pool and remember the slot.
      False when the slot is outside the table or the queue is full - the
      caller then owns AJob and answers its own refusal (never a silent
      stall). }
    function ParkOnJob(ASlot: Integer; AJob: TWorkJob): Boolean;

    { ICacheDiskHost: run one cache operation against the disk tier off the
      reactor thread. False when there is no disk tier attached, the slot is
      outside the table, or the queue is full - the protocol then answers its
      own refusal (an error), never a stall. }
    function ParkOnDiskOp(ASlot: Integer; AOp: TCacheDiskOp;
      const AKey, AValue: AnsiString; ATtlMs: Int64): Boolean;

    { Pump the pool: take every finished outcome, stow it by slot and resume
      the protocol. Called from the reactor's OnExternal when the wake fd
      fires, and callable directly by a test. }
    procedure Drain;

    { IProtocolHost. ParkOnWork and ParkOnOutbound are the HTTP shapes and are
      refused: a cache derives no file and makes no outbound call. }
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;

    { The core's index for the wake fd, or -1 while no pool exists. }
    property WakeIndex: Integer read FWakeIndex;
    property Pool: TWorkPool read FPool;
    { The disk tier this host parks operations on. NOT owned: the worker (or
      the deployment) creates it and closes it. Nil means a disk-mode park
      refuses. }
    property Disk: TCacheDisk read FDisk write FDisk;
    { Pool threads, read when the pool is first created. Set before the first
      park; ignored afterwards. }
    property PoolThreads: Integer read FPoolThreads write FPoolThreads;
  end;

implementation

const
  { The HTTP reactor's offload default. A cache's parked work is short (one
    SELECT or one transaction); four threads keeps the writer busy while reads
    still run concurrently. }
  CacheHostDefaultThreads = 4;

constructor TCacheHost.Create(ACore: TReactorCore);
begin
  inherited Create;
  if ACore = nil then
    raise Exception.Create('TCacheHost: a nil reactor core');
  FCore := ACore;
  FWakeIndex := -1;
  FPoolThreads := CacheHostDefaultThreads;
  { ATTACHED HERE, not left to the caller. The core is the only thing a host
    can attach to, and a worker that forgot the assignment would hand every
    protocol a nil host and turn each park into a stall that no test notices. }
  FCore.ProtocolHost := Self;
end;

destructor TCacheHost.Destroy;
begin
  { The pool before the core: its wake fd is registered with the core, and a
    closed descriptor is not something to leave in the multiplexer. }
  FreeAndNil(FPool);
  FCore := nil;
  inherited;
end;

procedure TCacheHost.EnsurePool;
begin
  if FPool <> nil then
    Exit;
  FPool := TWorkPool.Create(FPoolThreads);
  { The completion signal is a descriptor the core dispatches back by index, so
    a worker's completion arrives as ordinary readiness on the reactor thread. }
  FWakeIndex := FCore.AddExternal(FPool.WakeFd);
end;

procedure TCacheHost.EnsureTable;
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

function TCacheHost.ParkOnJob(ASlot: Integer; AJob: TWorkJob): Boolean;
begin
  Result := False;
  if AJob = nil then
    Exit;
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit;
  EnsurePool;
  EnsureTable;
  if not FPool.SubmitJob(ASlot, AJob) then
    { The queue is full: the caller still owns the job and answers its own
      refusal. }
    Exit;
  { A PARK IS ONE OUTCOME. Clearing the flag before submitting is what stops a
    stale result from a previous park on a recycled slot answering this one. }
  FParked[ASlot] := True;
  FParkedReady[ASlot] := False;
  FParkedStatus[ASlot] := 0;
  FParkedBody[ASlot] := '';
  Result := True;
end;

function TCacheHost.ParkOnDiskOp(ASlot: Integer; AOp: TCacheDiskOp;
  const AKey, AValue: AnsiString; ATtlMs: Int64): Boolean;
var
  Job: TCacheDiskJob;
  Deadline: Int64;
begin
  Result := False;
  if FDisk = nil then
    { No disk tier attached: the protocol answers its own error rather than
      parking on something nobody can run. }
    Exit;
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit;
  { THE HOST OWNS THE CLOCK. The protocol asked for a RELATIVE lifetime; the
    record stores an ABSOLUTE deadline against the disk store's own clock -
    the same clock its TTL reads use, so a test's injected clock and the
    sweep cannot disagree. }
  Deadline := 0;
  if ATtlMs <> 0 then
  begin
    if ATtlMs > High(Int64) - FDisk.NowMsAbs then
      Deadline := High(Int64)
    else
      Deadline := FDisk.NowMsAbs + ATtlMs;
  end;
  Job := TCacheDiskJob.Create(FDisk, AOp, AKey, AValue, Deadline);
  if not ParkOnJob(ASlot, Job) then
  begin
    { ParkOnJob declined (queue full): the job is OURS to free - the pool only
      takes ownership on True. }
    Job.Free;
    Exit;
  end;
  Result := True;
end;

procedure TCacheHost.ResumeIfParked(ASlot: Integer);
var
  P: PCoreConnection;
begin
  { A CONNECTION CAN CLOSE WHILE ITS OPERATION IS IN FLIGHT, and the slot is
    then recycled. The core refuses a ccFree slot itself, but a slot already
    handed to a NEW connection is not free - so resuming it would answer a
    connection that never asked. The state check is the only thing that tells
    the two apart, and it is the check the HTTP reactor's DrainWork has always
    made (this is the note that used to sit here saying it was missing). }
  P := FCore.ConnectionAt(ASlot);
  if P = nil then
    Exit;
  if P^.State <> ccWaiting then
    Exit;
  FCore.ResumeProtocol(ASlot);
end;

procedure TCacheHost.Drain;
var
  Outcome: TWorkOutcome;
begin
  if FPool = nil then
    Exit;
  { Clear the eventfd first: it is level-triggered, so a completion that
    arrives while we drain must re-arm it, and reading before draining achieves
    that - the same order TReactor.DrainWork uses. }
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
    { The protocol serialises the reply through its OWN encoder: TakeParked is
      how it finds the result, and ResumeProtocol is what calls OnResume. The
      resume is GUARDED: a slot that closed and was recycled must not be
      answered for a connection that never asked. }
    ResumeIfParked(Outcome.Slot);
  end;
end;

function TCacheHost.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
begin
  { The HTTP file-derivation shape. A cache derives no file from a path, and a
    SQLite operation is not a path - it goes through ParkOnJob. }
  Result := False;
end;

function TCacheHost.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
begin
  { A cache makes no upstream calls. }
  Result := False;
end;

function TCacheHost.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  { ONE TAKE PER PARK. The flag is cleared here so a second OnResume cannot
    answer the same parked request twice on one connection. }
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

procedure TCacheHost.CountRequest(ASlot: Integer; ARejected: Boolean);
begin
  { The cache's counters are the protocol's (INFO reads them); nothing to do. }
end;

procedure TCacheHost.NoteHandlerFailure;
begin
  { Nothing to count here: a SQLite failure is a TWorkOutcome status of 500,
    reported to the client, not an operator-level handler fault. }
end;

end.
