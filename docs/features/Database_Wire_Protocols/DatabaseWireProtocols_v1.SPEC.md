# Component Specification: Database Wire Protocols v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** building — Phases 1–5 landed:
`Wirthy.PgProtocol.pas` (the message layer), `Wirthy.PgAuth.pas` (the
authentication exchange), `Wirthy.PgQuery.pas` (the query and result layer),
`Wirthy.DbPool.pas` (the bounded pool), `Wirthy.PgConn.pas` (one connection's
state machine), `Wirthy.DbConnProtocol.pas` (the `IConnectionProtocol` adapter),
`Wirthy.DbOutbound.pas` (one query as an `IOutboundCall` a reactor can drive),
`Wirthy.DbClient.pas` (the synchronous client) and `tests/TestPgLive.pas` (the
live test against a real Postgres 19 with SCRAM auth). The protocol deliberately
never returns `paPark` — a database reply arrives on its own descriptor.
**Phase 6 (MySQL classic) has landed a working client** — framing, auth,
queries, prepared statements, a blocking client, a reactor adapter and live
tests. Auth completes all three ways: an empty password, the caching_sha2 fast
path, and full auth over TLS or the RSA public-key exchange. **Still open:
migrations, and a reactor-side consumer that drives the pool.** The X Protocol
is tabled (docs/research/mysql-two-protocols.md). The contracts below are the
design; the landing notes per phase live in `DatabaseWireProtocols_v1.TODO.md`.

## Purpose

Talk to Postgres (and then MySQL) by **speaking the wire protocol on the
reactor**, not by binding a client library. `src/database` has been an empty
slot; this fills it with the driver the roadmap waited for.

## Settled decisions

| # | Decision | Value |
| --- | --- | --- |
| 1 | Order | **Postgres first, then MySQL.** Postgres's framing is regular (a type byte, an int32 length, a payload) and `ReadyForQuery` delimits every exchange. |
| 2 | Transport | **Non-blocking, driven by the reactor.** The socket is created by `NetTcpConnect` and driven by an outbound seam — never a blocking call, never a thread per connection. |
| 3 | Framing | **Length-prefixed messages, a resumable parser** — the `Wirthy.Resp` discipline: stateless, byte-testable, `need more` consumes nothing. |
| 4 | Auth | Postgres: cleartext, MD5, **SCRAM-SHA-256** (the modern default). MySQL: `caching_sha2_password` — **`mysql_native_password` is GONE in 9.7** (ERROR 1524, the plugin is no longer shipped); `sha256_password` is the other one listed. **And MySQL's default auth cannot complete over a plaintext connection without the RSA public-key exchange** — see `docs/research/mysql-two-protocols.md`. |
| 5 | Results | **Rows as `TSerializable`** — the value model already exists (int, double, bytes, list, map), so a row is a map and a result set is a list. |
| 6 | Parameters | **Bound, never interpolated** — `$1` in Postgres, `?` in MySQL. The security boundary; a string-built query is a bug. |
| 7 | Errors | **The engine's own message preserved** — never replaced by a generic one. |
| 8 | Pool | **Bounded**, refusing rather than queueing without limit — the same rule as the work pool. |
| 9 | No ORM | Raw SQL only. The roadmap's stance, restated. |

## The four blockers the roadmap named — and the answer for each

| Blocker | What v1 does |
| --- | --- |
| `IOutboundCall`'s result is HTTP-shaped (`out AStatus`, `out ABody`) | **A DATABASE SHAPE, NOT AN HTTP ONE.** `TQueryResult` (rows + `TQueryError`) crosses the seam through a per-call result the caller owns, not through `IOutboundCall.TakeResult` — the call reports `osDone` and the caller reads its own object. |
| No outbound TLS upgrade | **`IOutboundCall` gains an optional upgrade request**: the call reports `TlsUpgradePending` and the reactor hands the socket to a client-side `TTlsProtocol`-equivalent for the rest of the exchange. Deferred to v1.1 — cleartext and Postgres `SSLRequest` are the v1 path, and the upgrade is the named follow-on. |
| No connection pool | **`TDbPool`**: bounded, borrow/return on the reactor thread, a borrow parks the caller while the pool has no free connection. |
| No await-the-query model | **The query is a reactor park.** A caller's `Query` submits the statement and **parks**; the response's `ReadyForQuery` posts back and resumes it — the same `paPark`/`IResumableProtocol`/`ResolveParked` machinery the cache-fill route already uses. |

## Contracts

```pascal
unit Wirthy.DbProtocol;
{ A database wire protocol as a state machine: bytes in, bytes out. No socket,
  no reactor — a test feeds it bytes. }

type
  { What a caller wants: SQL plus bound parameters. }
  TQuery = record
    Sql: string;
    Params: array of TSerializable;   { nil when none }
  end;

  { What a caller gets: rows, or the engine's own error. }
  TQueryResult = record
    Rows: array of TSerializable;     { each a map: column name -> value }
    RowCount: Int64;
    Error: string;                    { '' on success }
    Code: string;                     { the engine's SQLSTATE / error number }
  end;

  TDbProtocolState = (dbStartup, dbAuthenticating, dbReady, dbQuerySent,
    dbClosing, dbFailed);

  TDbProtocol = class
  public
    { Feed bytes from the socket. Never blocks; a partial message is retained
      and the next call continues. }
    procedure Feed(AData: PByte; ALen: PtrUInt);
    { Take bytes to write. Empty when nothing is pending. }
    function TakeOutput: TSlice;
    { True when the server said ReadyForQuery — the exchange is complete. }
    function Ready: Boolean;
    function State: TDbProtocolState;
    function Result: TQueryResult;
  end;
```

**And the two new pieces the exception path needs** (named, not designed in a
SPEC):

- a **resumable** message parser per protocol, byte-level testable;
- the **pool** type, whose array of connections and free list are the shape
  `TWirthyDb` already uses for SQLite readers (sqlite in-process, but the same
  borrow/return discipline).

## Testing requirements

- **Every message, byte-level**: feed a recorded server byte stream and assert
  the parser's state and the bytes the client would reply. No socket, no server.
- **Authentication**: the SCRAM-SHA-256 exchange against recorded vectors.
- **The pool**: borrow/return, the bound refusing, a borrow that parks.
- **A live test** against the real servers (Postgres 19 and MySQL 9.7 are on
  this machine), **skipped with a reason** when absent — the pattern
  `boot_smoke.sh` and the bench use.

## Prior art (Ponytail, rung by rung)

- **Rung 1 — build it?** Yes — `src/database` is an empty slot, the roadmap
  named it, and a packaged client hides the reactor capability.
- **Rung 2 — reuse:** `TReactorCore` + `IOutboundCall` + `NetTcpConnect`
  (`src/net`); the resumable-parser discipline (`Wirthy.Resp`); `TSerializable`
  for values; `TWirthyDb`'s borrow/return pool shape; the park-await seam.
- **Rung 3–6:** none — no RTL primitive speaks either protocol.

## Out of scope for v1

`COPY`, `LISTEN/NOTIFY`, server-side cursors, prepared-statement caching across
connections, the outbound TLS upgrade (v1.1), and MySQL (v2).
