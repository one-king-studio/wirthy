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

- [x] `ReasonPhrase` already in `src/http/HttpTypes.pas`
- [x] `HttpDateNow`, `EncodeChunkWire`, `EncodeLastChunkWire` already in `src/http/HttpResponse.pas`
- [x] Move `WriteCapacity` (reads only `P`) to a unit-level function taking `P: PCoreConnection`
- [x] Gate: `make check`  (`9c20c16`)

## Step 1 — the response serialiser

- [x] Move `MaxResponseBytes` to `src/http/HttpResponse.pas` — as
      `HttpMaxResponseBytes`, because `HttpExchange` already exports a
      client-side `MaxResponseBytes` and two used units exporting one name
      shadow silently
- [x] **Test** `TestHttpRespond`: exact status line and header bytes for a fixed response
- [x] **Test**: `Content-Length` equals the body length; empty body is zero
- [x] **Test**: over `HttpMaxResponseBytes` returns False and allocates nothing
- [x] **Test**: a `TResponse` with `Produces` set yields headers only and reports `StreamBody`
- [x] **Test**: `ResetResponseState` clears exactly its fields and leaves `FileFd` alone
- [x] Implement `BuildResponse`, `BuildResponseFrom`, `ResetResponseState` in
      `src/http/HttpRespond.pas`, taking `P` and returning dispositions
- [x] Add `TestHttpRespond` to `tests/WirthyTests.pas`
- [ ] Rewire `TReactor`'s call sites to the extracted routines — **the ~15 call
      sites still go through three thin adapters** (`TReactor.BuildResponse`,
      `BuildResponseFrom`, `ResetResponseState`). Deliberately left for step 3,
      where the dispatcher itself moves and the adapters disappear with it.
- [x] Gate: `make check`; re-verify `/big` (1 KiB and 64 KiB) and `/stream`
      (40960 bytes) on the release binary — all correct, stderr clean
      (`52171da`)
- Found on the way: `TResponse.Init` did not reset `FBodyOwned`, so a
  `TResponse` on uninitialised stack freed arena memory in `ReleaseBody`. Fixed.

## Step 2 — the lifecycle stage machine

- [x] `EnsureLifecycle`, `AdvanceStage`, `FinishLifecycle`, `EnsureScope`,
      `FinishScope`, `EnsureConnScope`, `FinishConnScope` move out — into
      `src/http/HttpRequestState.pas`, with the three per-slot arrays and the two
      config fields; the reactor delegates and forwards `OnStage`/`Container`
- [x] Gate: `make check`; `TestHttpLifecycle` still proves `rsCompleted` fires
      once, and `TestHttpRequestState` (7 tests) proves it with no reactor at all
      (`c9fc36f`)

## Step 3 — the HTTP dispatch

- [x] `DispatchTerminal` and `DispatchAsLink` (plus the response scratch, the
      middleware chain and the four handler shapes) into `THttpDispatcher` in
      `src/http/HttpDispatch.pas` — the name in the plan was `THttpKernel`; the
      class is `THttpDispatcher` because that is what it turned out to be
      (`efa27ed`, `1eb5424`)
- [x] Prerequisite: the three handler types moved to `src/http/HttpContext.pas`
      — a `src/http` dispatcher cannot use a `src/server` unit
- [ ] `ServeRequests`, `OnReadable`, `OnWritable` into the same unit — **not
      done.** They read the connection table, the pool, the core hooks and the
      per-slot buffers; that is a larger move than the cascade and it belongs
      with step 4 (the protocol seam), where those accesses get replaced by the
      seam rather than moved.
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

- [ ] `StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions`, `FTlsFileBuf`,
      `FHandshakeTimeoutMs` become a protocol implementation
- [ ] Gate: `make check`; `TestTlsReactor` (21 tests) is the proof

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

## Remaining: step 4 — TLS behind the protocol seam

Not started. `StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions`, `FTlsFileBuf`
and `FHandshakeTimeoutMs` become an `IConnectionProtocol` implementation, gated
by `TestTlsReactor`'s 21 tests. This is the step that makes the seam cover HTTP,
and where `ServeRequests`/`OnReadable`/`OnWritable` can finally move.

## Close out

- [ ] `make check` green
- [ ] Update `SPEC.md` where the implementation diverged
- [ ] Rename this file to `.DONE.md`; update the `FEATURES.md` row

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

**Suggested shape:** `src/http/HttpDispatch.pas`, class `THttpDispatcher` —
config (router, the three handlers, middleware chain, request state) set once;
`Run(ASlot, P, AHttp, APool, const AReq, AKeepAlive, const ACtx): Boolean` does
the cascade, the middleware wrap and the error boundary that currently lives in
`ServeRequests`. `ServeRequests` keeps the parse, the hooks and the stage
advances.
