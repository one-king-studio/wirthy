# Component Specification: Queue v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** built — `Queue_v1.DONE.md`. `src/queue` (index 10, above `cache`).

## Purpose

A durable work queue on the reactor: producers enqueue jobs, consumers take
them, each job is handled once at a time, and nothing is lost if a consumer
dies mid-job.

## Settled decisions

| # | Decision | Value |
| --- | --- | --- |
| 1 | Deliverable shape | A **work queue**: one consumer per job. Fan-out is `src/events`. |
| 2 | Delivery | **At-least-once.** Exactly-once is out of scope; handlers are idempotent. |
| 3 | Visibility | A popped job is **leased** for `VisibilityMs`; unacked, it returns to the queue. |
| 4 | Durability | A job is **written before the producer is acked**. SQLite + WAL, as the cache's disk mode. |
| 5 | Blocking pop | **A reactor park** — `paPark` + `IResumableProtocol`; no polling, no thread per consumer. |
| 6 | Delayed retry | A due time on the job; a retry becomes visible when it is due. |
| 7 | Dead-letter | After `MaxAttempts`, the job goes to a dead-letter queue and is never retried. |
| 8 | Concurrency | One writer, many readers, from **WAL**; jobs are single-owner like cache keys (sharded by job id). |
| 9 | Ordering | FIFO per queue. No global ordering across queues. |
| 10 | Bound | `MaxPending` refuses (`-QUEUE FULL`) rather than growing without limit. |
| 11 | Durability tier | `PRAGMA synchronous=NORMAL` (WAL). Measured: `FULL` = 2,446 µs a commit on this disk, `NORMAL` = 141 µs — so `NORMAL` is what lets an operation run synchronously on the reactor thread. Safe from corruption and survives a process crash; a **power loss can roll back the most recent commits**. |
| 12 | Dispatch | Every op except a *waiting* `BPOP` is synchronous on the reactor thread; `BPOP` tries one inline pop and parks only when the queue is empty. One operation ≈ 140 µs on a real disk. |

## The mechanisms a queue needs (and where each comes from)

| Mechanism | How |
| --- | --- |
| Enqueue / dequeue | atomic ops on a queue's head/tail; one row per job in SQLite, one entry in the RAM head |
| Blocking pop | **park the connection** (`paPark`) and resume on enqueue (a `ready` watcher) or timeout |
| Ack / visibility timeout | lease the job on pop; a reaper returns expired leases to ready |
| Durability | write-ahead: SQLite WAL, acked only after the commit |
| Delayed retry | a `due_at` column; the reaper promotes due jobs to ready |
| Dead-letter | `attempts` counter; at `MaxAttempts` set `state = dlq` |
| Fan-out vs work queue | this is the work queue; `src/events` is the fan-out bus |

## Contracts

```pascal
unit Wirthy.Queue;

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Serializable;

const
  QueueDefaultMaxPending   = 100000;
  QueueDefaultVisibilityMs = 30000;
  QueueDefaultMaxAttempts  = 3;

type
  TQueueState = (qsReady, qsLeased, qsDelayed, qsAcked, qsDead);

  { A job as the producer writes it and the consumer reads it. Payload is bytes;
    headers/metadata are a TSerializable map for kind, attempt count, trace ids. }
  TQueueJob = record
    Id: Int64;
    Queue: string;
    Payload: TSlice;
    Headers: TSerializable;
    DueAtMs: Int64;      { 0 = now }
    Attempts: Integer;
  end;

  TQueueResult = (qrOk, qrEmpty, qrFull, qrTimeout, qrLeaseExpired, qrDead);

  { ONE QUEUE, ONE STORE. Threading: the reactor thread owns the RAM head; the
    SQLite writer is behind one critical section (one writer at a time). }
  TQueueStore = class
  public
    function Push(const AJob: TQueueJob): TQueueResult;
    { Non-blocking pop: lease the next ready job, or qrEmpty. }
    function Pop(const AQueue: string; AVisibilityMs: Integer;
      out AJob: TQueueJob): TQueueResult;
    function Ack(AJobId: Int64): TQueueResult;
    function Nack(AJobId: Int64; ARetryAtMs: Int64): TQueueResult;
    { The reaper: promote due retries, return expired leases, dead-letter. }
    function Reap(ANowMs: Int64): Integer;
    property Count: Integer read FCount;
  end;
```

## The blocking pop

This is the part the cache does **not** have, and it is why a queue is not "a
few more cache commands":

