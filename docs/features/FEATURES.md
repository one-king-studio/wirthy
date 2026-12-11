# Features

The index. One row per feature, with its artifact chain and verified status.
A feature exists as a row here only once its `FEATURE.md` is written.

## Status vocabulary

| Status | Means |
| --- | --- |
| `planned` | Roadmap row only; no `FEATURE.md` yet |
| `specced` | `FEATURE.md` + `SPEC.md` exist; no code |
| `building` | implementation underway; `TODO.md` is live |
| `done` | `TODO.md` renamed `DONE.md`; `make check` green |
| `rejected` | investigated and declined; reason in `docs/research/` |

## Foundation

| Feature | Status | Chain | Notes |
| --- | --- | --- | --- |
| `Async_Core` | `done` (vendored) | [FEATURE](Async_Core/FEATURE.md) · [SPEC](Async_Core/Async_Core_v1.SPEC.md) · [DONE](Async_Core/Async_Core_v1.DONE.md) · [generics notes](Async_Core/FPC_Generics_Notes.md) | Pinned from the reference project at `260fc91`. **Self-contained:** `src/async/tests/` carries the library's own 11 suites (3,465 lines), and `docs/features/Async_Core/` carries its docs — the parity test reads `DONE.md` and asserts every blocked and unimplemented operator is named there, so the doc is load-bearing. Copy `src/async/` and you get code, tests and docs as one backportable unit. Extractable: `make async-isolation` fails if it ever `uses` a wirthy unit. |
| `Arena_Allocator` | `done` | [FEATURE](Arena_Allocator/FEATURE.md) · [SPEC](Arena_Allocator/Arena_Allocator_v1.SPEC.md) · [DONE](Arena_Allocator/Arena_Allocator_v1.DONE.md) | 248.6 B/connection at 10k measured through the unit; 16-byte alignment costs 3.4% over a raw slab. |

## Network stack

Ordered by dependency. The stack is layered so HTTP is a *tenant* of the
connection layer, not its landlord — see `docs/design/connection-layers.md`, and
`docs/design/design-gap-analysis.md` for the risk/feasibility of each piece.

