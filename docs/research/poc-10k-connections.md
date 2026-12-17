---

# POC result: 10,000 concurrent connections on one thread

> **DATED SNAPSHOT.** Its tables are left as measured. The `/static … sendfile`
> rows describe a mechanism that no longer exists: a file is a bounded-buffer
> producer (`HttpFileBody.TFileBody`) since `Http_As_Protocol`, for plaintext and
> TLS alike. Current figures: `docs/research/benchmarks.md`
> ("Last full re-measure: 2026-12-17"): 10,000 connections on one thread at
> **31.3 MB** peak RSS, 0 failures.

Measured on Linux x86-64, FPC 3.3.1, single-threaded reactor
(`src/server/Wirthy.ServerHttpReactor.pas`), epoll driver, `Redis`-free, no async
framework. Client: `examples/loadgen.pas`, one OS thread per connection
(deliberate — the client is not what is under test).

| Concurrent connections | Server threads | Established sockets | Server RSS | Requests | Failures |
| --- | --- | --- | --- | --- | --- |
| 1,000 | **1** | 1,000 | 16 MB | 5,000 | 0 |
| 2,000 | **1** | 2,000 | 21 MB | 6,000 | 0 |
| 4,000 (cap was 2,000) | 1 | 2,000 | 21 MB | 6,000 | 2,000 rejected cleanly |
| **10,000** | **1** | **10,000** | **96 MB** | 30,000 | **0** |

Throughput observed: **64,103 req/s** at 1,000 connections × 20 requests.

## What this proves

The thesis holds: **10,000 concurrent connections served by one OS thread**,
with `Threads: 1` in `/proc/PID/status` sampled while all 10,000 sockets were
established. The reactor is not thread-per-connection, and it is not blocking.

## What it also proves honestly

**96 MB for 10k connections is ~9.8 KB per connection** — and that is the
deliberate naive shape: one fixed 4 KiB read buffer plus one fixed 4 KiB write
buffer per connection, allocated inline. It matches the prediction exactly
(4 KiB + 4 KiB + headers + state ≈ 9.7 KB).

This is the number the POC exists to expose. The measured optimisation from
`buf_probe` takes the same 10k workload from **79 MiB** (fixed 8 KiB per
connection) to **16 MiB** (pooled buffers sized by bytes in flight) — a 5×
improvement, and it is the next step, not a surprise.

So: **concurrency is solved; per-connection memory is not yet optimised.** Both
statements are true and should be reported together.

## Clean failure at the cap

At 4,000 connections against a 2,000 cap, the server rejected 2,000 connections
and served the rest with **zero crashes, zero hangs, and a stable 21 MB RSS**.
The cap fails closed, which is the behaviour the SPEC required.

## Defects found by building it

- `TMethod` collides with FPC's built-in method-pointer record → `THttpMethod`.
- `Method` as a record field caused a call-site type mismatch → `Verb`.
- `ioRead`/`ioWrite` already exist in `Sockets` → `BW_IO` prefix.
- FPC cannot declare one identifier in two set types → one shared enum.
- `fpGetTimeOfDay` is **not exported** by `BaseUnix` → `GetTickCount64`.
- `FpPoll` takes `ppollfd` (a pointer), not a `var` array — an earlier static
  array probe decayed silently and gave a false positive.
- `{$POINTERMATH ON}` is required to index a `PHeader` as an array.
- A connection array sized with 4 KiB buffers inline would have been ~176 MB
  before any connection existed; the fixed array plus a free list is correct.

`TestArchitecture` caught that `src/net` was missing from the dependency order
table — the gate doing exactly its job on a real change.

---

# After buffer pooling: 98 MB → 23.6 MB at 10,000 connections

The first shape gave every connection a fixed 4 KiB read buffer and a fixed 4 KiB
write buffer, inline in the connection record. That was the deliberate naive
baseline. `NetBufferPool` plus three changes to the reactor:

1. **Lazy acquisition** — an accepted connection holds no buffer until its first
   byte arrives. An idle connection costs its record and nothing else.
2. **Bounded growth** — the read buffer starts at 1 KiB and grows 4 KiB → 16 KiB
   only when the request actually needs it. 16 KiB is the fail-closed ceiling
   (431 beyond it).