- `Pop` finds nothing → the protocol returns `paPark`. The core already parks a
  connection on something the loop owns (offload work, an outbound call) and
  calls `IResumableProtocol.OnResume` when it completes.
- a `ready` signal (the queue's own wake fd, an eventfd) resumes parked
  connections when a job arrives; a per-connection deadline handles the timeout.
- the cache's `TCacheProtocol` is deliberately stateless with no
  `IResumableProtocol` — the queue's driver is, by nature, stateful between
  pop and ack.

**BUILT (2026-12-22): the waiter registry — a parked pop holds NO thread.**
The first implementation was a waiting job that polled the store once per
millisecond, which spent one work-pool thread per blocked consumer. The pool is
FIFO with four threads, so four blocked consumers occupied all of them: a
`PUSH` queued behind them and could not run, so the waiters could not see a job
either — the queue wedged for up to `timeout_ms`. The built mechanism:

- `BPOP` is submitted as an ordinary **one-shot** pop. If it finds nothing,
  `TQueueHost.Drain` puts the slot in a **waiter registry** (slot, queue,
  absolute deadline, visibility) and submits nothing further. The slot stays
  parked; no pool thread is held and nothing polls.
- A `PUSH` that lands wakes the **first waiter for its queue** — in `Drain`, on
  the reactor thread, where the push's own outcome is already in hand. No
  separate wake fd and no cross-thread race. The woken waiter gets a fresh pop
  job with its **original** deadline restored, so a job taken by another
  consumer first means waiting for the remainder, not a fresh timeout.
- `ExpireWaiters` runs once per turn (the worker's `OnTurn`) and answers
  `QueueOpEmpty` to any waiter whose deadline has passed — the timeout half,
  the same contract as the cache's TTL sweep.
- `ForgetSlot` on the core's `OnClose`: a waiter whose connection closed is
  dropped, or the slot is recycled and resumed for a connection that never
  asked.

Concurrency is limited only by the connection table, the wakeup is immediate
rather than up to a quantum, and the store's writer lock is free for producers
while consumers wait.

## Storage

The same shape as the cache's disk mode (`Cache_v1.SPEC.md` § *Scaling and
storage*): a **vendored SQLite** amalgamation, static archive, direct binding
([hildi](https://github.com/one-king-studio/hildi) — `HildiSQLITE` is the reference), `PRAGMA journal_mode=WAL`, a schema
under `PRAGMA user_version`. One illustrative schema:

```sql
CREATE TABLE jobs (
  id        INTEGER PRIMARY KEY,
  queue     TEXT NOT NULL,
  payload   BLOB NOT NULL,
  headers   TEXT,
  state     TEXT NOT NULL,      -- ready | leased | delayed | acked | dead
  due_at    INTEGER NOT NULL DEFAULT 0,
  leased_at INTEGER NOT NULL DEFAULT 0,
  attempts  INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX jobs_ready ON jobs(queue, state, due_at);
```

WAL gives one writer and many concurrent readers, which is the "1 write worker,
N readers" shape from the engine.

## Prior art (Ponytail, rung by rung)

- **Rung 1 — build it at all?** Yes: `ROADMAP.md` lists `Queues` as one of the
  four core libraries; `Events` explicitly defers durable delivery to it.
- **Rung 2 — reuse:** the reactor (`paPark`/`IResumableProtocol`), the cache's
  store shape and byte accounting, the cache's SQLite/WAL disk work, the
  sharded owner model for single-owner jobs, the event bus's frame encoding
  (not the bus itself).
- **Rung 3 — RTL/FCL:** none of this is in the RTL.
- **Rung 4/5/6 — platform/deps/one-liner:** SQLite is the one dependency, and
  it is vendored as the cache's disk mode does.

## Testing requirements

- Unit tests of the store (no socket): push/pop, the lease expires and returns
  the job, ack removes it, nack with a due time delays it, attempts reaching
  `MaxAttempts` dead-letters it, FIFO order per queue.
- Byte-level tests of the driver: the command surface, partial frames, errors.
- One socket-level test: enqueue and pop over TCP; the blocking pop parks and
  resumes when a second client enqueues.
- A durability test: close and reopen the store; unacked jobs survive; acked
  jobs do not come back.
- An isolation gate: compile with `$(call wirthy-fu,queue)` only — no http.

## Out of scope for v1

- Exactly-once delivery; cross-host replication; priority queues; cron.
