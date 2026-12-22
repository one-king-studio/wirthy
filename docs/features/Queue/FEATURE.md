# Queue — a durable work queue on the reactor

**Status:** built (`Queue_v1.DONE.md`). `src/queue` (index 10, above `cache`):
`Wirthy.QueueStore`, `Wirthy.QueueSeam`, `Wirthy.QueueDriver`, `Wirthy.QueueHost`,
`Wirthy.QueueWorker`; `queue-isolation` gate in `make check`.

## Overview

A **work queue**: producers enqueue jobs, consumers take them, and each job is
handled by exactly one consumer — with the guarantees a queue needs (ack,
redelivery, durability, retry) that a cache deliberately does not have.

It is one of the four **core framework libraries** (`docs/design/batteries-and-drivers.md`:
cache, queue, cluster, validation) and plugs into `TReactorCore`.

## Problem Statement

There is no durable way to hand work between parts of an application today.
`src/events` is a fire-and-forget, at-most-once **bus** — it is the fan-out
side, and it says so. The roadmap's note is explicit: *"durable delivery is
`src/queue`'s job and stays a separate library"*.

People reach for Redis when they want a queue. Why does that work, and what
would we have to build to be that?

- A queue is **not a list plus a pop**. The hard 80% is the delivery
  guarantees: an ack/visibility timeout so a crashed consumer's job is
  redelivered; durability before ack; delayed retry; a dead-letter queue.
- **Why Redis qualifies**: it has the primitives — atomic list ops, a real
  **blocking pop**, sorted sets for due times, and persistence — and then a
  dedicated type (Streams + consumer groups) for acks and redelivery.
- **Why memcached does not**: no list type, no blocking pop, no persistence.
  Using it as a queue means `add`/CAS loops on individual keys.

**A cache's policy fights a queue.** A cache may evict a key at any moment
(that is its job); a queue may not — losing a queued job is data loss, not a
cache miss. Same storage substrate, opposite eviction policy. That is the
reason this is a **separate library** and not "a few more cache commands".

## Goals

- Enqueue / dequeue with **blocking pop**, served by the reactor (no polling,
  no extra thread per consumer).
- **At-least-once delivery**: a popped job is leased; unacked, it returns.
- **Durable** before it is acked to the producer.
- **Delayed retry** and a **dead-letter** queue.
- Reuse the metal that already exists: the reactor, the park seam, the cache's
  store shape and the SQLite/WAL work from the cache's disk mode.

## Non-goals

- Not a broker; no cross-host replication or clustering of the queue itself.
- Not the fan-out bus — `src/events` owns that.
- Not a scheduler of cron jobs.
- Not a cache: no eviction, no TTL-only expiry on the job log.

## User Stories

- As an application author, I want to enqueue a job and have it survive a
  restart so that in-flight work is not lost.
- As a consumer, I want to block until a job is available so that I do not
  busy-poll.
- As an operator, I want failed jobs retried with backoff and, after N
  attempts, parked so that one poison job cannot loop forever.

## Acceptance criteria

### Functional

- [ ] `LPUSH`/`RPOP` semantics for work, plus a **blocking pop** with a timeout
      (park the connection; resume on work or timeout).
- [ ] **Ack + visibility timeout**: an unacked job is redelivered.
- [ ] **Durable**: written to the store before the producer is acked.
- [ ] **Delayed retry** (a due time) and a **dead-letter** path after N failures.
- [ ] Works at `--workers 1` and `--workers N`: the queue is one logical thing.

### Non-functional

- [ ] No lock and no second thread in `src/queue` where it can be avoided; the
      reactor owns the loop.
- [ ] The queue library compiles with the `queue` closure only — no http.

## Out of scope (stated)

- Exactly-once delivery. At-least-once is the contract; idempotent handlers are
  the application's job.
- Priority queues, scheduled cron, work stealing across hosts.

## Dependencies

- `src/net` — `TReactorCore`, and **`paPark`/`IResumableProtocol`** for the
  blocking pop.
- `src/cache` — the store shape and the SQLite/WAL disk work
  (`Cache_v1.SPEC.md` § *Scaling and storage*).
- `src/events` — **not** a dependency; it is the other shape (fan-out bus).

## Risks

- **Durability before ack costs an fsync per job.** Group commit (batch a few
  writes, one fsync) is the standard answer and the one to design in.
- The queue's ack state machine is a *new* state machine; the SPEC must draw it
  before any code.
