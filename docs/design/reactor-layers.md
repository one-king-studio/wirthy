# The reactor core as the framework foundation

**Status:** design accepted, extraction in progress.

## The goal this serves

> A non-blocking loop as the foundation, with server applications built on top —
> a web server, a cache (Redis clone), and anything else that speaks a protocol.

That means the dependency arrow points **from the application down into the loop**,
never the reverse. Today it points the other way.

## The problem, with evidence

`src/server/ServerHttpReactor.pas` is **3,288 lines**, which is **75% of the entire
`src/server` layer** (4,359 lines across 4 units), and it contains **40 references
to `TRequest`/`TResponse`**.

It is simultaneously:

- the accept loop
- the connection/slot table and free list
- the timeout sweeper
- the TLS handshake state machine
- the `IConnectionProtocol` dispatcher
- the **HTTP** dispatcher, router bridge, keep-alive policy, response serialiser
- the offload and outbound coordinators

Because that one unit holds the loop, any other application — a cache — must sit at
`src/server` (index 16) to reach it, which means depending on HTTP. The one-way
rule forbids it, correctly.

`docs/design/design-gap-analysis.md` already lists this: *"the reactor is
HTTP-coupled (seam not extracted)"*.

## Target structure

```
    apps/webserver        apps/cache          apps/<anything>
         │                    │                     │
    HttpProtocol         RespProtocol        <YourProtocol>      ← protocols (plugins)
         └────────────────────┼─────────────────────┘
                       TReactorCore                                ← the foundation
                  (accept, slots, watch, sweep)
                              │
                IIoMultiplexer + async core                        ← primitives
```

After this split, `AGENTS.md`'s claim that `src/server` is *"the kernel"* becomes
false in the useful direction: **`TReactorCore` in `src/net` is the kernel**, and
`src/server` is *the HTTP application* built on it.

## The three seams (already built, unchanged)

| Seam | Direction | Implemented by |
| --- | --- | --- |
| `IConnectionProtocol` | inbound | `THttpProtocol`, `TWebSocketProtocol`, future `TRespProtocol` |
| `IOutboundCall` | outbound | `TTunnelExchange`, future DB client |
| `IIoMultiplexer` | readiness | epoll, poll |

The seam contracts do not change. Only their **caller** becomes protocol-agnostic.

## The architectural test

> **If a protocol cannot be written without touching the core, the boundary is wrong.**

HTTP, WebSocket, RESP and a raw TCP echo must all be plugins. A cache protocol is
the demanding case: long-lived, no request/response framing, no keep-alive policy.
The seam already has the escape hatches (`paContinue`, `IsLongLived`) but they must
move **down** with the loop, not stay in the HTTP adapter.

## What moves, what stays

| Moves to `TReactorCore` (`src/net`, index 2) | Stays in `TReactor` (`src/server`, index 16) |
| --- | --- |
| `FConns` slot table, free list | `TRequestHandler` / `TResponseHandler` / `TContextHandler` adaptation |
| `AcceptAll`, `ReleaseSlot`, `CloseConnection` | `ServeRequests`, `Dispatch*`, `BuildResponse*` |
| `SweepTimeouts` (split, see below) | Router / container / lifecycle / `OnStage` bridges |
| `DriveProtocol`, `DriveProtocolWritable`, `SwapProtocol` | HTTP keep-alive policy |
| `DriveOutbound`, `TryOutbound` | TLS **policy** (`TlsEnabled`), not mechanism |
| `ConnRecv` / `ConnSend` (TLS mechanism) | Offload hook (`TOffloadHook`) |
| EMFILE reserve, buffer-pool wiring | Per-request arena |

Estimated split: **~1,800 lines core / ~1,500 lines HTTP adapter**. That is an
estimate from where the HTTP references cluster, not a counted split.

## The risky part: the timeout sweep

`SweepTimeouts` currently walks every slot and mixes three unrelated policies in
one pass:

1. TLS handshake deadline
2. HTTP header deadline (slowloris)
3. Idle reaping

**They split by owner.** The core sweeps idle and outbound-waiting connections and
knows a generic "deadline" concept; the HTTP adapter registers its header
deadline; TLS registers its handshake deadline. Both register through one core
API — a per-connection deadline plus a callback — so the core never learns what
the deadline *means*.

This is the single most likely regression: the existing tests cover handshake
abandonment, trickled handshakes, and plaintext exemption. They must stay green.

## Extraction order, each step gated

1. **`TReactorCore` in `src/net`, no behaviour change.** Slot table, accept, watch,
   protocol dispatch, outbound dispatch, generic deadline sweep. `TReactor` keeps
   HTTP and delegates. **652 tests are the proof.** ← *in progress*
2. **Protocols become plugins** — move HTTP's deadline registration onto the core
   API; verify with the existing TLS/HTTP tests.
3. **RESP framing in `src/cache`** — pure, byte-array testable, no loop needed.
   The Autobahn lesson applies: get framing right in isolation first.
4. **Cache app** — `TReactorCore` + `TRespProtocol`. This is the proof the
   extraction worked.
5. **HTTP and embedded deployment modes** — cheap once 1–4 exist.

## Where the async core fits

**Available, not mandatory.** A cache is parse → dictionary hit → write: synchronous,
microseconds, never suspends. Futures there add allocation and scheduling for work
that does not wait. The async core earns its place where something genuinely waits
— an offloaded query, an outbound call, a timer — and `NetAsyncBridge` is already
the join point for when it does.

Build on the reactor core; let the async core be optional per application. This
keeps a cache server thin and stops the foundation becoming a framework tax.
