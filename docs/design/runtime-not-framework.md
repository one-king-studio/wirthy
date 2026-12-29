# A runtime, not a framework

**Status:** decided. This records the distinction, the evidence that the code has
already taken it, and what it changes about how work is ordered.

## The thesis in one line

Wirthy is a **runtime for Free Pascal** — a non-blocking reactor plus the
libraries it requires to host real server applications. It is not "Laravel for
Pascal". The batteries exist because the runtime has no package manager to supply
them, not because a web framework conventionally has them.

## Why this needed writing down

The repo carried two framings at once, and they disagree about what the product
is. That is not a wording problem: it decides what gets built next.

| Framing | Says the product is | Ordering follows from |
| --- | --- | --- |
| Framework | a set of app-facing features whose list mirrors a web framework | the framework's feature table |
| **Runtime** | a loop plus the capabilities a long-lived server process needs | what the reactor makes possible |

`AGENTS.md` was corrected to lead with the runtime framing. **This document is
the durable statement of it**, because a one-paragraph header in a contributor
guide is not where a reader looks to understand scope decisions, and the roadmap
below it was still headed "Laravel parity".

## The load-bearing distinction

> Anything that speaks a protocol sits on `TReactorCore` and knows nothing about
> HTTP. Anything that is HTTP sits above it and is replaceable.

`TReactorCore` (`src/net`) owns the accept loop, the slot table, the multiplexer,
protocol dispatch, and the loop. It has no knowledge of requests, responses,
routing or headers. `IConnectionProtocol` is the seam, and the test of the
boundary is stated in the unit itself: *if a protocol cannot be written without
touching this unit, the boundary is wrong.*

That is the sentence a framework could not have written, because a framework's
foundation **is** its HTTP handling.

## The evidence: the code has already diverged

This is not a plan. These are things in the tree that a web framework would have
no reason to build.

1. **A protocol-agnostic core with a listener-less mode.**
   `TReactorCore` runs with `FListenFd = -1` and dispatches only registered
   external descriptors. That mode exists for one reason: the cluster supervisor
   is a reactor that never accepts a connection. Measured at ~1.5M dispatches/s
   (`docs/research/event-bus-ceiling.md`, `examples/bus_bench.pas`).

2. **A supervisor that is a reactor** (`docs/design/supervisor-as-reactor.md`).
   The master process becomes a `TReactorCore` application watching socketpairs
   and a SIGCHLD self-pipe. Both halves of a deployment — workers and supervisor
   — run on the same foundation. A framework has no supervisor.

3. **Serialization below HTTP** (`docs/features/Serialization/`).
   `TSerializable`, RESP3 and JSON live in `src/support` (index 1), not in `src/http`.
   They were put there because the **event bus and the cache** both need
   length-prefixed binary framing, and `src/events` (6) cannot reach `src/cache`
   (7). That ordering constraint is a runtime-structural decision; under a
   framework framing the natural home would have been HTTP, and the bus could not
   have used it.

4. **An event bus that is not a dispatcher** (`docs/features/Events/`).
   Delivery is at-most-once, non-blocking, drop-and-count, with routing in the
   supervisor. A framework dispatcher is synchronous and in-process; this one is
   cross-process infrastructure.

5. **Logging with a per-turn drain** (`docs/features/Log_Core/` for the library, `docs/features/Logging/` for the service and facade).
   The reactor calls `TLog.Drain` once per turn so no sink ever runs on its
   stack — because a blocking write there stalls unrelated connections
   (`docs/research/blocking-io.md`). Infrastructure registering work with the
   loop is a **runtime facility**. A framework logger writes where it is called.

6. **The one-way dependency order itself** (`docs/guidelines/architecture.md`).
   A topological sort of seventeen libraries, enforced by `TestArchitecture`,
   whose payoff is that each can be *lifted into its own package*. A framework
   does not care whether its parts are extractable; a runtime is defined by it.

