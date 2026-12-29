unit Wirthy.WorkPool;
{ An offload pool for work that MUST block, so the reactor never does.

  PROTOCOL-AGNOSTIC, which is why it lives in its own library (`src/work`, just
  above `container`) rather than in `src/server`. Its only dependencies are the
  Async Core and the service container, so a database or a queue driver - neither
  of which may depend on `src/http` or `src/server` - can reach it. It was
  `ServerWorkPool` at index 16; moving it here is fix 2 of
  docs/design/batteries-and-drivers.md. The old name is kept as the topic of the
  docs that mention it; the unit is `WorkPool`.

  WHY THIS EXISTS. Measured: a handler that calls Sleep(50) or does a blocking
  file read drops the whole server from 120,252 rps to 254 — a 473x collapse —
  because there is one thread and a blocking call does not yield it. Files cannot
  be made non-blocking on Linux at all (epoll_ctl on a regular file returns
  EPERM), so the only honest answer is to move that work somewhere else.

  This is the same shape libuv uses for fs and dns: a small thread pool plus a
  notification back to the event loop. Two deliberate departures:

  1. The completion signal is an EVENTFD the reactor already watches, so a worker
     never calls into reactor state directly. That is the same trick libuv uses
     with its async pipe, and it keeps all reactor mutation on one thread.
  2. The queue is bounded and Submit REFUSES rather than growing without limit.
     An unbounded queue turns a slow disk into an OOM.

  DATA, NOT VIEWS. A request's components are slices into the connection's read
  buffer. That buffer is reused as soon as the reactor moves on, so a worker
  given a slice would read freed memory. Submit therefore takes COPIES (the path
  as a string), and the outcome carries an owned body. This is the POD-handoff
  rule applied: pass data across a thread boundary, never a view.

  THREADS: the executor is Async Core's TExecutorScheduler, so the framework's
  own concurrency primitive is doing the work rather than a bespoke thread pool. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, SyncObjs, BaseUnix,
  Wirthy.AsyncBase, Wirthy.AsyncScheduler, Wirthy.AsyncConcurrency, Wirthy.ContainerRegistry;

const
  { Bounded: a slow disk must apply backpressure, not grow the queue. }
  MaxPendingWork = 4096;
  { What a worker should derive from the file. Kept as an enum so the work is
    real but deterministic, which makes the benchmark comparable. }
  DefaultWorkMs = 0;

type
  { One finished piece of work, handed back to the reactor. }
  TWorkOutcome = record
    Slot: Integer;
    Status: Word;
    Body: string;
  end;

  TWorkPool = class;

  { A GENERIC unit of offloaded work: run this on a pool thread and report a
    status and a body. This is the seam the cache's SQLite tier uses - a
    SQLite call is synchronous wherever it runs, so it runs HERE and the
    reactor parks on the outcome. The file-derivation job (TWorkItem) is the
    original HTTP-shaped user of the same pool.

    Owned by the pool once submitted: it is freed after Run. }
  TWorkJob = class
  private
    FStatus: Word;
    FBody: string;
  public
    { Runs on a pool thread where blocking is legal. }
    procedure Run; virtual; abstract;
    property Status: Word read FStatus write FStatus;
    property Body: string read FBody write FBody;
  end;

  { A unit of offloaded work. Owns its inputs and its result, so nothing it
    holds points into a connection buffer. }
  TWorkItem = class
  private
    FOwner: TWorkPool;
    FSlot: Integer;
    FPath: string;
    FBusyMs: Integer;
    { Non-nil for the generic path (SubmitJob); the file path is nil. }
    FJob: TWorkJob;
    { True once Run has consumed FJob, so the destructor does not free it. }
    FJobConsumed: Boolean;
  public
    constructor Create(AOwner: TWorkPool; ASlot: Integer;
      const APath: string; ABusyMs: Integer);
    { The generic job constructor: FJob is run and freed by Run. }
    constructor CreateJob(AOwner: TWorkPool; ASlot: Integer; AJob: TWorkJob);
    { Frees FJob when Run never ran it - an item the pool discarded at Destroy
      rather than executed. }
    destructor Destroy; override;
    { Runs on a pool thread. Does the blocking read and the derivation, or the
      job it was given. }
    procedure Run;
  end;

  TWorkPool = class
  private
    FExecutor: TExecutorScheduler;
    FWakeFd: Integer;
    FLock: TCriticalSection;
    FDone: array of TWorkOutcome;
    FDoneCount: Integer;
    FHighWater: Integer;
    { Jobs submitted but not yet completed. Guards MaxPendingWork. }
    FPending: Integer;
    { EVERY ITEM THAT HAS BEEN SCHEDULED AND HAS NOT YET FINISHED.

      The executor owns the JOB (the method pointer is its Data), never the
      item: when the pool is destroyed with work still queued, the executor
      discards the pointer and nobody frees the item - which is a leak of the
      item and of the TWorkJob it holds. This list makes that a deliberate
      free in Destroy instead. Guarded by FLock; an item removes itself at the
      end of Run, so after Destroy has joined the workers anything still here
      never ran. }
    FItems: TList;
    FCompleted: Int64;
    FRefused: Int64;
    { Read files with O_DIRECT, bypassing the page cache. Set before Run. }
    FDirect: Boolean;
    { Optional service container. When set, each work item gets its OWN scope,
      parented to GLOBAL - not the request's. A worker is a different thread and
      a different lifetime, so nothing request-scoped may cross that boundary;
      keeping the scope separate is what lets the pool stay ignorant of request
      state (board decision #21). }
    FContainer: TServiceContainer;
    procedure PushOutcome(const AOutcome: TWorkOutcome);
  private
    { The item has finished: drop it from the outstanding list so Destroy does
      not free it again. Called from the worker thread. }
    procedure Forget(AItem: TWorkItem);
    { Register an item as outstanding, BEFORE it is scheduled (a worker may run
      it before Schedule returns). }
    procedure Remember(AItem: TWorkItem);
  public
    constructor Create(AThreads: Integer);
    destructor Destroy; override;
    { The descriptor the reactor watches for completions. }
    function WakeFd: Integer;
    { Hand off one job. Returns False when the queue is full, so the caller can
      answer 503 instead of queueing without limit. }
    function Submit(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    { Hand off a GENERIC job (a SQLite call, anything synchronous that must not
      run on the reactor thread). False when the queue is full. The pool owns
      AJob and frees it after Run. }
    function SubmitJob(ASlot: Integer; AJob: TWorkJob): Boolean;
    { Non-blocking: one finished outcome, or False when none are waiting. Call
      until it returns False. }
    function Take(out AOutcome: TWorkOutcome): Boolean;
    { Clear the eventfd after a wakeup, so the next completion re-arms it. }
    procedure DrainWake;
    property Completed: Int64 read FCompleted;
    property Refused: Int64 read FRefused;
    property HighWater: Integer read FHighWater;
    { O_DIRECT on file reads: defeats the page cache so a measurement reflects
      the disk rather than memcpy. Set before the reactor runs. }
    property Direct: Boolean read FDirect write FDirect;
    { Set to give each offloaded work item its own service scope. Nil means the
      pool holds no container and work items resolve nothing. }
    property Container: TServiceContainer read FContainer write FContainer;
  end;

{ Derive a summary from a file: read it chunk by chunk (optionally with O_DIRECT
  so the read reaches the disk rather than the page cache), count lines and
  printable bytes, return the summary.

  EXPORTED so the inline and offloaded paths do IDENTICAL work. Before this, the
  inline route used a TFileStream that truncated at 14 KB while the offloaded
  route read the whole file — so an A/B between them compared two different
  workloads and proved nothing. }
function DeriveFromFile(const APath: string; const ADirect: Boolean;
  out AStatus: Word; out ANote: string): string;

implementation

{ Declared as a direct libc external because FPC binds only the syscall NUMBERS,
  not the function.

  THE EVENTFD IS PER POOL. A comment here used to claim one per process was the
  design and that the syscall had "no per-instance identity" - both are wrong:
  eventfd() returns a fresh descriptor on every call, and this unit has always
  stored it per instance (FWakeFd). Verified: two pools get distinct fds. }
function eventfd(initval: cuint; flags: cint): cint; cdecl; external 'c' name 'eventfd';

const
  EFD_NONBLOCK = $800;
  EFD_CLOEXEC = $80000;

{ Count newlines and printable bytes in one chunk. Split out so the read loop
  stays readable. }
procedure BlockScan(ABuf: PByte; ALen: PtrInt; var ALines, APrintable: Int64);
var
  I: PtrInt;
begin
  for I := 0 to ALen - 1 do
  begin
    if ABuf[I] = 10 then
      Inc(ALines);
    if (ABuf[I] >= 32) and (ABuf[I] < 127) then
      Inc(APrintable);
  end;
end;

{ Derive something from a file's bytes: read it, count lines and printable
  characters, return a short summary.

  The point is that it TOUCHES DISK, so it must actually reach the disk rather
  than the page cache. ADirect asks for O_DIRECT, which bypasses the cache
  entirely. Without it, a 10.8 MB file reads in 0.3 ms (~32 GB/s) because it is
  served from RAM — which measures memcpy, not the disk, and is why the earlier
  /file measurement showed no stall at all.

  O_DIRECT has requirements that are easy to get wrong and fail SILENTLY:
    - the buffer must be aligned (4096 here, the usual page size);
    - the read length must be a multiple of the alignment;
    - it is unsupported on tmpfs, and patchy on some filesystems.
  Verified working on this machine's btrfs. If the open or any read fails we fall
  back to a normal cached read and SAY SO in the response, so a silent fallback
  cannot masquerade as a disk measurement. }
function DeriveFromFile(const APath: string; const ADirect: Boolean;
  out AStatus: Word; out ANote: string): string;
const
  Align = 4096;
  ChunkBytes = 256 * 1024;   { past any readahead, so the read cannot be a no-op }
var
  Fd: cint;
  Raw, Buf: PByte;
  N: PtrInt;
  Total, Lines, Printable: Int64;
  OpenFlags: cint;
  UseDirect: Boolean;
begin
  ANote := '';
  Total := 0;
  Lines := 0;
  Printable := 0;

  if not FileExists(APath) then
  begin
    AStatus := 404;
    Exit('no file at ' + APath + #10);
  end;

  OpenFlags := O_RDONLY;
  UseDirect := False;
  if ADirect then
  begin
    OpenFlags := O_RDONLY or O_DIRECT;
    UseDirect := True;
  end;

  Fd := fpOpen(APath, OpenFlags);
  if Fd < 0 then
  begin
    if ADirect then
    begin
      { Fall back, and be explicit about it. A silent cached read would look
        like a disk measurement and be nothing of the kind. }
      ANote := '  note=O_DIRECT unsupported here (errno ' + IntToStr(fpgeterrno) +
        '), fell back to cached read'#10;
      UseDirect := False;
      Fd := fpOpen(APath, O_RDONLY);
      if Fd < 0 then
      begin
        AStatus := 404;
        Exit('cannot open ' + APath + ': errno ' + IntToStr(fpgeterrno) + #10);
      end;
    end
    else
    begin
      AStatus := 404;
      Exit('cannot open ' + APath + ': errno ' + IntToStr(fpgeterrno) + #10);
    end;
  end;

  { With O_DIRECT the buffer MUST be aligned and the length a multiple of the
    alignment. GetMem gives at most 16-byte alignment, so over-allocate and
    round up inside it. }
  GetMem(Raw, ChunkBytes + Align);
  try
    Buf := PByte((PtrUInt(Raw) + (Align - 1)) and not PtrUInt(Align - 1));
    while True do
    begin
      { ONE CALL. The if/else here had two identical arms - the alignment is what
        O_DIRECT needs and the buffer is aligned above either way. }
      N := fpRead(Fd, Buf^, ChunkBytes);
      if N < 0 then
      begin
        if UseDirect then
        begin
          ANote := '  note=O_DIRECT read failed (errno ' + IntToStr(fpgeterrno) +
            '), result is PARTIAL'#10;
          UseDirect := False;
        end;
        Break;
      end;
      if N = 0 then
        Break;
      { Scan the chunk. Counting bytes is the cheap deterministic "work" that
        makes this a real read rather than a stat(). }
      BlockScan(Buf, N, Lines, Printable);
      Inc(Total, N);
    end;
  finally
    FreeMem(Raw);
    fpClose(Fd);
  end;

  AStatus := 200;
  Result := 'derived from ' + APath + #10 +
    '  bytes=' + IntToStr(Total) + #10 +
    '  lines=' + IntToStr(Lines) + #10 +
    '  printable=' + IntToStr(Printable) + #10 +
    '  direct_io=' + BoolToStr(UseDirect, 'yes', 'no') + #10 +
    ANote;
end;

constructor TWorkItem.Create(AOwner: TWorkPool; ASlot: Integer;
  const APath: string; ABusyMs: Integer);
begin
  inherited Create;
  FOwner := AOwner;
  FSlot := ASlot;
  { The COPY. The caller's slice dies with the connection buffer. }
  FPath := APath;
  FBusyMs := ABusyMs;
  FJob := nil;
end;

constructor TWorkItem.CreateJob(AOwner: TWorkPool; ASlot: Integer;
  AJob: TWorkJob);
begin
  inherited Create;
  FOwner := AOwner;
  FSlot := ASlot;
  FPath := '';
  FBusyMs := 0;
  FJob := AJob;
end;

procedure TWorkItem.Run;
var
  Status: Word;
  Body: string;
  Note: string;
  Outcome: TWorkOutcome;
  Sc: TServiceScope;
begin
  { THE OFFLOAD SCOPE. One per work item, parented to GLOBAL by EnterScope - not
    to the request's. A worker thread cannot see request state, so sharing the
    request scope is impossible; giving the item its own is what keeps the pool
    ignorant of HTTP (board decision #21).

    Disposed in the finally below, after the work but before the outcome is
    published, so a service Shutdown runs while the result is still local. }
  Sc := nil;
  Status := 500;
  Body := '';
  Note := '';
  try
    try
      if FOwner.Container <> nil then
        Sc := FOwner.Container.EnterScope;

      { THE GENERIC PATH: a SQLite call, or anything synchronous that must not
        run on the reactor thread. The job reports its own status and body. }
      if FJob <> nil then
      begin
        try
          FJob.Run;
          Status := FJob.Status;
          Body := FJob.Body;
        except
          on E: Exception do
          begin
            Status := 500;
            Body := E.Message;
          end;
        end;
        { Consumed: the destructor must not free it a second time. }
        FJobConsumed := True;
        FJob.Free;
        FJob := nil;
      end
      else
      begin
        { The blocking part, running on a pool thread where blocking is legal. }
        if FBusyMs > 0 then
          Sleep(FBusyMs);

        if FPath = '' then
        begin
          { A pure delay: the stand-in for a slow dependency (database,
            upstream API). No file to derive from, so report the wait rather
            than 404-ing. }
          Status := 200;
          Body := 'slept ' + IntToStr(FBusyMs) + 'ms off-thread'#10;
        end
        else
          Body := DeriveFromFile(FPath, FOwner.Direct, Status, Note);
        Body := Body + Note;
      end;
    except
      { The file path has no inner guard: an exception here would leave the
        worker thread through WorkerStep and KILL IT. One dead worker out of a
        pool of four silently quarters the offload capacity. Answer the slot
        with the failure instead. }
      on E: Exception do
      begin
        Status := 500;
        Body := E.Message;
      end;
    end;
  finally
    if Sc <> nil then
    begin
      Sc.Dispose;
      Sc.Free;
    end;
  end;

  Outcome.Slot := FSlot;
  Outcome.Status := Status;
  Outcome.Body := Body;
  FOwner.PushOutcome(Outcome);
  { Unlink before freeing: after this the pool's Destroy must not touch us. }
  FOwner.Forget(Self);
  { Free ourselves: nobody else owns us. }
  Free;
end;

destructor TWorkItem.Destroy;
begin
  { An item the pool discarded at Destroy never ran its job, so the job is
    still ours to free. }
  if (FJob <> nil) and not FJobConsumed then
    FJob.Free;
  inherited;
end;

constructor TWorkPool.Create(AThreads: Integer);
begin
  inherited Create;
  if AThreads < 1 then
    AThreads := 1;
  FLock := TCriticalSection.Create;
  FItems := TList.Create;
  FDoneCount := 0;
  FPending := 0;
  FCompleted := 0;
  FRefused := 0;
  FHighWater := 0;
  FDirect := False;

  FWakeFd := eventfd(0, EFD_NONBLOCK or EFD_CLOEXEC);
  if FWakeFd < 0 then
    raise Exception.CreateFmt('eventfd failed: errno %d', [fpgeterrno]);

  { Async Core's pool, so the framework's own concurrency primitive is the one
    doing the work. }
  FExecutor := TExecutorScheduler.Create(AThreads);
end;

destructor TWorkPool.Destroy;
var
  I: Integer;
begin
  { Joining the workers first: after this nothing is running, so whatever is
    still in FItems was queued and never executed. }
  FExecutor.Free;
  if FItems <> nil then
  begin
    for I := 0 to FItems.Count - 1 do
      TWorkItem(FItems[I]).Free;
    FItems.Free;
  end;
  if FWakeFd >= 0 then
    fpClose(FWakeFd);
  FLock.Free;
  inherited;
end;

procedure TWorkPool.Remember(AItem: TWorkItem);
begin
  FLock.Acquire;
  try
    FItems.Add(AItem);
  finally
    FLock.Release;
  end;
end;

procedure TWorkPool.Forget(AItem: TWorkItem);
begin
  FLock.Acquire;
  try
    FItems.Remove(AItem);
  finally
    FLock.Release;
  end;
end;

function TWorkPool.WakeFd: Integer;
begin
  Result := FWakeFd;
end;

function TWorkPool.Submit(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
var
  Item: TWorkItem;
begin
  FLock.Acquire;
  try
    { Bounded by OUR counter, not the executor's: the executor exposes only
      HasPending, and the policy belongs here anyway. A slow disk must apply
      backpressure rather than grow the queue without limit. }
    if FPending >= MaxPendingWork then
    begin
      Inc(FRefused);
      Exit(False);
    end;
    Inc(FPending);
  finally
    FLock.Release;
  end;

  Item := TWorkItem.Create(Self, ASlot, APath, ABusyMs);
  { Remember BEFORE scheduling: a worker may finish it before Schedule returns. }
  Remember(Item);
  { TNotify is `procedure of object`, so the item's Run is the work. }
  FExecutor.Schedule(Item.Run, 0);
  Result := True;
end;

function TWorkPool.SubmitJob(ASlot: Integer; AJob: TWorkJob): Boolean;
var
  Item: TWorkItem;
begin
  FLock.Acquire;
  try
    if FPending >= MaxPendingWork then
    begin
      Inc(FRefused);
      Exit(False);
    end;
    Inc(FPending);
  finally
    FLock.Release;
  end;

  Item := TWorkItem.CreateJob(Self, ASlot, AJob);
  Remember(Item);
  FExecutor.Schedule(Item.Run, 0);
  Result := True;
end;

procedure TWorkPool.PushOutcome(const AOutcome: TWorkOutcome);
var
  V: Int64;
begin
  FLock.Acquire;
  try
    if FDoneCount >= Length(FDone) then
      SetLength(FDone, FDoneCount + 64);
    FDone[FDoneCount] := AOutcome;
    Inc(FDoneCount);
    if FDoneCount > FHighWater then
      FHighWater := FDoneCount;
    Inc(FCompleted);
    { RELEASE THE PENDING SLOT. Every job that was submitted arrives here
      exactly once - TWorkItem.Run publishes its outcome on BOTH paths (the
      generic job and the file derivation) and then frees itself. Without this
      the counter only ever grew: after MaxPendingWork submissions the pool
      refused EVERY job for the life of the process, for the queue, the cache's
      disk mode and the HTTP offload path at once. The bound is about work
      OUTSTANDING, not work done. }
    if FPending > 0 then
      Dec(FPending);
  finally
    FLock.Release;
  end;

  { Wake the reactor. eventfd needs exactly 8 bytes. A full pipe means a wakeup
    is already pending, which is fine - it is a level-triggered signal. }
  V := 1;
  if FWakeFd >= 0 then
    fpWrite(FWakeFd, V, SizeOf(V));
end;

function TWorkPool.Take(out AOutcome: TWorkOutcome): Boolean;
var
  I: Integer;
begin
  Result := False;
  FLock.Acquire;
  try
    if FDoneCount = 0 then
      Exit;
    AOutcome := FDone[0];
    { ASSIGN, NEVER Move. TWorkOutcome holds a managed string (Body), so a
      bitwise Move copies the POINTER without touching the reference count -
      the record that was shifted from the end still holds it, and the same
      buffer is then freed twice when the array is finalised. That was an
      intermittent access violation in the pool's destructor (fpc_ansistr_decr_ref
      <- fpc_finalize <- TWorkPool.Destroy). Assigning moves the reference
      properly, and clearing the vacated slot drops the one the array still
      owns. }
    for I := 0 to FDoneCount - 2 do
      FDone[I] := FDone[I + 1];
    FDone[FDoneCount - 1] := Default(TWorkOutcome);
    Dec(FDoneCount);
    Result := True;
  finally
    FLock.Release;
  end;
end;

procedure TWorkPool.DrainWake;
var
  V: Int64;
begin
  if FWakeFd < 0 then
    Exit;
  { Read the counter out. Non-blocking, so a spurious wake is a no-op. }
  fpRead(FWakeFd, V, SizeOf(V));
end;

end.
