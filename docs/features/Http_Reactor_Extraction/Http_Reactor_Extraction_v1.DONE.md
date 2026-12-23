# Implementation Plan: HTTP Reactor Extraction v1

**Related Specification:** `Http_Reactor_Extraction_v1.SPEC.md`
**Related Feature:** `FEATURE.md`
**The ordered plan:** `docs/design/server-http-reactor-extraction-plan.md`

## Overview

Six steps, each its own `make check`-green commit. **Step 0 is largely already
done** (verified 2026-12-16): `ReasonPhrase` is in `HttpTypes`, `HttpDateNow` and
the two chunk-wire encoders are in `HttpResponse`, and no unit-level pure
function remains in the reactor. What is left starts at the listed items.

## Phase 0 — the artifact chain

- [x] `FEATURE.md`, `SPEC.md`, this file
- [x] Add the row to `docs/features/FEATURES.md`
- [x] Point `ROADMAP.md`'s "Live work" section at this feature

## Step 0 — the pure helpers

- [x] `ReasonPhrase` already in `src/http/Wirthy.HttpTypes.pas`
- [x] `HttpDateNow`, `EncodeChunkWire`, `EncodeLastChunkWire` already in `src/http/Wirthy.HttpResponse.pas`
- [x] Move `WriteCapacity` (reads only `P`) to a unit-level function taking `P: PCoreConnection`
- [x] Gate: `make check`  (`9c20c16`)

## Step 1 — the response serialiser

- [x] Move `MaxResponseBytes` to `src/http/Wirthy.HttpResponse.pas` — as
      `HttpMaxResponseBytes`, because `HttpExchange` already exports a
      client-side `MaxResponseBytes` and two used units exporting one name
      shadow silently
- [x] **Test** `TestHttpRespond`: exact status line and header bytes for a fixed response
- [x] **Test**: `Content-Length` equals the body length; empty body is zero
- [x] **Test**: over `HttpMaxResponseBytes` returns False and allocates nothing
- [x] **Test**: a `TResponse` with `Produces` set yields headers only and reports `StreamBody`
- [x] **Test**: `ResetResponseState` clears exactly its fields and leaves `FileFd` alone
- [x] Implement `BuildResponse`, `BuildResponseFrom`, `ResetResponseState` in
      `src/http/Wirthy.HttpRespond.pas`, taking `P` and returning dispositions
- [x] Add `TestHttpRespond` to `tests/WirthyTests.pas`
- [x] Rewire `TReactor`'s call sites to the extracted routines. **CLOSED
      IN `Http_As_Protocol` (phase 3), not here**: every connection is a
      protocol, so the dispatcher serialises through `HttpRespond` directly and
      the reactor's own response paths (the 502/503 refusals and the offload
      completion) are the only callers left — one thin `TReactor.BuildResponse`
      adapter, four call sites. `TReactor.BuildResponseFrom` is **gone**, and
      `TReactor.ResetResponseState` has **no callers at all** (verified
      2026-12-23) and is dead scaffolding.
      The `TRequestContext.Slot` / `TResponse.Await` work added two adapter-free
      hooks rather than more adapter call sites.
- [x] Gate: `make check`; re-verify `/big` (1 KiB and 64 KiB) and `/stream`
      (40960 bytes) on the release binary — all correct, stderr clean
      (`52171da`)
- Found on the way: `TResponse.Init` did not reset `FBodyOwned`, so a
  `TResponse` on uninitialised stack freed arena memory in `ReleaseBody`. Fixed.

## Step 2 — the lifecycle stage machine

- [x] `EnsureLifecycle`, `AdvanceStage`, `FinishLifecycle`, `EnsureScope`,
      `FinishScope`, `EnsureConnScope`, `FinishConnScope` move out — into
      `src/http/Wirthy.HttpRequestState.pas`, with the three per-slot arrays and the two
      config fields; the reactor delegates and forwards `OnStage`/`Container`
- [x] Gate: `make check`; `TestHttpLifecycle` still proves `rsCompleted` fires
      once, and `TestHttpRequestState` (7 tests) proves it with no reactor at all
      (`c9fc36f`)

