# HTTP As A Protocol

## Overview

Make `THttpProtocol` the **default** path for HTTP — so that every connection,
not only those with `--ws`, goes through `IConnectionProtocol`. Then TLS,
WebSocket, a cache protocol and anything else compose the same way: by wrapping.

This is the last step of `docs/features/Http_Reactor_Extraction/`, and it is
what makes `TTlsProtocol` usable: a decorator needs something to wrap.

## Problem Statement

`TReactor` has **two** dispatch paths, and only one of them is a protocol:

| | built-in path | protocol path |
| --- | --- | --- |
| when | `ProtocolFactory = nil` (the default) | `--ws` / a factory is set |
| parser | reactor's `ServeRequests` | `THttpProtocol.OnData` |
| router, middleware, DI | **yes** (`FDispatcher.Run`) | **no** |
| offload / outbound / file hooks | **yes** | **no** |
| request lifecycle, scopes | **yes** | **no** |
| streaming bodies | yes | **no** — 501 |
| TLS | yes (`ConnRecv`/`ConnSend`) | n/a |

That split is what blocked extraction step 4: `TTlsProtocol` can wrap a
protocol, but the HTTP path that real servers use is not one. Wiring TLS to the
protocol path today would silently drop routing from every TLS server.

## Goals

- **One HTTP path.** The reactor builds a protocol per connection always; the
  built-in byte path is deleted, not kept as a fast alternative.
- `THttpProtocol` gains what the protocol path lacks: the dispatcher (router,
  middleware, DI), the three hooks, the lifecycle stages, the scopes and
  streaming bodies.
- `TTlsProtocol` wraps it when TLS is on — deleting `ConnRecv`/`ConnSend`'s TLS
  branches, `StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions` and the two
  `TlsState` guards from the reactor.

## Non-Functional Requirements

- **Throughput: no regression.** Measured in `docs/research/throughput-tls-ws.md`:
  `--ws` (every connection on a protocol) reads **104,572 rps** against
  **101,312** on the built-in path — **+3%, inside the noise**. The old fear
  that "the protocol path costs the whole server" is not borne out; the gate is
  a re-measure, not a promise.
- **Memory:** one protocol object per connection. Acceptable at 10k — the
  measured TLS-at-10k figure already includes a per-connection session.
- **No behaviour change** for the routes: 898 tests, `TestHttpReactor`,
  `TestTlsReactor`, the middleware suite and the boot smoke are the gate.

## The obstacle that must be solved first

**`HttpRespond` writes into the CONNECTION's write buffer, and a protocol has
none.** `BuildResponse(P: PCoreConnection; AHttp: PConnHttp; APool:
TBufferPool; ...)` and `BuildResponseFrom(...)` allocate from the pool and write
to `P^.WriteBuf`. `THttpProtocol` instead owns `FOutput: AnsiString` and hands
slices out through `TakeOutput`.

So the dispatcher cannot be moved into `THttpProtocol` unchanged. Options, to
decide in the SPEC:

1. **A sink abstraction** — `HttpRespond` fills a caller-supplied byte sink
   (an interface or a callback record) instead of a `PCoreConnection`. The
   reactor's sink writes to `P^.WriteBuf` as today; the protocol's appends to
   `FOutput`. One serialiser, two sinks.
2. **The protocol owns a connection view** — pass `PCoreConnection`/`PConnHttp`
   down from the reactor into `OnData` (a widened seam), so `HttpRespond` is
   reused verbatim. Cheaper to write, but widens `IConnectionProtocol` beyond
   "bytes in, bytes out" — the thing the seam exists to keep small.
3. **`THttpProtocol` keeps its own serialiser** — its `Serialise` already builds
   headers into an AnsiString. Extending that duplicates the response format
   (Date, Content-Length, Connection, the guard against `HttpMaxResponseBytes`)
   in two places, which is the drift this project keeps refusing.

## Dependencies

- `src/http`: `HttpDispatch` (`THttpDispatcher` — exists), `HttpRespond` (the
  serialiser — exists), `HttpContext` (the handler and hook types — moved there
  in `c8d345e`).
- `src/net`: `IConnectionProtocol`, `TReactorCore`; `NetTlsProtocol` for the
  TLS wrap (exists).
- **Nothing new.**

## Out of Scope

- Changing HTTP behaviour, response format, headers or timeout policies.
- The cache / RESP protocol (this unblocks it; it is not part of it).
- Removing `TReactor` — it stays the kernel and keeps the wiring.

## Risks

| Risk | Why it matters | Mitigation |
| --- | --- | --- |
| Throughput regression | Every connection pays a protocol object | Measured +3% / no regression (`throughput-tls-ws.md`); re-measure as the gate |
| Streaming bodies come back as 501 | `THttpProtocol` currently refuses a `bmStreaming` response | Covered explicitly — the streaming path must move too, or `/stream` breaks |
| Two response serialisers drift | `THttpProtocol.Serialise` vs `HttpRespond` | One serialiser, one sink — do not extend `Serialise` |
| TLS regression | `TestTlsReactor`'s 12 tests are the only TLS-on-the-reactor proof | Gate on them plus the `--tls-self-signed` boot smoke (add it to `boot_smoke.sh`) |
| The router silently stops firing | Exactly the failure the two-path split produces today | A routed route must be served on the protocol path in the test suite, not just a handler |
