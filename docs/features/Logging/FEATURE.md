# Logging

## Overview

Two things, deliberately separate, because they have different reasons to change:

- **`src/log` — a pure library.** It owns the *record*, the *level*, the *sink
  seam*, and the fan-out to wherever records are delivered. It has no global,
  no container, no socket, no reactor, and no opinion about what an application
  is. Given a record it delivers it; given no sinks it does nothing. Everything
  about *where* logs go is configuration passed in, and *what else* can be a
  destination is an interface anybody may implement.
- **A logging service — an implementation that runs inside the reactor app.** It
  owns a dispatcher from `src/log`, is registered as a singleton in the service
  container, and is reachable globally through a facade resolved from that
  global container.

The split is the load-bearing part. The library is mechanism and is testable
with no app; the service is policy and is wired once at boot. Conflating them is
what produces a logging "library" that cannot be used without a running server,
which is most of why this has gone unbuilt.

## Problem Statement

There is no logging. What exists instead is **13 `WriteLn(StdErr, ...)` calls**
across `src/server` (7) and `src/net` (1), emitted unconditionally:

- **No level.** A bind failure and a TLS handshake diagnostic are equally loud,
  so an operator cannot raise verbosity without drowning in it.
- **No fields.** `'cluster: fork failed for worker ', AIndex, ': errno ', errno`
  is a sentence for a human. Nothing can filter, aggregate, or alert on it.
- **No timestamp.** Correlating a line with anything else is impossible.
- **No destination choice.** stderr only. No file, no rotate, no structured sink.
- **No configuration.** There is no `--log-level`, no key in `ServerSettings`.

And the absence has already cost real time, recorded in `fpc-gotchas.md`: SIGPIPE
silently killed the whole server, and it was diagnosed because *"`ab` exited 104
against a server with an empty log. The empty log was the tell — a handled
exception would have printed."* The diagnostic channel a failed server most needs
is the one that does not exist.

### Why the two halves must not be merged

`architecture.md` already states the rule this respects: a `src/http` handler
"takes an `ILogger` interface it can be handed — it does not `uses` `src/log`'s
concrete type." A facade is the exception that proves it: it exists precisely for
the call sites where threading a dependency through would be worse than the
coupling. So the facade is allowed, but it must not be able to infect the pure
layer with global state.

## Goals

- One record type, one level enum, one sink interface — usable with no app, no
  container and no reactor.
- Sinks are **open**: any implementation of the interface is a destination, with
  no registry to modify and no enum to extend.
- Levels, sinks and formatting are **configuration**, not code.
- In the reactor app, `Log.Info(...)` works from anywhere via the global
  container, and costs nothing when nobody subscribed.
- Logging must never be the reason a request is slow, and must never be the
  reason the reactor stalls.

## User Stories

- As an application developer, I want `Log.Info('order created', ['id', OrderId])`
  from anywhere in the app, so that I do not thread a logger through every
  constructor.
- As an operator, I want `--log-level warn` and a destination I chose, so that
  production is quiet and diagnosable.
- As a library author, I want to implement one interface to add a destination
  (a ring buffer, a file, a test collector), so that I do not modify this
  library to do it.
- As a test author, I want an in-memory sink that captures records, so that
  "did it log?" is an assertion rather than a grep of process output.
- As a runtime author, I want the reactor and the cluster supervisor to log
  through the same seam, so that their diagnostics are filterable like any app's.

## Acceptance Criteria

### Functional Requirements

- [ ] `src/log` exposes `TLogLevel`, a POD `TLogRecord`, and an `ILogSink`
      interface. It has **no** global state, no container dependency and no
      platform I/O beyond what a caller-supplied sink does.
- [ ] A dispatcher delivers a record to every attached sink whose minimum level
      admits it, in registration order, and to none whose level rejects it.
- [ ] Level filtering happens **once**, in the dispatcher, before any sink is
      called. A rejected record allocates nothing.
- [ ] At least three sinks ship: **console** (stderr), **file** (path + append),
      and **null**. Plus a **capturing** sink for tests.
- [ ] A user-supplied `ILogSink` needs no change to `src/log`. Demonstrated by a
      test that implements one and receives records.
