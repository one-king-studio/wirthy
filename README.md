# Wirthy

**An AI-native runtime and framework for Free Pascal.**

**One binary. No package manager, no installer, no runtime dependency.** A
non-blocking reactor that holds **10,000 concurrent connections on a single
thread** — and on the same loop, in the same process, a **RESP cache server**, a
**durable queue**, a **cross-process event bus** and a **logger**. HTTP is one
tenant of the reactor, not its landlord.

A **1.66 MB** binary, with no external service to install.

```sh
make release
./build/release/bin/wirthy-server --port 8080
```

---

## What it does, measured

Every figure below is reproducible from the record in
[`docs/research/benchmarks.md`](docs/research/benchmarks.md) — all by a
`make bench` phase except the one marked †.

| | |
| --- | ---: |
| **10,000 connections, one thread** | **0 failures**, 31.8 MB (~3.2 KB/conn) |
| Requests/sec, constant route, 1 worker | **82,761** |
| Requests/sec, 2 / 4 workers | **160,534** / **196,027** |
| Requests/sec, **6 workers** (peak) | **335,466** |
| **TLS** at 10,000 connections, one thread | **0 failures**, 279.6 MB |
| TLS cost per request | **−25%** |
| **Cache** — RESP, 20 commands, RESP2/RESP3 | **78,541** req/s on `/cache` 1 KiB |
| **Cache at 8 workers**, pipelined SET † | **2.04 M** cmd/s |
| **Queue** — durable, SQLite/WAL | **48.2k** push/s in-process |
| Queue `BPOP` wakeup, push → parked consumer | **p50 164 µs** |
| **Cache-fill gate** — stampede coalescing | **1 producer run** instead of **64** |
| Release binary | **1.66 MB** |

† from the Redis / Go / Node comparison, which is a separate measurement rather
than a `make bench` phase. The queue and cache-fill rows are phases 7 and 8.

---

## The bet

Node proved in 2009 that one event loop could hold more connections than a room
full of threads — and every language since has added cooperative concurrency in
response. That model is now the default for anything that waits.

Wirthy takes it natively compiled, and makes it **protocol-blind**: nothing in
`TReactorCore` knows what HTTP is. A web server, a RESP cache, a database, an
event bus all sit on the same loop.

And it rides on Pascal — a language built to be *understood*. When more code is
written by machines, the scarce resource is a human able to read it.

Three consequences:

- **The reactor is the product.** Accept, slot table, multiplexer, protocol
  dispatch — and zero references to requests or headers.
- **Infrastructure is the feature.** Clustering is not a process manager bolted
  on: the supervisor is itself a reactor. One thread does 10,000 connections, so
  scaling is adding processes.
- **Batteries you do not have to buy.** No Redis, no broker, no sidecar: cache,
  queue, events and logging are libraries in the same binary.

---

## One binary, the whole stack

Most systems stitch infrastructure together from outside: a Redis for the cache,
a broker for the queue, a Postgres for the data. That is a lot of moving parts —
and most applications need none of it.

| Library | What it is |
| --- | --- |
| `src/cache` | **A RESP server on the reactor.** 20 commands, RESP2/RESP3, TTLs on an injected clock, a hard byte bound enforced by refusal, a sampled-LRU eviction waterfall, and a disk/hybrid tier on vendored SQLite (WAL). `redis-cli` talks to it. **Zero `http` dependency** — a compile gate proves it. |
| `src/cache` fill gate | **Stampede protection, as a library primitive.** On a miss, one caller produces the value and every concurrent caller parks and is answered from the same fill — **1 producer run where a naive route makes 64**. |
| `src/queue` | **A durable work queue** on the same reactor: at-least-once delivery, visibility leases, delayed retry, dead-letter, and a **blocking pop that parks the connection** (no thread, no poll). |
| `src/events` | **A cross-process event bus** — one socketpair per worker, routed by a supervisor that is itself a reactor. At-most-once, drop-and-count. |
| `src/log` | **Fire-and-forget logging** — a bounded queue drained once per reactor turn, so no sink ever runs on the loop's stack. |
| `src/cluster` | **Fork, shared listener (`SO_REUSEPORT`), worker supervision and restart** — protocol-agnostic, so a cache or a queue clusters without HTTP. |
| `src/net` + `src/http` | The reactor core and HTTP: parser, router (**104 ns/match, flat to 10k routes**), middleware, lifecycle, WebSocket, TLS as a protocol decorator. |

