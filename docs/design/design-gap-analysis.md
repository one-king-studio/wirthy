# Design Gap Analysis: a holistic server + client

**Purpose.** The libraries must stand alone *and* together: `src/http` usable as
a server with no `src/server`; the client usable with no routing, container or
app; both fully async on the Async Core. This document inventories what is
missing to meet that bar, with a risk and feasibility call per gap, so the gaps
are decided deliberately rather than discovered in month three.

Nothing here is implemented. Where a gap changes a written spec, it says so.

## The bar

"Holistic" is taken to mean all four of:

1. **Either direction.** The same message types serve request-parsing (server)
   and response-parsing (client).
2. **Independently consumable.** A program may use the client alone, or the
   server alone, or both.
3. **Fully async.** No operation tying up a thread that could be serving others;
   anything that must block is offloaded.
4. **Real-world interop.** Talks to nginx, curl, and browsers without footnotes.

## Method

- **Risk** — severity × likelihood of getting it wrong. **H** = security,
  data-loss, or architecture-invalidating, *or* routinely got wrong by
  competent people. **M** = detectable but costly. **L** = contained.
- **Feasibility** — **H** = straightforward with what we have; **M** = buildable
  but intricate, or needs a hand-written binding; **L** = blocked or unclear.
- **P0** = a working server or client cannot exist without it.
  **P1** = needed for real use. **P2** = later/polish.

## Summary

| # | Gap | Pri | Risk | Feas | Note |
| --- | --- | --- | --- | --- | --- |
| G-01 | `SerializeRequest` (client write) | P0 | L | H | Same types, other direction |
| G-02 | `ParseResponse` (client read) | P0 | M | H | Shares tokeniser; needs its own limits |
| G-03 | Chunked **decode** | P0 | H | H | `501` is fatal for a client |
| G-04 | Chunked **encode** | P1 | M | H | Streaming request/response bodies |
| G-05 | Trailers | P2 | M | M | gRPC/checksum; rarely needed |
| G-06 | Bodyless responses (204/304/HEAD) | P0 | M | H | A client that waits for a body hangs |
| G-07 | Close-delimited body (no CL, no TE) | P0 | H | H | HTTP/1.0 and many real servers |
| G-08 | `TUrl` parse/format | P0 | L | H | Nothing exists |
| G-09 | Host derivation, absolute-form | P1 | M | H | Required header in 1.1 |
| G-10 | `Expect: 100-continue` | P2 | L | H | Large uploads |
| G-11 | Default/required headers | P1 | L | H | `Host`, `User-Agent` |
| G-12 | HTTP date format/parse | P1 | L | H | `Retry-After`, cookies, caching |
| G-13 | Timeout taxonomy | P0 | H | H | Currently ad hoc |
| G-14 | **Backpressure on writes** | P0 | **H** | H | Unbounded = OOM at 10k |
| G-15 | Slowloris / min throughput | P1 | H | H | Trivial to exploit otherwise |
| G-16 | `EMFILE`/`ENFILE` handling | P1 | M | H | Reserve-fd trick |
| G-17 | Graceful shutdown | P0 | M | H | Drain, not just exit |
| G-18 | Half-close (`shutdown WR`) | P1 | M | H | Clients that stop sending |
| G-19 | Pipelining policy | P1 | M | H | Handle or refuse, explicitly |
| G-20 | `accept4` not bound | P1 | L | M | **Verified absent**; 2 extra syscalls |
| G-21 | Multi-reactor accept strategy | P0 | **H** | H | `SO_REUSEPORT=15` **verified** |
| G-22 | TCP tuning (`NODELAY` etc.) | P1 | L | H | Latency, not correctness |
| G-23 | `RLIMIT_NOFILE` management | P0 | M | H | `FpGetRLimit` **verified** |
| G-24 | Idle connection reaper | P1 | M | H | Both sides |
| G-25 | Timer facility at 10k | P0 | M | H | `gpriorityqueue` present |
| G-26 | DNS offload (no async resolver) | P0 | M | H | **Verified: blocking only** |
| G-27 | Client connection pool | P1 | M | H | Per-host, evict, health |
| G-28 | Redirect following | P1 | M | H | Loop cap, method rewrite rules |
| G-29 | Retry/backoff | P2 | M | H | Idempotency-aware |
| G-30 | Cookie jar (client) | P1 | M | H | Real clients need it |
| G-31 | Proxy support | P2 | M | M | `CONNECT` tunnel |
| G-32 | Response decompression | P1 | M | **H** | `paszlib` **verified present** |
| G-33 | Multipart encode/decode | P2 | M | M | Uploads |
| G-34 | TLS client verification | P0 | **H** | M | Security-critical |
| G-35 | Auth helpers | P2 | L | H | Basic/Bearer sugar |
| G-36 | **Non-blocking TLS** | P0 | **H** | **M** | Most intricate piece |
| G-37 | TLS server (SNI, certs, resumption) | P1 | H | M | |
| G-38 | TLS backend choice + vendoring | P0 | H | M | "No host dep" goal |
| G-39 | ALPN | P2 | L | H | Needed for h2 later |
| G-40 | **Reactor ↔ Async bridge** | P0 | **H** | M | The "host pump" |
| G-41 | Cancellation → socket close | P1 | M | H | Async Core tokens exist |
| G-42 | Blocking-offload boundary | P0 | H | H | Executor exists |
| G-43 | Thread model decision | P0 | H | H | Blocks the reactor spec |
| G-44 | Handler exception isolation | P0 | H | H | One handler must not kill a thread |
| G-45 | Metrics hooks | P1 | L | H | |
| G-46 | Logging integration points | P1 | L | H | |
| G-47 | Reactor introspection | P2 | L | H | Debug dump |
| G-48 | Health/readiness | P2 | L | H | App-level |
| G-49 | **Benchmark harness** | P0 | H | H | Still unowned; credibility |
| G-50 | Fuzz corpus | P1 | H | H | Parser + chunked |
| G-51 | Interop conformance | P1 | M | H | curl/nginx both ways |
| G-52 | Chaos tests | P1 | M | H | RST mid-body, slow reads |

