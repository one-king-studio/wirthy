# Implementation Plan: HTTP As A Protocol v1

**Related Specification:** `Http_As_Protocol_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

## Overview

Five phases, each `make check`-green. The order matters: the **sink** first
(behaviour-neutral), then the dispatcher into the protocol, then the reactor
wiring and the TLS wrap, then the re-measure.

## Phase 0 — the artifact chain

- [x] `FEATURE.md`, `SPEC.md`, this file
- [ ] Add the row to `docs/features/FEATURES.md`

## Phase 1 — the sink (behaviour-neutral)

- [ ] `TResponseSink` in `HttpRespond.pas`: a `Ctx` + a `Write` method reference
- [ ] `BuildResponse`/`BuildResponseFrom` take a sink instead of
      `PCoreConnection`/`PConnHttp`/`TBufferPool`
- [ ] The reactor's sink writes to `P^.WriteBuf` exactly as today
- [ ] **Gate:** `make check`; `TestHttpRespond`'s exact-byte assertions unchanged

## Phase 2 — the dispatcher into `THttpProtocol`

- [ ] `THttpProtocol` owns a `THttpDispatcher`, a `TRequestState`, the three
      hooks (`Offload`, `Outbound`, `FileHook`) and a sink
- [ ] `OnData` becomes: parse → lifecycle stages → hooks → `FDispatcher.Run` →
      `TakeOutput`
- [ ] **Streaming bodies** (`bmStreaming`) — currently 501: must move, or
      `/stream` breaks. Check `TakeOutput` can hand out a producer's chunks
- [ ] **Gate:** `make check`; a new test that a ROUTED route answers on the
      protocol path; a new test that a streaming body works there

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