3. **One header scratch array for the whole thread** — parsing is single-threaded,
   so one 48-entry array serves all 10,000 connections instead of 48 × 32 bytes
   per connection (~15 MB at 10k).

Measured with `ab -k` (an independent client), sampled continuously during the
run:

| | Naive (fixed 4 KiB + 4 KiB inline) | Pooled, lazy, bounded growth |
| --- | --- | --- |
| Server RSS at 10,000 connections | **98 MB** | **23.6 MB** |
| Per connection | ~9.8 KB | **~2.4 KB** |
| Server threads | 1 | **1** |
| Requests served | 30,000 (loadgen) | 100,000 (`ab`) |
| Failures | 0 | **0** |
| Keep-alive requests | – | **100,000** |
| Throughput | 64,103 req/s @ 1k | **53,196 req/s @ 10k** |

**~4.2× less memory at the same concurrency**, and the remainder is close to the
theoretical floor: the connection record (~2 KB with its two buffer pointers and
counters) plus one 1 KiB pooled buffer each.

## The bug this measurement exposed

Pooling initially appeared to *break* keep-alive: every connection served exactly
one request then failed. It was two separate defects, and only one was in the
server.

**Defect 1 (server, real): `Connection` is tri-state, not boolean.** The parser
handled `Connection: close` and then skipped the version default whenever *any*
`Connection` header was present — so an HTTP/1.1 client explicitly asking for
`keep-alive` got `Connection: close` in the response. Fixed by recording
`(cmAbsent | cmKeepAlive | cmClose)` and resolving once at the end.

**Defect 2 (load generator, real): partial writes.** `fpSend` was assumed to
write the whole request. Under 10,000-way contention it does not, and a short
write was counted as a server failure. Fixed with a send loop, plus a proper
response reader that scans for the header terminator and drains
`Content-Length` bytes instead of assuming one `recv` is a whole response.

**How they were told apart:** `ab -k -n 100 -c 10` returned 100/100 complete, 0
failed, 100 keep-alive — and `curl` reused one connection across three requests.
An independent client is the arbiter when two of your own disagree.

## Reproduce

```
make poc            # builds server + loadgen, runs ab at 1k and 10k, prints the table
```

Requires `ab` (Apache Bench) for the authoritative numbers; the bundled
`loadgen` is kept for the in-tree case but is no longer the reference.
## `make poc` — the reproducible sweep

`make poc` builds the server and loadgen, then measures three concurrency levels
with `ab -k` (100,000 requests each), sampling threads, sockets and RSS
throughout:

| Connections | Threads | Established | Peak RSS | Completed | Failed | req/s |
| --- | --- | --- | --- | --- | --- | --- |
| 1,000 | **1** | 1,000 | 5.4 MB | 100,000 | **0** | 88,556 |
| 5,000 | **1** | 5,000 | 13.5 MB | 100,000 | **0** | 65,856 |
| 10,000 | **1** | 10,000 | **23.5 MB** | 100,000 | **0** | 40,184 |

Two things worth reading off that table:

- **Memory grows sub-linearly.** 5.4 MB at 1k → 23.5 MB at 10k. The marginal
  cost above the first thousand is ~2.1 KB per connection, not the ~9.8 KB the
  naive shape charged. The fixed base (~3 MB) is the process, the code and the
  pooled free lists.
- **Throughput falls as expected** (88k → 40k req/s) because 10,000 sockets
  sharing one core each get a tenth of the time. That is the correct shape for a
  single-threaded reactor: scale across cores with `SO_REUSEPORT`, not by adding
  threads inside one reactor.

---

# RPS ceiling: one reactor thread ≈ 118k req/s, and it scales by process

Measured on loopback (127.0.0.1), release build, 133-byte responses, 12-core
machine. Client is `ab` (single-threaded), so multi-client runs are used to
avoid measuring the client.

## Where a single reactor peaks

| Concurrency | rps |
| --- | --- |
| 10 | 114,872 |
| **50** | **118,504** |
| 100 | 116,930 |
| 200 | 105,315 |
| 500 | 105,455 |
| 1000 | 94,921 |

The peak is at ~50 concurrent connections. Past that, throughput *falls* — more
connections contending for one core means more scheduling overhead and deeper
queues, not more work done.

