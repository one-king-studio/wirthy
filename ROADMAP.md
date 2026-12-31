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
  the one-way rule at step two. The **build order is the core-libraries-first
  split** in `docs/design/batteries-and-drivers.md`: the core framework libraries
  (cache, queue, cluster, contract) plug into the reactor and ship with us;
  everything else is a driver. **`contract` and `events` are done** and `cache` and
  `queue` are done, so the live order is `cache → queue → cluster →
  database wire protocols (Postgres, then MySQL) → contract → storage →
  session → auth`. **`Contract` is DONE** (closed 2026-12-28: `src/contract/
  Wirthy.Contract.pas` + `Wirthy.Contract.Frame.pas`, 57 tests, both the
  runtime schema and the frame bridge). It was a **library of its own** —
  contracts, the runtime schema of a `TSerializable` value — and it *is* the
  runtime typing (decision 23, 2026-12-26). **`Storage` is DONE** (`f81dd0c` the
  contract + local driver, `4603207` the SQLite driver; 22 settled decisions,
  28 tests, `make check` green) — the next feature is `session`.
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
   4–8 KiB). **Throughput is measured too** — `make bench` runs eight phases and
   `docs/research/benchmarks.md` is the complete record: 82,321 req/s on
   `/health` at one worker, 313k at 6 workers, 10,000 connections on one thread
   with 0 failures and ~2.8 KB/connection, TLS at −28.5%. The claim is a gate
   that can fail, not a promise.

## Tier 0 — Foundation (done)

| Item | State |
| --- | --- |
| Directory skeleton, one-way dependency rule | done |
| Build/test/leak/isolation gates (`make check`) | done |
| Async Core first-party, isolated | done |
| `TestArchitecture` enforcing the one-way rule | done |
| Per-connection memory calibration | done |
| Spec-chain templates and guidelines | done |

## Tier 1 — The minimum that serves a request (done)

**All of it is built and measured.** The names below are the feature rows on the
status board (`docs/features/FEATURES.md`); `Io_Reactor` landed as `Net_Core` +
`Tcp_Server`, and `Http_Foundation` is the directory behind the `Http_Message`
row.

| # | Feature | Why here | State |
| --- | --- | --- | --- |
| 1 | `Service_Container` | every feature resolves through it | done |
| 2 | `Configuration` | env + config files; the server cannot boot without it | done |
| 3 | `Http_Foundation` | request, response, headers, cookies, status | done (`Http_Message`) |
| 4 | `Routing` | verbs, path params, middleware binding | done |
| 5 | `Io_Reactor` | epoll, connection lifecycle, **10k/thread**, benchmark | done (`Net_Core`, `Tcp_Server`) |
| 6 | `Server_Kernel` | boot, middleware pipeline, graceful shutdown | done |

The reactor was where the two targets were won, and they were: 10,000
connections on one thread at ~2.8 KB/connection, and 82k req/s on a constant
route. The rest of the network stack shipped alongside it and is `done` on the
board: `Request_Lifecycle`, `Async_Io_Bridge`, `Tls`, `Tcp_Client`,
`Http_Protocol`, `WebSocket` — plus, below HTTP, `Async_Core`,
`Arena_Allocator`, `Slice` and **`Serialization`** (the POD value model
`TSerializable` with RESP3, JSON and TOML codecs), which is the framing both the
event bus and the cache are built on.

## Tier 2 — The batteries

What the framework must supply because there is no package manager, not because a
web framework conventionally has it.

**The split is the build order** — see `docs/design/batteries-and-drivers.md`.
The **core framework libraries** are the ones that plug into `TReactorCore` and
ship with us; everything else is a **driver** to something external. Build the
core first: the framework *is* those libraries running in our reactor.

### Core framework libraries (build these first)

