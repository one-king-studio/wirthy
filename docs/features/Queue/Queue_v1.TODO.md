# Implementation Plan: Queue v1

**Related Specification:** `Queue_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

**Status:** BUILT — phases 0-3 complete. `Wirthy.QueueStore`, `Wirthy.QueueSeam`, `Wirthy.QueueDriver`, `Wirthy.QueueHost`, `Wirthy.QueueWorker`, `TestQueueServer`, `examples/queue_standalone.pas` + the `queue-isolation` gate. 24 queue tests in the suite.

## Overview

Three units in dependency order, each testable before the next: the store (a
SQLite-backed job log, no socket), the driver (bytes over the seam, with the
park-based blocking pop), then the worker (the reactor deployment).

**Prerequisite:** the cache's **disk mode** (`Cache_v1.SPEC.md` § *Scaling and
storage*): the vendored SQLite amalgamation, the direct `sqlite3` binding and
`PRAGMA journal_mode=WAL`. The queue reuses all three — build them once, in the
cache, before this.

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

## Not this feature's to edit

- `docs/features/FEATURES.md` — the `Queue` row is the owner's.