| Feature | Status | Notes |
| --- | --- | --- |
| `Support_Slice` | `done` | `src/support/SupportSlice.pas` — `TSlice` + allocation-free compares. 13 tests. |
| `Http_Message` | `building` | [FEATURE](Http_Foundation/FEATURE.md) · [SPEC](Http_Foundation/Http_Foundation_v1.SPEC.md) · [TODO](Http_Foundation/Http_Foundation_v1.TODO.md) — request direction done: POD `TRequest`, zero-copy parser, 49 tests (21 happy + 28 adversarial). **Response done** (`src/http/HttpResponse.pas`): `TResponse` with bmEmpty/bmFixed/bmStreaming, chunked encoding, response-splitting guards, 17 tests. Client direction (`SerializeRequest`/`ParseResponse`), framing resolver, chunked DECODE, `TUrl` still to build. |
| `Request_Lifecycle` | `done` | [FEATURE](Request_Lifecycle/FEATURE.md) · [SPEC](Request_Lifecycle/Request_Lifecycle_v1.SPEC.md) · [DONE](Request_Lifecycle/Request_Lifecycle_v1.DONE.md) — `src/http/HttpLifecycle.pas`, a **hot** `TSubject<TRequestStage>` (`received` → `matched` → `handling` → `responded` → `followup` → `completed`). Wired into the reactor per **request** (a subject is one-shot, so a keep-alive connection gets a fresh lifecycle each time). **14 tests** (9 unit + 5 socket). The completion invariant is the load-bearing part: `rsCompleted` fires exactly once on every path — served, rejected, offloaded, disconnected — via `Finish` at the flush point and in `ReleaseSlot`. No lifecycle is created when `OnStage` is unassigned, so the default path costs one branch; measured **113,821 rps** on `/health` at c=50 (vs 114,947 before, within noise). |
| `Benchmark_Harness` | `building` | `make poc` reproduces the concurrency/memory sweep; `make mem-probe` and `make buf-probe` cover the calibration. Per-stage request profiler still to build. |
| `Net_Core` | `building` | `src/net/NetMultiplexer.pas` (epoll + poll), `src/net/NetBufferPool.pas` (size-classed, lazy). Reactor loop currently lives in `src/server` because it is HTTP-coupled; the general `IConnectionProtocol` seam is still to be extracted. |
| `Tcp_Server` | `building` | `src/server/ServerHttpReactor.pas` — listener, accept, free list, backpressure, idle + header timeouts, EMFILE recovery, pooled buffers, offload hook, `TCP_NODELAY`, zero-copy `sendfile`. **13 socket tests.** Measured 10k conns / 1 thread / 23.5 MB; sendfile 1 MiB at 5.0 MB RSS vs 57.9 MB buffered; `/stream` verified chunked end to end with hand-rolled dechunking in the test. `TResponseHandler` streams through `TBodyProduce` with park-on-`bsNotReady`. **Dual-stack listener** (`src/net/NetListen.pas`): binds `::` with `IPV6_V6ONLY` explicitly 0 so it accepts both families, falling back to IPv4 rather than refusing to start; shared by the single-process and cluster paths. Remaining: the reactor is HTTP-coupled (seam not extracted). |
| `Async_Io_Bridge` | `done` | `src/net/NetAsyncBridge.pas` — a scheduler the reactor drives. `Post` is safe from any thread (boxed on the calling thread, since a method reference's Data points at a caller's stack frame); `DrainOnce` runs once per loop turn and drains to quiescence, bounded so a self-reposting continuation raises instead of hanging a turn. **5 tests**, including four workers posting and all four running on the DRAIN thread. Exposed as `TReactor.AsyncScheduler` — any other scheduler runs continuations on whichever thread settled them. |
| `Tls` | `specced` | [FEATURE](Tls/FEATURE.md) — **decided**: optional, mbedTLS 3.6.7 pinned, CA **or generated self-signed** (no OpenSSL needed for generation), ~32 KiB/conn memory cost accepted, handshake as a reactor state machine. `ITlsSession` seam with want-read/want-write. Client verification on by default. **Do not copy the reference shim's handshake — it spins on non-blocking fds.** |
| `Tcp_Client` | `done` | [FEATURE](Tcp_Client/FEATURE.md) · [SPEC](Tcp_Client/Tcp_Client_v1.SPEC.md) · [DONE](Tcp_Client/Tcp_Client_v1.DONE.md) — `src/net/NetTcpConnect.pas` + `src/http/HttpClient.pas`. **Native, deliberately**: `fphttpserver` launches a PROCESS PER CONNECTION and `TFPHTTPClient` blocks the calling thread — the same mismatch in opposite directions, so the RTL's parts are used and its convenience layers are not. **Non-blocking connect** driven by the caller (timer thread not needed: the reactor already has a loop), with `SO_ERROR` as the only correct completion check and refusal/timeout/unreachable distinguished because the remediation differs. **Dual-stack** via `getaddrinfo` (netdb's `ResolveAddress6` is broken here — verified -1 for a name with an AAAA record) with `TResolvedAddr` carrying the family, because an AF_INET socket handed an AF_INET6 address fails like a timeout. **10 connect + 7 client tests**, all against real sockets including a real `::1` listener. **Four bugs found by running it**, none visible by reading: `ResolveName`'s 1/-1 convention, host-vs-network byte order (literals timed out while names worked), reading a non-blocking socket without waiting (EAGAIN on every request), and the broken `ResolveAddress6`. **Both APIs:** `THttpClient.Get` (blocking, for a CLI or worker) and `THttpExchange` (the same request in STEPS a reactor drives, with `Socket`/`NeedsWrite` exposed; `StepDoesNotBlockUntilDone` is the test that distinguishes them). `examples/http_client.pas` runs both modes side by side. **Not done:** redirects, pooling, TLS, happy-eyeballs, and wiring the server's pool into the resolver seam. **The server is dual-stack too** (`src/net/NetListen.pas`, shared by `TReactor.Listen` and `TCluster.MakeSharedListener` so `--workers 1` and `--workers N` cannot diverge); verified 200 on both `127.0.0.1` and `[::1]`. |
| `Http_Protocol` | `planned` | The `IConnectionProtocol` adapter, both directions. |
| `WebSocket` | `planned` | RFC 6455 frames, handshake, ping/pong. Usable client and server. Requires no reactor change — that is the test of the seam. |

## Application layer

