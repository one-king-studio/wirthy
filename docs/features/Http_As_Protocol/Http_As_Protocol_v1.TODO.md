# Implementation Plan: HTTP As A Protocol v1

**Related Specification:** `Http_As_Protocol_v1.DONE.md` (was `.SPEC.md`)
**Related Feature:** `FEATURE.md`

**STATUS: DONE.** All five phases plus the unplanned Phase 2c are committed and
gated: 902 tests, `make check` green (leak, isolation, boot smoke with TLS),
`make bench SCALE=0.2` all 8 phases PASS. The divergences from the SPEC are
recorded at the bottom of this file.

## Overview

Five phases, each `make check`-green. The order matters: the **sink** first
(behaviour-neutral), then the dispatcher into the protocol, then the reactor
wiring and the TLS wrap, then the re-measure.

## Phase 0 — the artifact chain

- [x] `FEATURE.md`, `SPEC.md`, this file
- [x] Add the row to `docs/features/FEATURES.md`

## Phase 1 — the sink (behaviour-neutral)  — DONE (`30c81dd`)

- [x] `TResponseSink` in `HttpRespond.pas` — as shipped it is a `Context` plus
      two PLAIN function pointers (`Reserve`, `Commit`), not a single `Write`
      callback: the serialiser needs a pointer to write into, and two plain
      function pointers keep the per-response path allocation-free (an
      `of object` method reference would carry an interface reference)
- [x] `BuildResponseTo` / `BuildResponseFromTo` take a sink; the connection-based
      `BuildResponse` / `BuildResponseFrom` stayed as thin wrappers, so **no
      existing caller or test changed** — `TestHttpRespond`'s exact-byte
      assertions passed untouched, which is the behaviour-neutral proof
- [x] `ReactorSink(var ACtx, P, APool)` writes to `P^.WriteBuf` exactly as
      before. `ACtx` is CALLER-OWNED: a first cut did `New(Ctx)` inside and
      leaked, since a record of plain function pointers has no destructor
- [x] **Gate:** `make check` green, 899 tests (one new: a custom array-backed
      sink gets the same bytes as the connection buffer, with no
      `PCoreConnection` in sight)

## Phase 1b — the sink in the DISPATCHER  — DONE (`1122d68`)

- [x] `THttpDispatcher.Run/DispatchTerminal/SerialiseFResp/BuildFixed` take
      `const ASink: TResponseSink` where they took `PCoreConnection` +
      `TBufferPool`; `AConn`/`APool` have 0 references in the unit
- [x] the parked link fields shrink 3 -> 2 (Sink, Http): a sink carries its own
      context
- [x] the per-connection HTTP state (`CloseAfterWrite`, `StreamBody`,
      `StreamDone`) is still set here, NIL-TOLERANT: a protocol passes nil
- [x] the reactor builds the sink per request, `ReactorSink(SinkCtx, P,
      FCore.Pool)`, with SinkCtx a stack local (the sink POINTS at it)
- [x] **Gate:** `make check` green, 899 tests — the sink is threaded through
      and the cascade is unchanged

## Phase 2 — the dispatcher into `THttpProtocol`   — DONE

- [x] `THttpProtocol` owns a `THttpDispatcher`, a `TRequestState` and a sink.
      **The three hooks moved to Phase 2c** (below): they are reactor machinery
      and the seam has no way to park a connection, so owning the properties
      before the seam can honour them would be a setting that does nothing.
- [x] `OnData` becomes: parse → lifecycle stages → `FDispatcher.Run` →
      `TakeOutput`
- [x] **Streaming bodies** — the 501 is gone. `TakeOutput` pulls one bounded
      chunk per call (`PullChunk`), framing it chunked on `bmStreaming`; the
      old `Serialise` and its duplicate head format were deleted, so there is
      one serialiser again.
- [x] **Gate:** `make check` green (900 tests, leak, isolation, boot smoke);
      new `ARoutedRouteAnswersOnTheProtocolPath` and
      `AStreamingBodyArrivesChunked` in `TestHttpProtocol`, replacing the
      `StreamingIsRefusedRatherThanTruncated` test whose premise this phase
      removed

Two bugs the existing suite caught, both worth remembering:

- **`Req`'s headers are SLICES into `FInput`.** Deciding the 101 upgrade after
  `Delete(FInput, 1, Res.Consumed)` read moved bytes and refused every
  WebSocket handshake (two failing tests). The decision must come BEFORE the
  consume.
- **`THttpDispatcher.LastStatus` must be set in BOTH `SerialiseFResp` and
  `BuildFixed`.** Only `BuildFixed` had it at first, so a handler's 101 left
  the status at 0 and no upgrade ever fired — and the *other* edit to
  `SerialiseFResp` had silently failed to apply. When a test fails for a
  reason that looks impossible, verify the edit landed before re-deriving the
  logic.