## Step 3 — the HTTP dispatch

- [x] `DispatchTerminal` and `DispatchAsLink` (plus the response scratch, the
      middleware chain and the four handler shapes) into `THttpDispatcher` in
      `src/http/Wirthy.HttpDispatch.pas` — the name in the plan was `THttpKernel`; the
      class is `THttpDispatcher` because that is what it turned out to be
      (`efa27ed`, `1eb5424`)
- [x] Prerequisite: the three handler types moved to `src/http/Wirthy.HttpContext.pas`
      — a `src/http` dispatcher cannot use a `src/server` unit
- [x] `ServeRequests`, `OnReadable`, `OnWritable` into the same unit —
      **CLOSED IN `Http_As_Protocol` (phase 3) AND SUPERSEDED, not moved.**
      `ServeRequests` was **deleted** with the built-in byte path (every
      connection is a protocol now, so there is no separate HTTP request path
      to move — the dispatcher runs from `THttpProtocol`). `OnReadable` and
      `OnWritable` remain as three-line delegations to `DriveProtocol` /
      `DriveProtocolWritable`; they are reactor wiring, not HTTP, and moving
      them would move the loop itself. The step's intent — HTTP out of the
      reactor — is what phase 3 delivered.
- [x] Gate: `make check` green (888 tests, leak, isolation, boot smoke at 1 and
      2 workers) and the release binary re-verified — `/health`, `/big` 64 KiB,
      `/stream` 40960 bytes, 404, JSON POST, `/config.toml`, stderr clean
- [x] Throughput re-measure — `make bench SCALE=0.2`, all eight phases PASS,
      every figure within the run-to-run spread. The extraction is
      throughput-neutral; recorded in `docs/research/benchmarks.md`.
- Still open from step 1: the reactor's three response adapters
      (`BuildResponse`, `BuildResponseFrom`, `ResetResponseState`). The
      dispatcher no longer uses them — it calls `HttpRespond` directly — but the
      reactor's own error, offload and outbound paths still do, so they did not
      become dead code in this step.


## Step 4 — TLS behind the protocol seam

- [x] `StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions`, `FTlsFileBuf`,
      `FHandshakeTimeoutMs` become a protocol implementation — **DONE, in
      `Http_As_Protocol` (see *Step 4 — DONE* below).** `StartTls`, `DriveTls`,
      `CloseTls`, `FTlsSessions` and `FTlsFileBuf` are **deleted**;
      `TTlsProtocol` (a decorator around every protocol) owns the handshake.
      `FHandshakeTimeoutMs` stayed in the reactor as ONE sweep deadline, keyed
      to `ITlsHandshakeProbe.HandshakePending` — the deadline is a loop policy,
      not a TLS detail.
- [x] Gate: `make check`; `TestTlsReactor` is the proof — **9 tests, not 21**
      (the count in this plan was wrong; the suite is 9 `published` test
      methods, 1183 tests in the whole suite, `make check` green).

## Step 5 — one deadline mechanism

- [x] **Deleted the core's unused path** (`aa644ab`), rather than giving it a
      registrar: `SetDeadline` had no production caller, so the whole deadline
      mechanism left `TReactorCore` — `TDeadlineExpired`, `DeadlineMs`/
      `DeadlineTag`, `FDeadlineCount`, `Sweep`, `SweepIntervalMs`, `FLastSweepMs`
      and `SweepEveryMs`. The reactor's `SweepTimeouts` (idle, header/slowloris,
      TLS handshake in one pass) is the single mechanism.
- [x] Gate: `make check` green — 887 tests (one fewer: the deleted test), leak,
      isolation, boot smoke. `TestTlsReactor`'s handshake-abandonment cases and
      the slowloris tests still pass, so the three timeout policies are intact.

## Remaining: step 4 — TLS behind the protocol seam — **BLOCKED on a seam shape**

Surveyed 2026-12-16. `StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions`,
`FTlsFileBuf` and `FHandshakeTimeoutMs` are the target (63 references), gated by
`TestTlsReactor`. **It is not a mechanical move, and the obstacle is in `NetTls`.**

