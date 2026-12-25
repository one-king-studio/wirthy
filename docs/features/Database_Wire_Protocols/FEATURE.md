# Feature: Database Wire Protocols (Postgres, then MySQL)

**Status:** building — Phases 1–7 landed (Postgres and MySQL: framing, auth, TLS,
the RSA public-key exchange, queries, prepared statements, a bounded pool, both
reactor adapters, the outbound call, live tests). **Still open: a reactor-side
consumer that drives the pool, and migrations** (deferred to the framework side).
See `DatabaseWireProtocols_v1.TODO.md` for the per-phase landing notes.

## Overview

**Speak the database wire protocol ourselves**, on the reactor, instead of
binding a packaged client. Postgres first (the simpler protocol to start from:
one message format, a documented pipeline, a fixed startup exchange), then MySQL.

The point is not "a database driver" — it is the **demonstration that the
reactor can drive an outbound protocol at all**. A packaged client library is a
blocking C library with its own socket, its own threads and its own idea of the
event loop; it cannot show what the runtime is for. A wire protocol driven by
`IOutboundCall` — thousands of queries in flight on one thread, no thread per
connection — can.

`src/database` has been an empty `.gitkeep` slot since the beginning, defined in
the roadmap as **"connection, migrations, raw SQL — no ORM, no query builder"**.
This is the driver that fills it.

## Problem Statement