## The per-request allocation tax is measurable

| Route | rps | |
| --- | --- | --- |
| `/health` (constant body, no allocation) | **117,732** | baseline |
| `/probe` (`SliceText` twice + concatenation) | **100,359** | −14.8% |

That gap is the demo handler's string allocations, and it is the argument for the
zero-allocation handler the design intends: writing the body as slices straight
into the write buffer would recover ~15% before touching anything else.

## One thread is the bottleneck, proven

Four `ab` clients against **one** server process:

```
client1=24934  client2=24714  client3=24803  client4=24933
TOTAL = 99,385 rps     (vs 118,504 with a single client)
```

More clients made it *slower*. Adding load did not add throughput, which is the
signature of a saturated server — a client-bound result would have risen. Server
CPU was ~44% of a core while shared across four processes, i.e. roughly one full
core per process under saturation.

## Scaling with SO_REUSEPORT

The reactor is single-threaded by design, and `SO_REUSEPORT` (verified: value 15)
lets N independent processes each own a listener on the same port:

| Reactor processes | Aggregate rps | Per process |
| --- | --- | --- |
| 1 | 118,504 | 118,504 |
| 4 | 347,550 | 86,888 |
| 8 | **495,947** | 61,993 |

Near-linear, degrading as the `ab` clients compete for the same 12 cores. The 8×8
figure is therefore a **floor, not a ceiling** — client and server share the box.

## What this establishes

- **One reactor thread sustains ~118k req/s** on a 133-byte response.
- **Throughput scales by adding reactor processes**, not threads inside a reactor.
  This is exactly the `SO_REUSEPORT` strategy the design chose, now measured.
- **The allocation-free path is worth ~15%** — measured, not assumed.

## What it does not establish

- Absolute throughput. Client and server share 12 cores, and `ab` is
  single-threaded, so every aggregate figure is client-limited to a degree.
- Anything about realistic payloads. 133 bytes is a request-rate micro-benchmark.
- Anything about a real handler. `/health` returns a constant; `/probe` still
  allocates. A full framework path (routing, middleware, views) will be slower.

**A credible number needs a multi-threaded client** (`wrk -t4 -c400` or a
thread-pool load generator) on a separate host, and a zero-allocation handler.

---

# Cluster mode: a supervisor, not a delegating master

`--workers N|auto` spawns N worker **processes**, each a single-threaded reactor.
The supervisor never accepts a connection and never parses a request.

## What was measured

| | |
| --- | --- |
| Processes with `--workers 4` | **5** (1 supervisor + 4 workers) |
| Listeners on the port (Linux) | **4** — one per worker, via `SO_REUSEPORT` |
| Aggregate throughput | **363,942 req/s** across 4 clients |
| Worker killed with `SIGKILL` | back to 5 processes, still serving |
| `SIGTERM` to supervisor | **0 processes remaining** |

## Strategy is chosen by platform, not by the operator

| Platform | Strategy | Why |
| --- | --- | --- |
| Linux | `csReusePort` | each worker binds its own socket; the kernel gives each its own accept queue, so no thundering herd. Measured fastest. |
| macOS/BSD and others | `csSharedFd` | the supervisor binds one socket before forking and workers inherit it. `SO_REUSEPORT` does NOT provide Linux-style load balancing on BSD, so the portable path is the shared descriptor. |

The important consequence: **the wrong choice is a silent performance cliff**, not
an error. That is the argument for deciding it here rather than exposing a flag.

## Why not "master accepts, delegates to children"

Parse in the master → serialise → IPC → deserialise → re-handle in the child
costs the work twice. Worse, the request's slices point into the *master's*
buffer, which the child cannot see — so a zero-copy design cannot be preserved
across that boundary at all. The only cheap handoff is the fd itself
(`SCM_RIGHTS`), which puts one process in the accept path for every connection:
a bottleneck and a single point of failure.

So the supervisor's whole job is spawn, reap, restart, forward signals. Load
balancing belongs to the kernel.

## The bug this exposed

`SIGTERM` initially killed nothing: all 5 processes survived.