The same loop that serves HTTP carries the cache, the queue and the bus. Own all
of it, and the pieces stop being services and become **libraries in the same
binary**.

The end state is a **single deployable**: the server, the cache, the queue, the
bus, the logger — and, on the same vendored SQLite, the data. That covers **80%+
of the applications that exist** with no external service to install.

This is the Cloudflare move — dogfood your own platform — applied to a single
binary.

---

## What works today

| | |
| --- | --- |
| **Reactor core** — accept, slots, epoll/poll, protocol seam | ✔ |
| **HTTP** — parser, router, middleware, lifecycle, streaming | ✔ |
| **TLS** — mbedTLS, a decorator around the protocol; every body goes through a bounded buffer | ✔ |
| **WebSocket** — RFC 6455 framing, reassembly, UTF-8 validation, 17 compliance tests | ✔ |
| **Clustering** — `SO_REUSEPORT`, supervisor-as-reactor, worker restarts, a SIGCHLD self-pipe | ✔ |
| **Serialization** — `TSerializable` with RESP3, JSON and TOML codecs | ✔ |
| **Contract** — the runtime schema of a value: composable, checkable, coercing data | ✔ |
| **Data frame** — columnar row set with transforms and JSON encoding | ✔ |
| **Cache** — the RESP server, memory + SQLite disk tier, eviction waterfall, sharding | ✔ |
| **Cache fill gate** — stampede coalescing (1 producer run vs 64) | ✔ |
| **Queue** — durable, leased, retrying, dead-lettering, blocking pop | ✔ |
| **Event bus** — cross-process, supervisor-routed | ✔ |
| **Logging** — fire-and-forget, bounded queue, per-turn drain (`Log_Core` library + `TLog` facade) | ✔ |
| **DI container / config / routing** — scopes, boot-time resolution | ✔ |
| **Database** — Postgres and MySQL wire protocols on the reactor, TLS, the RSA public-key exchange, a bounded pool | ✔ |
| **Storage, session, auth, views** | next — see [`ROADMAP.md`](ROADMAP.md) |
| **The harness** | next — see below |

**1,492 tests**, plus a leak gate, three isolation gates (the async core, the
cache and the queue each compile with only their own dependencies) and a boot
smoke that starts the real binary — all under one command: `make check`.

---

## The road to parity

- **Already ahead:** the concurrency model, clustering, and the battery set.
  Neither Laravel nor a thread-per-request server gives you 10,000 connections
  on one thread — or a RESP cache, a queue and a bus in the same binary.
- **Parity planned:** database access, auth, sessions, storage, views,
  validation. See [`ROADMAP.md`](ROADMAP.md).
- **Ahead on a new layer:** the harness. Nothing comparable exists in either
  ecosystem.

---

## What we are not building

**No ORM. No query builder. No models.**

An ORM existed to save a human from typing SQL. That trade made sense when SQL
was a separate skill; it does not now. An agent writes the query you need — and it
writes the *good* query: the right index, the covering index, the `EXPLAIN` plan.
No ORM has ever been optimised to the level a hand-written query can be, and a
framework that hides the query behind a fluent API is hiding what costs money.

Where an abstraction removed a *human* limitation, we keep it. Where it existed
only to save typing, we do not. For the ORM-shaped world, **mORMot2** is excellent
and years ahead on it.

---

## Getting started

```sh
make release
./build/release/bin/wirthy-server --port 8080

make bench    # the complete benchmark set — ten phases
make check    # tests, leak gate, isolation gates, boot smoke
```

A route is one line:

```pascal
FRouter.Post('/json', ActJson);

function TDemoApp.ActJson(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  AResponse.SetHeader('Content-Type', 'application/json');
  AResponse.SetBodyText('{"ok":true}');
  Result := True;
end;
```

