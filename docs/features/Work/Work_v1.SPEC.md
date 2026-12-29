# Component Specification: Work v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** shipped — `src/work/Wirthy.WorkPool.pas` (index 4).
**Unit:** `src/work/Wirthy.WorkPool.pas`, `uses: async, container`.

## Purpose

An offload pool for work that **must block**, so the reactor never does. A file
read, a SQLite commit, anything synchronous that would stall the one thread
serving every connection. The pool is protocol-agnostic: a cache, a queue or an
HTTP server submits to it without reaching into `src/server`.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **The threads are Async Core's `TExecutorScheduler`** | The framework's own concurrency primitive does the work rather than a bespoke thread pool |
| 2 | **Completion is an eventfd the reactor already watches** | A worker never calls into reactor state; all reactor mutation stays on one thread. The libuv shape |
| 3 | **The queue is bounded and `Submit` REFUSES** at `MaxPendingWork = 4096` | An unbounded queue turns a slow disk into an OOM; the caller answers 503 instead |
| 4 | **The bound is on work OUTSTANDING, not work done** | `FPending` is decremented on completion. A counter that never decremented refused every job after 4,096 — the regression the test exists for |
| 5 | **Data, not views, across the thread boundary** | A request's slices point into a buffer the reactor reuses; `Submit` takes copies (the path as a string) |
| 6 | **A job is owned by the pool on `True` only** | On a refused `SubmitJob` the caller still owns the `TWorkJob` and frees it. `QueueHost` and `CacheHost` both honour this |
| 7 | **A raised exception answers the slot, never kills the worker** | Both the generic job path and the file path are guarded; the outcome is status 500 with the message |
| 8 | **Each item gets its own service scope** (when a container is set) | A worker thread cannot see request state, and nothing request-scoped may cross that boundary |
| 9 | **Destroy frees what never ran** | The executor holds only a method pointer, so an item it never ran is the pool's to free — with the `TWorkJob` it owns |
| 10 | **One `fpRead` call in the O_DIRECT loop** | The `if UseDirect` branches were byte-identical: alignment is what O_DIRECT needs, not a different call |

## Contracts

```pascal
unit Wirthy.WorkPool;

const
  MaxPendingWork = 4096;

type
  TWorkJob = class
  public
    procedure Run; virtual; abstract;
    property Status: Word read FStatus write FStatus;
    property Body: string read FBody write FBody;
  end;

  TWorkOutcome = record
    Slot: Integer;
    Status: Word;
    Body: string;
  end;

  TWorkPool = class
  public
    constructor Create(AThreads: Integer);
    destructor Destroy; override;
    function WakeFd: Integer;
    function Submit(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function SubmitJob(ASlot: Integer; AJob: TWorkJob): Boolean;
    function Take(out AOutcome: TWorkOutcome): Boolean;
    procedure DrainWake;
    property Completed: Int64 read FCompleted;
    property Refused: Int64 read FRefused;
    property HighWater: Integer read FHighWater;
    property Direct: Boolean read FDirect write FDirect;
    property Container: TServiceContainer read FContainer write FContainer;
  end;

{ One exported derivation, so the inline and offloaded paths do identical work. }
function DeriveFromFile(const APath: string; const ADirect: Boolean;
  out AStatus: Word; out ANote: string): string;
```

## Architecture

- **Owns:** the queue bound, the outcome table, the item lifetime, the wakeup.
- **Needs:** `async` (`TExecutorScheduler`, `TBoundedQueue`) and `container`
  (the optional offload scope). It must never use `src/http` or `src/server`.
- **Data flow:** `Submit` / `SubmitJob` (under `FLock`: bound check, `FPending`
  increment, `Remember` the item) → `Schedule` on the executor → a worker runs
  `TWorkItem.Run` → `PushOutcome` (under `FLock`: append to `FDone`, `FPending`
  decrement) → `Forget` → `Free` → eventfd write → the reactor's `DrainWake`
  then `Take` until empty.

## Error Handling

- A refused submit returns `False` and increments `Refused`; the caller owns the
  job and decides (503, or answer-nothing).
- An exception inside `TWorkJob.Run` or `DeriveFromFile` is caught in
  `TWorkItem.Run`; the outcome carries status 500 and the message. The worker
  thread survives.
- `TWorkPool.Create` raises if `eventfd` fails.
- A `TWorkItem` discarded by `Destroy` frees its unrun `TWorkJob`.

## Testing Requirements

Colocated `src/work/Wirthy.WorkPool.Test.pas`, registered in
`tests/WirthyTests.pas`.

- [x] `APoolAcceptsWorkPastThePendingBoundOnceJobsComplete` — the pending
      counter is released on completion.
- [x] `QueuedWorkIsFreedWhenThePoolIsDestroyed` — heaptrc sees the leak if a
      queued item is not freed.
- [x] `ARaisingJobIsAnsweredAndTheWorkerSurvives` — status 500, and the same
      worker still runs real work afterwards.

## Success Criteria

- [x] `make check` green, leak gate included.
- [x] A blocking call costs the reactor nothing (the 473× collapse removed).

## Future Considerations

- In-flight cancellation (a job already running cannot be stopped).

**Corrected 2026-12-29.** This section used to claim the unit kept one `eventfd`
per process (`GEventfdReady`) — a "single-pool ceiling". That was wrong on both
counts: `eventfd()` returns a fresh descriptor per call and the unit has always
stored it per instance (`FWakeFd`). Verified: two pools get distinct fds (3 and
4). The dead global is gone; `WakeFd` is per pool, as it should be.