The cause was two separate `GStopRequested` flags — one in `ServerCluster` (set by
the signal handler, read by the supervisor loop) and one in `ServerHttpReactor`
(read by the *worker* loop). A worker never runs the supervisor loop, so the flag
it actually needed was never set. The handler now sets both, and the reactor's
flag is declared process-wide precisely because a signal handler cannot reach an
object.

This is the same class of defect as the earlier dead `--once-ms`: **a flag that
is written but never read.** Both were found by exercising the behaviour rather
than reading the code.

## Deliberately not built yet

**Zero-downtime reload** — spawn a new generation, drain the old. This is the real
prize over Node (no dropped connections on deploy), but it needs generation
tracking and is a second design.

**Round-robin in the supervisor** — refused. It reintroduces the fd-passing hop
and the single point of failure for zero gain over kernel distribution.
Affinity/sticky sessions, if ever needed, belong at the routing layer.

---

# Benchmark suite, and the Nagle stall it exposed

`make bench [DUR=n]` is the comprehensive throughput benchmark: request rate plus
buffered-vs-zero-copy static file serving, at three sizes. It uses `wrk` when
installed (multi-threaded) and falls back to `ab` (single-threaded), and it
PRINTS which one it used — a benchmark that hides its instrument is worthless.

Measured here with `ab`, c=50, debug build, loopback. **FAILED is now a column**:
the previous version of this table did not track failures, and two of these rows
were silently failing half their requests when it was written. A benchmark that
reports throughput without failures can be measuring a broken server.

| Measurement | req/s | bytes/s | p95 | FAILED | PEAK | HWM | SETTLED |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `/health` (constant) | 70,418 | 6.3 MB/s | 1 ms | 0 | 5.4 MB | 5.4 MB | 5.4 MB |
| `/probe` (echo) | 53,902 | 5.7 MB/s | 1 ms | 0 | 5.4 MB | 5.4 MB | 5.4 MB |
| `/big` 1 KiB buffered | 51,359 | 57.3 MB/s | 1 ms | 0 | 5.6 MB | 5.6 MB | 5.6 MB |
| `/big` 64 KiB buffered | 28,596 | **1.9 GB/s** | 3 ms | 0 | 9.3 MB | 9.0 MB | **6.0 MB** |
| `/big` 1 MiB buffered | 702 | 736 MB/s | 73 ms | 0 | **59.4 MB** | 59.0 MB | **6.9 MB** |
| `/static` 1 KiB sendfile | 38,810 | 43.8 MB/s | 2 ms | 0 | 5.3 MB | 5.3 MB | 5.3 MB |
| `/static` 64 KiB sendfile | 33,509 | 2.2 GB/s | 2 ms | 0 | 5.4 MB | 5.4 MB | 5.4 MB |
| `/static` 1 MiB sendfile | 2,984 | **3.1 GB/s** | 18 ms | 0 | **5.4 MB** | 5.4 MB | 5.4 MB |

Read SETTLED against PEAK: the buffered large-body rows are the only ones where
they diverge, which is the "spike that subsides" signature. Everything else is
flat across all three, including `/static` at every size.

These are `ab` (single-threaded) on a debug build, so the absolute req/s are not
comparable to the release-build figures elsewhere in this document. The RSS and
the all-zero FAILED column are the meaningful parts. The earlier version of this
table also showed `/big 64 KiB` and `/big 1 MiB` as **0 req/s** in one run
because the server had died; see below.

## Concurrency sweep, release build, and what the container cost

`scripts/poc.sh` (now measuring the RELEASE binary — it had the same
debug-binary bug `bench.sh` had). One thread, `/probe`, 60,000 requests:

| CONNS | THREADS | ESTABLISHED | PEAK RSS | COMPLETED | FAILED | REQ/s |
| --- | --- | --- | --- | --- | --- | --- |
| 1,000 | 1 | 1,000 | 6.7 MB | 60,000 | 0 | 89,115 |
| 5,000 | 1 | 5,000 | 15.8 MB | 60,000 | 0 | 64,214 |
| 10,000 | 1 | 10,000 | 27.6 MB | 60,000 | 0 | 32,545 |

Zero failures at every level. Thread count stays at **1**: the reactor is
single-threaded by design and the sampler confirms it under 10,000 concurrent
connections.

