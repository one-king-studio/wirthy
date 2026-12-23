# Feature: Cache Fill (a stampede gate on the cache)

**Status:** planned — `FEATURE.md`, `CacheFill_v1.SPEC.md` and `CacheFill_v1.TODO.md` only. No code.

## Overview

A **cache-fill gate** for `TCacheStore`: when a cacheable key is missing and the
value costs real time to produce, exactly ONE caller produces it and every other
caller for that key waits and is answered from the same fill. One miss, one
expensive call; N concurrent misses are coalesced instead of stampeding.

It is a **library primitive** in `src/cache`, not a helper an application writes
for itself. Applications currently reimplement this per endpoint (a map of
futures, a mutex, a condition variable) and get the edge cases wrong — a leader
that dies mid-fill hangs its waiters, a waiter whose client disconnected answers
a recycled connection, a key that has no fill in flight still blocks.

## Problem Statement

A cache is at its most expensive the moment it is empty. The standard failure —
**cache stampede**, also called dogpiling or the thundering herd — is:

1. a hot key expires (or the cache is flushed, or a process restarts), and
2. the next request misses, and starts producing the value, and
3. every request that arrives while that production is in flight ALSO misses,
   and ALSO starts producing it.

So the busiest key pays N × the cost of the producer, all at once, for one
value that only needed producing once. For a 24 ms database query that is 24 ms
of *correct* latency multiplied into N counts of pressure on the database that
is already the bottleneck. This is the mechanism by which a cache that worked
takes a database down when it restarts.

`src/cache` today cannot express the answer. `TCacheStore` is pure data — `Get`,
`SetValue`, `Del`, `IncrBy`, `Sweep`, `Trim` — with no notion of a loader, so a
miss is only ever `False`. The RESP surface is 20 commands and none is a fill.
Nothing in the tree detects or coalesces a miss: a grep for
stampede / single-flight / coalesce / dogpile / in-flight across `src/cache`,
`docs/features/Cache` and `docs/design` finds nothing.

**Rung 1 of the Ponytail ladder, asked honestly:** does this need to exist in the
library? Yes. It is not a feature someone wants on a roadmap; it is the
behaviour a cache is *expected* to have once a miss can be expensive. An
application that reaches for a cache to protect a back end needs this on the
same day — and, done per endpoint, it is the application-level implementation the
operator says they normally write. The point of this feature is that they should
not have to.

**Rungs 2–6:** the store exists; the reactor's park/resume seam exists; the
queue's waiter registry (`Wirthy.QueueHost`: `FWaiters`, `WakeWaiterFor`,
`AnswerWaiter`, `ExpireWaiters`) is the same shape, already proven. What is
genuinely new is only: a per-key registry of waiters, a leader role, and the
wake/fail/expire transitions. That is the gap this feature designs.

## Goals

- **One fill per key.** While a fill of key K is in flight, a second caller for
  K is a WAITER, not a second producer.
- **Waiters are answered with the filled value**, or with the leader's failure —
  never left to guess and never hung.
- **The gate is library-level.** An application calls one primitive; it does not
  write a lock, a condition or a future map.
- **No lock and no thread.** The gate is reactor-thread-only, like the store.
  Waiting is a *parked connection*, not a blocked thread — the queue's rule.
- **A dead leader cannot hang anyone.** A fill that never completes expires; its
  waiters are answered honestly.
- **Per-process, stated as such.** One worker per key means a gate is
  per-worker; N workers can fill one key N times. That is the existing sharding
  model, not a new limitation.

## User Stories

- As an application developer, I want a cache read that misses once and fills
  once under load, so that a cold or expired key does not send N simultaneous
  requests to my database.
- As an application developer, I want to pass my producer as a job to run
  off-thread, so that I do not have to build a waiter registry, a mutex and a
  timeout myself.
- As an operator, I want a fill that never completes to release its waiters, so
  that a bug or a hung database shows up as a slow response and not as a
  connection table full of silent sockets.
- As an operator, I want to see the gate's counters (fills started, joined,
  expired) in `INFO`, so that I can tell a healthy warm cache from a cold or
  misconfigured one.
- As a test author, I want to drive the gate with a clock I supply and a wake
  callback I can count, so that expiry and coalescing are unit tests with no
  sleep and no socket.

## Acceptance Criteria

### Functional Requirements

- [ ] `TCacheFill` exposes a leader/waiter decision for a key: the first caller
      for a key with no fill in flight is the leader; every concurrent caller
      for the same key is a waiter.
- [ ] `Complete(key, value)` answers every waiter for that key and releases the
      gate so the next miss starts a fresh fill.
- [ ] `Fail(key)` answers every waiter for that key without storing a value, so
      a failed fill is not cached as a success and the next caller retries.
- [ ] `Abandon(slot)` removes one waiter whose connection closed; the fill is
      unaffected.
- [ ] `Cancel(key)` (or an equivalent) abandons a fill whose leader is gone,
      answering its waiters — a leader closing its connection must not strand
      them.
- [ ] `Expire(now)` runs once per turn and answers any waiter whose deadline has
      passed, and expires a fill that has outlived its own deadline.
- [ ] A key that is already present in the store is answered by the store; the
      gate is only consulted on a MISS.
- [ ] Exactly one waiter-wake is delivered per waiter — a resumed connection is
      never answered twice for one parked request.
