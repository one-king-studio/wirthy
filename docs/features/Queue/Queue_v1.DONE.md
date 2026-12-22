# Implementation Plan: Queue v1

**Related Specification:** `Queue_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Five units in dependency order, each testable before the next: the store (a
SQLite-backed job log, no socket), the seam (no SQLite import, so the driver
does not link it), the driver (bytes over the seam, with the park-based
blocking pop), the host (the park half — a work pool, a waiter registry), then
the worker (the reactor deployment).

**Prerequisites, both built before this feature started:** the cache's **disk
mode** (the vendored SQLite amalgamation, the direct `sqlite3` binding,
`PRAGMA journal_mode=WAL`) and `paPark`/`IResumableProtocol` in `src/net`.

**Not this feature's to edit:** `docs/features/FEATURES.md` — the `Queue` row.
Written, not claimed: see *The index row* below.

## What was built

| Unit | What it is |
| --- | --- |
| `Wirthy.QueueStore` | the `jobs` table and the delivery state machine — ready/leased/delayed/dead, `Push`/`Pop`/`Ack`/`Nack`/`Reap`, an injected clock |
| `Wirthy.QueueSeam` | the op enum, the status codes and `IQueueHost` — no SQLite, so the driver's unit does not link it |
| `Wirthy.QueueDriver` | RESP over the seam: `PUSH`/`POP`/`BPOP`/`ACK`/`NACK`/`QLEN`/`QUIT`/`INFO`, every operation parking |
| `Wirthy.QueueHost` | the park half: a `TWorkPool`, a **waiter registry** (a parked pop holds no thread), the reaper offloaded, the recycled-slot guard |
| `Wirthy.QueueWorker` | the deployment: reactor + store + host + listener; the reaper and the waiter sweep are `OnTurn` hooks |

37 tests in the suite: **12 store** (`Wirthy.QueueStore.Test`), **9 driver**
(`Wirthy.QueueDriver.Test`, over a stub host), **4 socket-level**
(`tests/TestQueueServer.pas` — including the six-waiters-on-a-four-thread-pool
test) and **12 host** (`Wirthy.QueueHost.Test` — the waiter registry's expiry,
wake, FIFO and forget, `SubmitReap`, and the recycled-slot guard). `make check`
green, including the `queue-isolation` gate (`examples/queue_standalone.pas`
compiled with `$(call wirthy-fu,queue)` only — no http, no server).

## Implementation Tasks

### Phase 0: Prerequisites

- [x] **Build the disk tier once** (cache's SQLite work): vendored
      amalgamation + static archive + direct binding, `PRAGMA journal_mode=WAL`
- [x] **Confirm `paPark`/`IResumableProtocol`** is usable from a non-HTTP
      protocol (the cache's worker already runs on the core; the queue's driver
      will be the first to park)

### Phase 1: The store — `Wirthy.QueueStore`, no socket

- [x] **Test**: `PushThenPopReturnsTheJob`
- [x] **Test**: `PopOnAnEmptyQueueIsEmpty`
- [x] **Test**: `FifoOrderWithinAQueue`
- [x] **Test**: `AnUnackedJobReturnsAfterItsLeaseExpires` — the visibility
      timeout
- [x] **Test**: `AckRemovesTheJob`
- [x] **Test**: `NackWithADueTimeDelaysTheJob`
- [x] **Test**: `MaxAttemptsDeadLettersTheJob`
- [x] **Test**: `ReopenKeepsUnackedJobsAndForgetsAckedOnes` — durability
- [x] **Test**: `MaxPendingRefusesRatherThanGrowing`
- [x] **Implement**: the schema (`jobs` table + the ready index), the store

### Phase 2: The driver — `Wirthy.QueueDriver`, bytes in and out

- [x] **Test**: `PushAndPopRoundTrip`
- [x] **Test**: `ABlockingPopParksAndResumesOnEnqueue` — the park seam
- [x] **Test**: `ABlockingPopTimesOut`
- [x] **Implement**: the command surface and the park/resume path

### Phase 3: The worker and the gate

- [x] **Test**: one socket-level test — enqueue from one client, pop from another (tests/TestQueueServer.pas: PUSH/POP over TCP, a blocking pop resumed by another client, and an unacked job redelivered after its lease expires)
- [x] **Create** `examples/queue_standalone.pas` and an isolation gate (`queue-isolation` in `check:`, SQLITE_LDFLAGS needed since the queue links SQLite)
      (`$(call wirthy-fu,queue)` only — no http)

## Dependencies & Ordering

- The cache's disk mode (SQLite/WAL/binding) **before** Phase 1.
- `paPark`/`IResumableProtocol` (already in `src/net`) **before** Phase 2.

## What was NOT done, deliberately

- **No `TQueueClusterSupervisor`.** The store is one SQLite file, so a
  multi-worker deployment would need every worker on the *same* file. WAL allows
  it (one writer, many readers) and the writer critical section is per-process,
  so v1's answer is **one worker per database**. A cluster supervisor is the
  upgrade path, not an omission.
- **Exactly-once delivery** — out of scope in the SPEC; at-least-once is the
  contract and handlers are idempotent.
- **Priority lanes** — considered and rejected: with N waiters all *inside* a
  `BPOP`, a priority lane has nothing to select from. The waiter registry
  removed the need for one.
- **No `src/queue` command-line application.** The queue is a library;
  `examples/queue_standalone.pas` is the smallest program that exercises it.

## The index row

`docs/features/FEATURES.md`'s `Queue` row was written **by this feature**, not
the owner: it said `specced — no code yet`, which stopped being true. Recorded
here rather than left stale.

## Defects found after v1 was declared built

1. **The waiter registry replaced the polling pop.** A parked `BPOP` used to
   hold one work-pool thread for the whole wait and poll once per millisecond.
   The pool is FIFO with four threads, so four blocked consumers wedged the
   queue — a `PUSH` queued behind them and never ran. A parked pop now holds
   **no thread**: the slot is registered and a `PUSH` wakes it.
2. **`TWorkPool.FPending` was never decremented** (`src/work`). After 4,096
   lifetime submissions the pool refused everything, for the queue, the cache's
   SQLite tier and the HTTP offload path at once. Found while reviewing the
   ceiling; fixed with its own regression test.
3. **The reaper ran SQLite on the reactor thread.** `OnTurn` called
   `FStore.Reap` inline; now `SubmitReap` submits a `qoReap` job to the pool.
4. **A recycled slot could be resumed.** A connection closing while its work was
   in flight could have its slot handed to a new connection, which would then be
   answered. `ResumeIfParked` checks the core's slot state first — the same
   guard, applied in the same sitting, to `TCacheHost`.