Throughput falls as concurrency rises (89k → 32k) — expected for one epoll loop
with one thread: more sockets means more per-turn bookkeeping and more time in
`epoll_wait` returning large ready sets. It is still 10,000 concurrent
connections on one core.

### What the service container costs at 10,000 connections

Two runs, same binary, flags toggled:

| | PEAK RSS | REQ/s | FAILED |
| --- | --- | --- | --- |
| `--no-container` | 25,528 KB | 41,577 | 0 |
| container wired | 27,188 KB | 41,788 | 0 |

**+1,660 KB at 10,000 concurrent connections — about 170 B/conn.** That is the
connection scope: one `TServiceScope` per socket, since the chain is
global → connection → request and the connection scope is created lazily on
first dispatch. Throughput is unchanged (the 0.5% difference is noise).

170 B/conn is the honest price of the middle of the chain. It is not free, and
the earlier "−1.1%, not measurable" figure was measured BEFORE connection scopes
existed — with one scope per request and none per socket. Worth stating because
the two figures are not comparable and the newer one is worse.

Note the baseline also moved: `--no-container` is 25.5 MB here against the 23.5 MB
recorded earlier. That drift is the lifecycle, router and dispatch work, not the
container.

## Attributing the 10,000-connection memory, feature by feature

The breakdown above left ~2 MB unattributed. Measured instead of bisected, using
the runtime flags — same binary, one run each, 10,000 concurrent connections:

| Configuration | PEAK RSS | Delta |
| --- | --- | --- |
| `--no-container --no-observer --no-router` (bare reactor) | 25,112 KB | — |
| + router | 25,044 KB | ~0 (noise) |
| + router + observer | 25,512 KB | +468 KB (~47 B/conn) |
| ALL (live config, + container) | 27,116 KB | +1,604 KB (~160 B/conn) |

So, per connection: **router ≈ 0, lifecycle observer ≈ 47 B, container ≈ 160 B.**
The router costs nothing in memory (it is built once at boot; its nodes are
constant thereafter). The observer is a per-request `TLifecycle` — no longer a
per-request `TSubject`, which is why it fell from the 12.6% CPU it once cost. The
container's 160 B/conn is the connection scope, one `TServiceScope` per socket.

**The baseline itself moved.** The bare reactor now reads 25.1 MB against the
23.5 MB this document originally recorded. That ~1.6 MB predates all three
features and comes from this session's structural work: three per-slot arrays
(lifecycles, request scopes, connection scopes) at 8 bytes × 10,000 each, plus
the reactor record growing with the dispatch machinery. Nothing was measured
regressing; the all-flags-off path simply is not the original code any more.

The honest headline: **10,000 connections on one thread now costs 27.6 MB, not
23.5 MB**, and the increase is understood — 1.6 MB baseline drift, 0.5 MB
observer, 1.6 MB container, 0 router.

## TLS: measured, and it costs more than predicted

Release build, TLS 1.3 (AES-256-GCM), self-signed cert, `ab` over HTTPS.

### Throughput, /health, c=50

| | REQ/s | FAILED | Peak RSS |
| --- | --- | --- | --- |
| plaintext | 78,669 | 0 | 4,736 KB |
| **TLS 1.3** | **34,627** | **0** | 7,808 KB |

TLS runs at **~50% of plaintext throughput** after the alignment fix (was 44%). That is the encryption cost, and it
is in the expected range for a userspace TLS stack — every byte passes through
mbedTLS rather than the kernel, plus a per-connection handshake on first use.

### Memory at 1,000 concurrent connections

| | Peak RSS | Per connection |
| --- | --- | --- |
| plaintext | 6,904 KB | ~7 KB |
| **TLS** (as first measured) | 54,240 KB | ~54 KB |
| **TLS** (after the two fixes below) | **51,096 KB** | **~51 KB** |

**~44 KB per TLS connection** after fixing two avoidable costs:

- **Certificates were re-parsed per connection** (54,240 → 51,088 KB, ~3.2 KB
  each). `mbedtls_x509_crt_parse` allocates a chain of decoded fields the ssl
  config only needs to *point at*. Now parsed once per process.