## The eight that actually decide the architecture

### G-36 / G-38 — Non-blocking TLS (highest risk)

**Missing:** no TLS design at all. One line says "use FPC openssl or vendored
mbedTLS."

**Why it is the hardest gap:** TLS is not a wrapper around a socket in a reactor.
`SSL_read`/`SSL_write` can return *want-read* or *want-write* — the call must be
retried when the **opposite** readiness event arrives. So the connection state
machine gains a four-state TLS handshake plus renegotiation, and a write may
block on reads. Every naive "just wrap it" implementation deadlocks somewhere.

**Verified feasibility findings:**

- FPC ships `openssl`, `fpopenssl`, `opensslsockets`. But **`opensslsockets` is a
  blocking wrapper** — it wraps a socket and runs a blocking handshake. It is the
  wrong shape for a reactor, exactly as `fphttpserver` was the wrong shape for a
  server. The underlying `SSL_*` calls are usable; the convenience layer is not.
- **Why `fphttpserver` was the wrong shape, concretely: it launches a new PROCESS
  per connection.** That is a threading model rather than a reactor, and it
  cannot meet the 10,000-connections-per-thread target by construction.
  `TFPHTTPClient` has the mirror-image problem - it blocks the calling thread -
  which is why the client is being written natively too.
- **Host OpenSSL** means a runtime `.so` dependency, which contradicts
  "one binary, no runtime." mbedTLS vendored as static archives is the pattern
  the reference project already proved (`deps/mbedtls`, fetched, checksummed, a
  C shim).
- mbedTLS is callback-oriented (`f_recv`/`f_send` returning
  `MBEDTLS_ERR_SSL_WANT_READ`) and fits a reactor more naturally than OpenSSL's
  `SSL_get_error` polling.

