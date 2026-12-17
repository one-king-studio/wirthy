# `ServerHttpReactor` — what is still in there, and what would split it

**Status:** analysis, 2026-12-15. Companion to
`docs/design/architecture-review.md` (Finding 2) and to the extraction plan in
`docs/design/reactor-layers.md`.

The extraction those documents called for **did happen**: `TReactorCore` exists
(`src/net/Wirthy.NetReactorCore.pas`, 1,320 lines, zero references to
`TRequest`/`TResponse`/`HttpTypes`, 5 tests). What did not happen is the second
half — the HTTP layer never left the unit. This records exactly what is still in
there, measured, so the next person does not begin by re-reading 3,146 lines.

## The numbers

| Measure | Value |
| --- | --- |
| Lines | **3,146** (69% of `src/server`, 4,498) |
| Was, when `reactor-layers.md` was written | 3,288 — so the unit shrank ~140 lines |
| Private fields on `TReactor` | **57** |
| Methods | **57** |
| Interface `uses` entries | **34** |
| `FCore.` delegations | 72 |
| `TRequest` / `TResponse` references | 40 |
| Per-slot parallel arrays | **8** |
| Exported types | 11 |

The 72 `FCore.` delegations are the good news: the unit *does* delegate the loop,
the accept, the watch set and the close funnel. The 40 HTTP references and the 57
fields are the bad news: it delegates the reactor and then holds an HTTP framework
alongside it.

## The six jobs still inside `TReactor`

All in one class. Each is named from its own fields and methods.

### 1. HTTP dispatch
`FRouter`, `FDispatch`, `FMiddleware`, `FRespHeaders`, `FRequestArena`;
`DispatchTerminal`, `DispatchAsLink`, `EnsureLifecycle`, `AdvanceStage`,
`FinishLifecycle`.

The router bridge, the middleware chain, handler invocation, response
serialisation and the lifecycle stage machine.

### 2. The TLS handshake state machine
`FTlsSessions`, `FTlsCred`, `FGeneratedCert`, `FTlsEnabled`, `FTlsFileBuf`,
`FHandshakeTimeoutMs`; `StartTls`, `DriveTls`, `CloseTls`.

A whole protocol state machine (states `tlsPlain`/`tlsHandshake`/`tlsReady`/
`tlsFailed`, its own deadline, its own file-buffer path) living in the HTTP
kernel. It already has the shape of a protocol — that is exactly what
`IConnectionProtocol` is for.

### 3. Container scope ownership
`FRequestLifecycles`, `FRequestScopes`, `FConnScopes`; `EnsureConnScope`,
`FinishConnScope`, `EnsureScope`, `FinishScope`.

Three separate lifetimes orchestrated here (connection scope, request scope, and
the lifecycle that anchors them). The container itself is index 3 and knows
nothing about HTTP — but the reactor is the only thing that decides when a scope
starts and ends.

### 4. Offload, outbound and file hooks
`FWorkPool`, `FWorkExtIndex`, `FOffload`, `FOutbound`, `FFileHook`,
`FOffloadThreads`, `FOffloadDirect`; `TryOutbound`, `DrainWork`,
`DispatchTerminal`'s offload path.

Three distinct "do this elsewhere" mechanisms, all coordinated in this one unit.

### 5. Its own three-policy timeout sweep
`SweepTimeouts` walks **all 10,000 slots** and applies three policies in one
pass:

1. the TLS handshake deadline (checked first, because a connection
   mid-handshake has `RequestStartMs = 0` so the slowloris guard cannot see it);
2. the HTTP header deadline (slowloris);
3. the keep-alive idle reaper.

`FLastSweepMs` and `FSweepIntervalMs` drive it from `CoreOnTurn`.

### 6. Protocol upgrade plumbing
`FProtocols`, `FStreamModes`, `FStreamProducers`; `DriveProtocol`,
`DriveProtocolWritable`, `SwapProtocol`.

The WebSocket/upgrade path: which slot runs a protocol, what its body mode is,
and the swap when one upgrades mid-connection.

## The eight per-slot parallel arrays

Everything the slot table needs beyond `TCoreConnection` is here, indexed by slot
in eight separate arrays of the same length:

```
FHttp              array of TConnHttpState     the HTTP state record
FStreamModes       array of TBodyMode
FStreamProducers   array of TBodyProduce
FRequestLifecycles array of TLifecycle
FRequestScopes     array of TServiceScope
FConnScopes        array of TServiceScope
FTlsSessions       array of ITlsSession
FProtocols         array of IConnectionProtocol
```

