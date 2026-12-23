unit Wirthy.NetAsyncBridge;
{ The keystone the design kept arriving at: a scheduler the REACTOR drives.

  Without this, Async Core continuations run on whichever thread settled the
  future. Verified: TQueueScheduler.Schedule immediately calls Drain, so a worker
  that resolves a future runs the continuation ON THE WORKER - mutating reactor
  state off-thread, which is the one thing the whole design forbids.

  THE HARD PART IS THE CROSS-THREAD HAND-OFF, not the scheduler. A worker must be
  able to post from any thread, but the underlying scheduler's job list is a
  single-threaded structure: RunPending reads FJobs.Count and indexes FJobs[FHead]
  while it runs. A worker calling Schedule underneath that is a reallocation
  during iteration - list corruption, not a lost wakeup.

  So workers NEVER touch the scheduler. Post appends to this bridge's own queue
  under a lock; DrainOnce swaps that queue out under the same lock and then feeds
  the scheduler from the reactor thread only. The lock is never held while work
  runs, so a continuation that posts again cannot deadlock.

  RULES:

    1. DrainOnce is called ONCE per reactor loop turn, after readiness dispatch.
       Everything posted before that point runs on the reactor thread, in order.
    2. Post is safe from ANY thread.
    3. DrainOnce never re-enters itself; a continuation that posts another
       continuation has it run in the SAME drain (the asap head-index rule), so a
       chain resolves to quiescence in one turn rather than one turn per step.

  POST WAKES THE LOOP. Queueing alone is not enough: the reactor blocks in the
  multiplexer for up to 100 ms when nothing is ready, so a continuation posted
  from a worker would be seen only on the NEXT turn - measured as a 100.49 ms
  response on a route whose producer takes ~1 ms. So Post also writes to an
  eventfd the reactor watches (WakeFd), which makes the wait return at once.
  The same mechanism TWorkPool uses for its completions.

  This is deliberately NOT a thread pool. Work that must BLOCK belongs to
  WorkPool; this is for work that must land back on the loop. }

{$mode delphi}{$H+}

interface

uses
  {$ifdef unix}BaseUnix,{$endif} SysUtils, Classes, SyncObjs,
  Wirthy.AsyncBase, Wirthy.AsyncScheduler;

type
  TAsyncBridge = class
  private
    FScheduler: TAsapScheduler;
    FPostLock: TCriticalSection;
    { Work handed in by OTHER threads. Only DrainOnce drains it, on the reactor. }
    FIncoming: TList;
    { THE WAKEUP: an eventfd the reactor registers as an external, so a Post
      from a worker breaks the multiplexer's wait instead of waiting out its
      100 ms timeout. -1 when the platform refused one (Post still works, one
      turn slower). }
    FWakeFd: Integer;
    FDrains: Int64;
    FPosted: Int64;
  public
    constructor Create;
    destructor Destroy; override;
    { The scheduler to hand to futures/observables that must land here. }
    function Scheduler: IAsyncScheduler;
    { Post work from ANY thread. It runs on the next DrainOnce, on the reactor. }
    procedure Post(const AWork: TNotify);
    { Run every pending continuation. Call ONCE per reactor loop turn. }
    procedure DrainOnce;
    { The descriptor the reactor watches. -1 when there is none. }
    function WakeFd: Integer;
    { Clear the wakeup after the loop has seen it. }
    procedure DrainWake;
    property Posted: Int64 read FPosted;
    property Drains: Int64 read FDrains;
  end;

implementation

const
  { eventfd flags, as the work pool uses them. }
  EFD_NONBLOCK = $800;
  EFD_CLOEXEC = $80000;

{$ifdef unix}
function eventfd(initval: cuint; flags: cint): cint; cdecl; external 'c' name 'eventfd';
{$endif}

{ A posted closure, boxed so it can outlive the posting call. TNotify is a
  method reference; its `Self` data is a thread's stack frame when the caller
  returns, so it MUST be copied into a stable record rather than pointed at. }
type
  TPostedWork = class
  private
    FCode: Pointer;
    FData: Pointer;
    FRan: Boolean;
  public
    constructor Create(const AWork: TNotify);
    { Invoked by the scheduler on the reactor thread. Frees itself afterwards. }
    procedure Run;
    property Ran: Boolean read FRan;
  end;

constructor TPostedWork.Create(const AWork: TNotify);
var
  M: TMethod;