**Recommendation:** a dedicated `Tls` feature, specced before `Tcp_Client` is
implemented, with the backend behind a `ITlsSession` seam —
`HandshakeStep`, `Read`, `Write` each returning `(done | want-read | want-write |
failed)`. Two backends (mbedTLS static for shipping; OpenSSL for development) is
**not** worth it initially — pick mbedTLS and keep the seam if OpenSSL is ever
needed. **Risk H, feasibility M.**

**G-34 — client verification** is separable but P0 in severity: hostname check,
chain validation, expiry. Getting this wrong silently is the worst possible
outcome for a client library. It must be on by default with no "disable" switch
that is easy to reach.

### G-14 — Backpressure on writes (highest risk after TLS)

**Missing:** nothing at all. The design has a write buffer and no policy.

**Why it is critical:** a client that reads slowly cannot be written to faster
than it reads. The bytes queue. Without a ceiling, 10,000 slow clients × an
unbounded queue is an out-of-memory crash — and it is the standard way naive
proxies fall over. This single gap can negate the entire memory story measured
so far.

**Recommendation:** a per-connection write high-water mark; past it, stop
reading from that connection (do not buffer more) and optionally pause accepting.
This composes with the already-measured policy: buffers are **pooled and
bounded**, and cost tracks bytes in flight. **Risk H, feasibility H.**

### G-40 — Reactor ↔ Async bridge (the "full async" claim rests here)

**Missing:** the Async Core spec promises "host pumps for I/O" and none exists.
Today `TFuture.Await` drives microtasks and timers; it has no idea about sockets.

**Why it matters:** without this, a handler cannot `await` a socket operation,
and "fully async" is false. It is the piece that makes the Async Core earn its
keep on the network path.

**Shape:** an `IIoPump` registered with the scheduler — `Await` drains microtasks,
pumps timers, then asks each registered pump to step (i.e. let the reactor wait
on readiness with a timeout, then dispatch). That is exactly the reference
project's model, applied to sockets.

**Risk H** (if wrong, the async story collapses), **feasibility M** — the
scheduler seam exists; the work is the pump contract and the re-entrancy rules.

### G-43 — Thread model

**Missing:** no decision. It determines the reactor spec and cannot be deferred.

**Options:**