### The obstacle: the TLS BIO owns the fd, `IConnectionProtocol` does not

`ITlsSession` is driven by mbedTLS's **fd-backed BIO**: `NetTls.pas:615` does
`mbedtls_ssl_set_bio(..., @TlsBioSend, @TlsBioRecv, nil)`, and those two
callbacks call `fpSend`/`fpRecv` on `FBio.Fd` directly. The session reads and
writes the SOCKET — it is never handed bytes.

`IConnectionProtocol` is the opposite contract: the reactor reads the socket and
calls `OnData(const AIncoming: TSlice)` (the doc even says "AIncoming is valid
only for the duration of the call: it points into the connection's read
buffer"), and takes bytes back through `TakeOutput`. **A protocol never touches
an fd.** The core's own `TReactorCore.DriveProtocol` is the proof: it does
`fpRecv` on the fd itself and hands the slice to the protocol.

So `THttpTls` as an `IConnectionProtocol` cannot simply wrap `ITlsSession`:
on the first `OnData` the session would go back to the socket for more bytes
and hit EAGAIN while the reactor holds the real bytes in its slice.

The reactor works today only because its protocol path is **already TLS-aware in
a different way**: `TReactor.DriveProtocol` reads through `ConnRecv` (line 1007),
which is the TLS-aware read — so TLS sits *under* the protocol seam, not behind
it. And the comment at `ServerHttpReactor.pas:632` says it outright:
`DELIBERATELY NOT FCore.ProtocolFactory. Protocols must stay behind this unit's
TLS step; the core would drive them on raw ciphertext.`

### What step 4 therefore needs first — pick one

1. **A memory BIO in `NetTls`.** Give `ITlsSession` a second mode where the BIO
   callbacks read from an input buffer and append to an output buffer instead of
   calling `fpRecv`/`fpSend`. Then `OnData` feeds the buffer, `Step` runs, and
   `TakeOutput` returns what the BIO produced. This is the standard way TLS is
   put over a non-fd transport, and it is a change to `src/net/Wirthy.NetTls.pas` plus
   its tests — **not** to the reactor. `TestTlsReactor`'s 12 tests (21 assertions
   elsewhere) are the gate either way.
2. **Keep TLS under the seam** and drop the "TLS behind `IConnectionProtocol`"
   goal: accept that `ConnRecv`/`ConnSend` are the TLS-aware I/O pair and that
   TLS is a property of the connection, not a protocol. Cheaper, and honest
   about what the code already does — but it means the seam never covers TLS.

**Recommendation: 1**, because a cache or SSE client that needs TLS would
otherwise re-implement `ConnRecv`/`ConnSend` per protocol, which is the
duplication the seam exists to remove. But it is a design decision for the
operator, not a detail to pick inside a refactor step.

### What step 4 is NOT

Not blocked: `ServeRequests`/`OnReadable`/`OnWritable`. They could move to the
dispatcher independently of the TLS question, since `ConnRecv`/`ConnSend` stay
in the reactor as the TLS-aware pair.

## Close out

- [x] `make check` green — **1183 tests**, leak gate, all three isolation gates,
      boot smoke at 1 and 2 workers (2026-12-23).
- [x] Update `SPEC.md` where the implementation diverged — the divergence is in
      the *Step 3/4/5* sections below (`THttpDispatcher` not `THttpKernel`;
      `HttpMaxResponseBytes` not `MaxResponseBytes`; the deadline mechanism
      DELETED rather than registered on the core; step 3's remaining move
      SUPERSEDED by `Http_As_Protocol`).
- [x] Rename this file to `.DONE.md`; update the `FEATURES.md` row.

### What "done" means for this feature, stated plainly

The extraction's PURPOSE was "move HTTP out of `src/server` back into
`src/http`". It landed **through `Http_As_Protocol`**, not by moving the four
remaining `TReactor.*` methods one by one: every connection is a protocol, so
the built-in HTTP path — and with it `ServeRequests` — is gone, the dispatcher
lives in `src/http`, the serialiser in `HttpRespond`, the lifecycle in
`HttpRequestState`, and TLS is a decorator. `src/server` keeps the loop and its
plumbing, which is what a server layer is for.

