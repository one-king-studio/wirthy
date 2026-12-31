# Features

The index. One row per feature, with its artifact chain and verified status.
A feature exists as a row here only once its `FEATURE.md` is written.

**What gets built first** is set by `docs/design/batteries-and-drivers.md`: the
**core framework libraries** plug into the reactor and ship with us; everything
after is a **driver** to something external.

**The sections are a reading order, not a dependency order.** The enforced order
is `WIRTHY_LIBS` in `wirthy.mk`; nothing here restates it — see
`docs/guidelines/architecture.md`.

## Status vocabulary

| Status | Means |
| --- | --- |
| `planned` | Roadmap row only; no `FEATURE.md` yet |
| `scoped` | `FEATURE.md` exists; no `SPEC.md` yet |
| `specced` | `FEATURE.md` + `SPEC.md` exist; no code |
| `building` | implementation underway; `TODO.md` is live |
| `done` | `TODO.md` renamed `DONE.md`; `make check` green |
| `rejected` | investigated and declined; reason in `docs/research/` |

## Foundation

The leaf libraries: nothing of ours, or only `support`/`async`. Everything above may use
these; these may use nothing above.

| Feature | Status | Notes |
| --- | --- | --- |
| `Async_Core` | `done` | [FEATURE](Async_Core/FEATURE.md) · [SPEC](Async_Core/Async_Core_v1.SPEC.md) · [DONE](Async_Core/Async_Core_v1.DONE.md) · [generics notes](Async_Core/FPC_Generics_Notes.md) · [hildi](https://github.com/one-king-studio/hildi) — First-party async core: futures and the operator set. Uses no other wirthy library — `make async-isolation` fails if it ever does. |
| `Arena_Allocator` | `done` | [FEATURE](Arena_Allocator/FEATURE.md) · [SPEC](Arena_Allocator/Arena_Allocator_v1.SPEC.md) · [DONE](Arena_Allocator/Arena_Allocator_v1.DONE.md) — Bump allocator for per-request and per-connection memory. 248.6 B per connection at 10k. |
| `Hash_Primitives` | `done` | [FEATURE](Hash_Primitives/FEATURE.md) · [SPEC](Hash_Primitives/HashPrimitives_v1.SPEC.md) · [DONE](Hash_Primitives/HashPrimitives_v1.DONE.md) — SHA-256, SHA-1, MD5 and HMAC/PBKDF2 in-tree: no RTL `hash`, no assembly, no external dependency. 27 tests against published vectors. |
| `Serialization` | `done` | [FEATURE](Serialization/FEATURE.md) · [SPEC](Serialization/Serialization_v1.SPEC.md) · [DONE](Serialization/Serialization_v1.DONE.md) — `TSerializable`, the typed value model the formats share, with RESP3, JSON and TOML codecs. The framing both the event bus and the cache are built on. |
| `Slice` | `done` | `TSlice`: a pointer-plus-length view and allocation-free compares — the zero-copy type the parsers use. 13 tests. |
| `Base64` | `done` | Base64 encode/decode, shared by the WebSocket handshake and SCRAM. Deliberately lenient on input (unpadded, whitespace allowed). |
| `Compress` | `specced` | [FEATURE](Compress/FEATURE.md) · [SPEC](Compress/Compress_v1.SPEC.md) — deflate/inflate over FPC's pure-Pascal paszlib (static, no `libz.so`): zlib and gzip formats, a bounded inflate, a stream pair. No code yet. |
| `Crypto` | `done` | [FEATURE](Crypto/FEATURE.md) · [SPEC](Crypto/Crypto_v1.SPEC.md) — the crypto library at the leaf: fail-closed CSPRNG, AES-256-GCM, HKDF/HMAC, ECDSA P-256, base64url, constant-time compare. Over the vendored mbedTLS. 12 tests; `make check` green. |
| `Jwt` | `done` | [FEATURE](Jwt/FEATURE.md) · [SPEC](Jwt/Jwt_v1.SPEC.md) — generate and verify JSON Web Tokens (HS256, ES256): `alg` is a parameter never read from the token, `alg: none` refused, claims checked (`exp`/`nbf`/`iss`/`aud`). The stateless credential Auth verifies. 12 tests; `make check` green. |
| `Data_Frame` | `done` | [FEATURE](Data_Frame/FEATURE.md) · [SPEC](Data_Frame/DataFrame_v1.SPEC.md) · [DONE](Data_Frame/DataFrame_v1.DONE.md) — `TDataFrame`: one owning row set stored column-major with a row as a view, the transforms, and JSON encoding. 0.31× the memory of a row map and ~13× faster scans. |
| `Contract` | `done` | [FEATURE](Contract/FEATURE.md) · [SPEC](Contract/Contract_v1.SPEC.md) · [DONE](Contract/Contract_v1.DONE.md) — the runtime schema of a `TSerializable` value: composable, named, checkable data, no code generation and no static types. This is the runtime typing. |
| `Log_Core` | `done` | [FEATURE](Log_Core/FEATURE.md) · [SPEC](Log_Core/Log_Core_v1.SPEC.md) · [DONE](Log_Core/Log_Core_v1.DONE.md) — The logging library: the level, the record, the sink seam, the dispatcher and four sinks. `lmAsync` copies into a bounded queue and returns, so no sink ever runs on the reactor thread. |
| `Service_Container` | `done` | [FEATURE](Service_Container/FEATURE.md) · [SPEC](Service_Container/Service_Container_v1.SPEC.md) · [DONE](Service_Container/Service_Container_v1.DONE.md) — dependency injection with four lifetimes over generic scopes, not requests: the container may not know HTTP exists. Catches a singleton holding a scoped service. |
| `Work` | `done` | [FEATURE](Work/FEATURE.md) · [SPEC](Work/Work_v1.SPEC.md) — the offload pool: a bounded thread pool plus an eventfd the reactor watches, for work that must block (a file read, a SQLite commit). Consumed by the cache, the queue and the HTTP offload path. |
| `Configuration` | `done` | [FEATURE](Configuration/FEATURE.md) · [SPEC](Configuration/Configuration_v1.SPEC.md) · [DONE](Configuration/Configuration_v1.DONE.md) — layered config (default < file < env < flag) with typed accessors and provenance. Reports every missing key at once and never echoes a secret. |

## Runtime

The reactor and the protocols on it. HTTP is a *tenant* of the connection layer, not
its landlord — see `docs/design/connection-layers.md` and
`docs/design/design-gap-analysis.md`.

| Feature | Status | Notes |
| --- | --- | --- |
| `Net_Core` | `done` | The reactor core — multiplexer (epoll/poll), sized buffer pool, listeners, and the `IConnectionProtocol` seam. |
| `Tcp_Server` | `done` | The server reactor: accept, backpressure, timeouts, EMFILE recovery, offload hook. 10,000 connections on one thread at 31.3 MB. |
| `Async_Io_Bridge` | `done` | Lets the reactor drive async continuations: `Post` from any thread, drained once per loop turn. |
| `Tls` | `done` | [FEATURE](Tls/FEATURE.md) · [SPEC](Tls/Tls_v1.SPEC.md) · [DONE](Tls/Tls_v1.DONE.md) — optional TLS via mbedTLS, server and client, verification on by default, self-signed certificate minted at boot. ~45 KB per connection; the limit is handshake CPU (~310/s per thread), not capacity. |
| `Tcp_Client` | `done` | [FEATURE](Tcp_Client/FEATURE.md) · [SPEC](Tcp_Client/Tcp_Client_v1.SPEC.md) · [DONE](Tcp_Client/Tcp_Client_v1.DONE.md) — the non-blocking TCP connect the reactor drives, and the HTTP client on top of it. Native — the RTL's blocking client was not reused. |
| `Http_Message` | `done` | [FEATURE](Http_Foundation/FEATURE.md) · [SPEC](Http_Foundation/Http_Foundation_v1.SPEC.md) — request and response types, the zero-copy parser and serialiser, and `TUrl`. |
| `Request_Lifecycle` | `done` | [FEATURE](Request_Lifecycle/FEATURE.md) · [SPEC](Request_Lifecycle/Request_Lifecycle_v1.SPEC.md) · [DONE](Request_Lifecycle/Request_Lifecycle_v1.DONE.md) — publish/subscribe hooks on the request stages (`received` → `completed`). Off by default: no lifecycle is created unless someone subscribes. |
| `Http_Reactor_Extraction` | `done` | [FEATURE](Http_Reactor_Extraction/FEATURE.md) · [SPEC](Http_Reactor_Extraction/Http_Reactor_Extraction_v1.SPEC.md) · [DONE](Http_Reactor_Extraction/Http_Reactor_Extraction_v1.DONE.md) — moved HTTP out of the server reactor and back into `src/http`, so the reactor carries no protocol of its own. |
| `Http_As_Protocol` | `done` | [FEATURE](Http_As_Protocol/FEATURE.md) · [DONE](Http_As_Protocol/Http_As_Protocol_v1.DONE.md) · [TODO](Http_As_Protocol/Http_As_Protocol_v1.TODO.md) — every connection is a protocol object: HTTP rides the seam like any other protocol, and TLS wraps it as a decorator. |
| `Http_Protocol` | `done` | [FEATURE](Http_Protocol/FEATURE.md) · [DONE](Http_Protocol/Http_Protocol_v1.DONE.md) — `THttpProtocol`: HTTP as one implementation of the connection seam, replaceable by another. |
| `WebSocket` | `done` | [FEATURE](WebSocket/FEATURE.md) · [SPEC](WebSocket/WebSocket_v1.SPEC.md) · [DONE](WebSocket/WebSocket_v1.DONE.md) — RFC 6455 WebSocket: framing, reassembly, handshake, an acceptance test through a real reactor, and a client. |

## Core libraries

The batteries that plug into `TReactorCore` and ship with us.

| Feature | Status | Notes |
| --- | --- | --- |
| `Events` | `done` | [FEATURE](Events/FEATURE.md) · [SPEC](Events/Events_v1.SPEC.md) · [DONE](Events/Events_v1.DONE.md) — the event bus: supervisor and workers publish and subscribe, in-process or across a fork. At-most-once — drop and count on overflow; durability is `Queue`'s job. |
| `Cluster` | `done` | [FEATURE](Cluster/FEATURE.md) · [SPEC](Cluster/Cluster_v1.SPEC.md) — the process supervisor: fork, reap, restart, one bus per worker, two listener strategies (`SO_REUSEPORT` on Linux, shared fd elsewhere) plus per-worker ports for a sharded deployment. Protocol-agnostic through `IClusterWorker`; a core framework library. |
| `Cache` | `done` | [FEATURE](Cache/FEATURE.md) · [SPEC](Cache/Cache_v1.SPEC.md) · [DONE](Cache/Cache_v1.DONE.md) — a RESP cache server on the reactor: TTLs, a hard byte bound, and a disk tier. The first core framework library. 73 tests. |
| `Cache_Fill` | `done` | [FEATURE](Cache_Fill/FEATURE.md) · [SPEC](Cache_Fill/CacheFill_v1.SPEC.md) · [DONE](Cache_Fill/CacheFill_v1.DONE.md) — the stampede gate: concurrent misses for one key coalesce into a single producer, the rest wait on the same fill. |
| `Queue` | `done` | [FEATURE](Queue/FEATURE.md) · [SPEC](Queue/Queue_v1.SPEC.md) · [DONE](Queue/Queue_v1.DONE.md) — a durable job queue on the reactor: leased, retried, dead-lettered, with a blocking pop that parks the connection instead of a thread. |

## Drivers

A capability the OS or another process provides; the framework adds one contract.

| Feature | Status | Notes |
| --- | --- | --- |
| `Database_Wire_Protocols` | `building` | [FEATURE](Database_Wire_Protocols/FEATURE.md) · [SPEC](Database_Wire_Protocols/DatabaseWireProtocols_v1.SPEC.md) · [TODO](Database_Wire_Protocols/DatabaseWireProtocols_v1.TODO.md) — the Postgres and MySQL wire protocols spoken directly on the reactor — TLS, auth, queries, pool. Raw SQL, no ORM. Open: migrations, and a reactor-side consumer of the pool. |
| `Storage` | `done` | [FEATURE](Storage/FEATURE.md) · [SPEC](Storage/Storage_v2.SPEC.md) · [DONE](Storage/Storage_v2.DONE.md) — the storage service: `IStorage` plus explicit capabilities, `TBlob` as a handle, a local driver and a SQLite driver. One contract for whatever stores bytes. 28 tests; `make check` green. |
| `Process` | `specced` | [FEATURE](Process/FEATURE.md) · [SPEC](Process/Process_v1.SPEC.md) · [TODO](Process/Process_v1.TODO.md) — run a host process: exit code, bounded capture, a timeout that kills the group, a streamed stdout, stdin, and a **PTY** for a child that insists on a terminal. No shell by default. Over FPC's `fcl-process` and the RTL PTY primitives. No code yet. |

## Application layer

The pieces an application assembles.

| Feature | Status | Notes |
| --- | --- | --- |
| `Routing` | `done` | [FEATURE](Routing/FEATURE.md) · [SPEC](Routing/Routing_v1.SPEC.md) · [DONE](Routing/Routing_v1.DONE.md) — compiled segment trie: 104 ns per match, flat from 7 to 10,000 routes. 404 and 405 distinguished; mounts flatten at boot. |
| `Server_Kernel` | `done` | [FEATURE](Server_Kernel/FEATURE.md) · [SPEC](Server_Kernel/Server_Kernel_v1.SPEC.md) · [DONE](Server_Kernel/Server_Kernel_v1.DONE.md) — middleware chain (a link may short-circuit), ordered shutdown phases, and the error boundary. |
| `Logging` | `done` | [FEATURE](Logging/FEATURE.md) · [SPEC](Logging/Logging_v1.SPEC.md) · [DONE](Logging/Logging_v1.DONE.md) — the logging service and the `TLog` facade: `Log.Info(...)` from anywhere via the global container, wired once at boot, plus `TServiceContainer.Current`. The library half is `Log_Core`. |
| `Auth` | `specced` | [FEATURE](Auth/FEATURE.md) · [SPEC](Auth/Auth_v1.SPEC.md) — **one authentication layer** for the API, a stateless **MCP** endpoint and the **WebSocket** upgrade: one bearer guard (the middleware link covers `/ws` too), a per-request principal, a 401 with `WWW-Authenticate`. Closed by default. Stateless verification by default, with **opt-in revocation** through a decorator guard over an allow-list validity cache (cache-first, store on a miss). No code yet. |
| `OAuth` | `specced` | [FEATURE](OAuth/FEATURE.md) · [SPEC](OAuth/OAuth_v1.SPEC.md) — an OAuth 2.1 authorization server adequate for **MCP**: RFC 8414/9728 discovery, RFC 7591 dynamic registration, PKCE (S256), RFC 8707 resource indicators, ES256 JWT access tokens, rotating refresh tokens. No code yet. |
| `Mcp` | `specced` | [FEATURE](Mcp/FEATURE.md) · [SPEC](Mcp/Mcp_v1.SPEC.md) — a **stateless** MCP server over Streamable HTTP: one POST endpoint speaking JSON-RPC 2.0 (`initialize`, `tools/list`, `tools/call`), 202 for a notification, 405 for GET/DELETE, Origin validation, and the **same Auth middleware** as the API and WebSocket (401 + `WWW-Authenticate` `resource_metadata`, `aud` check). No code yet. |
| `Firewall` | `done` | [FEATURE](Firewall/FEATURE.md) · [SPEC](Firewall/Firewall_v1.SPEC.md) · [DONE](Firewall/Firewall_v1.DONE.md) — a **live request gate** ahead of the router: a middleware link driven by rules that change without a recompile (drop with no response, gate 404/403/429, redirect, delay, rate-limit, rewrite, close an open socket), targeted by peer IP/CIDR, route, method, parameter, header or principal, with per-rule expiry and a rule store in `storage`. Default is **open for declared routes**; a rule narrows. One link covers the API, MCP and `/ws`. **33 tests**; armed with `--firewall DIR`, one rule file per rule under `firewall/rules/`, obeyed within `PollMs`. A 10-rule scan costs ≈ -8 to -10% of `/health` throughput. |

## Retired

Kept as the design record; nothing is built at this stage.

| Feature | Status | Notes |
| --- | --- | --- |
| `Streaming_Transforms` | `rejected` | [FEATURE](Streaming_Transforms/FEATURE.md) — retired. The streaming path is `Data_Frame`'s lazy `TStreamFrame`, which replaced this design and its refusal list. Kept as the design record. |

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

