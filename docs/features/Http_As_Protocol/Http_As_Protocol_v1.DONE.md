# Specification: HTTP As A Protocol v1 — DONE

**Related Feature:** `FEATURE.md`
**Related:** `docs/features/Http_Reactor_Extraction/` (step 4 is unblocked by
this and done)

**STATUS: DONE.** Kept as the SPEC it was, with a divergence table at the end
(§8) recording every place the implementation said something different and the
plan was wrong. `make check` green (902 tests, leak, isolation, boot smoke with
`--tls-self-signed`), `make bench SCALE=0.2` all 8 phases PASS.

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

## 8. Divergence: where the implementation disagreed with this SPEC

Each row is a measured finding, not a preference. The SPEC above is left as it
was written so the difference can be read.

| § | SPEC said | Shipped |
| --- | --- | --- |
| 2 | `TResponseSink` has one `Write` callback | `Context` plus two PLAIN function pointers (`Reserve`/`Commit`): the serialiser needs a POINTER to write into, and an `of object` method reference would carry an interface reference on the per-response path |
| 3 | `THttpProtocol` owns a `THttpDispatcher` and a `TRequestState` | it **adopts the reactor's** shared ones (`IHttpHooks.ApplyDispatch`) — a per-connection dispatcher had no router, middleware, observer or container |
| 3 | the three hooks live in the protocol | they do, and getting them there needed **Phase 2c**, which was not planned: `paPark` in `TProtocolAction`, `IResumableProtocol.OnResume` (a separate interface, not a method on `IConnectionProtocol`), `IProtocolHost` in `src/net`, `TProtocolFactory(AHost, ASlot)` |
| 3 | the file hook is sendfile | a bounded-buffer producer (`src/http/Wirthy.HttpFileBody.pas`, `TFileBody`) — a protocol hands out bytes, so the kernel-to-socket copy is unreachable |
| 4 | `(FProtocols[I] as TTlsProtocol).State = tlsWrappedHandshake` | `ITlsHandshakeProbe.HandshakePending` — an interface-to-class cast is not legal Pascal |
| 4 | `FTlsFileBuf` stays | deleted with the sendfile path in 2c step 4 |
| 4 | delete `ConnRecv`/`ConnSend` | they survive as plain `fpRecv`/`fpSend` — the TLS branches went, the two helpers stayed |
| 6 | `TestTlsReactor`'s 12 tests | 9 tests in that suite; the gate is those plus `make check` and boot smoke |
| 7 | the gate is the `--ws` +3% re-measure | that number was the seam, not the decorator. The decorator's first cut cost **40–60% handshake p50** at identical throughput; `ff38423` (`SendOrQueue`) restored it: p50 at 2,000 connections 3,171 → 1,988 ms (baseline 1,978), at 10,000 15,459 → 8,560 ms (baseline 9,840) |
| 6 | "10,000 established, 0 failures" is the TLS-at-10k gate | failure count is a bad acceptance test. The 10 s `HandshakeTimeoutMs` is now enforced where the old path skipped `csWriting` connections; one worker admits ~338 handshakes/s, so 10,000 need ~30 s. `5fdd12f` ramps the bench phase over 30 s at one worker (10,000 / 0 failures / p99 690 ms); 4 workers at a 10 s ramp also passes (p99 286 ms) |

## 9. The result

**One HTTP path.** Every connection is a `THttpProtocol` — the app's factory if
it set one, otherwise `MakeHttpProtocol`. `THttpDispatcher`, `TRequestState`,
the hooks, the lifecycle and streaming all live in it; `TTlsProtocol` wraps it
when TLS is on. The reactor is wiring: accept/close hooks, the protocol drive
and resume paths, per-slot state, the sweep.

**Deleted:** `ServeRequests`, `ServeFromFile`, `BuildResponseFrom`,
`GrowReadBuffer`, the built-in `OnReadable`/`OnWritable` branches, `FScratch`,
the sendfile state (`FileFd`/`FileOffset`/`FileRemaining`) and `FTlsFileBuf`,
`StartTls`/`DriveTls`/`CloseTls`, `FTlsSessions`, the two `TlsState` guards.

**Gates:** 902 tests, `make check` green (leak, isolation, boot smoke with a
`--tls-self-signed` step), `make bench SCALE=0.2` — all 8 phases PASS.
