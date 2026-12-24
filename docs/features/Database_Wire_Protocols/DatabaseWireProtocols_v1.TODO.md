# Implementation Plan: Database Wire Protocols v1

**Related Specification:** `DatabaseWireProtocols_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Postgres first (the regular framing), then MySQL. Each phase gates on
`make check`; every message is a byte-level test.

## Implementation Tasks

### Phase 0 — the artifact chain

- [x] `FEATURE.md`, `SPEC.md`, this file
- [x] Add the row to `docs/features/FEATURES.md`
- [x] Re-order the ROADMAP: the wire protocols before `Validation`

### Phase 1 — the Postgres message layer (bytes only)

- [x] **Test**: a message parser reads `type + int32 length + payload`
- [x] **Implement**: `Wirthy.PgProtocol` — `README` the framing, a resumable
      parser (`need more` consumes nothing)
- [x] **Test**: a partial message is retained and resumed
- [x] **Test**: `StartupMessage` and `SSLRequest` encoded byte-for-byte

Landing notes (Phase 1, `src/database/Wirthy.PgProtocol.pas`, 19 tests):
`PgParseMessage` is the whole framing — one message in, the payload a VIEW into
the caller's buffer, `TotalLen` only set on `pgOk`. The three refusals are
distinct outcomes because a caller reacts differently to each: `pgNeedMore`
(read more), `pgBadLength` (a length below 4 or negative — a frame that can never
be valid, so waiting parks the connection for ever), `pgTooBig` (a claim over
`PgDefaultMaxMessage`, refused BEFORE the bytes arrive). The startup phase has
NO type byte and is kept apart: `PgSslRequest` and `PgStartupMessage` are
encoders only — a client never parses them, and the server's one-byte 'S'/'N'
answer to SSLRequest is not a framed message.

**A bug the tests caught:** `PgStartupMessage` first relied on `SetLength` to
zero the NUL separators. FPC reallocates without zeroing, so the wire bytes were
`userspostgrestdatabase3test` — every parameter terminator was whatever the heap
held. The NULs are now written explicitly. Worth remembering: in this repo, do
not assume a fresh `SetLength` region is zeroed.

### Phase 2 — authentication

- [x] **Test**: cleartext and MD5 auth against recorded vectors
- [x] **Test**: SCRAM-SHA-256 (RFC 5802/7677) against recorded vectors
- [x] **Implement**: the auth exchange; the client's SCRAM proof

Landing notes (Phase 2, `src/database/Wirthy.PgAuth.pas`, 21 tests):
`PgParseAuthMessage` classifies an `Authentication*` payload into
`akOk`/`akCleartext`/`akMd5Password`/`akSasl`/`akSaslContinue`/`akSaslFinal`;
an UNKNOWN code is refused rather than treated as "continue" (which is how an
unsupported requirement gets silently passed over). `TPgAuth.Handle` is the
exchange: it takes the payload and returns `arNeedReply` (with the reply
payload) / `arDone` / `arFailed` (with a reason).

The SCRAM-SHA-256 proof reproduces **RFC 7677 section 3's vector exactly** —
client proof `dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=`, server signature
`6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=`. Composition:
`SaltedPassword = PBKDF2(HMAC-SHA-256, password, salt, i, 32)`,
`ClientKey = HMAC(SaltedPassword, "Client Key")`,
`StoredKey = SHA-256(ClientKey)`,
`AuthMessage = client-first-bare , server-first , client-final-without-proof`,
`ClientSignature = HMAC(StoredKey, AuthMessage)`,
`ClientProof = ClientKey XOR ClientSignature`,
`ServerSignature = HMAC(HMAC(SaltedPassword, "Server Key"), AuthMessage)`.

**What is checked rather than trusted** (four negatives, each mutation-verified):
the server nonce must START WITH the client nonce (a server returning its own
nonce is replaying, and the proof would be over a nonce we never chose);
`m=` (a mandatory extension) is refused; an iteration count of zero is refused
(PBKDF2 is defined with c >= 1, and c = 0 leaves the salted password equal to
the password); the server signature is compared in constant time.

**Five mutations, each failed**: nonce-prefix check weakened (3 failures);
server-signature check dropped (2 failures — the tampered-signature and
wrong-password tests); iteration bound dropped (1 failure); channel binding
one byte short (3 failures, `c=biw=`); MD5's inner hex text replaced (1
failure — the double-hash vector).

**Two test-side mistakes the vectors caught**, both worth keeping in mind:
`AuthenticationOk` is what ENDS the exchange — the server signature verifying
is a different moment (a client treating "verified" as done would pipeline
queries before the server said yes); and a test helper that double-prefixed
`md5` on top of `PgMd5Password`'s own prefix.

**A prerequisite that landed first**: base64 moved from `src/net` (index 2) to
`src/support/Wirthy.Base64.pas` (index 1), because `src/database` is index 14
and the one-way rule forbade the edge. `WsBase64Encode`/`WsBase64Decode`
remain as thin aliases, so no WebSocket caller changed. **That move found a
real bug**: the alphabet was a string constant (1-based in FPC) indexed from
0, so every character was off by one — `Zg==` encoded as `Yf==`, caught by the
RFC 4648 vector test on the first run.

### Phase 3 — queries and results

- [x] **Test**: a simple query (`Q`) → `RowDescription` + `DataRow` rows + `ReadyForQuery`
- [x] **Test**: an extended query with `$1` bound parameters, never interpolated
- [x] **Test**: an `ErrorResponse` preserves the engine's message and `SQLSTATE`
- [x] **Implement**: rows as `TSerializable` maps; the result record

Landing notes (Phase 3, `src/database/Wirthy.PgQuery.pas`, 25 tests):
a second unit beside the framer, because the framer knows how a message is
spelled and this one knows what its PAYLOAD MEANS — which is what keeps the
framer reusable for MySQL and these parsers testable without a server.

**The client messages**: `PgSimpleQuery` (framed `Q`), and the pipelined
extended form `PgParseQuery`/`PgBindQuery`/`PgDescribePortal`/`PgExecutePortal`/
`PgSyncMessage`, which `TPgQuery.StartExtended` sends as one turn (Parse, Bind,
Describe, Execute, Sync). **Bound parameters never become text in the SQL**:
the `$1` placeholder stays in Parse and the value travels in Bind's parameter
array — the test asserts both (SPEC decision 6).

**Rows are `TSerializable` maps** keyed by the column names from
RowDescription, with the VALUE KIND decided by the column's type OID: int2 /
int4 / int8 → vkInt64, bool → vkBool, float4 / float8 → vkDouble, anything
else stays vkBytes (correct for every type, convenient for the common ones;
an unknown OID is not an error). **A NULL column is a PRESENT key with a vkNull
value**, not a missing key.

**`TPgQuery.Feed`** is the exchange: one framed server message in, `peMore` /
`peReady` / `peError` out. **Only `ReadyForQuery` reports `peReady`**, so a
client cannot pipeline before the server says the exchange is over. An
`ErrorResponse` ends it with the engine's own words — message, SQLSTATE,
severity, detail, hint, position — preserved (SPEC decision 7).

**Four mutations, each failed**: NULL-column handling disabled (1 failure);
Bind's parameter bytes dropped (3 failures); the SQLSTATE field dropped (2
failures); OidInt8 removed from the integer arm — **this one PASSED at first**,
which is the point of mutating: int2 and int4 were covered and int8 was not. A
test (`AnInt8ColumnBecomesAnInt64`, plus `AnInt2ColumnBecomesAnInt64`) was
added, and the mutation now fails.

**Two FPC traps hit, both already in `fpc-gotchas.md`:**
1. A class declaration cannot follow a procedure in the same `type` section —
   the compiler's error is "Unknown procedure directive had to be ignored:
   TPGQUERY", which names neither the class nor the procedure.
2. `SmallInt(Word)` is a CONVERSION, not a reinterpretation: Postgres spells a
   variable-length column's type length as `$FFFF` (-1) and the conversion
   raised `ERangeError` under `-Crtio`. Fixed by masking the word and
   subtracting 65536.

### Phase 4 — the pool and the await model

**DONE, with one deferred half named below.**

- [x] **Test**: borrow/return; the bound refuses; a borrow parks
- [x] **Implement**: `TDbPool` (bounded, reactor-thread)
- [x] **Test**: a query parks the caller and resumes on `ReadyForQuery`
- [x] **Implement**: the reactor-facing adapter — `src/database/Wirthy.DbConnProtocol.pas`,
      `IConnectionProtocol` + `IResumableProtocol` over `TDbConn` (13 tests).
- [ ] **DEFERRED, deliberately**: the `paPark`/`ResolveParked` wiring proper.
      `TDbConnProtocol` **never returns `paPark`**, and that is a decision, not
      an omission: `paPark` means "waiting for something THE LOOP owns" and the
      reactor then UNWATCHES the fd — a database connection waiting for its own
      server is waiting on its own descriptor, so `paPark` would unwatch the
      socket the reply arrives on. `paContinue` is the correct action. The await
      half of the SPEC belongs to the POOL (a borrow with no free connection
      queues the slot; a `Return` wakes it), which `TDbPool` already does with a
      wake callback. **Not yet done: the wiring that takes an outbound socket
      from `NetTcpConnect` and drives `TDbConnProtocol` over it** — the adapter
      is socket-free (bytes in through `OnData`, bytes out through
      `TakeOutput`), so that wiring is additive and touches none of it.
      (`src/database`, index 13, MAY use `src/net`, index 2 — see correction
      #117 — and must not use `src/server`, index 18.)

Landing notes (Phase 4, `Wirthy.DbPool.pas` 14 tests, `Wirthy.PgConn.pas` 7):
the pool is bounded and **allocates every connection at Create** rather than
opening on demand (a connection is expensive; an on-demand pool is a connection
storm). `Borrow` answers `poBorrowed` / `poQueued` / `poRefused`; the bound
refuses rather than queueing without limit; `Return` hands the connection to
the FIRST waiter and fires the wake in the same call. `ForgetSlot` drops a
waiter whose connection closed — a recycled slot must not be resumed.
`TDbConn` is one connection's state machine over the three units below it:
`Start` (startup message), `Feed` (bytes in, bytes out), `Query` (goes to
`dcQuerySent` and parks). **The wake fires only on `ReadyForQuery`** — the test
feeds RowDescription, DataRow and CommandComplete and asserts the wake has
still not fired.

**A real protocol bug the tests caught:** the cleartext and MD5 replies were
handed back WITHOUT their NUL terminator. The PasswordMessage payload is the
password + a zero byte on the wire; framing it bare sends a string the server
reads past the end of. Now terminated in `TPgAuth.Handle` — the only layer that
knows which mechanism is in play, since a SASL response in the same reply slot
must NOT be terminated. Two `PgAuth` tests were updated to expect the NUL.

**Mutations: three of four failed, one passed and a test was strengthened.**
- waiter bound loosened (queue never refuses) → 2 failures.
- **double-return guard removed → PASSED AT FIRST.** Counting `FreeCount` could
  not see it (it is capped at the capacity, so a duplicated free-list entry
  hides behind an unchanged count). The test now borrows BOTH connections after
  the double return and asserts they are distinct; the mutation fails.
- wake moved to `CommandComplete` instead of `ReadyForQuery` → 1 failure.

**The reactor adapter** (`src/database/Wirthy.DbConnProtocol.pas`, 13 tests):
`IConnectionProtocol` + `IResumableProtocol` over `TDbConn`. It **loops over
messages** in `OnData` - the reactor hands over whatever the socket had (half a
message, or a RowDescription and three DataRows), and `PgParseMessage`'s
resumable contract is what makes that safe: a partial message consumes nothing
and is left in `FInput` for the next read. It **never returns `paPark`** (see
the checklist above for why: `paPark` unwatches the fd the reply arrives on).
`paClose` is checked BEFORE pending output, because a failed connection must go
away even when there are bytes queued to flush - a bug the test caught
(`AFailedConnectionClosesTheProtocol` expected `paClose`, got `paRespond`).

**A second bug the tests caught, in the adapter's `TakeOutput`:** the first
version did `FOutput := ''`, which FREES the bytes the returned slice points
into - breaking the seam's "valid until the next TakeOutput" rule. The length is
now tracked in `FOutLen` separately from the buffer (the `TCacheProtocol`
pattern), so a returned slice stays readable.

**Mutations: both failed.** the multi-message loop cut to one message per
`OnData` → 1 failure; the retained-input buffer dropped → 1 failure
(`AMessageSplitAcrossTwoReadsCompletes`, which is the property that matters
under load).

### Phase 5 — the live test

- [x] A test against the real Postgres 19 (`/usr/pgsql-19/bin/initdb` for a
      private cluster), **skipped with a reason** when absent

Landing notes (Phase 5, `tests/TestPgLive.pas` 8 live tests,
`src/database/Wirthy.DbClient.pas` + `Wirthy.DbClient.Test` 7 unit tests):
`TDbClient` is the SYNCHRONOUS client — `Open` / `Query` / `Close`, reusing
`TDbConn` + `TDbConnProtocol` + `NetTcpConnect` + `NetMultiplexer`. It is a loop,
not protocol logic, and it says plainly that it blocks the calling thread (honest
for a CLI or a worker, never safe on a reactor — the server uses
`Wirthy.DbConnProtocol`).

**The live cluster is SCRAM-authenticated** (`--auth=scram-sha-256`), so every
test exercises the full SASL exchange rather than trust. It is hermetic: a
private data directory under `build/` (gitignored), an **ephemeral port** picked
per run (`PickFreePort`), stopped at `finalization`, and `Ignore`d with a reason
when the Postgres 19 tools are absent.

**FOUR REAL BUGS THE LIVE SERVER FOUND, and the byte-level unit tests could
not.** This is the whole argument for the phase:

1. **`PgBindQuery` was missing the trailing result-format count.** Bind ends with
   an int16 saying how many result-column format codes follow; 0 means "all
   text". Omitted, Postgres answered `08P01 insufficient data left in message` —
   Bind is not prefix-parseable, so the message is *malformed*, not short. The
   unit test asserted the same malformed layout, so test and code agreed with
   each other and both disagreed with the server. Both Bind builders fixed; both
   assertions updated to the real wire bytes. Confirmed against the server with
   an independent Python client, which got the same error and then, with the
   field added, `ParseComplete`/`BindComplete`/`RowDescription`/`DataRow`/
   `CommandComplete`/`ReadyForQuery`.
2. **After `SASLFinal` the client sent an EMPTY `p` message.** `TPgAuth.Handle`
   returned `arNeedReply` with an empty reply, and `TPgConn` framed `p` + length
   4. The server answered `invalid frontend message type 112` and hung up — the
   SCRAM handshake had **worked**, and we poisoned it afterwards. Added
   `arAwaitOk`: verified, nothing to send. Not `arNeedReply` with an empty
   string.
3. **`TTcpConnect` leaves the socket non-blocking** (it must, for a non-blocking
   connect). The blocking client saw EAGAIN from `fpSend`/`fpRecv` and reported
   "the server closed the connection during authentication". Cleared
   `O_NONBLOCK` once connected.
4. **The adapter had no `Start`.** `Conn.Start` *returns* the startup message and
   nothing queued it, so the client sent nothing and the server waited. Added
   `TDbConnProtocol.Start` — startup and queries now go out through the same
   single `TakeOutput` path. (`Submit` also returned the bytes as well as queuing
   them; a caller using both would send the query twice, so it now returns the
   queued length.)

**`Wirthy.DbClient.Test`** covers the paths that need NO server: a query before
`Open` is refused, `Open` against a closed port fails with the host and port
named, a query after a failed open is refused, `Close` is idempotent, and a
refused query CLEARS the out-param (a caller that read `RowCount` without the
boolean would otherwise see the previous query's rows).

**A hermeticity bug in the test itself, fixed:** a relative `-k` socket directory
made the server fail with `could not create lock file`, which reads like a
permissions problem and is not one — the path is resolved against the server's
own cwd. Fixed with `GetCurrentDir + '/' + PgLiveDir`.

### Phase 6 — MySQL (v2, after Postgres lands)

**PARTLY DONE: the CLASSIC protocol works end to end against a live MySQL 9.7.4.**
Committed by the operator: **the X Protocol is tabled** while they research
protobuf, and **MySQL classic is what gets built** (see
`docs/research/mysql-two-protocols.md`).

- [x] **Framing** — `Wirthy.MyProtocol`: the 3-byte little-endian length +
      sequence id, the v10 greeting, the client handshake response, OK/ERR/EOF,
      the lenenc readers, and the split rule for payloads over `0xFFFFFF`
- [x] **Auth** — `Wirthy.MyAuth`: `caching_sha2_password` and
      `mysql_native_password` scrambles (vectors from an independent
      implementation); an EMPTY password is an EMPTY response; `sha256_password`
      is refused as it needs TLS/RSA
- [x] **Queries** — `Wirthy.MyQuery`: `TMyQueryResult` fed packet by packet;
      rows as `TSerializable` maps keyed by column name, NULL a present key with
      a `vkNull` value
- [x] **Client** — `Wirthy.MyClient`: the blocking client (like `Wirthy.DbClient`)
- [x] **Live test** — `tests/TestMyLive.pas`, 6 tests against the local MySQL
      9.7.4 (root, no password), `Ignore`d with a reason when absent
- [x] **Benchmark** — `make my-bench` (parse floor 2.17 µs/row; blocking 17.6–22.4k
      q/s; mysqlslap reference 20.3k)
- [x] **Prepared statements** (`COM_STMT_PREPARE`/`EXECUTE`) — bound
      parameters, never interpolated (SPEC decision 6). `MyPrepareStatement`,
      `MyParsePrepareOk`, `MyExecuteStatement` in MyProtocol; `Prepare` /
      `Execute` / `CloseStatement` in MyClient; binary-row parsing
      (`SetBinaryRows`) in MyQuery. **Four new byte tests + 2 live tests.**
- [ ] **A reactor fanout adapter** (an `IConnectionProtocol` over MyProtocol) —
      NOT done; the units are pure and it could be written over the multiplexer
- [x] **Full `caching_sha2_password` auth over TLS** — `MySslRequest` (32
      bytes, CLIENT_SSL) + the TLS upgrade + the `0x04` step (password
      NUL-terminated over the secure channel). `UseTls`/`TlsPolicy` on the
      client config. PROVEN against the server with a password user: TLSv1.3,
      `0x04` challenge, password, OK. **Not implemented: the RSA public-key
      exchange** (a plaintext alternative to TLS).

Landing notes (Phase 6, `Wirthy.MyProtocol` 19 tests, `Wirthy.MyAuth` 7,
`Wirthy.MyClient`+`TestMyLive` 6 live):

The classic protocol's framing is NOT Postgres's: a 3-byte **little-endian**
length (excluding its own 4 bytes) plus a sequence id, and a 0xFFFFFF payload
is split across frames with a trailing EMPTY packet when the length lands on
the boundary — a rule my first `MyFrameSplit` got wrong and a test caught.

The auth scrambles are the two documented ones:
`caching_sha2_password` = `XOR(SHA256(pw), SHA256(SHA256(SHA256(pw)) || scramble))`
and `mysql_native_password` = `XOR(SHA1(pw), SHA1(scramble || SHA1(SHA1(pw))))`.
Both are in the test file as hex vectors computed independently. **An empty
password is an EMPTY auth response** — scrambling `''` and sending 32 bytes is
refused.

**Prepared statements found two real bugs, both by running against the server:**
1. `MyExecuteStatement` wrote param type bytes as `AnsiChar(t) + #$80`
   (unsigned) — the server wanted the flag byte `#$00`; and