begin
  inherited Create;
  { Copy the method reference NOW, while the caller's frame is still alive. }
  M := TMethod(AWork);
  FCode := M.Code;
  FData := M.Data;
  FRan := False;
end;

procedure TPostedWork.Run;
var
  M: TMethod;
  W: TNotify;
begin
  FRan := True;
  M.Code := FCode;
  M.Data := FData;
  W := TNotify(M);
  try
    W();
  finally
    { Nobody else owns us. If the job were cancelled before running we would
      leak, so Post is deliberately not cancellable: a posted continuation is
      expected to run. }
    Free;
  end;
end;

constructor TAsyncBridge.Create;
begin
  inherited Create;
  FScheduler := TAsapScheduler.Create;
  FPostLock := TCriticalSection.Create;
  FIncoming := TList.Create;
  FWakeFd := -1;
  {$ifdef unix}
  FWakeFd := eventfd(0, EFD_NONBLOCK or EFD_CLOEXEC);
  {$endif}
  FDrains := 0;
  FPosted := 0;
end;

destructor TAsyncBridge.Destroy;
begin
  FIncoming.Free;
  FScheduler.Free;
  FPostLock.Free;
  if FWakeFd >= 0 then
    fpClose(FWakeFd);
  inherited;
end;

function TAsyncBridge.Scheduler: IAsyncScheduler;
begin
  Result := FScheduler;
end;

function TAsyncBridge.WakeFd: Integer;
begin
  Result := FWakeFd;
end;

procedure TAsyncBridge.DrainWake;
var
  V: Int64;
begin
  if FWakeFd < 0 then
    Exit;
  { Read the counter out, non-blocking. A spurious wake is a no-op. }
  fpRead(FWakeFd, V, SizeOf(V));
end;

procedure TAsyncBridge.Post(const AWork: TNotify);
var
  V: Int64;
begin
  FPostLock.Acquire;
  try
    { Box NOW, on the caller's thread, while its stack frame is still valid. }
    FIncoming.Add(TPostedWork.Create(AWork));
    Inc(FPosted);
  finally
    FPostLock.Release;
  end;
  { WAKE THE LOOP. Without this the reactor is still blocked in the multiplexer
    for up to 100 ms with nothing to do, and a continuation posted from a worker
    is seen only on the NEXT turn - measured as a 100.49 ms response on a route
    whose producer takes ~1 ms. eventfd needs exactly 8 bytes. }
  V := 1;
  if FWakeFd >= 0 then
    fpWrite(FWakeFd, V, SizeOf(V));
end;

procedure TAsyncBridge.DrainOnce;
var
  I, Passes: Integer;
  Batch: TList;
begin
  { Drain to QUIESCENCE, not once. A continuation that posts another continuation
    appends to FIncoming, so a single transfer leaves the second stage waiting for
    the next loop turn - the very thing the doc comment claimed it did not do. The
    test caught it: the inner job never ran (sum 11 instead of 31).

    Each pass: swap the queue out under the lock, feed the scheduler from the
    reactor thread, drain. Repeat while the queue is non-empty. The lock is never
    held while work runs, so a continuation that posts takes an uncontended lock.

    BOUNDED. A continuation that posts itself unconditionally would otherwise spin
    this loop forever inside one reactor turn, starving every other connection.
    The ceiling turns that into a diagnosable error rather than a hang - the same
    reasoning as the scheduler's self-rescheduling-timer guard. }
  Batch := TList.Create;
  try
    Passes := 0;
    while True do
    begin
      FPostLock.Acquire;
      try
        if FIncoming.Count = 0 then
          Break;
        { Swap: move the batch out and clear the queue, so the lock is released
          immediately and posts made during the drain land in a fresh batch. }
        for I := 0 to FIncoming.Count - 1 do
          Batch.Add(FIncoming[I]);
        FIncoming.Clear;
      finally
        FPostLock.Release;
      end;

      for I := 0 to Batch.Count - 1 do
        FScheduler.Schedule(TPostedWork(Batch[I]).Run, 0);
      Batch.Clear;

      { Runs this batch plus anything the asap scheduler chained internally.
        Nothing in the scheduler was touched from another thread, so RunPending's
        iteration of its job list cannot race a reallocation. }
      FScheduler.Drain;

      Inc(Passes);
      if Passes > 64 then
        raise Exception.CreateFmt(
          'TAsyncBridge.DrainOnce: still posting after %d passes - a ' +
          'continuation is re-posting itself unconditionally', [Passes]);
    end;
  finally
    Batch.Free;
  end;

  Inc(FDrains);
end;

end.
