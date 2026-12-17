# Feature: Cache (a RESP server on the reactor)

**Status:** planned — `FEATURE.md`, `Cache_v1.SPEC.md` and `Cache_v1.TODO.md` only. No code.

## Overview

A **cache server that speaks RESP** and runs on `TReactorCore`, with no HTTP
anywhere in its dependency closure. It holds byte keys and byte values in one
in-process store, answers the small set of commands a cache client actually
sends, expires keys on a TTL, and refuses writes rather than growing past a
memory bound.

It is the **first non-HTTP protocol on the `IConnectionProtocol` seam** — the
second thing to sit on the reactor after HTTP, and the first to get there
without an HTTP server above it.

## Problem Statement

There is no cache. A runtime that ships no package manager and no broker cannot
tell an application to "just use Redis": `docs/design/batteries-and-drivers.md`
names `cache` as one of the four **core framework libraries** — the ones that
ship with us and plug into the reactor — and the plan's stated test of the whole
structure is this feature:

> Build the cache next. If the cache needs anything from `http` to run, the
> structure is wrong.

So this is two deliveries at once:

1. A cache an application can actually use (sessions, page fragments, rate
   counters, the thing every web app reaches for).
2. The proof that the reactor is protocol-agnostic in practice and not just in
   its unit tests. `TReactorCore` is already HTTP-free (asserted by
   `Wirthy.NetReactorCore.Test.TheCoreCarriesNoHttpDependency`), and
   `Wirthy.ClusterSupervisor` is already worker-agnostic. Nothing has yet run on
   both without `src/server`.