7. **The measured targets** are runtime targets, not framework ones: 10,000
   connections per thread at 240 B/connection, and a dispatch ceiling in events
   per second. "Competitive with nginx on memory, with Node on throughput" is not
   a framework's success criterion.

## Why the batteries still look like a web framework's

Because it is the honest scoping device, and this is the part that keeps getting
misread as a goal.

There is **no package manager, no installer, one binary**. So whatever an
application needs must ship with the runtime. The tier list is a checklist of
*what a real application needs*, borrowed from a well-known framework precisely
because its order is already worked out — not a declaration that Wirthy is
modelling itself on Laravel.

The distinction shows up immediately in the ordering. From this repository:

- **`Logging` was built before the event bus**, not because a framework wants
  logging early, but because `src/events` declares an edge to `src/log` and the
  gate would fail without it. Infrastructure first, by dependency.
- **`Serialization` shipped before `Events` and `Caching`**, because both need
  its framing and neither may depend on the other.
- **`Queue` is specified as at-least-once and durable, deliberately separate from
  the bus's at-most-once** — a distinction a framework's single "events"
  abstraction tends to blur.

## The test for classifying new work

Ask these in order. The first that answers decides.

1. **Could this run in a program that never speaks HTTP?**
   Yes → it is **runtime infrastructure** (`support`, `net`, `container`,
   `config`, `log`, `events`, `cache`, `queue`, `storage`, `database`).
   No → it is an **application library** (`http`, `server`, `session`, `auth`,
   `view`, `validation`).

2. **Does it sit on `TReactorCore` rather than on HTTP?**
   If it speaks a protocol, the protocol driver goes in its own library and only
   the reactor is shared. A cache, a bus, a WebSocket endpoint all qualify.

3. **Would it exist if we had a package manager?**
   If a third-party package would do the job adequately, this is a **battery**,
   and it is ordered behind whatever the runtime genuinely requires.

Anything that fails all three is a candidate for deletion rather than a place in
the tiers.

## What this changes about the roadmap

Not the tier list — that scoping is still right. Three things do change:

- **Ordering is by what the reactor makes possible**, not by what a framework
  conventionally provides next. Concretely: the supervisor-as-reactor and the
  event bus come before anything app-facing, because every later piece that needs
  IPC depends on them.
- **"Parity" stops being a status column.** A feature is `done` when it is
  measured and gated, not when it matches a Laravel counterpart. Several will
  deliberately *not* match one: the bus is at-most-once, the queue is a separate
  library, and the cache is a RESP server rather than a facade over a driver.
- **Tier 3 is re-read with suspicion.** It was written as feature-for-feature
  parity, and several entries are framework-shaped questions a runtime answers
  differently:

| Framework item | The runtime answer |
| --- | --- |
| Broadcasting | the event bus already does it, cross-process; there is no third-party websocket service to bridge to |
| Notifications | a channel is a sink; the service-container pattern already models it |
| Scheduling | a reactor with timers; the Async Core supplies them |
| An `Artisan` equivalent | a CLI over the runtime, not a generator for framework scaffolding — there is no package manager for scaffolding to serve |
| Queues with a broker | in-process by default, since there is no broker to connect to |

## What it does not change

- Views, sessions, auth and validation remain worth building, and remain
  framework-shaped. They are batteries: applications need them and there is
  nowhere else to get them.
- The one-way rule, the artifact chain and `make check` are unchanged.
- The measured targets are unchanged; if anything they bind harder, because a
  runtime's performance is part of its definition.

## One consequence worth stating plainly

A runtime is judged by what can be **built on it**, so the reactor-facing
proofs carry more weight than feature counts. That is why the evidence above is
mostly measured numbers and structural constraints rather than a list of shipped
features — and why `examples/bus_bench.pas`, `docs/research/event-bus-ceiling.md`
and `TestArchitecture` are first-class deliverables rather than tooling.

`docs/design/reactor-layers.md` is the structural companion to this note: it
records the extraction that made the distinction true in the code rather than
only in the docs.