- [ ] Structured fields are carried on the record as **POD key/value `TSlice`
      pairs**, not `TSerializable`. Renegotiated in the SPEC with the reason: `TSerializable`
      is arena-owned, so a field-bearing log call would need an arena and an
      allocation per field, which is how loggers stop being called. The stated
      ceiling is no nested structures in a field, with a `TSerializable` overload as
      the upgrade path once a caller needs depth.
- [ ] The **logging service** is a `TService` registered as a **singleton**, so
      it is built once at `Boot` and disposed at `Shutdown`.
- [ ] A facade resolves the logging service **from the global container** and
      forwards `Trace/Debug/Info/Warn/Error/Fatal`. It is callable from the
      reactor, from a worker, and from app code with no injection.
- [ ] The facade is **safe before boot and after shutdown**: no sinks bound means
      records are discarded, not crashes. A log call in a `finalization` block
      must not fault.
- [ ] **A log call made on the reactor thread NEVER performs I/O and never
      blocks.** It copies the record into a bounded queue and returns. Delivery
      happens elsewhere: drained per-turn by the reactor (`OnTurn`), or by a
      dedicated drain thread where there is no reactor.
- [ ] **The queue is bounded and drops are counted.** A fast producer cannot grow
      memory without limit and cannot apply backpressure to the reactor. Overflow
      drops the OLDEST record and increments a counter, so "we lost 4,182 lines"
      is visible rather than silent.
- [ ] Levels, sink list and format come from configuration, with defaults that
      keep the current behaviour quiet-by-default at `warn`.
- [ ] The 13 existing `WriteLn(StdErr, ...)` sites are routed through the seam, so
      they gain a level and a timestamp.

### Non-Functional Requirements

- [ ] A log call at a level the dispatcher rejects costs **no allocation** and no
      formatting.
- [ ] Emitting a record **must not** stall the reactor: on the reactor the
      dispatcher is `lmAsync`, so a log call copies into a bounded queue and
      returns, and sinks are only invoked from `Drain` on a later loop turn. No
      sink call ever happens on the reactor's stack.
- [ ] No per-request allocation when a request does not log.
- [ ] `make check` green, including the leak gate: no sink, dispatcher, service or
      facade binding may leak.
- [ ] Portability: Linux and macOS. No new platform dependency; file and stderr
      are RTL facilities.
- [ ] `src/log` remains **below** every library that declares an edge to it
      (`events`, `cache`, `queue`, `storage`, `database`, `http`, `server`).

## Success Metrics

### Quantitative

- Rejected-level log call: **≤ 5 ns**, zero allocations (measured, not asserted).
- Accepted console record: measured and recorded, so a regression is visible.
- Binary size delta for the shipped sinks: measured against the 1.61 MB release
  baseline.

### Qualitative

- Adding a destination is one interface implementation and one line of config.
- A developer can explain in one sentence why the library and the service are
  separate, and where their own code should call which.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- `src/log` is index 5, so it may use `async` (0), `support` (1), `net` (2),
  `container` (3) and `config` (4) — lower index only, per the one-way rule.
  **The pure layer will use `support` only**, and that is a design commitment
  rather than a permission — a `uses ContainerRegistry` in the core unit is the
  signal that the split has been violated.
- The service and facade are a **separate unit** in the same library, and are the
  only units that may touch the container.
- `TLogRecord` should be **POD** so it can cross a thread boundary and be held in
  an array without managed-field traps (`fpc-gotchas.md`).

### Business / Time

None.

## Dependencies

### Internal

| Depends on | Why |
| --- | --- |
| `src/support` | `TSerializable` + `Json` for structured fields; `TSlice` |
| `src/container` | the singleton registration and the facade's resolution |
| `src/config` | level and sink selection at boot |

**Prerequisite — a gap, not an assumption.** The container has **no global
accessor**: `TServiceContainer` has `Global: TServiceScope` (a property on an
instance) and `Resolve`, but no process-wide way to reach the current container.
A facade resolved "via the global service container" therefore needs one added.
Verified absent: `grep -rn "class function|class var|Current" ` over
`ContainerRegistry.pas` finds nothing of the kind.

Two shapes, and the spec must pick one before implementation starts:

1. **A container-level accessor** (`TServiceContainer.Current`, set at `Boot`,
   cleared at `Shutdown`). The facade resolves by id through it. This is what the
   operator's framing describes — "the service container itself CAN be a global" —
   and it serves every future facade, not just logging. It also adds mutable
   process-global state to a library that is currently free of it.
