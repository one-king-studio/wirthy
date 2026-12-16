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
- [ ] Add the row to `docs/features/FEATURES.md`
- [ ] Point `ROADMAP.md`'s "Live work" section at this feature

## Step 0 — the pure helpers

- [x] `ReasonPhrase` already in `src/http/HttpTypes.pas`
- [x] `HttpDateNow`, `EncodeChunkWire`, `EncodeLastChunkWire` already in `src/http/HttpResponse.pas`
- [ ] Move `WriteCapacity` (reads only `P`) to a unit-level function taking `P: PCoreConnection`
- [ ] Gate: `make check`

## Step 1 — the response serialiser

- [ ] Move `MaxResponseBytes` to `src/http/HttpResponse.pas` (a `src/http` unit
      cannot `uses` a `src/server` one)
- [ ] **Test** `TestHttpRespond`: exact status line and header bytes for a fixed response
- [ ] **Test**: `Content-Length` equals the body length; empty body is zero
- [ ] **Test**: over `MaxResponseBytes` returns False and allocates nothing
- [ ] **Test**: a `TResponse` with `Produces` set yields headers only and reports `StreamBody`
- [ ] **Test**: `ResetResponseState` clears exactly its fields and leaves `FileFd` alone
- [ ] Implement `BuildResponse`, `BuildResponseFrom`, `ResetResponseState` in
      `src/http/HttpRespond.pas`, taking `P` and returning dispositions
- [ ] Add `TestHttpRespond` to `tests/WirthyTests.pas`
- [ ] Rewire `TReactor`'s call sites to the extracted routines
- [ ] Gate: `make check`; re-verify `/big` and `/stream` on the release binary

## Step 2 — the lifecycle stage machine

- [ ] `EnsureLifecycle`, `AdvanceStage`, `FinishLifecycle`, `EnsureScope`,
      `FinishScope`, `EnsureConnScope`, `FinishConnScope` move out
- [ ] Gate: `make check`; `TestHttpLifecycle` still proves `rsCompleted` fires once

## Step 3 — the HTTP dispatch

- [ ] `DispatchTerminal`, `DispatchAsLink`, `ServeRequests`, `OnReadable`,
      `OnWritable` into a `THttpKernel` owned by the reactor
- [ ] Gate: `make check`; `make boot-smoke`; throughput re-measure

## Step 4 — TLS behind the protocol seam

- [ ] `StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions`, `FTlsFileBuf`,
      `FHandshakeTimeoutMs` become a protocol implementation
- [ ] Gate: `make check`; `TestTlsReactor` (21 tests) is the proof

## Step 5 — one deadline mechanism

- [ ] Register HTTP's header and TLS's handshake deadlines through
      `TReactorCore.SetDeadline`, or delete the core's unused path
- [ ] Gate: `make check`; the three timeout policies still covered

## Close out

- [ ] `make check` green
- [ ] Update `SPEC.md` where the implementation diverged
- [ ] Rename this file to `.DONE.md`; update the `FEATURES.md` row

## Full plan reference

`docs/design/server-http-reactor-extraction-plan.md` — the constraints, the
traps from the last migration, and the target metrics.