Streamed bodies, static files served through a bounded buffer, an offload hook
for work that must not block the loop, and **a handler that answers LATER** — the
seam the cache-aside route uses — are in [`docs/features/`](docs/features/).

---

## The architecture in one rule

> A library may use the libraries **above it** in a list, and nothing below it.

**Nineteen libraries, one direction**, enforced by a test that parses every
`uses` clause. The payoff: `src/http` lifts out with no server, `src/events` runs
with no HTTP, `src/cache` compiles with no HTTP in its closure, and the async core
is compiled alone to prove it depends on nothing of ours.

---

## The harness

*Planned — not built yet.*

A **pluggable harness inside the runtime**: hooks into connections, the event
bus, the cluster and the lifecycle, plus a control channel. Not middleware — a
control surface over the whole runtime, so an AI can live *inside* your
application rather than watch it from a distance.

It is **not HTTP-shaped**. The harness exists for any non-blocking Pascal
application: a cache, a database, an event bus, a web server. The seams it hooks
are the ones the runtime already has, and HTTP is one tenant among them.

The shape, to be settled in a specification first:

- **A harness registry** — modules register as services in the container, not as
  a special case.
- **Hooks on seams that already exist** — the event bus is the general one:
  subscribe to what happened, publish what matters. For an HTTP application, the
  lifecycle stages come too (`TSubject<TRequestStage>` fires `received → matched
  → handling → responded → followup → completed` exactly once per request).
- **A control channel** — a unix socket or a route, so an agent can attach,
  subscribe and issue commands.
- **Pluggable, not privileged** — a minimal runtime does not pay for it.

---

## Where to read next

| You want to… | Read |
| --- | --- |
| Understand where this is heading | [`docs/design/vision.md`](docs/design/vision.md) |
| See why it is a runtime, not a framework | [`docs/design/runtime-not-framework.md`](docs/design/runtime-not-framework.md) |
| See what exists, is specified, or is planned | [`docs/features/FEATURES.md`](docs/features/FEATURES.md) |
| Know the dependency rule | [`docs/guidelines/architecture.md`](docs/guidelines/architecture.md) |
| Check a performance claim | [`docs/research/benchmarks.md`](docs/research/benchmarks.md) |
| Know what is planned and in what order | [`ROADMAP.md`](ROADMAP.md) |
| Work on the code | [`AGENTS.md`](AGENTS.md) |

---

## Why Pascal, and the name

**Reviewability is the bottleneck now.** AI writes more code than anyone can read;
a language designed for comprehension is worth more than one designed for
cleverness. Pascal is explicit, readable, has no pointer-arithmetic surprises, and
compiles to one native binary. C++ and Rust are excellent — neither is optimised
for a non-author reading AI-written code at speed.

**Named after Niklaus Wirth** — Pascal's designer. His 1995 essay *A Plea for Lean
Software* reads like a manifesto for this project:

> "Software is getting slower more rapidly than hardware becomes faster." —
> Wirth's Law (he attributed it to Martin Reiser)

> "The art in engineering is not so much to make something very complicated. The
> art is to make a complicated problem simpler."

> **Power through simplicity, simplicity through generality.**

That is the standard this project is held to, and it is measurable here: a
**1.66 MB** binary serving **10,000 connections on a thread**, a dependency order
enforced by a test rather than a convention, no ORM and no scaffolding —
abstractions that save typing rather than remove a limitation.

The same essay noted the industry prefers "20% design, 80% debugging" because it
ships sooner. This project is spec-first for that reason: nothing is built until
its `FEATURE.md` exists, and nothing is done until the gate passes.

---

## License

**MIT** — see [`LICENSE`](LICENSE). Use it, change it, ship it; keep the notice.

Two dependencies are not ours, both fetched into `deps/` rather than committed:
**mbedTLS 3.6.7** (TLS, dual-licensed Apache-2.0 OR GPL-2.0-or-later — choose
either) and **SQLite** (the public domain amalgamation, for the cache's disk tier
and the queue). Everything else in `src/` is this project's own code, including
the Async Core (see below).

The Async Core (`src/async/`) was designed after GocciaScript's async machinery
(MIT) but is a re-implementation against the FPC RTL, not a derivative work —
it shares no code with it.