**Residue, named rather than hidden (verified 2026-12-23):**

- `TReactor.TryOutbound` — **no callers anywhere**, and the only reason the
  reactor still `uses Wirthy.HttpParser`. Dead.
- `TReactor.ResetResponseState` — **no callers**; the dispatcher calls
  `HttpRespond.ResetResponseState` directly. Dead.
- `FStreamModes` / `FStreamProducers` — per-slot arrays that are only ever
  ASSIGNED (`:= bmEmpty` / `:= nil`), never read: streaming state moved to the
  protocol. Dead.
- `TReactor.BuildResponse` remains as ONE thin adapter with four call sites
  (the 502/503 refusals and the offload completion). Alive, and the last
  adapter of its kind.

None of the dead items changes behaviour; they are four small deletions, tracked
as a follow-on rather than smuggled into a doc commit.

## Full plan reference

`docs/design/server-http-reactor-extraction-plan.md` — the constraints, the
traps from the last migration, and the target metrics.

## Step 3 — the seam, worked out before writing it

Measured in the tree at `619ad88` (so the next session starts here rather than
re-deriving it):

| What `DispatchTerminal` reads | Reference count | Where it should live |
| --- | ---: | --- |
| `FResp` (the response record) | 12 | scratch, owned by the dispatcher |
| `FRouter` / `FResponseHandler` / `FContextHandler` / `FHandler` | 5 / 5 / 7 / 3 | dispatcher config |
| `FRequestState` (`ScopeAt`, `AdvanceStage`) | 3 | passed in from the reactor |
| `FRespHeaders`, `FRequestArena` | 3 / 2 | scratch, owned by the dispatcher |
| `FTerminalRan`, `FLinkSlot`, `FLinkKeepAlive`, `FDispatch` | 4 / 3 / 3 / 6 | dispatcher state |

`DispatchAsLink` is a one-line forwarder that exists only because `TNextLink`
cannot carry a slot or the keep-alive decision — those two parked fields
(`FLinkSlot`, `FLinkKeepAlive`) are the signal that the chain's signature and
the dispatch's needs disagree. A `THttpDispatcher` that owns the parked state
makes that honest rather than adding a third field.

**The one real coupling to break first:** `DispatchTerminal` calls
`BuildResponseFrom(ASlot, ...)` and `BuildResponse(ASlot, ...)` — the reactor
adapters. `HttpRespond` already takes `P`, `AHttp` and the pool explicitly, so
the dispatcher must be handed the connection and pool once per `Run` and call
`HttpRespond` directly. Doing that also deletes the three adapters left over
from step 1, which is the remaining unticked box there.

**Suggested shape:** `src/http/Wirthy.HttpDispatch.pas`, class `THttpDispatcher` —
config (router, the three handlers, middleware chain, request state) set once;
`Run(ASlot, P, AHttp, APool, const AReq, AKeepAlive, const ACtx): Boolean` does
the cascade, the middleware wrap and the error boundary that currently lives in
`ServeRequests`. `ServeRequests` keeps the parse, the hooks and the stage
advances.

## Step 4 — the pieces are IN; only the reactor wiring remains

Done and committed: `ITlsMemorySession` (`3073b0e`) and `TTlsProtocol`
(`c06088d`, `src/net/Wirthy.NetTlsProtocol.pas`, 5 tests, no socket). What is left is
to point the reactor at the decorator instead of its own TLS code.

### The exact wiring, surveyed at `c06088d`

Today (fd-driven TLS, ~63 references in `ServerHttpReactor.pas`):

- `CoreOnAccept` builds `FProtocols[Slot] := FProtocolFactory`, then calls
  `StartTls(Slot)` — the START is on the connection path, not the protocol.
- `OnReadable` has a TLS guard BEFORE the protocol path: `if TlsState <>
  tlsReady then if not DriveTls then Exit` — so a TLS connection is stepped by
  the reactor, not by its protocol.