- **One reactor per core, `SO_REUSEPORT`** (verified: `SO_REUSEPORT = 15` in
  FPC's `linux` unit). Each thread has its own epoll, accept queue and
  connections. No sharing, no locks — matches the "one arena, one owner" rule.
- **One reactor + executor pool.** Simpler, but a single epoll is a single core
  on accept and dispatch; the executor helps only if handlers block, which the
  G-42 rule says they must not.

**Recommendation:** **one reactor per core with `SO_REUSEPORT`**, and the
executor reserved for genuinely blocking work (DNS, files). This keeps the hot
path lock-free and makes cross-thread handoff explicit rather than incidental.
**Risk H, feasibility H.**

### G-21 / G-20 — Accept path details

`SO_REUSEPORT` (15) and `SOCK_NONBLOCK` (2048) / `SOCK_CLOEXEC` (524288) are all
verified present in FPC's `linux` unit.

**`FpAccept4` is NOT bound** — verified: `Identifier not found "FpAccept4"` when
the symbol is referenced. Consequences:

- Using plain `fpAccept` + two `fcntl` calls costs **two extra syscalls per
  accepted connection** — at 10k connections that is 20k avoidable syscalls on
  the accept path.
- Options: declare our own `accept4` binding (`external 'c' name 'accept4'`) —
  one line — or pay the syscalls. The binding is worth it, and is the same class
  of decision as declaring `EPOLLRDHUP = $2000`. **Risk L, feasibility M.**

### G-13 / G-25 / G-24 — Timeouts and timers

**Missing:** a timeout taxonomy — connect, TLS handshake, request read, idle
keep-alive (server), response wait (client), write stall, total request. No
timers beyond the Async Core's, and no reaper.

**Feasibility:** `gpriorityqueue` exists (fcl-base/fcl-stl), so a timer heap is
straightforward. The design question is scale: at 10k connections, per-connection
timers must not be a per-tick scan. A hierarchical timer wheel or a min-heap with
lazy cancellation is the answer; both are known.

**Recommendation:** idle timeouts are enforced by a **sweep** over connections
with a monotonic last-activity stamp, not one timer object per connection —
10,000 timer objects with cancellation is more memory and more bookkeeping than a
periodic sweep. **Risk H (a missing idle timeout is a trivial DoS), feasibility
H.**

### G-03 / G-06 / G-07 — Framing completeness

Three separate body-framing rules, and the client needs all three:

- **`Content-Length`** — have it.
- **Chunked** — currently `501`. Fatal for a client: nginx, gzip streaming and
  CGI responses all chunk. **Must be required on the client path.**
- **Close-delimited** — no `Content-Length`, no `Transfer-Encoding`: the body
  ends at FIN. **Entirely absent**, and it is how HTTP/1.0 and a surprising
  number of real servers reply.
- **Bodyless** — `204`, `304`, and any response to `HEAD`: no body **even if**
  `Content-Length` says otherwise. A client that trusts `Content-Length` here
  hangs waiting for bytes that will never come. **Absent.**

**Recommendation:** a framing resolver that returns one of
`(none | length(n) | chunked | until-close)` from status + method + headers, used
by both directions. That single function prevents all three bugs. **Risk H,
feasibility H.**

## What this changes in written specs

1. **`Http_Foundation_v1.SPEC.md`** — add `SerializeRequest`, `ParseResponse`,
   the framing resolver (G-03/06/07), `TUrl` (G-08), date helpers (G-12), and
   **separate client-direction limits** (a client must also protect itself from a
   hostile server's header size). Move chunked from "deferred" to "required
   (client path)".
2. **`docs/design/connection-layers.md`** — the `TProtocolAction` simplification
   already agreed (`paRespond` removed); add the client adapter and the two
   buffer shapes (fixed arena for HTTP requests, bounded-growth for chunked/WS
   reassembly).
3. **`ROADMAP.md`** — add `Tls`, `Async_Io_Bridge`, `Tcp_Client`,
   `Benchmark_Harness` as first-class features; today none of them exist.

## Recommended order

Dependency-driven, riskiest-and-foundational first:

1. **`SupportSlice`** — unblocks the codec and `src/net` (already Phase 0).
2. **`Http_Message`** (grown `Http_Foundation`) — all four codec directions, the
   framing resolver, `TUrl`. Pure, no I/O, fully fuzzable.
3. **`Benchmark_Harness`** — before the server, so every later claim is a number.
4. **`Net_Core`** — multiplexer + reactor + connection + protocol seam, with the
   **thread model decided** (G-43) and **backpressure** (G-14) from day one.
5. **`Tcp_Server`** — listener, admission limits, `EMFILE`, graceful shutdown.
6. **`Async_Io_Bridge`** — makes the reactor awaitable (G-40).
7. **`Tls`** — the mbedTLS seam; needed by both directions.
8. **`Tcp_Client`** — connect, DNS offload, pool, timeouts.
9. **`Http_Protocol`** — the adapter for both directions.
10. **`WebSocket`** — frames, handshake, ping/pong.

Gaps deliberately left to Tier 2/3: proxy (G-31), multipart (G-33), retry (G-29),
HTTP caching, ALPN/h2 (G-39), compression *encoding* on the server.

## The three assumptions worth challenging

1. **"Fully async" cannot mean "nothing blocks."** FPC has no async DNS (only
   blocking `ResolveName`/`ResolveHostByName` — verified), and no fibers. Async
   here means *the reactor never blocks*: blocking work goes to the executor.
   Any doc claiming otherwise is wrong.
2. **TLS may be the single largest remaining work item** — larger than the
   reactor. It deserves its own feature with its own risk review, not a line in
   another spec.
3. **`paszlib` exists** (verified), so gzip/deflate on the client is in-RTL and
   adds no dependency. That is a genuinely pleasant surprise: decompression is a
   P1 that costs little.