2. **`Copy(PAnsiChar(@Bitmap[0]), 1, BitmapLen)` for the null bitmap was
   EMPTY**: `Copy` on a `PAnsiChar` stops at the first NUL, and a bitmap with
   no NULLs IS a zero byte — so the payload shifted by one and the server
   answered `Incorrect arguments to mysqld_stmt_execute`. Replaced with an
   explicit loop. The byte-level test would have caught it if the test had
   asserted the bitmap byte — it did not at first.

**Two TLS sequence-id bugs, both found by running against the server:**
1. The handshake response was hardcoded to sequence 1 — but after an
   SSLRequest it must be **2** (`Got packets out of order`).
2. The full-auth password was sent **unframed** — it needs a frame with the
   packet's next sequence id (`Got packets out of order` again).
The sequence id must CONTINUE across every step of the handshake.

**Postgres TLS landed too** (this session): `Wirthy.DbTls` — a client-side
in-memory TLS upgrade shared by the state machines; `PgConn` gained
`dcTlsRequest`/`dcTlsHandshake` states, a `FeedBytes` byte-level entry point
(loops whole messages when plaintext, hands slices to TLS when not), and the
encrypted StartupMessage sent when the handshake completes. `DbConnProtocol`
now calls `FeedBytes` — so the reactor adapter does TLS without changing shape.
PROVEN against a real SSL-enabled Postgres 19: SSLRequest → TLSv1.3 → encrypted
StartupMessage → SCRAM-SHA-256 → `dcReady`.