| Feature | Status | Notes |
| --- | --- | --- |
| `Service_Container` | `done` | [FEATURE](Service_Container/FEATURE.md) · [SPEC](Service_Container/Service_Container_v1.SPEC.md) · [DONE](Service_Container/Service_Container_v1.DONE.md) — `src/container/ContainerRegistry.pas`. Four lifetimes (`slConstant`, `slSingleton`, `slScoped`, `slFactory`) over generic **scope** regions, not requests: the container is index 3 and may not know HTTP exists. **19 tests**, no socket and no thread. Singletons built eagerly at `Boot`, which is what makes `Resolve` lock-free. **`EServiceScopeViolation` catches the leak that review misses** — a singleton capturing a scoped service — verified to fail when the guard is removed. Disposal is reverse-order and idempotent. Lifetimes documented with a worked example each in `docs/guidelines/service-scopes.md`. |
| `Configuration` | `done` | [FEATURE](Configuration/FEATURE.md) · [SPEC](Configuration/Configuration_v1.SPEC.md) · [DONE](Configuration/Configuration_v1.DONE.md) — `src/config/ConfigStore.pas`: four layers (**default < file < env < override**), typed accessors, provenance per value. **18 tests**, plus 2 integration. Missing required keys are reported **together**; a bad value names the key and LAYER but never echoes the text (a config value can be a secret). Precedence and the collect-all behaviour are mutation-verified. The store knows nothing of HTTP or the reactor — the one-way rule holds. **Wired into the entrypoint:** flags are the OVERRIDE layer, so precedence is one rule (default < file < env < flag), verified on the release binary. `--tls-cert`/`--tls-key` are sugar that read the file and store PEM text, so the store holds one representation. Refusals exit 2. **Found by running it:** the environment layer was dead — `SetEnvironmentSource` was never called, so every `WIRTHY_*` var was ignored while all 420 tests passed. **Throughput: ~103k rps `/health`** (release, `ab`, c=50, interleaved). An earlier note here claimed the archived 113,821 did not reproduce; that was WRONG — it measures 112k–115k at the commit that recorded it. A 21% regression was hiding in the tree, from `HttpDateNow` running a varargs `Format()` per response; cached per second in `6804e2a`, which recovered ~21%. |
| `Routing` | `done` | [FEATURE](Routing/FEATURE.md) · [SPEC](Routing/Routing_v1.SPEC.md) · [DONE](Routing/Routing_v1.DONE.md) — `src/http/HttpRouter.pas`, a compiled segment trie. **19 tests**, no socket and no thread. **104 ns/match, FLAT from 7 to 10,000 routes** (`examples/routebench.pas`) via a boot-time compiled index (`Compile`): open-addressed, keyed by node + FNV-1a of the segment, with the binary search as fallback. `:name` binds a slice into the request path (no copy); `*name` binds the remainder; static beats parameter; 404 vs 405 distinguished with an allowed set. `Mount` **flattens at boot** (replays the child's route log), so dispatch cost does not depend on nesting depth. Owns `TRouteAction` rather than `TResponseHandler` because `src/server` is above `src/http`. |
| `Server_Kernel` | `done` | [FEATURE](Server_Kernel/FEATURE.md) · [SPEC](Server_Kernel/Server_Kernel_v1.SPEC.md) · [DONE](Server_Kernel/Server_Kernel_v1.DONE.md) — `src/http/HttpMiddleware.pas` + shutdown phases in the reactor. **Middleware**: an ordered chain, each link able to SHORT-CIRCUIT (an observer cannot — auth must answer *instead of* the handler, which is why this is not a lifecycle operator). Built once at `Listen`; with no chain `FDispatch` is nil and dispatch is a direct call, so the unused path costs one `Assigned`. **Graceful shutdown**: `spRunning → spDraining → spDone`; listener closed first, idle connections closed at once, in-flight responses drained under `ShutdownDeadlineMs` (5 s), forced closes counted in `DrainedWhileActive`. **8 unit + 4 socket + 4 shutdown tests**, ordering/identity/idle-reap/counter all mutation-verified. **Four bugs found by running it**, none visible to the green suite: the error boundary was left behind in the cascade extraction (killed the reactor thread), the response was not initialised before middleware (`too many headers (0)` → AV), a short-circuit produced no bytes, and **SIGTERM never reached the drain** — the single-process path installed no handler and the loop still `Break`ed. Throughput unchanged: interleaved A/B ~99.1k → ~100.1k rps. |

See `ROADMAP.md` for tiers 2 and 3 and for deferred decisions.

## Cross-cutting decisions

- `docs/guidelines/architecture.md` — the one-way library rule, enforced by
  `tests/TestArchitecture.pas`.
- `docs/design/connection-layers.md` — transport/connection/protocol layering,
  and why macOS ships on `poll`.
- `docs/design/design-gap-analysis.md` — 52 gaps with risk and feasibility, and
  the recommended build order.
- `docs/design/io-multiplexer-driver.md` — the `IIoMultiplexer` contract.
- `docs/research/memory-per-connection.md` — measured per-connection and
  per-buffer costs; the basis for every 10k claim.
