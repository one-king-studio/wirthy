# Feature: Events (the event bus)

**Status:** planned — `FEATURE.md` only. No `SPEC.md`, no code.

## What it is

A **bus** for application events, owned by the supervisor process. The supervisor
and every worker can publish to it and listen on it. It routes each event to the
listeners registered for it, in the supervisor, and dispatches there.

It is not a Laravel-style synchronous dispatcher. It is process-wide
infrastructure with a local implementation for single-process apps and an
IPC-backed implementation for a cluster, behind one registration API.

## Why it exists

Three reasons, in ascending order of importance.

1. Applications want publish/subscribe — a cache that broadcasts
   invalidation, a web app that fires domain events.
2. **A runtime with no IPC cannot host multi-process applications that need to
   coordinate.** Wirthy ships no broker and no package manager, so "use Redis
   pub/sub" is not available to it. If the runtime does not provide the bus, no
   application built on it can have one without vendoring a dependency — which
   is the thing this project exists to avoid.
3. It is the second thing that sits on `TReactorCore` rather than on HTTP. HTTP is
   the first application; a cache is planned as the second; the bus is
   infrastructure that *both* can use. Each of those proves the extraction
   independently.

`docs/design/reactor-layers.md` states the shape this serves:

> A non-blocking loop as the foundation, with server applications built on top —
> a web server, a cache (Redis clone), and anything else that speaks a protocol.

## What it is not

- **Not `src/queue`.** Delivery here is at-most-once and non-blocking; an event
  may be dropped under pressure. Guaranteed, retryable, durable handling is the
  queue's job and is a separate library at index 8. The two must not be blurred:
  a listener that must not miss events subscribes to the queue, not the bus.
- **Not cross-server.** Fan-out to other machines needs P2P semantics (peer
  discovery, trust, partial failure) and is deferred. The seam is designed so it
  can latch on later without changing the registration API.
- **Not a message broker.** No presence, no history, no replay, no offsets, no
  consumer groups.
- **Not the reactor's callback hooks.** `OnReadable`, `OnTurn`, `OnClose` are
  `src/net`'s internal driver seam and stay there. The name collision is real and
  already caused confusion twice (see `architecture.md`).

## Goals

- One registration API that works unchanged in a single process and in a cluster.
- Routing decided in the **supervisor**, so a worker is only written the events it
  actually has a listener for.
- No blocking on the publish path, ever.
- No listener doing real work on the supervisor's delivery loop.
- A local implementation that needs no cluster, no fork and no socket, so tests
  and single-process apps use the same API.

## User stories

- As an application developer, I want to publish a domain event and have
  interested listeners run, so that components stay decoupled.
- As an application developer running `--workers 4`, I want the same publish call
  to reach listeners in other workers, so that I do not have to build IPC myself.
- As an operator, I want dropped events to be counted and logged, so that silent
  loss is distinguishable from nothing happening.
- As a test author, I want to drive the bus synchronously with no cluster, so that
  a bus test is a unit test.

## Acceptance Criteria

### Functional Requirements

- [ ] Publish is callable from the supervisor and from any worker.
- [ ] Subscribe is callable from the supervisor and from any worker.
- [ ] An event published by a subscriber's own process IS delivered to that
      subscriber (fan-out to self — decided deliberately; listeners must not
      assume otherwise).
- [ ] Routing happens in the supervisor against an event-name → listener index.
      A worker is written only the events it has listeners for.
- [ ] An event with no listeners anywhere is dropped without a write to any
      worker, and counted.
- [ ] The supervisor invokes its own listeners for events it is interested in.
- [ ] Both ends are drained to `EAGAIN`; nothing is left readable.
- [ ] A worker that dies while holding a bus fd does not stall delivery to the
      others.
- [ ] Bus fds are established **before fork**; each worker inherits exactly one;
      every process closes the ends it does not own.
- [ ] The local implementation requires no cluster: create, subscribe, publish,
      dispatch — no sockets.

### Non-Functional Requirements

- [ ] **Supervisor cost per event stays under ~1 µs** (measured floor without
      listener invocation is 675 ns; see `docs/research/event-bus-ceiling.md`).
- [ ] **Publish from a worker never blocks**, including when its outbound socket
      is full: drop and count rather than wait.
- [ ] **Supervisor memory does not grow with backlog.** A stalled worker has a
      bounded outbox; overflow is dropped and counted, never buffered without
      limit.
- [ ] No listener runs on the supervisor's loop when it could block; supervisor
      listeners dispatch, they do not compute.
- [ ] `make check` green, including the leak gate.
- [ ] Portability: Linux (`SO_REUSEPORT` cluster) and the shared-fd strategy.
      Unix sockets only; no new platform dependency.

## Success Metrics

### Quantitative

