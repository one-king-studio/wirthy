# Implementation Plan: HTTP As A Protocol v1

**Related Specification:** `Http_As_Protocol_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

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

- [ ] `paPark` in `TProtocolAction` and `function OnResume: TProtocolAction` on
      `IConnectionProtocol` (net/src)
- [ ] `IProtocolHost` in `src/net`: `ParkOnWork` / `ParkOnOutbound` /
      `ParkOnFile` / `Wake` / `TakeParked`
- [ ] `TProtocolFactory` takes the host;
      `TReactor` implements `IProtocolHost` by lifting `TryOutbound` + the
      offload branch + `ServeFromFile` into methods
- [ ] `THttpProtocol` owns the three hook properties and the precedence
      outbound → file → offload → dispatch
- [ ] **The sendfile trade (operator-approved):** the file path goes through a
      bounded buffer as a producer, which DELETES `FileFd`/`FileOffset`/
      `FileRemaining`, the sendfile branch in `OnWritable`, and `FTlsFileBuf`.
      Record the zero-copy regression for `/static` with TLS off in the SPEC.
- [ ] **Gate:** `make check`; `TestHttpReactor`'s offload and static tests over
      the protocol path, with a factory set

## Phase 3 — the reactor wiring

- [ ] `CoreOnAccept` always sets `FProtocols[Slot] := FProtocolFactory`
- [ ] Delete `ServeRequests`, `OnReadable`'s built-in branch, `OnWritable`'s
      response branch, `ConnRecv`, `ConnSend`
- [ ] **Gate:** `make check` — `TestHttpReactor`, the middleware suite, the boot
      smoke

## Phase 4 — TLS as the wrap

- [ ] `TTlsProtocol.Create(cred, inner)` when TLS is on; delete `StartTls`,
      `DriveTls`, `CloseTls`, `FTlsSessions`, the two `TlsState` guards
- [ ] The handshake deadline stays in the reactor sweep, keyed to
      `(FProtocols[I] as TTlsProtocol).State = tlsWrappedHandshake`
- [ ] `FTlsFileBuf` stays; its write queues through the protocol output
- [ ] `boot_smoke.sh` gains a `--tls-self-signed` step (it has none today)
- [ ] **Gate:** `make check`; `TestTlsReactor`'s 12 tests

## Phase 5 — close out

- [ ] `make bench SCALE=0.2` — the throughput re-measure (SPEC §7: +3% measured,
      gate is "inside the spread")
- [ ] Update `SPEC.md` where the implementation diverged; rename to `.DONE.md`
- [ ] Update the `FEATURES.md` row and `docs/features/Http_Reactor_Extraction/`
      (step 4 done)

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