- **The contexts were byte-aligned** — bare `array of Byte` has alignment 1, so
  the `ssl_context` sat at offset 17 in the session object, an odd address for a
  struct of pointers and uint64s that mbedTLS reaches with SSE loads on the
  AES-NI path. Wrapping each in an 8-byte-aligned record cost +8 B/conn and
  bought **~12% throughput** (34,627 → ~39,000 rps).

The remaining ~44 KB is the record buffers (16 KiB in + 16 KiB out) plus the
per-connection mbedTLS contexts, which is close to the floor for a userspace TLS
stack at this record size.

**Measured and rejected:** `MBEDTLS_SSL_VARIABLE_BUFFER_LENGTH` plus
`IN_CONTENT_LEN=4096` changed nothing (54,444 vs 54,240 KB).

Prediction for 10,000 TLS connections at this rate: **~510 MB**, against 27.6 MB
plaintext. The FEATURE assumed 320 MB; the measured figure is ~59% higher and is
the number to quote.

**This is a function of CONCURRENT CONNECTIONS ONLY.** Measured with the
connection count fixed at 50 and the request count varied 500 → 20,000 (40x),
peak RSS stayed flat at ~7,8xx KB. Per-request TLS work is CPU (record framing
and AEAD), not memory, so a connection serving 1,000 requests costs the same as
one serving 1.

**TLS figures are reported separately and never merged into the plaintext
headline**, per the FEATURE's own rule.

## The memory result is the point

At 1 MiB, three numbers rather than one — because peak alone cannot tell a
working set from a leak:

```
                    PEAK    HWM     SETTLED (after the client stops)
/big   buffered    59.4 MB  59.0 MB   6.9 MB
/static sendfile    5.4 MB   5.4 MB   5.4 MB
```

**The 59 MB is transient.** The buffered path climbs while 50 connections each
hold a 1 MiB write buffer, then returns to **6.9 MB** once the load stops. An
earlier version of this document reported the peak alone, which reads as if the
memory were retained — it is not. The correct statement is that buffering a large
body costs a large *working set*, not a leak.

`/static` is identical in all three columns at every size, which is the zero-copy
claim holding under the stricter measurement: the body never enters process
memory at any point, so there is nothing to spike and nothing to settle.

Throughput also favours it: 3.1 GB/s against 731 MB/s at 1 MiB, and 2,984 req/s
against 702 — because the buffered path spends CPU copying bytes the kernel can
move itself.

So the honest summary changed twice: it is not only "less memory", it is **faster
too**, at every size above 1 KiB; and the memory advantage is larger than it
looked, because buffering's cost is a spike that subsides rather than a permanent
occupation.

### How the three numbers are taken

- `PEAK_KB` — sampled every 50 ms during the run. Can step over a spike.
- `HWM_KB` — the kernel's high-water mark. Cannot miss a transient.
- `SETTLED_KB` — taken 0.5 s *after* the client stops. This is the retention
  column, and it is the one that answers "did we give it back".

Memory samples sum over the **process tree**, not just the parent pid. In cluster
mode the parent is a supervisor that holds no connection state, so sampling only
it reports a couple of megabytes no matter what the load is — a measurement that
looks plausible and means nothing.

## The bug this found: TCP_NODELAY was never set

The first full run showed `/static` on a **1 KiB** file at **1,220 req/s, 41 ms per
request** against `/big` at 94,127 — a 77x gap that made no sense.

It was the classic Nagle / delayed-ACK interaction. Headers go in one `send()` and
the body in a separate `sendfile()`, so the second write waited on the first's
ACK: ~40 ms, the Linux delayed-ACK timer. Larger bodies hid it entirely because
their second segment is big enough for Nagle to flush immediately — which is why
only the 1 KiB case looked broken.

Setting `TCP_NODELAY` on accept took that case from **1,220 to 40,088 req/s**, a
33x improvement in the one place a static file server is most used.

This is a good example of why benchmarking is not decoration: the defect had been
present since `sendfile` landed, all 117 tests passed, and no functional test could
have found it. Only the timing did.

## Two harness bugs found before the numbers were trustworthy

- `Transfer rate:` is field **3** in `ab` output and is in **Kbytes**; reading
  field 4 produced a confident, silent zero.