| Feature | State | Notes |
| --- | --- | --- |
| `Caching` | **done** | the RESP server on `TReactorCore` — `src/cache`, plus the **cache fill gate** (`TCacheFill`, stampede coalescing) |
| `Queues` | **done** | `src/queue` — durable, leased, retrying, dead-lettering, a blocking pop that parks the connection |
| `Cluster` | **done** | `src/cluster` — the supervisor lifted out of `src/server`; protocol-agnostic. [FEATURE](docs/features/Cluster/FEATURE.md) · [SPEC](docs/features/Cluster/Cluster_v1.SPEC.md) |
| `Contract` | **done** | **contracts — the runtime schema of a `TSerializable` value**: composable, named, checkable data; no code generation, no static types. **It IS the runtime typing** (decision 23 in `docs/features/Data_Frame/DataFrame_v1.SPEC.md`) and **not a feature of the dataframe** — the frame carries a contract as metadata and validation maps it to a `TColumnKind` + a `TRowPredicate`. Formats (JSON, decimal, date, uuid) are checks, not new value kinds. `src/contract` (index 11), `support` its only dependency. **FEATURE + SPEC + TODO written** (`docs/features/Contract/`) — **done** (closed 2026-12-28: `src/contract/Wirthy.Contract.pas` + `Wirthy.Contract.Frame.pas`, 57 tests, `Wirthy.Contract.Test` and the live bridge in `TestPgLive`); regex and coercion are in scope, callbacks are not (a contract is pure data, with a text form). Was deferred 2026-12-23 behind the wire protocols and closed once they landed |
| `Events` | **done** | the event bus, `src/events` — supervisor-routed, drop-and-count |
| `Logging` | **done** | `src/log` — two halves: `Log_Core`, a foundation library (record, level, sink seam, dispatcher, four sinks; fire-and-forget, drained per reactor turn), and the `Logging` service plus `TLog` facade that applications call |

### Drivers (after the core)

