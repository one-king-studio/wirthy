# Architecture

The framework is a set of extractable libraries. This document is the contract
for how they may depend on each other, and why.

## The one-way rule

Every directory under `src/` is a library root and is its own `-Fu` path. The
rule:

> A library may use the libraries **above it** in the list below, and nothing
> below it. `src/async` is leaf-most and uses nothing of ours; `src/server` is
> top-most and may use anything.

**The order itself is in `wirthy.mk`, as `WIRTHY_LIBS`, and nowhere else.** It
is the build's `LIBDIRS`, the gate's table (`tests/TestArchitecture.pas` reads
it), and a consumer's closure source. Do not copy it into prose — three copies
is how `src/net` came to be missing from this document while the build and the
gate both had it.

```
    src/async      Async Core (first-party)   uses: nothing of ours
    src/support    leaf helpers               uses: nothing of ours
    src/net        the reactor core           uses: async, support
    src/container  DI / service container     uses: support
    src/work       offload pool               uses: async, container
    src/config     configuration              uses: support
    src/log        structured logging         uses: async, container, config
    src/events     event bus (local + IPC)    uses: support, log
    src/cluster    process supervisor         uses: net, events, log
    src/cache      cache contract             uses: support, log
    src/queue      jobs and workers           uses: support, log, events
    src/validation rules, validator           uses: support
    src/storage    filesystem abstraction     uses: support, log
    src/database   connection, query, migrate uses: support, log, storage
    src/session    session store              uses: support, storage
    src/auth       authentication, guards     uses: support, session
    src/view       template rendering         uses: support
    src/http       request/response/routing   uses: support, net, container, log
    src/server     the HTTP server app        uses: http, cluster, log, config
```

**This ladder is the plan's shape** — see `docs/design/batteries-and-drivers.md`.
The core framework libraries are **cache, queue, cluster and validation** (they
plug into the reactor); everything else is a **driver**. `src/cluster` sits BELOW
`src/http` deliberately: the topology (fork, bus pairs, shared listener, reap) is
protocol-agnostic and the HTTP reactor is only one worker it can host. `src/work`
is above `container` because its only dependencies are the Async Core and the
service container — a driver that may not touch `src/http` can still offload
blocking work. `src/validation` is pure over the serializer, so it sits above
`storage`/`database` where nothing can tempt it into a database dependency.

**`src/events` is a BUS, not a Laravel dispatcher.** It is an event bus with a
buffer, owned by the main process: the main process and every worker can publish
to it and listen on it, and its job is to locate registered listeners and invoke
them. Local (in-process) and IPC-backed implementations share one registration
API; cross-server fan-out latches onto the same seam later but needs P2P and is
out of scope for now. Delivery at this layer is **at-most-once** — non-blocking
publish, drop and count on overflow. Guaranteed handling is `src/queue`'s job.

It sits ABOVE `src/log` because it logs. The order below previously listed
`events` before `log` while declaring `events uses: log`, which the
`TestArchitecture` one-way check rejects (`Target > Own`). Nothing failed only
because the directory was empty; the first `uses Log` in a dispatcher would have
turned `make check` red.

**Naming collision, stated because it has already caused confusion.** "Events"
means three different things here, and the next reader will conflate them:
reactor callbacks (`OnReadable`, `OnTurn` — `src/net`), application publish and
subscribe (this library), and durable job dispatch (`src/queue`).

The order is a topological sort: a library only ever points *up* the list. That
is what makes each one liftable — `src/http` does not know a server exists, and
`src/container` does not know HTTP exists.

**`src/async` is special.** It is **first-party** — designed after GocciaScript's
async machinery (MIT) and re-implemented here against the FPC RTL, and owned and
maintained in this repository (see `docs/features/Async_Core/`). It must remain a
leaf: it may not `uses` any wirthy unit, ever. The `make async-isolation` gate
compiles it alone, so a violation is a build failure rather than a code-review
finding.

## Why this rule and not fewer directories

The temptation is one `src/` with sixty flat units, which is how the reference
project looks after two years of growth — and it is why its `src/http`-equivalent
code cannot be lifted out. The cost of a directory is one line in the `FU`
variable. The cost of tangled dependencies is that a test needs a socket, a
server, and a thread pool to exercise the router.

The payoff, concretely:

- A routing test builds a router and calls `Dispatch` — no socket, no thread.
- The query builder is testable against a fake connection.
- A module can be extracted into `deps/` or a separate package without untangling.

This is the Ponytail ladder applied to structure: the smallest *shape* that keeps
the options open, because the shape is the expensive thing to change later.

## Enforcement

`docs/` conventions erode. The one-way rule is enforced two ways:

1. **The build.** Each library is a separate `-Fu` root, so a unit that names
   the wrong path does not resolve. This catches "not listed"; it does not catch
   "listed but the wrong direction", because all the roots are on one search
   path — as they must be, or FPC cannot find anything.
2. **A test.** `tests/TestArchitecture.pas` reads each `.pas` under `src/`,
   extracts its `interface`-section `uses` clause, and asserts every cross-
   library `uses` points *up* the list. It is a text check, not a compile — the
   compiler cannot express "direction". This is the check that actually holds
   the line, and it is why the rule is stated as a list with an order rather
   than a diagram.

The test's own table is the source of truth for the order; `AGENTS.md` and this
document describe it, and the test fails the gate if they drift.

## The server as entrypoint

`apps/server/` is the "server" the framework is built around: the process
entrypoint that wires the container, loads configuration, boots the kernel in
`src/server`, and exits with a status. It stays thin on purpose.

`src/server/` holds the kernel: the reactor (epoll), the connection lifecycle,
and the accept loop. It is the only library that owns threads and sockets, so
everything below it stays synchronous and testable. The Async Core supplies the
executor, the schedulers, the futures and the cancellation that make the reactor
possible; the server supplies the I/O readiness.

## Grading a new dependency

Before adding an edge, ask the Ponytail question: does the lower library
actually need the higher one, or does it need *data* the higher one happens to
produce? Pass a value, not a dependency. A `src/http` handler that needs the
logger takes an `ILogger` interface it can be handed — it does not `uses
src/log`'s concrete type. Interfaces point up; concrete types point at the thing
that owns them.
