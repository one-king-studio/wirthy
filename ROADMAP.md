# Roadmap

**A runtime and its batteries, in dependency order.**

Wirthy is a **runtime for Free Pascal** — a non-blocking reactor plus the
libraries it needs to host real server applications — not "Laravel for Pascal".
The batteries exist because the runtime ships no package manager, so whatever an
application needs has to come with it. **The reactor is the product; the battery
list is how scope is decided.**

Read `docs/design/runtime-not-framework.md` before ordering anything here: it
records the distinction, the evidence in the code that has already taken it, and
the three questions that classify new work. The short version is that work is
ordered by **what the reactor makes possible**, not by what a web framework
conventionally provides next.

Each feature follows the artifact chain (`FEATURE.md` → `SPEC.md` → `TODO.md` →
`DONE.md`) under `docs/features/<Feature_Name>/`. A feature is not started until
its `FEATURE.md` exists; it is not done until `make check` passes and its
`DONE.md` is written. **Done means measured and gated, not "matches a
counterpart".**

Two consequences worth stating up front, because the tier numbering below has
been read as a build order and it is not one:

- **The tier numbers are priority, not sequence.** `Database` (#8) needs
  `Storage` (#16) and `Logging` (#13). Following the numbers as written violates
  the one-way rule at step two. The buildable order is
  `log → validation/view → storage → events → cache → database → session →
  queue → auth`.
- **The battery list is not a wish to be Laravel.** It exists because Wirthy
  ships no package manager, so the framework must supply what npm would.

## The two targets that shape everything

1. **10,000 concurrent connections per thread.** Measured to be a *buffer policy*
   question, not an accept-loop question: connection state costs 240 B
   (2.3 MiB per 10k); an 8 KiB buffer per connection costs 79 MiB per 10k. See
   `docs/research/memory-per-connection.md`. The reactor design follows from
   this: no per-connection buffer, a shared pool sized by bytes in flight.
2. **Memory efficiency competitive with C, throughput competitive with Node.**
   Memory is measured and won (240 B/connection idle, vs nginx's preallocated
   4–8 KiB). Throughput is *unproven* until a benchmark exists — so the reactor
   feature owns a benchmark harness as a deliverable, and the claim is a gate
   that can fail, not a promise.

## Tier 0 — Foundation (done)

| Item | State |
| --- | --- |
| Directory skeleton, one-way dependency rule | done |
| Build/test/leak/isolation gates (`make check`) | done |
| Async Core vendored, pinned, isolated | done |
| `TestArchitecture` enforcing the one-way rule | done |
| Per-connection memory calibration | done |
| Spec-chain templates and guidelines | done |

## Tier 1 — The minimum that serves a request

Nothing above this tier is useful until a request can be routed and answered.

| # | Feature | Why here | Depends on |
| --- | --- | --- | --- |
| 1 | `Service_Container` | every feature resolves through it | support |
| 2 | `Configuration` | env + config files; the server cannot boot without it | support |
| 3 | `Http_Foundation` | request, response, headers, cookies, status | support |
| 4 | `Routing` | verbs, path params, middleware binding | http |
| 5 | `Io_Reactor` | epoll, connection lifecycle, **10k/thread**, benchmark | async, config |
| 6 | `Server_Kernel` | boot, middleware pipeline, graceful shutdown | all above |

`Io_Reactor` is where the two targets are won or lost, and it is intentionally
*spec'd after* HTTP and Routing so the reactor knows what a connection actually
has to carry. Speccing a reactor against a hypothetical request shape is how you
get a buffer policy that does not fit the framework.

## Tier 2 — The batteries

What the framework must supply because there is no package manager, not because a
web framework conventionally has it.

**The numbers are priority, not sequence** — see the note at the top.

Ordered by what a real application needs first, not by what is interesting.

| # | Feature | Notes |
| --- | --- | --- |
| 7 | `Validation` | request validation rules |
| 8 | `Database` | connection, migrations, **raw SQL** — no ORM, no query builder |
| 9 | `Sessions` | cookie + store; needs http and storage |
| 10 | `Auth` | guards, providers, password hashing |
| 11 | `Views` | template rendering, layouts, escaping |
| 12 | `Events` | dispatch, listeners, queueable events |
| 13 | `Logging` | structured, levelled, request-scoped |
| 14 | `Caching` | store contract, memory + file drivers |
| 15 | `Queues` | jobs, workers, retries, delayed dispatch |
| 16 | `Storage` | local filesystem service |

**No ORM, and no query builder.** An ORM existed to save a human from typing SQL;
that trade does not survive an agent writing the code, and a hand-written query is
the one that gets the right index and the `EXPLAIN` plan. The database battery is
a connection, migrations and SQL. The same test applies across this list: an
abstraction stays if it removes a *human* limitation, and not if it only saved
typing. See the README's "What we are not building".

## Tier 3 — Re-read, not a parity list

This tier was originally written as feature-for-feature parity with a web
framework, and **that framing was wrong for several entries**. It is kept as a
checklist of things a real application may ask for, but each is answered the way
a runtime answers it rather than the way a framework would. See
`docs/design/runtime-not-framework.md` for the classification questions.

| Item | The runtime's answer |
| --- | --- |
| Scheduling | a reactor with timers — the Async Core already supplies them. Not a cron clone. |
| Broadcasting | the event bus, cross-process. There is no third-party websocket service to bridge to. |
| Notifications | a channel is a sink; the service-container pattern already models it. |
| Mail | a battery, and framework-shaped: worth building, ordered behind the runtime work. |
| Authorization policies | a battery, built on `Auth`. |
| Rate limiting | a reactor-adjacent capability — a counter with a window, not a middleware convention. |
| Pagination | an application library concern; belongs with `view`/`http`, not the runtime. |
| File uploads | mostly `Http_Foundation` (multipart parsing); no new library. |
| Localization | a battery, framework-shaped. |
| Testing helpers (`assertSee`) | application-library sugar over the suites that already exist. |
| A CLI console | **a CLI over the runtime**: command dispatch and lifecycle, not a code generator. One exception — a `new` command that scaffolds a starter project carrying the agent-facing material (see `docs/design/project-template.md`); that is a *starting point*, not generated framework internals. |
| An `Artisan` equivalent | the same answer: the useful part is command dispatch and lifecycle, not code generation. |

Two entries are deliberately **not** planned as framework counterparts:

- **Queues with a broker.** In-process by default, because there is no broker to
  connect to and the bus already covers fire-and-forget. Durable delivery is
  `src/queue`'s job and stays a separate library.
- **A cache facade over drivers.** The cache is a RESP server on the reactor, not
  a facade over a third-party store.

## Deferred and rejected

Recorded so the reasoning is not re-derived. Detail goes in `docs/research/`
when a decision is actually made.

- **macOS reactor backend.** *Decided: macOS is supported.* FPC binds
  `FpPoll`/`TPollFd` in `BaseUnix`, so a POSIX `poll` driver is the portable
  baseline and macOS works on day one with **no bindings to write**. Linux uses
  epoll behind the same `IIoMultiplexer` seam. FPC does **not** bind `kqueue`
  (verified: no `kevent` in the installed unit tree), so kqueue is a later
  optimisation to lift macOS from "works" to "meets the 10k floor" — `poll`'s
  O(n) per wakeup is the gap. See `docs/design/io-multiplexer-driver.md`.
- **`select()` as a fallback.** Rejected: `FD_SETSIZE` caps it at 1024
  descriptors on most systems, below our per-thread target. `poll` has no such
  ceiling.
- **Coroutines as a language feature.** The Async Core supplies futures,
  observables, schedulers and cancellation. What it does *not* supply is a
  reactor, and no fiber/stack-switching coroutine library exists in the RTL.
  Deferred until the reactor proves the continuation model is insufficient.
- **`MergeAll`-style nested-generic operators.** FPC 3.3.1 forbids a generic
  inside a generic as a type; the reference project already hit this wall and
  it will constrain any combinator we add.

## Conventions for this document

- A feature is listed when it is *planned*, and moves rows only when its
  `FEATURE.md` exists.
- The order is a dependency order. Parallel work is possible within a tier, but
  crossing a tier boundary usually means the lower feature's contract is not
  settled yet.
- This file is the index; `docs/features/FEATURES.md` is the status board.
