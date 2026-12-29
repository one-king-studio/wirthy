# Feature: Work (the offload pool)

**Status:** shipped — `src/work/Wirthy.WorkPool.pas` (index 4,
`uses: async, container`). Written retrospectively from the unit and its test.
**See:** [Work_v1.SPEC.md](Work_v1.SPEC.md) — the design.

## Overview

The pool that moves work which **must block** off the reactor: file reads, a
SQLite commit, anything that would otherwise stall the one thread serving every
connection. It is protocol-agnostic — a cache, a queue or an HTTP server can all
submit to it without reaching into `src/server`.

## Problem Statement

Measured, in the unit's own header: a handler that calls `Sleep(50)` or does a
blocking file read drops the server from 120,252 rps to **254** — a 473× collapse.
Files cannot be made non-blocking on Linux at all (`epoll_ctl` on a regular file
returns `EPERM`), so the only honest answer is to move that work somewhere else
and hand the result back.

## Goals

- A small thread pool (Async Core's `TExecutorScheduler`) plus an **eventfd**
  the reactor already watches — the shape libuv uses for fs and dns.
- A **bounded** queue that refuses rather than growing without limit.
- Data, not views, across the thread boundary: a request's slices point into a
  buffer the reactor reuses, so `Submit` takes copies.
- Accounting an operator can see: completed, refused, high-water.

## Non-Goals

- A general job scheduler, priorities, or persistence — that is `src/queue`.
- Cancellation of an in-flight job.

## Acceptance Criteria

### Functional

- [ ] `TWorkPool.Create(AThreads)`; the executor is `TExecutorScheduler`.
- [ ] `Submit(Slot, Path, ...)` and `SubmitJob(Slot, AJob)` accept work; both
      **refuse** at `MaxPendingWork` (4096).
- [ ] `WakeFd` is an eventfd the reactor watches; `DrainWake` clears it.
- [ ] `Take(out AOutcome)` returns a finished job to the reactor thread.
- [ ] `Completed`, `Refused`, `HighWater` are readable.
- [ ] `FPending` is decremented on completion — the pool accepts work past the
      pending bound once jobs finish (the regression the test exists for: it was
      never decremented, so after 4,096 submissions the pool refused **every**
      job for the life of the process, for the queue, the cache's disk mode and
      the HTTP offload path at once).

### Non-Functional

- [ ] The reactor thread never runs a job; a worker never calls into reactor
      state directly (the eventfd is the only signal).
- [ ] No thread or descriptor leaks; `make test-leak` clean.
- [ ] Linux and macOS.

## Success Metrics

- A blocking call on the pool costs the reactor nothing: the measured 473×
  collapse does not occur on an offloaded route.
- The pool is the seam everything offloads through — verified by its consumers.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- `src/work` is index 4; it may use `async` and `container` and nothing higher.
  That is what lets a database or a queue driver reach it without `src/http`.

## Dependencies

### Internal

| Depends on | Why |
| --- | --- |
| `src/async` | `TExecutorScheduler` — the threads; `TBoundedQueue` |

## Further reading

- `src/work/Wirthy.WorkPool.pas` — the header holds the measurement and the
  design rationale.
- `docs/research/blocking-io.md` — the 473× measurement.
- Consumers: `src/cache/Wirthy.CacheHost.pas` and `CacheDiskJob.pas`,
  `src/queue/Wirthy.QueueHost.pas`, `src/server/Wirthy.ServerHttpReactor.pas`.