Three bugs found by running it: (1) nothing sent the StartupMessage after the
handshake — the server waited for a message that never came; (2) `FeedTls`'s
plaintext dispatch re-entered the TLS branch and recursed — fixed with a
`FInPlainFeed` guard; (3) `FState := dcStartup` on every later call clobbered
the authentication state.

**What MySQL 9.7 does not have:** `mysql_native_password` is gone (ERROR 1524);
only `caching_sha2_password` and `sha256_password` ship. The client handles an
empty password and the caching_sha2 fast path; a server **without** a warm
password cache demands full auth, which needs TLS or the RSA exchange — neither
is implemented, so the client fails with a named reason rather than hanging.

## Dependencies & Ordering

### Must Complete Before Starting

- Phase 1 before 2 (auth needs the framing).

### Critical path

1. Framing → 2. auth → 3. queries → 4. pool/await → 5. live.

## Files to Create/Modify

### New Files

```
src/database/Wirthy.PgProtocol.pas
src/database/Wirthy.PgProtocol.Test.pas
src/database/Wirthy.DbPool.pas
src/database/Wirthy.DbPool.Test.pas
```

### Modified Files

```
tests/WirthyTests.pas   (the colocated test units)
```

## Success Criteria

- [ ] A `SELECT` with a bound parameter works against a real Postgres
- [ ] The protocol is byte-testable with no socket
- [ ] `make check` green (tests, leak, isolation, architecture)