- `OnWritable` checks `FProtocols[ASlot] <> nil` FIRST, then a handshake-step
  branch — the two orders differ between Read and Write, which is itself a
  smell the wiring removes.
- `DriveProtocol` reads through `ConnRecv` and writes through
  `ConnSend`/`QueueProtocolOutput`; both are TLS-aware.
- `SweepTimeouts` checks `HandshakeDeadlineMs` with `TlsState = tlsHandshake`.
- `FTlsFileBuf` is the bounce buffer for `/static` over TLS (sendfile cannot
  encrypt).

### The change (one commit, gated by TestTlsReactor + boot smoke)

1. `CoreOnAccept`: when `FTlsEnabled` and a `FProtocolFactory` is assigned,
   `FProtocols[Slot] := TTlsProtocol.Create(FTlsCred, FProtocolFactory())`;
   otherwise `FProtocols[Slot] := FProtocolFactory` exactly as now. `StartTls`
   is not called on that path.
2. Delete `StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions`, the `TlsState`
   guards in `OnReadable`, the handshake branch in `OnWritable`, the
   `FTlsSessions` branches in `ConnRecv`/`ConnSend` — the decorator owns the
   handshake and the record framing.
3. `ConnRecv`/`ConnSend` become plain `fpRecv`/`fpSend` again, so
   `DriveProtocol` reads the socket once and the decorator does the TLS.
4. `SweepTimeouts`'s handshake deadline: keep `FHandshakeTimeoutMs` and
   `HttpFor(P)^.HandshakeDeadlineMs`, but the state test becomes
   "the protocol is a `TTlsProtocol` still in `tlsWrappedHandshake`" — reachable
   via `(FProtocols[I] as TTlsProtocol).State`, so `src/server` now uses
   `NetTlsProtocol`. (Alternative: `TTlsProtocol` exposes the deadline itself;
   decided against — the deadline is a POLICY, and the reactor already owns the
   other two.)
5. `FTlsFileBuf` stays in the reactor: serving a file over TLS is the reactor's
   `ServeFromFile`/`OnWritable` path, not the protocol's. Its write goes through
   the flush path, which is now protocol output — so the bounce buffer must
   queue into `QueueProtocolOutput`, i.e. the sendfile-over-TLS path still goes
   through the protocol. **This is the fiddliest part** — check
   `OnWritable`'s `FTlsFileBuf` branch against the new protocol-output path.
6. `--tls-self-signed` and `TestTlsReactor`'s 12 tests are the gate; also
   re-verify the boot smoke at `--tls-self-signed` (it is NOT in `boot_smoke.sh`
   today — consider adding a TLS smoke step).

### What NOT to change

- `ServerSettings.ApplyTo` keeps setting `TlsEnabled`/`TlsCredentials`; the
  reactor turns them into the decorator on accept, so nothing above changes.
- The demo's `MakeProtocol` (THttpProtocol + OnWebSocket) is unchanged; TLS
  wrapping happens in the reactor, so a WebSocket over TLS is the *inner*
  protocol's own `TakeUpgrade` — and `TTlsProtocol` currently REFUSES an inner
  `paUpgrade` (stated in its header). That refusal is correct until the
  upgrade-over-TLS question is decided; it will make `--ws --tls-self-signed`
  fail cleanly rather than silently, which is the right first move.

## CORRECTION to the step 4 wiring plan above (surveyed at `662ad1e`)

**The plan above assumes the built-in HTTP path has a protocol to wrap. It does
not — and forcing one would lose routing, middleware, DI and the hooks.**

What I checked:

- `TReactor` has TWO dispatch paths. The **built-in path** (no
  `ProtocolFactory`) parses HTTP in `OnReadable` and dispatches through
  `FDispatcher.Run` — that is where the router, middleware, the container scope,
  `FOffload`, `FFileHook` and `FContextHandler` live (32 references).