**Rung 1 of the Ponytail ladder, asked honestly:** does this need to exist?
Yes — and it is already planned, already slotted (`src/cache` is an empty
directory with a `.gitkeep` in `wirthy.mk`'s order), and the framing is not the
cost. But the *size* is a real question, and the answer this feature commits to
is small: **one store, twenty commands, no persistence, no eviction, no
replication.** A cache that tries to be every Redis command is out of scope
below.

**Rungs 2–6 already hold for most of it.** The codec exists and is complete
(`docs/features/Serialization/`), the seam exists, the reactor exists, the
cluster supervisor exists. What remains is the store, the command layer, and the
wiring — see *Prior Art & Reuse* in the SPEC.

## Goals

- A RESP server that a stock client (`redis-cli`, `redis-py`, `go-redis`) can
  talk to, over RESP2 and RESP3, with no client-side shims.
- **Zero dependency on `src/http`** — proven by a compile gate, not by assertion.
- One store mutated on the **reactor thread only**: no locks, no worker pool.
- A memory bound that is **enforced by refusal**, auditable, and never silent.
- Expiry that is correct on read and eventually reclaims unread keys, without a
  background thread and without an O(n) scan per command.
- A protocol driver that is **byte-testable**: feed it bytes, assert on the bytes
  it produces, no socket, no thread.

## User Stories

- As an application developer, I want to set a key with a TTL and read it back
  later, so that I can cache a session or a rendered fragment without vendoring
  Redis.
- As an application developer, I want the same client library everyone already
  knows to work against it, so that I do not write a bespoke client.
- As an operator, I want the cache to refuse writes at a configured memory bound
  rather than be OOM-killed, so that the failure mode is a `-OOM` reply and not
  a dead worker.
- As an operator running `--workers 4`, I want the cache to run as a cluster
  worker without the HTTP server being involved, so that a cache deployment is
  not an HTTP deployment with a cache bolted on.
- As a test author, I want to drive the store with a clock I supply and the
  driver with a byte array, so that expiry and framing are unit tests and neither
  needs a sleep or a socket.

## Acceptance Criteria

### Functional Requirements

- [ ] The store holds byte keys and byte values, binary-safe (embedded NUL,
      high bytes, CRLF keys and values round-trip).
- [ ] `GET`/`SET`/`DEL`/`EXISTS`/`INCR`/`DECR` behave as documented in the SPEC
      table, including `SET ... EX|PX|NX|XX`.
- [ ] `EXPIRE`/`PEXPIRE`/`TTL`/`PTTL`/`PERSIST` give Redis-compatible TTL
      semantics, including `-2` for a missing key and `-1` for a key with no
      TTL, and `EXPIRE key 0` deleting the key.
- [ ] An expired key is **indistinguishable from a missing key** on every read
      path, immediately (no waiting for the sweeper).
- [ ] `DBSIZE` and `INFO` report live state; `INFO` never leaks a key name or a
      value.
- [ ] A RESP2 client that never sends `HELLO` works; a client that sends
      `HELLO 3` gets RESP3 replies.
- [ ] The driver answers a malformed frame with `-ERR Protocol error: ...` and
      closes the connection; one bad client never affects another connection.
- [ ] An unknown command, wrong arity and a syntax error each get the documented
      error reply and leave the connection **open and in sync**.
- [ ] A `QUIT` reply is delivered **before** the connection closes.
- [ ] The cache runs as an `IClusterWorker` with no `src/http` in its closure,
      and the isolation gate proves it by compiling and running with the
      `wirthy-fu,cache` closure only.
- [ ] The store is mutated on the reactor thread only. No lock, no critical
      section, no second thread anywhere in `src/cache`.

### Non-Functional Requirements

- [ ] **Memory is bounded and enforced**: a write that would exceed
      `MaxBytes` is refused with `-OOM` and the store is **unchanged** (no
      partial application). Reads and deletes are still allowed at the bound.
- [ ] **No unbounded buffer**: the input buffer is capped (`CacheMaxBufferedCommandBytes`
      = 64 KiB) and an overrun is a protocol error, not an allocation. Pending
      output per turn is capped (`CacheMaxOutputBytes` = 4 MiB).
- [ ] **No allocation on a store hit**: `GET` returning a hit allocates nothing
      (the reply path encodes a view over the store's own bytes — see the SPEC).
- [ ] **Every buffer the driver keeps shrinks back** once it is empty and above
      the retain threshold, so an idle connection does not hold an empty 4 MiB
      buffer.
- [ ] No exception crosses the `IConnectionProtocol` seam; an internal failure
      becomes `-ERR internal error` plus a log record and a counter.
- [ ] `make check` green, including the heaptrc leak gate (the store owns raw
      blocks; the gate must see them freed).
- [ ] Linux (epoll) and macOS (kqueue).

## Success Metrics

### Quantitative

- Unpipelined `GET`/`SET` on loopback from a single connection: **≥ 100,000
  commands/s** per worker, single-threaded. *Target to be measured in the DONE
  phase; recorded there with the harness that measured it.*
- Pipelined (batches of 64) on loopback: **≥ 500,000 commands/s** per worker.
- A store hit is **O(1)** (one hash probe, one key compare) and allocates
  nothing; a store miss allocates nothing.

### Qualitative

- The command surface is small enough to read in one page and to test
  exhaustively — every command has arity, error and boundary tests.
- An implementer can add a command (say `GETSET`) by adding one branch to the
  dispatch and one test, without touching the store or the framing.

## Constraints

### Technical

- Must build with Free Pascal 3.3.1, `{$mode delphi}`, and compile under `-Sew`
  (warnings are errors): every `case` on an enum is explicit, no bare `else`.
- The one-way rule: `src/cache` is index 9 and may use `async`, `support`, `net`,
  `container`, `work`, `config`, `log`, `events`, `cluster` — and **never**
  `http` (index 17) or `server` (index 18). `tests/TestArchitecture` enforces the
  direction; the isolation gate proves the closure.
- `cthreads` first in any program, `TDictionary.AddOrSetValue` (not the setter)
  where a dictionary is used, no managed records in flat arrays or `FillChar`'d
  state.
- No new external dependency. No `deps/` addition.

### Business / Time

- This is spec work: nothing here is implemented. The plan is
  `Cache_v1.TODO.md`.

## Dependencies

### Internal

| Depends on | For |
| --- | --- |
| `src/support/Wirthy.Resp.pas` | the whole codec — decode and encode. **Not rewritten.** |
| `src/support/Wirthy.Serializable.pas` | the value model the codec produces and consumes; gains one documented view constructor |
| `src/support/Wirthy.Slice.pas` | `TSlice` for keys, values and byte views; `SliceEqNoCase` for command names |
| `src/support/Wirthy.Arena.pas` | the per-call arena the decoder allocates from |
| `src/net/Wirthy.NetProtocol.pas` | `IConnectionProtocol` — the seam the driver implements |
| `src/net/Wirthy.NetReactorCore.pas` | `TReactorCore`, `TCoreConfig`, `OnTurn`, `AdoptListener` |
| `src/cluster/Wirthy.ClusterSupervisor.pas` | `IClusterWorker` — how a deployment clusters a cache without HTTP |
| `src/log/Wirthy.LogFacade.pas` | `TLog` for the few things worth saying |
| `src/events` | only because `IClusterWorker` names `TWorkerBus` and `IBus` |

### External

- None. No `deps/` unit, no OS facility beyond sockets (already in `src/net`).

### Prerequisites owned by other libraries

Three small additions the cache needs from `src/net` and one from `src/support`.
They are listed with file and function names in the SPEC (`Prerequisites`) and as
Phase 0 of the TODO:

1. `TReactorCore` must honour `paClose` when output was queued in the same turn
   (it currently drops the action and leaves the socket open). HTTP works around
   this in `src/server`; the cache has no HTTP reactor above it.
2. `TReactorCore` must give a protocol one `OnData(SliceEmpty)` after a flush
   drains, so buffered pipelined commands make progress.
3. `Wirthy.NetListen` must be able to bind loopback, so a cache with no auth can
   be safe by default.
4. `Wirthy.Serializable` needs a documented non-copying `vkBytes` view, so a
   `GET` reply does not memcpy the value.

## Risks

- **Risk:** the store's hash table is written here rather than reused.
  *Mitigation:* it is ~80 lines of POD records; `TDictionary` cannot be used
  because its `string` key allocates on every lookup and it offers no resumable
  cursor for the bounded expiry sweep (argued in the SPEC). The test suite covers
  growth, delete, and rehash.
- **Risk:** the three `src/net` prerequisites are prerequisites — if they are not
  done, `QUIT` and pipelined commands stall, and the socket test hangs.
  *Mitigation:* they are Phase 0 of the TODO, each with a failing test named,
  and the existing HTTP precedent (`CloseAfterWrite`, the empty-slice drain) is
  cited so the fix is a copy of a known-good shape.
- **Risk:** "cache" scope creep into lists, hashes, pub/sub, persistence.
  *Mitigation:* the out-of-scope list is explicit and the FEATURE says why each
  is deferred.
- **Risk:** expiry was implemented with a background thread. *Mitigation:* the
  SPEC states the store is mutated on the reactor thread only and that expiry is
  lazy-on-read plus a bounded per-turn sweep; a lock in `src/cache` is a spec
  violation.

## Out of Scope

Explicitly, for v1:

- **Data types other than byte strings.** No lists, hashes, sets, sorted sets,
  streams, bitmaps, HyperLogLog, geo. One value type: bytes.
- **Persistence.** No RDB, no AOF, no `SAVE`/`BGSAVE`. A restart is an empty
  cache. This is a cache.
- **Eviction policies.** No LRU/LFU/random, no `maxmemory-policy`. The bound is
  enforced by refusing writes. (Eviction is named in *Future Considerations*.)
- **Replication, clustering across machines, failover, gossip.** `src/cluster`
  forks workers on one host; that is not replication.
- **Pub/sub, keyspace notifications, `WAIT`.** `src/events` is the bus and it is
  a different mechanism; a cache subscriber is a later feature.
- **Transactions** — `MULTI`/`EXEC`/`WATCH`, Lua `EVAL`, `SELECT` (one database).
- **`AUTH`, ACLs, TLS.** No auth in v1; the consequence is that the cache binds
  loopback by default and exposing it is an explicit opt-in.
- **Inline commands** (`GET foo\r\n` with no RESP framing). RESP arrays of bulk
  strings only.
- **`KEYS`, `SCAN`, `RANDOMKEY`, `SORT`** — anything O(n) on the reactor thread.
- **`SUBSCRIBE`/`MONITOR`** and server-side `CLIENT` management.
- **An application entrypoint** (`apps/cache`). The gate program lives in
  `examples/`. A binary is a separate decision.
- **Wiring into `apps/server`.** The HTTP server application does not gain a
  cache in this feature.

## Future Considerations

- **Eviction** (LRU with a sampled approximation, or `allkeys-lru`) once refusal
  is observed to be the wrong policy in practice.
- **An incremental rehash** across turns, if a 1M-key rehash shows up as a loop
  stall. Marked as a `ponytail:` ceiling in the SPEC.
- **Zero-copy decode** of the command arguments straight into the store's block.
- **`GETSET`/`SETNX`/`APPEND`/`STRLEN`/`GETRANGE`** — the rest of the string
  family, each a dispatch branch.
- **Keyspace notifications on the event bus** (`src/events`) so a cluster can
  invalidate.
- **TLS** by wrapping the driver in `TTlsProtocol` — no cache change needed, which
  is the point of the decorator.
- **A `apps/cache` binary** and a ConfigStore-backed settings record.

## Notes

**ICE score:** Impact **8** (a cache is table stakes for the framework, and this
is the plan's own structural proof), Confidence **9** (the codec, seam, reactor
and cluster worker all exist and are tested; the remaining work is one store and
one dispatch table), Ease **7** (small, self-contained, byte-testable; three
small `src/net` prerequisites are the only friction). **ICE = 8.0.**

Related reading: `docs/design/batteries-and-drivers.md` (why this is next),
`docs/design/runtime-not-framework.md`, `docs/features/Serialization/` (the
codec this reuses), `docs/features/Events/Events_v1.SPEC.md` (the nearest
precedent — a library that had to be careful about what it is not).