- Supervisor dispatch ceiling: **≥ 1,000,000 events/s** measured by the bus
  benchmark, which is the floor already established (1.5M measured, 1.0M required
  so a regression is visible).
- Supervisor cost per event: **≤ 1 µs**.
- Worker publish cost: **< 10 µs** at the 99th percentile, with a full outbox.

### Qualitative

- The same application code works at `--workers 1` and `--workers N` with no
  change beyond configuration.
- A developer can explain the at-most-once guarantee in one sentence, and the
  spec makes the queue the obvious escalation when they need better.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- `src/events` is index 6: it may use `support`, `log` and below — **and no more**.
  In particular it may not use `src/cache`, so any framing it shares with RESP
  must live below both.
- The supervisor is single-threaded; one delivery loop means a slow listener
  stalls every worker.
- `TReactorCore` must not gain protocol knowledge to support this.

### Business / Time

None. This is infrastructure, ordered first because other features depend on it.

## Dependencies

### Internal

| Depends on | Why |
| --- | --- |
| `src/support` | slices, arena |
| `src/log` (index 5) | the bus logs; this is why the order was corrected |
| `src/net` (index 2) | `TReactorCore` in listener-less mode, `AddExternal`, multiplexer |
| `src/server` (index 16) | the supervisor must become a reactor and own the bus — a **prerequisite**, see `docs/design/supervisor-as-reactor.md` |

**Ordering note — RESOLVED.** RESP and the event bus both need length-prefixed,
binary-safe framing. `src/events` (6) cannot reach `src/cache` (7), so a framer
living in the cache would have to be duplicated. The `Serialization` feature
settles this: the **`TSerializable` primitive and the RESP3/JSON codecs live in
`src/support` (index 1)**, which every consumer can reach, and the RESP *protocol
driver* stays in `src/cache`. The bus depends on the codec, not on the cache.
Serialization ships first, because it is smaller and unblocks both.

### External

None. Unix domain sockets (`fpSocketPair`) are already used and verified.

## Risks

| Risk | Mitigation |
| --- | --- |
| **The supervisor becomes a throughput bottleneck** — one thread, not scalable by adding workers | Measured: ~1.5M events/s. Spec sets 1.0M as a floor. The drop-and-count policy makes saturation visible rather than fatal. |
| **A slow supervisor listener stalls every worker** | Supervisor listeners dispatch, not compute; enforced by convention now and by the offload pool later. |
| **Silent event loss** — non-blocking publish drops under pressure | Every drop is counted and logged. Silence must be distinguishable from absence. |
| **SIGCHLD coalescing breaks worker restart** | Self-pipe handler reaps in a loop until `WNOHANG` returns 0, never one reap per byte. Recorded in the supervisor design. |
| **Fork ordering gets it wrong** — a bus fd created after fork is missing from children | Explicit sequence: socketpairs → self-pipe → handler → fork → supervisor reactor. Each side closes what it does not own. |
| **At-most-once is mistaken for at-least-once** | The guarantee is stated in the API docs, the feature doc and the spec, and the queue is named as the escalation path. |
| **Scope creep toward a broker** | "What it is not" is explicit: no history, no replay, no rooms, no presence. |

## Out of Scope

- Cross-server / multi-machine broadcasting (P2P).
- Guaranteed, durable, retryable delivery — that is `src/queue`.
- Event history, replay, or offsets.
- Persistent subscriptions across restarts.
- Message ordering guarantees beyond what a single-writer supervisor provides.
- Compression or encryption of bus traffic (it is a local unix socket).

## Future Considerations

- **Cross-server fan-out**, once P2P exists. The registration API is designed not
  to change.
- **Adaptive filtering** — if the supervisor's routing cost ever matters, move
  filters to workers. Measured now at ~104 ns/match shape (`HttpRouter`), so it
  is not the constraint.
- **Backpressure signalling to workers** rather than pure drop, if drop counters
  prove too blunt.

## Notes

**ICE:** Impact 8, Confidence 6, Ease 5.

Impact is high because the bus is what lets a multi-process runtime coordinate
without a third-party broker, and three planned libraries (`queue`, `cache`,
`events` itself) want it. Confidence is 6 rather than higher because the
supervisor-as-reactor change is a prerequisite that does not exist yet, and the
worker-side publish path has not been measured at all — only the supervisor's
read side has. Ease is 5: unix sockets and length-prefixed framing are simple, but
the fork ordering, the at-most-once semantics and the supervisor's new role are
each easy to get subtly wrong.

**The one number this feature is built on** is the measured supervisor ceiling of
~1.5M events/s at 675 ns per event, with no listener invocation
(`docs/research/event-bus-ceiling.md`). That is a *floor*: real listeners cost
more, so the practical ceiling is lower, which is why supervisor listeners must
dispatch rather than compute.