**We cannot talk to a database today.** `src/database` is an empty directory.
Everything in the framework that needs persistent state (sessions, auth, the
cache's disk tier excepted — that is SQLite, embedded) has nowhere to go.

> **LANDED since this was written** — `src/database` is no longer empty: both
> wire protocols, TLS, the RSA exchange, the pool and the outbound call are in
> and tested. What follows is the original problem statement, kept as the record
> of why this was built.

The roadmap recorded the deferral, and named the four things missing. The
wording below is quoted as it then stood — the ROADMAP has since been updated to
say they landed:

> **Database wire protocols (Postgres, MySQL) — deferred, not rejected.** The
> reactor can drive them (`IOutboundCall`, `NetTcpConnect`, TLS), but the work
> waits on a driver: `IOutboundCall`'s result shape is HTTP-shaped, an outbound
> TLS upgrade does not exist, and there is no connection pool or
> await-the-query model. Any core types a database needs (date/datetime,
> decimal) are added to `TSerializable` **when a driver exists**, not before.

**Rung 1 of the Ponytail ladder, asked honestly:** does this need to be built,
or is there a packaged client to bind? There is no package manager, and the
ecosystem's clients are either blocking (`libpq`) or their own event loops. The
runtime's whole claim — one loop, thousands of concurrent operations, no thread
per connection — is exactly what a blocking client cannot do. So the answer is
yes, and it is also the point: **this is the capability the reactor has that a
packaged client would hide.**

**Rungs 2–6:** the reactor core exists (`src/net` — `TReactorCore`,
`IOutboundCall`, `NetTcpConnect`); the outbound seam exists; TLS as a decorator
exists (`src/net/Wirthy.NetTlsProtocol.pas`); the framing discipline
(length-prefixed messages, a resumable parser) exists in `src/support`
(`Wirthy.Resp` is the model: stateless, resumable, byte-testable). What is
genuinely new: the protocol state machines, an outbound TLS upgrade, and a
connection/await model.

## Goals

- **A working Postgres client on the reactor**, then MySQL.
- **Wire-level, byte-testable** — the state machine is driven by bytes with no
  socket, so framing, authentication and the extended query protocol are unit
  tests.
- **Non-blocking**: the reactor drives the socket (`IOutboundCall`); no thread
  per connection, N queries in flight on one thread.
- **Connection and pool**, so a query is `Pool.Query(sql, params)` and not a
  socket dance at every call site.
- **Parameterised queries** (bind parameters, never interpolated) — the
  security boundary.
- **No ORM, no query builder** — raw SQL, as the roadmap states.

## Non-Goals

- **Not** an ORM, a query builder, or a model layer. `ROADMAP.md`: *"An ORM
  existed to save a human from typing SQL; that trade does not survive an agent
  writing the code."*
- **Not** every Postgres feature. Start with the startup handshake, simple and
  extended queries, parameter binding, and the common type set.
- **Not** `COPY`, `LISTEN/NOTIFY`, replication, or the full type catalogue.
- **Not** the SQLite tier — the cache/queue already use SQLite embedded; this is
  the network protocols.

## User Stories

- As an application developer, I want `SELECT ... WHERE id = $1` to work against
  a real Postgres, so that I can store state without a packaged client.
- As an operator, I want many queries in flight on one thread, so that a slow
  database does not starve my reactor.
- As a test author, I want the protocol driven by bytes, so that the framing and
  authentication are unit tests rather than a live server.
- As a reader of this repo, I want the wire protocol to be **our code**, so that
  the reactor's outbound capability is demonstrated and not hidden behind a
  library.

## Acceptance Criteria

### Functional

- [x] Postgres: the startup exchange (SSLRequest, StartupMessage), authentication
      (cleartext, MD5, SCRAM-SHA-256), simple query, extended query with
      parameters, and the ErrorResponse/ReadyForQuery/NoticeResponse handling.
- [x] MySQL: the later step — the handshake, `caching_sha2_password` (note:
      `mysql_native_password` is GONE in MySQL 9.7 — ERROR 1524), COM_QUERY and
      prepared statements. **Also a `caching_sha2_password` auth needs TLS or the
      RSA public-key exchange over a plaintext connection** — both are
      implemented — see
      `docs/research/mysql-two-protocols.md` for what both MySQL protocols cost
      and why protobuf is not a self-describing codec beside JSON/TOML.
- [x] A connection pool on the reactor: borrow, use, return; a bounded pool
      refuses rather than queueing without limit (the same rule as the work pool).
- [x] Parameterised queries: bind parameters, never string interpolation.
- [x] Errors map to a typed result — the engine's own message preserved, never
      replaced by a generic one.
- [x] The traffic is TLS-capable (Postgres `SSLRequest`, MySQL the TLS upgrade),
      which needs an **outbound TLS upgrade** — it exists: the TLS handshake runs
      IN MEMORY inside both state machines (`Wirthy.DbTls`), so a connection that
      owns no descriptor can still do TLS. A plaintext alternative is also
      implemented for MySQL: the **RSA public-key exchange**.

### Non-Functional

- [x] **No blocking** on the reactor thread: every step is non-blocking, driven
      by readiness.
- [x] **No lock and no thread per connection** (the pool is bounded).
- [x] Byte-testable: the protocol state machine takes bytes and returns them,
      with no socket (the `Wirthy.Resp` model).
- [x] `make check` green, including the leak gate and the architecture gate
      (`src/database` may use `support`, `log`, `storage`, and — by the one-way
      rule — everything above it).
- [x] A live test against a real server where available (Postgres 19 and MySQL
      9.7 are installed on this machine), skipped with a reason when absent.

### Still open

- [ ] **A reactor-side consumer** that drives the pool (the last named open item
      of the feature).
- [ ] **Migrations** — the other half of the roadmap's `Database` row. Explicitly
      deferred: they belong to the framework side, and this is still runtime
      libraries.

## What the roadmap already identified as missing

From `ROADMAP.md` § *Deferred and rejected*, the four blockers, and what each
needed:

1. **`IOutboundCall`'s result shape is HTTP-shaped** — `TakeResult(out AStatus,
   out ABody)`. A database wants rows, not an HTTP status and a body. Either the
   seam carries an opaque result, or the database speaks its own host seam.
2. **An outbound TLS upgrade does not exist** — `TTlsProtocol` decorates an
   inbound protocol; an outbound call that must upgrade to TLS mid-stream has no
   path.
3. **No connection pool.**
4. **No await-the-query model** — how a caller waits for a result the reactor
   drives.

**Those four were the design work of the SPEC, and all four are settled:**

1. **The database shape wins** — a query's result crosses in the caller's own
   object (`TDbOutbound.Rows` / `TDbClient.TDbResult`), not through
   `TakeResult`; the interface's HTTP-shaped return is left as 200 documentation.
2. **The TLS upgrade runs IN MEMORY** — `Wirthy.DbTls` bridges
   `ITlsMemorySession`, so a connection that owns no descriptor (a state machine)
   can still do a handshake. No `IOutboundCall` change was needed.
3. **`TDbPool`** — bounded, refuses rather than queueing without limit.
4. **The await model is the pool's** — `paPark` is deliberately never returned
   by the adapter (it would unwatch the fd the reply arrives on), and a borrow
   with no free connection queues the slot and wakes it on `Return`. The outbound
   half is `TDbOutbound`, one query as an `IOutboundCall`.

## Dependencies

- `src/net` — `TReactorCore`, `IOutboundCall`, `NetTcpConnect`, `TTlsProtocol`.
- `src/support` — `TSlice`, the resumable-parser discipline (`Wirthy.Resp`).
- `src/log` — errors and slow queries.
- Testing: a local Postgres (19.0, `/usr/pgsql-19`) and MySQL (9.7.4) are
  installed; MySQL connects as root with no password, and Postgres can be brought
  up as a private trust-auth cluster with `initdb` for tests.

## Out of Scope

- Other databases (SQLite is already embedded for the cache/queue).
- Replication, `COPY`, `LISTEN/NOTIFY`, server-side cursors.
- Pooling beyond one process; a cluster-wide pool is a later question.

## Future Considerations

- A `TSerializable` date/datetime/decimal once a driver exists — the roadmap
  says those types wait for a driver, and this is it.
- Migrations (the roadmap's `Database` row names them): a version table and a
  SQL script runner, once the client works.
- `src/session` and `src/auth` on top of the pool.

## Notes

**Why Postgres first.** Its protocol is documented and regular: a startup
message, a single message framing (`type` byte + `int32` length + payload),
`ReadyForQuery` delimiting every exchange, and SCRAM-SHA-256 as the modern auth
path. MySQL's handshake is more forgiving of variation but its capability
negotiation and `caching_sha2_password` are more involved; doing it second
means the pool, the await model and the byte-testable state machine are already
proven.

**The roadmap choice, restated.** Validation is deferred behind this: the wire
protocols are what `src/database` has been waiting for, and they are the
capability only the reactor can show — a thing a packaged client hides.
