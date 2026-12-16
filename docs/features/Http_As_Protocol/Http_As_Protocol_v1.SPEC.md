# Specification: HTTP As A Protocol v1

**Related Feature:** `FEATURE.md`
**Related:** `docs/features/Http_Reactor_Extraction/` (steps 0-3, 5 done; this is
step 4's prerequisite)

## 1. Scope

How the built-in HTTP byte path becomes a protocol, so `TTlsProtocol` has
something to wrap. The **order** is what makes it safe; the contracts below are
what must not change.

## 2. The decision the FEATURE left open: one serialiser, one sink

`HttpRespond` writes to `PCoreConnection.WriteBuf`. A protocol owns no
connection. **Decision: option 1 — a byte sink.**

```pascal
{ Where a serialised response goes. Implemented twice: the reactor's sink
  writes into the connection's write buffer (pool-allocated, as today), and the
  protocol's appends to its own FOutput. }
TResponseSink = record
  Ctx: Pointer;
  Write: procedure(ACtx: Pointer; AData: PByte; ALen: PtrUInt) of object;
end;
```

`HttpRespond.BuildResponse` / `BuildResponseFrom` take a `TResponseSink` instead
of `PCoreConnection`/`PConnHttp`/`TBufferPool`, and set `ACloseAfterWrite` /
`AStreamBody` out as they do now. The `HttpMaxResponseBytes` policy check and
the exact wire format stay byte-for-byte where they are.

**Rejected: option 2** (widening `IConnectionProtocol` to receive the
connection) — the seam's worth is that a protocol is bytes-in, bytes-out; a
protocol that needs the connection's write buffer is a protocol that needs the
reactor. **Rejected: option 3** (a second serialiser in `THttpProtocol`) —
`Serialise` already duplicates the head format; extending it doubles the drift
surface.

## 3. What `THttpProtocol` gains

The dispatcher and everything the built-in path has that the protocol path does
not. All of it already exists in `src/http` after `c8d345e`:

| Gap | Source |
| --- | --- |
| router, middleware, error boundary | `THttpDispatcher` (`HttpDispatch.pas`) |
| the optional request scope (nil with no container) | bound by the same dispatcher from `TRequestState` |
| `Offload`, `Outbound`, `FileHook` | `TOffloadHook`, `TOutboundHook`, `TFileHook` (`HttpContext.pas`) |
| lifecycle stages | `TRequestState` (`HttpRequestState.pas`) |
| request/connection scopes | same |
| streaming bodies (`bmStreaming`) | currently 501 — must move, or `/stream` breaks |

`THttpProtocol` therefore owns: a `THttpDispatcher`, a `TRequestState`, the
three hooks, and a sink. **It does NOT own or require a container.** The
dispatcher binds `Ctx.Scope` from `TRequestState.ScopeAt`, which is nil when no
container was configured — the same code path serves both. DI stays a framework
convenience for application handlers; the runtime runs without it. Its `OnData` becomes: parse → `TRequestState` stages →
hooks → `FDispatcher.Run` → `TakeOutput`.

## 4. The reactor becomes wiring

- `CoreOnAccept` ALWAYS sets `FProtocols[Slot] := FProtocolFactory`; there is no
  built-in byte path.
- Delete `ServeRequests`, `OnReadable`'s built-in branch, `OnWritable`'s
  response branch, `ConnRecv`, `ConnSend`, `StartTls`, `DriveTls`, `CloseTls`,
  `FTlsSessions`, the two `TlsState` guards.
- When TLS is on, the factory wraps: `TTlsProtocol.Create(cred, inner)`.
- The handshake deadline stays in the reactor's sweep, keyed to
  `(FProtocols[I] as TTlsProtocol).State = tlsWrappedHandshake`.
- `FTlsFileBuf` (the sendfile-over-TLS bounce buffer) stays in the reactor and
  queues through the protocol's output.

## 5. Contracts that must not change

1. **The response wire bytes** — `TestHttpRespond`'s exact-byte assertions stay
   green, unmodified.
2. **`HttpMaxResponseBytes`** — refused before any allocation, as today.
3. **Routing precedence** — matched route action > 405 > context handler > 404.
   The middleware suite (`TestMiddleware`) and `TestHttpRouter` are the proof.
4. **`rsCompleted` exactly once** — `TestHttpLifecycle`, and now also through
   the protocol path.
5. **The three timeout policies** — idle, header/slowloris, TLS handshake
   (`TestTlsReactor`, the slowloris tests).

## 6. Testing Requirements

- `TestHttpRespond` unchanged (the sink change must be behaviour-neutral).
- `TestHttpReactor`'s socket tests — unchanged, now over the protocol path.
- `TestTlsReactor`'s 12 tests — unchanged, now with `TTlsProtocol` in the chain.
- A new test that a **routed** route answers on the protocol path (the failure
  this change is most likely to introduce: routing stops firing).
- A new test that `/stream`-shaped streaming still works (`bmStreaming`).
- `boot_smoke.sh` gains a `--tls-self-signed` step (it has none today).
- Gate: `make check` **and** `make bench SCALE=0.2` — the throughput re-measure
  the plan asks for.

## 7. Performance

Measured, not promised: `docs/research/throughput-tls-ws.md` records `--ws`
(every connection on a protocol) at **104,572 rps** vs **101,312** built-in —
**+3%, within noise**. The gate is that the re-measure stays inside the spread;
if it does not, the sink allocation is the first suspect.