- The **protocol path** (`FProtocols[ASlot] <> nil`) is `THttpProtocol`, and it
  has **none** of those — grep for `FRouter|FDispatcher|FOffload|FFileHook|
  FContextHandler` in `HttpProtocol.pas` returns **0**. It is a bare
  parse/serialise loop.
- **TLS today rides the built-in path.** `TestTlsReactor` builds
  `TReactor.Create(0, Handle)` with no `ProtocolFactory` at all;
  `apps/server` sets one only with `--ws`. So the proposed
  "`CoreOnAccept`: `TTlsProtocol.Create(FTlsCred, FProtocolFactory())`" is a
  no-op for every TLS server that exists — and if TLS were made to force the
  protocol path, TLS servers would silently stop routing.

So step 4 cannot be finished by wiring alone. It needs **HTTP's default path to
be a protocol** — i.e. the dispatcher (routing, middleware, DI, error boundary,
offload hook, file hook) moves into `THttpProtocol` (or a successor), and then
`TTlsProtocol` wraps it uniformly for every connection.

That is the "seam covers HTTP" goal the extraction has been walking toward, and
it is a feature, not a wiring change:

- the dispatcher already exists (`src/http/Wirthy.HttpDispatch.pas`, `THttpDispatcher`)
  — `THttpProtocol` would own one and call `Run` from its parse loop;
- the hooks (`FOffload`, `FFileHook`, `FContextHandler`) are `src/server` types
  (`TOffloadHook`, `TFileHook`, `TContextHandler`) and would have to move down to
  `src/http` first, the same way the three handler types did in step 3a;
- the `TRequestContext`/scope binding already lives in `src/http`.

Until that exists, the honest state is: **TLS remains fd-driven on the built-in
path** (`ConnRecv`/`ConnSend`), and `TTlsProtocol` + `ITlsMemorySession` serve
the protocol path (`--ws`), where a protocol actually exists. Nothing is
regressed; the decorator is ready for the day HTTP becomes a protocol.

**Not to do:** do NOT make `TlsEnabled` force `ProtocolFactory` — that trades a
working TLS server with routing for a TLS server without it.

## Step 4 — DONE (`ea65f3b`, `0d977cf`, part of `Http_As_A_Protocol`)

The blocker above is gone: HTTP's default path IS a protocol now, so
`TTlsProtocol` wraps it uniformly for every connection.

- `CoreOnAccept` creates the protocol (the app's factory, else
  `MakeHttpProtocol`) and then wraps it: `if FTlsEnabled then FProtocols[Slot] :=
  TTlsProtocol.Create(FTlsCred, FProtocols[Slot])`.
- deleted: `StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions` (the array and its
  construction), the two `TlsState` guards in `OnReadable`/`OnWritable`, and the
  TLS branches of `ConnRecv`/`ConnSend` — those two are plain `fpRecv`/`fpSend`
  now, because the bytes on the wire are ciphertext the decorator owns.
- the handshake deadline stayed in the reactor sweep, keyed to a new
  `ITlsHandshakeProbe.HandshakePending` — **not** `(FProtocols[I] as
  TTlsProtocol).State`, which is not legal Pascal (an interface has no static
  relationship to its implementor).
- `FTlsFileBuf` did not survive: it was already deleted with the sendfile path
  when the file hook became a bounded-buffer producer (2c step 4).
- `boot_smoke.sh` gained a `--tls-self-signed` step (a second server on PORT+1,
  `https /health` 200 with `curl -k`).
- gate: `TestTlsReactor`'s 9 tests, `make check` (902 tests, leak, isolation,
  boot smoke with TLS).

**A regression the wrap introduced and that was found by the bench**
(`ff38423`): the decorator made TLS handshake p50 40–60% worse under concurrency
at identical aggregate throughput, because the fd-backed session used to write
ciphertext inside its own handshake step while the decorator queued it and armed
write interest — an extra event-loop turn per flight. `SendOrQueue` (try a
direct non-blocking send before queueing) plus a bounded pull-and-drain loop
restored it: p50 at 2,000 connections 3,171 ms → 1,988 ms (baseline 1,978);
p50 at 10,000 15,459 ms → 8,560 ms (baseline 9,840).