- [ ] A waiter whose slot has been recycled by a new connection is NOT resumed
      (the queue's `ResumeIfParked` guard).
- [ ] Counters: fills started, waiters joined, waiters answered, waiters expired,
      aborted fills — readable from one stats record.

### Non-Functional Requirements

- [ ] **No lock, no critical section, no thread** in the gate — reactor-thread
      only, the same rule as `TCacheStore` (Cache SPEC decision 7). A gate that
      needs a lock is a spec violation.
- [ ] **No allocation on the fast path** beyond the registry entry for a miss:
      the gate is not touched at all by a cache HIT.
- [ ] **Bounded**: the registry is bounded, and a waiter list that would exceed
      the bound is refused rather than growing without limit.
- [ ] **Leak-clean** under `make test-leak`; no `GetMem` without a matching
      `FreeMem`, no dangling key slices.
- [ ] **Portable**: Free Pascal 3.3.1, `{$mode delphi}`, no platform primitive
      that is not already used by `src/cache`.
- [ ] `make check` green: tests, leak gate, `cache-isolation` (the gate must not
      pull `src/http` into the cache's closure).

## Success Metrics

### Quantitative

- N concurrent misses of one key with a 24 ms producer: the producer runs
  **once**, and all N requests complete in ~24 ms — not N × 24 ms.
- A cache HIT through a fill-aware route costs the same as one through today's
  `TCacheStore.Get` (the gate is not on the hit path).
- Unit test coverage: every transition of the gate (leader, waiter, complete,
  fail, abandon, expire, cancel) has its own named test.

### Qualitative

- An application's cache-aside endpoint is a few lines with no lock and no
  future map.
- The API reads as cache vocabulary (leader, waiter, fill, deadline), not as a
  threading vocabulary.

## Constraints

### Technical

- Must build with Free Pascal 3.3.1, `{$mode delphi}`, `-Sew`.
- Must not add a dependency to `src/cache` that breaks `make cache-isolation`.
- Must not use a lock, a critical section, a thread or a `TThread` — Cache SPEC
  decision 7.
- Keys are `TSlice` (binary-safe, not NUL-terminated). The registry must own
  its copies: a slice into a connection buffer dies with the connection.

### Business / Time

- None. This is a library primitive, not a deadline.

## Dependencies

### Internal

- `Wirthy.CacheStore` (`src/cache`) — the store whose misses the gate coalesces.
- `Wirthy.Slice` (`src/support`) — key/value types.
- Prior art to READ and copy the structure of, not to depend on:
  `src/queue/Wirthy.QueueHost.pas` — the per-key waiter registry, the
  turn-swept expiry and the recycled-slot guard.
- For the integration (a task, not this library primitive): the reactor's
  `paPark` / `IResumableProtocol` (`src/net`) and the HTTP host seam.

### External

- None. No `deps/`, no OS facility beyond the monotonic clock the store already
  injects.

## Risks

- **Risk: the gate becomes a lock by another name.** Mitigation: the registry is
  plain arrays on one thread, the same shape as `FWaiters`; a lock is a test
  failure, and the SPEC says so.
- **Risk: a dead leader hangs its waiters — the one bug that turns a latency
  problem into an outage.** Mitigation: waiters have a deadline, the turn sweep
  answers them, and `Cancel` on the leader's close answers them immediately.
- **Risk: per-worker scope is mistaken for global coalescing.** Mitigation: the
  SPEC states the scope; the counters and the docs say "per worker".
- **Risk: the API overfits the HTTP route.** Mitigation: the primitive is
  protocol-agnostic — a queue worker, a cache RESP worker or an HTTP handler can
  all use it.

## Out of Scope

- **A new RESP command.** The cache's 20-command surface is closed (Cache SPEC
  decision 1: no other command is recognised). A client cannot ask a server to
  fill a key; the gate serves the application's own read path.
- **Cross-worker / global coalescing.** One worker per key (Cache SPEC decision
  7). N workers → up to N fills of one key. Stated, not solved.
- **Distributed locks or a leader election across processes.** That is a
  different feature and needs a different mechanism.
- **Cache warming, refresh-ahead or background recompute.** The gate answers a
  miss; it does not proactively warm.
- **A negative cache.** A failed fill is not stored. Whether to cache a negative
  result is the application's decision through the ordinary store.
- **The HTTP route and the benchmark.** `/cached-slow` and the bench rows are a
  follow-on task (the consumer that proves the primitive end-to-end), tracked in
  `CacheFill_v1.TODO.md` but not part of the library primitive itself.

## Future Considerations

- **Coalesced fill across a cluster**, via the event bus or the queue, if a
  deployment's back end can no longer tolerate per-worker fills.
- **Refresh-ahead**: serve the stale value while one leader fills — the gate
  already knows who the leader is.
- **A gate on the disk/hybrid tier**, where a fill is a parked SQLite write and
  the leader role is naturally the one writer.

## Notes

**The name.** The feature is `Cache_Fill`; the primitive is `TCacheFill`, a
*fill gate*. The vocabulary is deliberate: a cache has a **leader** (the one
caller producing a value), **waiters** (the callers coalesced onto that fill),
and the fill either **completes**, **fails**, or **expires** — no locks, no
futures and no "singleflight" borrowed from another language's library. The
gate itself is not named after a technique; it is named after what the cache
does, which is fill.

**The alternative rejected.** A mutex per key, held across the producer, is the
obvious answer and the wrong one: it blocks the reactor thread, which is the
whole server (the measurement in `Wirthy.WorkPool`'s header: a blocking call
takes 120,252 rps to 254). Waiting must be a parked connection and a registry
entry, not a blocked thread — the queue's BPOP, applied to a cache miss.

**Why not just let the application write it.** It can — and does, per endpoint,
today. A primitive in `src/cache` is the difference between a correct
implementation in one place and a subtly different one per route: the README
examples, the benchmark route and the operator's own endpoint would each carry a
hand-rolled version with its own timeout and its own recycled-slot bug.