2. **An explicit bind** (`TLogService.Bind` called once at boot with the instance
   the container built). No container change, no global on the container, but the
   app must remember one call and no other facade can reuse the mechanism.

Recommendation: **1**, because the operator has already decided the container may
be globally reachable and five Tier 2 features want facades.

### External

None.

## Risks

| Risk | Mitigation |
| --- | --- |
| **A blocking sink stalls the reactor.** stderr to a full pipe blocks the one thread serving thousands of connections — `docs/research/blocking-io.md` measured exactly this cost for *unrelated* requests. | **Removed by design, not mitigated.** On the reactor the dispatcher runs `lmAsync`: `Emit` copies into a bounded queue and returns, and sinks are only ever called from `Drain` on a later turn. The reactor's stack never enters a sink. A test asserts that `Emit` invokes no sink and opens no file. |
| **The queue becomes the new unbounded buffer.** A fire-and-forget path with no bound just moves the failure: memory grows until OOM. | Bounded `TBoundedQueue<TLogRecord>` (reused from `src/async`), drop-oldest, drops counted in `Stats.Dropped`. Losing 4,182 lines loudly beats an unbounded heap silently. |
| **Draining becomes the stall it was meant to remove.** A log flood could make one reactor turn unboundedly long. | `Drain` is capped at `MaxPerDrain` per turn; the remainder waits. The cap is what keeps the loop's latency independent of log volume. |
| **The facade re-introduces ambient global state** — the bug class board #20 rejected for request context. | The container is the global; the *request context* stays explicit. The facade reaches only singletons, never request-scoped services. Enforced by only ever resolving ids registered with `slSingleton`. |
| **The library and service merge back together** over time, because the facade is convenient. | Two units, and the core unit using `ContainerRegistry` is the detectable violation. Name the test after it. |
| **Log volume becomes the throughput problem.** At 100k rps a per-request log line is a second workload. | Level default `warn`; rejected calls allocate nothing; a per-request line is the developer's choice and is measured rather than assumed free. |
| **Fork interaction:** the singleton is built in the parent, inherited by every worker, all writing one file. | Interleaved writes are the operator's configuration problem, stated in the spec. The dispatcher holds no fd it did not open; a file sink opened pre-fork must be documented as shared. |

## Out of Scope

- Log rotation, compression or retention.
- Sampling, rate limiting or deduplication of records.
- Distributed tracing, span propagation, correlation ids (a *field* on a record is
  in scope; propagating one automatically is not).
- Metrics, counters and histograms — that is the adjacent G-45 gap, not this one.
- A remote/network sink, and shipping to an external collector.
- Replacing the queue: a durable sink is `src/queue`'s job.

## Future Considerations

- **A file-backed or sharded sink** once a single writer thread is the limit.
  Note that the bounded queue with off-loop draining is no longer deferred: it
  moved into the design in `lmAsync`, because a synchronous sink on the reactor
  is the head-of-line blocking `docs/research/blocking-io.md` measured.
- An event-bus sink once `Events` lands — a record is a natural event.
- **Backpressure signalling** to producers (a "slow sink" flag a caller can
  consult) if drop-and-count proves too blunt. Deferred deliberately: a
  self-reporting drop counter is honest, while backpressure on a log path risks
  making logging a reason a request waits.

## Notes

**ICE:** Impact 7, Confidence 8, Ease 6.

Impact is 7 rather than higher because a framework that serves requests fine
without logging does not fail for lack of it — but every *diagnosis* is worse, and
`fpc-gotchas.md` records one case where the empty log was the only available tell.
Confidence is high because the mechanism is small and the seams already exist
(`TSerializable`, JSON, the container, the lifecycle stages for request scoping — note
`StageName`'s own comment states it exists "for logging").
Ease is 6: the pure half is straightforward, and the facade's prerequisite in
`src/container` is the only genuinely new surface.

**On the ordering.** `ROADMAP.md` Tier 1 lists `Io_Reactor` as depending on
"async, log, config", but `NetReactorCore` cannot use log — it emits one
`WriteLn(StdErr, ...)`. That row overstates the edge and should be corrected when
this lands.