This is the price of the core's POD slot table (`TCoreConnection` must stay
unmanaged so the table can be `FillChar`'d and `Move`'d — see the core's own
comment). The core is right; the cost is that every new per-connection concern
adds an eighth, ninth, tenth parallel array here, and the invariant "these all
have the same length and are cleared together on slot release" is maintained by
hand in `ReleaseSlot`.

**That invariant is the one to watch.** A new array that is not cleared in
`ReleaseSlot` is the classic slot-reuse bug — the next connection on that slot
inherits the previous one's state.

## Two things genuinely missing, not just unsplit

### A. Two deadline mechanisms, one of them unused — **RESOLVED, deleted**

*(2026-12-16: `SetDeadline` never gained callers, so the core's whole deadline
path was deleted — `aa644ab`. The HTTP reactor's three-policy sweep is the one
mechanism; see the end of this section.)*

`TReactorCore.SetDeadline` exists and — verified by grep across `src/` — has **no
production caller**: the only call is in `tests/TestNetReactorCore.pas`.
Meanwhile `SweepTimeouts` here walks the whole slot table for three policies.

So there are still two deadline systems: the core's generic one (only a test
drives it) and the reactor's own three-policy sweep (used).

**Corrected from the first version of this note.** It said the core "sweeps
10,000 slots every second for deadlines nothing ever sets". That was true when
board #47 was written and is **no longer**: `Sweep` now early-exits on
`FDeadlineCount <= 0`, so with no deadlines set it does not walk the table at
all. The *duplication* remains; the *idle cost* does not.

`reactor-layers.md` says the intent: *"the HTTP adapter registers its header
deadline; TLS registers its handshake deadline. Both register through one core
API."* That registration never happened.

**Decided: deleted** (`aa644ab`). `SetDeadline`, `OnDeadlineExpired`,
`TDeadlineExpired`, the per-connection `DeadlineMs`/`DeadlineTag`, the
`FDeadlineCount` gate, the `Sweep` it drove and the `SweepIntervalMs` timer are
all gone from `TReactorCore`, together with the one test that exercised them.
The HTTP reactor's `SweepTimeouts` — idle, header/slowloris and TLS handshake in
one pass — is the single deadline mechanism, covered by `TestTlsReactor` and the
slowloris tests.

Registering through the core instead was the other option the plan named. It was
not taken: it would thread a `DeadlineTag` meaning through the reactor and add a
registrar, for a mechanism whose only consumer already works.

### B. No seam between the reactor and the HTTP application

The class is still called `TReactor` — asserting it **is** the reactor, while
`TReactorCore` is what actually is one. There is no `THttpKernel` holding router,
middleware, dispatcher, response serialiser and keep-alive policy as a protocol
plugged into the core.

`IConnectionProtocol` exists and is used (WebSocket goes through it, and it is
tested). The HTTP dispatch path does not sit behind an equivalent boundary — it
is interleaved with the reactor's own callbacks (`CoreOnAccept`, `CoreOnReadable`,
`CoreOnWritable`, `CoreOnTurn` all reach into HTTP state).

## What "done" would look like

- **`THttpKernel`** (or `THttpProtocol`) owning: router bridge, middleware
  invocation, handler dispatch, response serialisation, keep-alive policy,
  lifecycle stages.
- **`TReactor`** reduced to wiring: listener, protocol factory, per-turn hooks.
  Target 600–900 lines rather than 3,146. Renamed if it no longer names the
  thing — the name is part of the problem.
- **TLS behind `IConnectionProtocol`** — it already is a state machine with a
  deadline, which is precisely the seam.
- **One deadline mechanism.** **Done** — the core's unused path was deleted (`aa644ab`); the reactor's three-policy sweep is the one mechanism.
- **Per-slot HTTP state moves out of the parallel arrays** into storage the
  protocol owns — which removes the hand-maintained "clear all eight in
  `ReleaseSlot`" invariant.

## Why it is worth doing, and why it is not urgent

It is the integration point every change passes through: 34 interface
dependencies, and a disproportionate share of this session's compile failures
were in or against this file. It also means an application wanting a *different*
protocol cannot lift the HTTP-free part and leave HTTP behind — the thing
`reactor-layers.md` set out to make possible.

But nothing has made it more urgent. The boot smoke gate (architecture review
recommendation 1) was the right thing to do first, and it found two bugs in its
first five minutes. This is recommendation 3.