| Feature | State | Notes |
| --- | --- | --- |
| `Database` | **building** | **the Postgres wire protocol, then MySQL** — speak the protocol directly on the reactor instead of binding a packaged client. Connection, migrations, **raw SQL** — no ORM, no query builder. See `docs/features/Database_Wire_Protocols/` |
| `Storage` | **done** | **the filesystem service**, `src/storage` (index 12, `uses: support`) — a driver: one contract for read/write/delete/rename/append/list/glob/stat/lock, a bounded streamed read, atomic write, path rules in one place. [FEATURE](docs/features/Storage/FEATURE.md) · [SPEC](docs/features/Storage/Storage_v2.SPEC.md) (22 decisions) · [DONE](docs/features/Storage/Storage_v2.DONE.md) — `f81dd0c` (contract + local driver, 21 tests) and `4603207` (SQLite driver, 7 more). 28 tests; `make check` green. Unblocks `session` and the `Database` row's deferred migrations |
| `Process` | **specced** | **run a host process** — `src/process` (proposed, above `support`): exit code, bounded capture, a timeout that kills the process group, a streamed stdout, stdin, a **PTY** (not an emulator), no shell by default. Over FPC's `fcl-process` and the RTL PTY primitives. [FEATURE](docs/features/Process/FEATURE.md) · [SPEC](docs/features/Process/Process_v1.SPEC.md). **No code yet** |
| `Sessions` | planned | cookie + store; needs http and storage |
| `Auth` | planned | guards, providers, password hashing |
| `Firewall` | **done** | **a live request gate** — `src/http` (index 17, a middleware link, no new ladder slot): rules that change without a recompile — `drop` (no bytes), `gate` (404/403/429/451/503), `redirect`, `delay`, `rate-limit`, `rewrite` (a new `TRequest` to `ANext`), `close-open` (an already-open socket, `/ws` included) — targeted by peer IP/CIDR, route, method, query/route parameter, header or principal, with per-rule expiry, an observe mode, a rule store in `storage`, and a reload that reaches every worker (a shared version counter in-family, a polled version key out-of-family). Default is **open for declared routes**; a rule narrows. [FEATURE](docs/features/Firewall/FEATURE.md) · [SPEC](docs/features/Firewall/Firewall_v1.SPEC.md) · [DONE](docs/features/Firewall/Firewall_v1.DONE.md). **33 tests**; `--firewall DIR` on the server. Not yet: the in-family shared version counter (`apps/server`'s) and the RESP rate counter (cluster phase) |
| `Views` | planned | template rendering, layouts, escaping |

**Everything above is done and gated except the `Database` row (what remains
there is a reactor-side consumer and migrations).** `Storage` is DONE too
(`specced` → shipped: `f81dd0c` + `4603207`, 28 tests) — **`session` is the
next feature**. `Contract` is DONE (contracts, the runtime typing, decision 23;
`src/contract`, 57 tests).
The reactor already drives outbound sockets (`IOutboundCall`), so speaking
Postgres and MySQL directly is what demonstrates it — and it is the driver
`src/database` has been waiting for. A packaged client would hide exactly the
capability the runtime is for.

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
- **RTTI for serialization or row mapping.** Measured here: the `Rtti` unit adds
  ~443 KB and cannot enumerate record fields in FPC 3.3.1 at all; `TSerializable`
  is a variant record, so there is nothing to reflect over; and the explicit
  `case V.Kind` arms are exhaustive, which `-Sew` checks and RTTI would not.
  See also the no-ORM stance above.
- **Database wire protocols (Postgres, MySQL) — LANDED (was deferred).** The
  reactor drives them (`IOutboundCall`, `NetTcpConnect`, TLS). The four blockers
  that once held this back are settled: the result crosses in the caller's own
  object rather than through `IOutboundCall`'s HTTP-shaped return, the outbound
  TLS upgrade runs in memory (`Wirthy.DbTls`) so a state machine that owns no
  descriptor can still do it, `TDbPool` is bounded, and the await model is the
  pool's. **Still open: migrations** (the framework side) and a reactor-side
  consumer that drives the pool. Any core types a database needs
  (date/datetime, decimal) are added to `TSerializable` **when a driver needs
  them**, not before.
- **Class-based DI via RTTI auto-wiring.** Deferred. The container resolves by
  explicit registration and is interface-driven; auto-wiring by type would cost
  the RTTI binary above for no caller that needs it.

## Live work not yet in a tier

- **`ServerHttpReactor` extraction — DONE (2026-12-23).** See
  `docs/features/Http_Reactor_Extraction/` (FEATURE · SPEC · DONE). The six
  steps landed; steps 3 and 4 came through `Http_As_Protocol`, which deleted the
  built-in HTTP byte path so `ServeRequests` is gone rather than moved and
  `TTlsProtocol` wraps every protocol. `src/server` is the loop and its plumbing.
  Residue, named rather than hidden: `TReactor.TryOutbound` and
  `ResetResponseState` have no callers, `FStreamModes`/`FStreamProducers` are
  write-only, and `TryOutbound` is the only reason the reactor still `uses
  Wirthy.HttpParser` — four small deletions, tracked separately.
  **The `Database` wire protocols landed** (Postgres and MySQL, both wire
  protocols, TLS, the RSA exchange, the pool and the outbound call) — see
  `docs/features/Database_Wire_Protocols/`. Open on that row: a reactor-side
  consumer that drives the pool, and migrations (deferred to the framework side).
  **`Contract` landed and closed** (2026-12-28): contracts, a library of its
  own, and per decision 23 it *is* the runtime typing. **`Storage` is DONE**
  (`f81dd0c` + `4603207`): the `IStorage` contract, the local driver and the
  SQLite driver, 28 tests. The next feature is `session`.

## Conventions for this document

- A feature is listed when it is *planned*, and moves rows only when its
  `FEATURE.md` exists.
- The order is a dependency order. Parallel work is possible within a tier, but
  crossing a tier boundary usually means the lower feature's contract is not
  settled yet.
- This file is the index; `docs/features/FEATURES.md` is the status board.