### Phase 2 survey notes (read before editing)

- **The three hooks cannot be RUN through the seam.** `Offload` (work pool +
  `csWaiting` + `Unwatch`), `Outbound` (`FCore.SubmitOutbound`) and `FileHook`
  (`FileFd` + sendfile) are all reactor machinery, and `TProtocolAction` has no
  value that means "park me; something will wake me". `THttpProtocol` can own
  the hook properties, but running them needs a seam extension (or they stay
  reactor-side). Phase 3 deletes the built-in path — do not do that while
  `--offload`, `/static` and `--proxy` have nowhere to live.
- **101 → paUpgrade loses its input.** The protocol can no longer read the
  response status once the dispatcher owns `FResp`. Expose
  `THttpDispatcher.LastStatus` (and set it on the 405/404 `BuildFixed` branches
  too, or say plainly it is the handler's status only).
- **Streaming works when the producer is ready.** `DriveProtocolWritable` calls
  `TakeOutput` again after each write completes, so a chunk-at-a-time protocol
  streams with no seam change. A producer returning `bsNotReady` has no wake
  path in a protocol; the built-in path used `FCore.Unwatch` + the bridge.
- **Wiring:** `THttpProtocolHandler` ≡ `TResponseHandler`, so assign it straight
  to `FDispatcher.ResponseHandler`. Own `TRequestState.Create(1)` and use slot
  0; `EnsureLifecycle`/`EnsureScope` before `Run`, finish both in `OnClosed`.
  Sink must APPEND (`SetLength(FOutput, FLen + ANeed)`; `Commit` advances `FLen`)
  so one sink serves the head and then the stream chunks. `AHttp = nil` is
  correct; `CloseAfterWrite` is `not KeepAlive`, which the protocol knows.

### Phase 2 survey notes — RESOLVED, and the one that became Phase 2c

- **The three hooks cannot be RUN through the seam** — CONFIRMED, and it is
  Phase 2c below. `Offload`, `Outbound` and `FileHook` are reactor machinery
  (work pool, `SubmitOutbound`, sendfile) and `TProtocolAction` has no value
  meaning "park me; something will wake me". They are dead on the protocol path
  TODAY too (`--ws` sets a factory and the reactor then never consults them),
  so Phase 2 regressed nothing; Phase 3 would make the hole universal, which is
  why 2c comes first.
- **101 → paUpgrade loses its input** — SOLVED with
  `THttpDispatcher.LastStatus`, set in BOTH `SerialiseFResp` and `BuildFixed`.
- **Streaming** — SOLVED for a ready producer (`PullChunk`, one bounded chunk
  per `TakeOutput`, chunked framing on `bmStreaming`). A `bsNotReady` producer
  has NO wake path: nothing in the tree returns `bsNotReady` and no test covers
  it, and the built-in path's `FCore.Unwatch` park has no re-watch either — it
  stalls there today. Stated in `HttpProtocol.pas`'s header rather than given a
  guess at a wake mechanism.
- **Wiring** — as predicted: `THttpProtocolHandler` became an ALIAS of
  `TResponseHandler` (FPC rejects two structurally identical procedural type
  *declarations* as incompatible), `Owner` of slot 0, appending sink.

## Phase 2c — the hooks across the seam  (NEW; do this BEFORE Phase 3)

Needed because Phase 3 deletes the built-in path and would take `--offload`,
`/static` and `--proxy` dark.

- [x] `paPark` in `TProtocolAction` and `IResumableProtocol.OnResume` —
      **NOT** a method on `IConnectionProtocol` (that would give nine
      implementors a method they never write); a separate interface, checked
      with `Supports`. `TTlsProtocol` forwards it.
- [x] `IProtocolHost` in `src/net`: `ParkOnWork`, `ParkOnOutbound`,
      `TakeParked`, `CountRequest`, `NoteHandlerFailure`. **`ParkOnFile` was
      dropped** — the file hook serves inline through `TFileBody` and never
      parks.
- [x] `TProtocolFactory(AHost, ASlot)`; `TReactorHost` (a separate
      `TInterfacedObject`, plain back-pointer so no cycle) implements the host
      by lifting the pool submit and `SubmitOutbound` out of `ServeRequests`
- [x] `THttpProtocol` owns the three hook properties and the precedence
      outbound → file → offload → dispatch
- [x] **The sendfile trade (operator-approved):** `HttpFileBody.pas`
      (`TFileBody`), `BuildHeadTo`, and the deletion of `FileFd`/`FileOffset`/
      `FileRemaining`, the sendfile branch and `FTlsFileBuf`
- [x] **Gate:** `make check` 902 tests; `OffloadWorksOnTheProtocolPath` and
      `AStaticFileIsServedOnTheProtocolPath` in `TestHttpReactor`

## Phase 3 — the reactor wiring

- [x] `CoreOnAccept` always creates a protocol — the app's factory, else
      `MakeHttpProtocol` (an ordinary `THttpProtocol`; the handler comes from
      the **shared** dispatcher via `IHttpHooks.ApplyDispatch`, so the factory
      passes nil)
- [x] Delete `ServeRequests`, `ServeFromFile`, `BuildResponseFrom`,
      `GrowReadBuffer`, the built-in `OnReadable`/`OnWritable` branches, the
      sendfile state, `FScratch`, `FTlsFileBuf`. **`ConnRecv`/`ConnSend` stayed
      until Phase 4** — they were the TLS seam.
- [x] **Gate:** `make check`; the four defects this surfaced are in
      `70681f9`: pipelined drain, rejected-request lifecycle, idle detection
      (RequestStartMs), and a shutdown use-after-free

## Phase 4 — TLS as the wrap

- [x] `TTlsProtocol.Create(cred, inner)` on accept; delete `StartTls`,
      `DriveTls`, `CloseTls`, `FTlsSessions`, the two `TlsState` guards
- [x] The handshake deadline stays in the sweep — **keyed to
      `ITlsHandshakeProbe.HandshakePending`, not a class cast** (an
      interface-to-class cast is not legal Pascal)
- [x] `FTlsFileBuf` did not stay: it went with the sendfile path in 2c step 4
- [x] `boot_smoke.sh` gains a `--tls-self-signed` step, and gates on a 200
- [x] **Gate:** `make check`; `TestTlsReactor`'s 9 tests

## Phase 5 — close out

- [x] `make bench SCALE=0.2` — **all 8 phases PASS** (`5fdd12f`). See the
      divergence note below: the TLS-at-10k phase now ramps over 30 s, and the
      decorator's handshake-latency regression was found and fixed (`ff38423`)
- [x] `SPEC.md` divergences recorded; renamed to `.DONE.md`
- [x] `FEATURES.md` row and `docs/features/Http_Reactor_Extraction/` (step 4)

### Where the implementation diverged from the SPEC

The SPEC is a plan; these are the places the code said something different and
the plan was wrong. Each is a measured finding, not a preference.

| SPEC said | Shipped |
| --- | --- |
| `TResponseSink` has one `Write` callback | `Context` + two PLC function pointers (`Reserve`/`Commit`): the serialiser needs a POINTER to write into, and `of object` would carry an interface reference per response |
| `THttpProtocol` owns a `THttpDispatcher` and a `TRequestState` | it **adopts the reactor's** (one shared each) — a per-connection dispatcher had no router, middleware, observer or container |
| three hooks live in the protocol | they do, plus `paPark` / `IProtocolHost` / `IResumableProtocol` (Phase 2c, discovered not planned) |
| the file hook is sendfile | a bounded-buffer producer (`TFileBody`): a protocol hands out bytes, so kernel-to-socket copy is unreachable |
| `(FProtocols[I] as TTlsProtocol).State` | `ITlsHandshakeProbe.HandshakePending` — the cast is not legal Pascal |
| `FTlsFileBuf` stays | deleted with the sendfile path |
| the throughput gate is a +3% re-measure | that number was the `--ws` seam; the TLS decorator's first cut cost 40–60% handshake p50 and was fixed (`ff38423`) |
| "10,000 established, 0 failures" is the TLS-at-10k gate | failure count is a bad acceptance test: the 10 s deadline is now enforced where the old path skipped `csWriting` connections. Ramp 30 s (1 worker) or use 4 workers |


## A constraint on every phase: DI stays optional

The container is a FRAMEWORK component, not runtime infrastructure. The reactor,
`THttpProtocol` and `TTlsProtocol` must all serve requests with **no container
wired** — DI is a convenience for application handlers, and nothing here may
make it a precondition.

- `HttpDispatch`'s unused `ContainerRegistry` uses entry was removed for this
  reason; the protocol layer names no container identifier at all.
- `TRequestState` already checks `if Container = nil then Exit(nil)`; keep that
  path alive and covered — the demo's `--no-container` flag measures it.
- If a phase of this TODO ever needs a container to work, that phase is wrong.

## Ordering notes

- **Phase 1 before 2.** The sink is behaviour-neutral and testable on its own;
  doing the dispatcher move and the sink change together would make a failure
  ambiguous.
- **Phase 2 before 3.** The protocol must carry routing and streaming BEFORE the
  reactor starts sending every connection to it — otherwise routing goes dark
  for a commit.
- **Phase 4 last.** TLS wrapping only makes sense once the protocol is the
  default path.