- The server restart loop used `sleep 1.2` instead of polling for readiness, so one
  measurement ran against a server still starting and reported 1,228 rps. A fixed
  sleep in a benchmark is a guess about the thing under test.

## Two SERVER bugs this benchmark found: a crash and a truncation

Re-running the suite after the request-lifecycle work produced `0 req/s` for
`/big 64 KiB` and `/big 1 MiB`. Both were real, and both had passed every test.

**1. An oversize body killed the process.** `GET /big?n=65536` raised
`EArenaExhausted` — `TResponse.SetBodyText` copied the body into the 64 KiB
*request* arena, which is sized for headers — and nothing caught it, so the
exception unwound out of `Run` and took every connection with it. Any client could
end the server with one request. Verified against a worktree of the commit before
the lifecycle work: it died identically, so this predated it and was present in a
state the gate reported green. Fixed twice over: oversize bodies fall back to the
heap, and handler dispatch now has an error boundary that closes the connection
and counts `HandlerFailures` instead of letting the process die.

**2. Half of all keep-alive requests were truncated.** `/big` still reported ~2,500
failures. At **c=1** exactly half failed, which ruled out concurrency and pointed
at buffer reuse: a raw-socket test showed request 1 working and request 2 returning
zero bytes. `WriteCap` stores a NEGATIVE sentinel for directly-allocated buffers
(anything over `BufClassLarge`, 16 KiB), and the reuse check compared it against a
`PtrUInt` byte count:

```pascal
if (P^.WriteBuf = nil) or (Total > P^.WriteCap) then
```

`or` short-circuits, so the FIRST request skipped the comparison and worked; the
SECOND promoted the negative `Integer` to a huge `PtrUInt` and raised `ERangeError`
under `-Cr`. The bug could only appear on the second request of a keep-alive
connection with a body over 16 KiB — and **every existing test opened a fresh
connection per request**, which is exactly what hid it.

Both were invisible to a suite that checked one body, once, on a new connection.
The lesson is the same one `TCP_NODELAY` taught: a functional test asserts the
bytes are right, never that they stay right on the *n*th reuse.

## A measurement trap worth naming separately

`make debug` **does not exist**; the target is `make server`. Running it with
output suppressed left `ab` measuring a **stale binary** through three rounds of
"the fix did not work" conclusions. A benchmark re-run is only a re-run if the
binary was rebuilt — check the build succeeded, do not assume it.

## Caveats, stated plainly

- `ab` is single-threaded; aggregate figures are partly client-limited. `wrk` is
  supported and preferred when installed.
- Debug build. `make release` will be faster; these are relative comparisons.
- Loopback: no real network latency, so the p95 numbers flatter everything.
- The `/static` route serves ONE configured file (`--file`), so the sweep restarts
  the server per size.
- Still plaintext. TLS will change every memory figure (~32 KiB/conn).

## Measurement drift is larger than most optimisations: interleave A/B

This machine's `/health` throughput varies **99,887 → 114,384 rps (14%)** between
consecutive runs of the SAME binary. That is larger than any per-feature effect
measured in this project, so a sequential A/B ("run baseline, then run change")
will confidently report a regression or a win that does not exist.

Two measurements were wrong this way before the method was fixed:

- "Routing costs 4.7%" - a sequential comparison. Interleaved, it is ~0.4%.
- "The lifecycle observer costs 12.6%" - also sequential. Half of it was real
  (the per-request subject allocation, since removed) and half was drift.

**The method that works:** alternate A and B within one session, several rounds,
and compare the means. Drift affects both arms equally:

```
for i in 1..6: run baseline; run change      # interleaved, not sequential
```

Six interleaved rounds gave baseline 107,882 vs live 107,426 - 0.4%, i.e. no
measurable cost from routing plus observability together.

**Corollary:** end-to-end HTTP timing cannot resolve sub-5% effects at all. For
those, measure the component directly in a tight loop - `examples/routebench.pas`
exists for exactly this reason, and it is where the route-match numbers (104 ns,
flat) come from. Decide with the microbenchmark; confirm nothing broke
end-to-end with the 2x2.

**Also:** make the comparison togglable at RUNTIME (`--no-router`,
`--no-observer`) rather than by rebuilding between arms. Two binaries are two
things that can differ for reasons unrelated to the change.
