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

  This is deliberately NOT a thread pool. Work that must BLOCK belongs to
  ServerWorkPool; this is for work that must land back on the loop. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  Wirthy.AsyncBase, Wirthy.AsyncScheduler;

type
  TAsyncBridge = class
  private
    FScheduler: TAsapScheduler;
    FPostLock: TCriticalSection;
    { Work handed in by OTHER threads. Only DrainOnce drains it, on the reactor. }
    FIncoming: TList;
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
    property Posted: Int64 read FPosted;
    property Drains: Int64 read FDrains;
  end;

implementation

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
  FDrains := 0;
  FPosted := 0;
end;

destructor TAsyncBridge.Destroy;
begin
  FIncoming.Free;
  FScheduler.Free;
  FPostLock.Free;
  inherited;
end;

function TAsyncBridge.Scheduler: IAsyncScheduler;
begin
  Result := FScheduler;
end;

procedure TAsyncBridge.Post(const AWork: TNotify);
begin
  FPostLock.Acquire;
  try
    { Box NOW, on the caller's thread, while its stack frame is still valid. }
    FIncoming.Add(TPostedWork.Create(AWork));
    Inc(FPosted);
  finally
    FPostLock.Release;
  end;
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
