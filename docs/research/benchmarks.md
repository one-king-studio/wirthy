# Benchmarks

**This is THE benchmarks document.** Every number the project quotes, the
setup that produced it, and the caveats that decide how far to trust it.

Read it in this order: **the setup**, then **the numbers** (one table — the web
server benchmark), then **how we compare to Go and Node**, then the
**individual results** for everything that is not an HTTP endpoint, then the
**caveats**.

---

# 1. Setup

## The machine

| | |
| --- | --- |
| CPU | 12 cores (6 physical) |
| Memory | 15.9 GB |
| `ulimit -n` | 524288 |
| `net.core.somaxconn` | 4096 |
| Load | nothing else running — a leftover server once read 378k where the same config read 246k an hour later |

## The binary

`build/release/bin/wirthy-server`, `-O2 -CX -XX -Xs` (optimised, stripped,
smart-linked), ~1.6 MB. The **debug** binary (`-O- -Crtio`) is what the tests
use; benching it understates the server by a large, unknown factor.

## The client

`wrk -t2 -c50` (two client threads, 50 connections), loopback, 1 s per
measurement unless stated. Where `ab` is used instead it is named, because
`ab` is single-threaded and **understates TLS by ~27%** — `bench.sh` refuses
`BENCH_TLS=1` when only `ab` is installed.

**The client is part of the measurement.** Different `T` compares clients, not
servers; the high-worker rows are partly client-limited (see Caveats).

## How to run it

```sh
make bench              # the whole suite, ~3 minutes
make bench SCALE=0.2   # quick pass: 1 s per measurement
make compare-bench      # the cross-runtime comparable: ours vs Go+Redis vs Node+Redis
make pg-integrated      # the /pg route end to end: query -> contracts -> JSON, cache ON/OFF, TLS
```

`make bench` runs `scripts/bench_all.sh` — **twelve phases** in a fixed order,
printing a PASS / SKIP-with-reason summary per phase. A phase that needs a tool
that is missing is **skipped with a reason**, never silently reported as a pass.

Section 2 (the endpoint table) is **phase 1** plus phases 1b (worker counts),
2 (TLS vs plain) and 10 (the `/pg` arms). The tables in Section 2 are one
measurement pass, `SCALE=0.2` (1 s), which is what the quick pass produces.

---

# 2. The numbers — the endpoint table

**One table, one pass, one machine.** Every HTTP route the demo server serves,
at 1 worker (the default), measured by the same instrument. This is the table
that proves the runtime: it exercises the reactor, the parser, the router, the
value model and both codecs, the cache, the cache-fill gate, the offload pool,
the contract library, the database driver and TLS — end to end, over a real
socket.

`wrk -t2 -c50`, 1 s a row, **1 worker**, release binary, plaintext. `B` = bytes.

| Measurement | REQ/s | BYTES/s | p95 | Fails | Peak KB | Settled KB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `/health` (constant) | **93,602** | 11.9 MB | 0.96 ms | 0 | 5,744 | 5,744 |
| `/probe` (echo) | 78,660 | 10.3 MB | 1.16 ms | 0 | 5,776 | 5,776 |
| `/json` (POST, codec) | 78,815 | 12.1 MB | 1.38 ms | 0 | 5,788 | 5,788 |
| `/big` 1 KiB (generated) | 84,576 | 97.4 MB | 1.19 ms | 0 | 5,808 | 5,808 |
| `/big` 64 KiB | 33,635 | 2.21 GB | 2.75 ms | 0 | 9,324 | 6,204 |
| `/big` 1 MiB | 685 | 718 MB | 141.07 ms | 0 | 59,400 | 7,028 |
| `/cache` 1 KiB (hit) | 85,313 | 98.3 MB | 1.08 ms | 0 | 6,040 | 6,040 |
| `/cache` 64 KiB (hit) | 29,578 | 1.94 GB | 3.23 ms | 0 | 9,284 | 6,372 |
| `/cache` 1 MiB (hit) | 2,884 | 3.03 GB | 44.40 ms | 0 | 58,800 | 7,400 |
| `/static` 1 KiB (file) | 46,251 | 53.9 MB | 2.04 ms | 0 | 5,796 | 5,796 |
| `/static` 64 KiB (file) | 18,151 | 1.19 GB | 5.16 ms | 0 | 6,588 | 6,204 |
| `/static` 1 MiB (file) | 1,343 | 1.45 GB | 49.29 ms | 0 | 6,580 | 6,156 |
| `/cached-slow` **GATE ON** | 65,960 | 14.7 MB | 15.28 ms | 0 | 6,908 | 6,908 |
| `/cached-slow` **GATE OFF** | 74,520 | 16.6 MB | **134.37 ms** | 0 | 6,924 | 6,924 |
| `/pg` **CACHE ON** | **15,701** | 2.76 GB | 29.47 ms | 0 | 31,784 | 14,780 |
| `/pg` **NO CACHE** (gate on) | **1,296** | 228 MB | 54.65 ms | 0 | 35,884 | 15,240 |
| `/pg` **NO CACHE + NO GATE** | **146** | 25.6 MB | **355.15 ms** | 0 | 181,788 | 151,492 |

**`/pg` needs `--pg-pool-size` on the both-flags arm.** `/pg` borrows from a
`TDbPool` and a borrow that finds none free is **refused** (the pool does not
queue), so the pool is the route's concurrency ceiling: the bench passes
`--pg-pool-size $((BENCH_PG_POOL / workers))` (default total 64) because with
the default 8 the both-flags arm — where *every* caller borrows — answered
**503 for 71,758 of 71,857 requests** instead of running producers. With the
pool sized it is 0 failures and a genuine producer rate again.

**`/json` is 84% of `/health`** — the cost of decoding a request body into the
value model and re-encoding a reply, priced by the same instrument.

**`/cache` 1 MiB is 4.2× `/big` 1 MiB** (2,884 vs 685 req/s) and **its peak RSS
is 9× lower** (5.9 MB against 59.4 MB) — a cache hit is a `SetBodyView` borrow,
not a generate-and-copy.

**`/static` 1 MiB is 2.0× `/big` 1 MiB** (1,343 vs 685 req/s) and **9× its peak
memory** (6.6 MB against 59.4 MB): the file is read through a bounded buffer.

**`/cached-slow` GATE ON vs OFF is nearly the same req/s** (65,960 vs 74,520)
**with 8.8× better p95** (15.28 vs 134.37 ms) — and **15× fewer producer runs**
(17 vs 250). A gate is not a speedup: it removes duplicate work, which shows
up in the tail.

### The three `/pg` arms, and why they are not two

`--no-cache` is **not** "every request runs the producer". It skips the cache
**read** only; the **fill gate is still on**, so concurrent callers still
coalesce onto one producer. The counters prove it: at 1 worker `fill_misses`
1,362 → **`producer_runs` 29**. Only `--no-cache --no-fill-gate` is one
producer per caller.

| arm | flags | req/s | producers | what it means |
| --- | --- | ---: | ---: | --- |
| **CACHE ON** | — | **15,701** | 6 | a warm hit: a 175,570 B body, no query |
| **NO CACHE** | `--no-cache` | **1,296** | 28 | gate-coalesced producers (12.1× down) |
| **NO CACHE + NO GATE** | both | **146** | 197 | every caller runs a producer (**108× down**) |

**`/pg` borrows from a `TDbPool`, and a borrow that finds none free is
REFUSED** (`MaxWaiters = 0` — the pool does not queue), so the pool is the
route's concurrency ceiling. The bench passes
`--pg-pool-size $((BENCH_PG_POOL / workers))` (default total 64, above c=50),
because with the default 8 the both-flags arm — where *every* caller borrows —
answered **503 for 71,758 of 71,857 requests** instead of running producers.
Sizing it makes that arm a genuine producer rate again: 146 req/s, 0 failures,
197 producers for 197 misses. **The pool total is split across workers** (4
workers × 64 = 256 exceeded the cluster's `max_connections = 200` and every
`/pg` answered `502 database: no pooled connection`).

**The two real arms are the top two, and both have 0 failures.** The cache is
worth **12.1×** with the gate on. Their bottleneck is our own producer, not
Postgres: one producer is ~36 ms, of which the query is **0.94 ms (2.6%)** and
our row decode + two contract gates + JSON encode is ~26 ms (73%). Postgres
sampled during the run was **0 active queries in 33 of 40 samples**. The
per-worker ceiling is `FProducer := TExecutorScheduler.Create(4)` — 4 threads.

### 2.1 The same table by worker count

Every row at 1, 2 and 4 workers (`BENCH_WORKERS=N`). The right-hand column is
the multiple at four workers.

| Measurement | 1 worker | 2 workers | 4 workers | 4-worker multiple |
| --- | ---: | ---: | ---: | ---: |
| `/health` | 93,602 | 170,730 | 203,300 | 2.17× |
| `/probe` | 78,660 | 163,641 | 216,111 | 2.75× |
| `/json` | 78,815 | 147,972 | 189,374 | 2.40× |
| `/big` 1 KiB | 84,576 | 162,973 | 193,621 | 2.29× |
| `/big` 64 KiB | 33,635 | 58,741 | 66,887 | 1.99× |
| `/big` 1 MiB | 685 | 1,265 | 2,079 | **3.04×** |
| `/cache` 1 KiB | 85,313 | 150,189 | 183,325 | 2.15× |
| `/cache` 64 KiB | 29,578 | 61,147 | 62,508 | 2.11× |
| `/cache` 1 MiB | 2,884 | 4,257 | 4,005 | 1.39× |
| `/static` 1 KiB | 46,251 | 86,198 | 132,206 | 2.86× |
| `/static` 64 KiB | 18,151 | 31,664 | 53,399 | **2.94×** |
| `/static` 1 MiB | 1,343 | 2,394 | 4,727 | **3.52×** |
| `/cached-slow` GATE ON | 65,960 | 133,553 | 174,791 | 2.65× |
| `/cached-slow` GATE OFF | 74,520 | 113,108 | 113,570 | 1.52× |
| `/pg` CACHE ON | 15,701 | 24,361 | 28,178 | **1.79×** |
| `/pg` NO CACHE (gate on) | 1,296 | 1,584 | 1,615 | **1.25× — flat** |
| `/pg` NO CACHE + NO GATE | 146 | 232 | 277 | 1.90× |

**The gate-coalesced `/pg` arm does not scale (1.25×), and that is arithmetic,
not a ceiling.** With the gate on, all in-flight callers for a key park on ONE
producer and are answered together when it lands — so throughput is
`in-flight connections / producer latency` = `50 / 0.036 s ≈ 1,390 req/s`
(measured 1,296 / 1,584 / 1,615). Adding workers does not change it: the 50
connections split across the workers, and each worker coalesces its own share,
so the same 50/36ms appears at every worker count. **Postgres is not the
limit** — sampled during the run it had **0 active queries in 33 of 40
samples**.

**`/pg` CACHE ON scales 1.79×** off the same route because the work is
in-process (a hit is a borrow, not a producer). **NO CACHE + NO GATE scales
1.90×** (146 → 277) with the pool sized for its concurrency — the bench passes
`--pg-pool-size $((BENCH_PG_POOL / workers))`, and the total is split because
4 workers × 64 = 256 exceeded the cluster's `max_connections = 200`.

**`/big` 1 MiB scales 3.04×** — the copy is CPU work, and CPU is what workers
add. `/cache` 1 MiB is flat-ish (1.39×) because a hit is a borrow, not a copy.

**`/cached-slow` GATE OFF goes flat at 4 workers (1.52×)**: with the gate off,
every caller runs its own 8 MiB read, so the machine is saturated.

Latency falls where throughput scales: `/health` p95 0.96 ms → 563 µs → 304 µs.

### 2.2 The same table over TLS (https)

`BENCH_TLS=1` runs the whole table over `https://` with a generated
self-signed certificate — the same rows, the same client, one flag apart. This
is the case that matters most for the file rows: see the note under the table.

| Measurement | plain 1w | TLS 1w | TLS cost | TLS 2w | TLS 4w |
| --- | ---: | ---: | ---: | ---: | ---: |
| `/health` | 93,602 | 62,171 | **−33.6%** | 123,454 | 152,148 |
| `/probe` | 78,660 | 57,501 | −26.9% | 125,296 | 144,104 |
| `/json` | 78,815 | 51,846 | −34.2% | 114,773 | 136,620 |
| `/big` 1 KiB | 84,576 | 43,144 | −49.0% | 102,406 | 126,787 |
| `/big` 64 KiB | 33,635 | 3,029 | −91.0% | 7,313 | 13,104 |
| `/big` 1 MiB | 685 | 141 | −79.4% | 340 | 638 |
| `/cache` 1 KiB | 85,313 | 44,987 | −47.3% | 100,445 | 130,125 |
| `/cache` 64 KiB | 29,578 | 2,991 | −89.9% | 7,479 | 13,392 |
| `/cache` 1 MiB | 2,884 | 173 | −94.0% | 455 | 813 |
| `/static` 1 KiB | 46,251 | 29,535 | −36.1% | 63,326 | 97,320 |
| `/static` 64 KiB | 18,151 | 3,154 | −82.6% | 5,761 | 11,178 |
| `/static` 1 MiB | 1,343 | 149 | −88.9% | 395 | 795 |
| `/cached-slow` GATE ON | 65,960 | 46,115 | −30.1% | 98,273 | 128,122 |
| `/cached-slow` GATE OFF | 74,520 | 52,798 | −29.1% | 83,520 | 86,072 |
| `/pg` CACHE ON | 15,701 | **1,016** | −93.5% | 2,079 | 4,803 |
| `/pg` NO CACHE (gate on) | 1,296 | 570 | −56.0% | 948 | 1,127 |
| `/pg` NO CACHE + NO GATE | 146 | 135 | −7.5% | 210 | 252 |

**TLS costs ~34% at `/health` for one worker, and much more for a large body** —
a 1 MiB response pays the record framing on every byte, so `/static` 1 MiB drops
1,343 → 149 req/s (−88.9%). That is expected and unavoidable: TLS encrypts in
user space.

**The two 1 MiB rows that used to read 0 req/s now serve** — `/big` 1 MiB 141
req/s and `/cache` 1 MiB 173 req/s at one worker, scaling 4.5× and 4.7× to four.
They were truncated past 786 KB by a TLS guard that counted total laps instead
of progress (`90a0781`); before the fix `curl` returned 200 with 786,253 of
1,048,576 bytes and `wrk` saw ~350 socket read errors. See §5.

**TLS scales BETTER than plaintext at the large sizes**, because plaintext
`/static` 1 MiB is close to the loopback bandwidth floor while the TLS path is
CPU-bound — so adding workers helps the TLS row more:

| | 1 worker | 2 workers | 4 workers | 4-worker multiple |
| --- | ---: | ---: | ---: | ---: |
| `/static` 1 MiB plaintext | 1,343 | 2,394 | 4,727 | 3.52× |
| `/static` 1 MiB TLS | 149 | 395 | 795 | **5.34×** |
| `/big` 64 KiB plaintext | 33,635 | 58,741 | 66,887 | 1.99× |
| `/big` 64 KiB TLS | 3,029 | 7,313 | 13,104 | **4.33×** |
| `/big` 1 MiB TLS | 141 | 340 | 638 | **4.52×** |
| `/pg` CACHE ON plaintext | 15,701 | 24,361 | 28,178 | 1.79× |
| `/pg` CACHE ON TLS | 1,016 | 2,079 | 4,803 | **4.73×** |

**`/health` p95 over TLS falls 68.27 ms → 27.01 ms → 11.74 ms** across 1/2/4
workers — the handshake and encrypt cost is what dominated at one worker.

**The peak RSS of a TLS 1 MiB response is ~220 MB at one worker** (`/big` 1 MiB
peak 219,536 KB, `/cache` 1 MiB 219,472 KB), against 59 MB plaintext — ~4.3 MB
per connection at c=50, where the plaintext arm holds ~1.2 MB. `settled` drops
back to ~12 MB, so it is a per-response cost and not a leak. **Not
investigated why**: the obvious suspect is the decorator's ciphertext buffers
for a whole 1 MiB body, but that is a guess and is not measured.

### 2.3 The worker-scaling sweep

`scale_workers.sh` sweeps worker counts at a fixed client (`wrk -t2`, `T`
columns are the client threads), plaintext, `/health`:

| Workers | req/s | Per-core | Client threads T | Fails |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 78,722 | 78,722 | 8 | 0 |
| 2 | 145,331 | 72,666 | 8 | 0 |
| 4 | 253,496 | 63,374 | 8 | 0 |
| **6** | **312,960** | 52,160 | 6 | 0 |
| 8 | 320,397 | 40,050 | 4 | 0 |
| 12 | 178,005 | 14,834 | 2 | 0 |

**Scaling holds to 6 workers at ~313k req/s, then flattens.** Two caveats are
visible in the table itself: the **T column falls** as workers rise (8 → 6 → 4
→ 2), so the high-worker rows are partly client-limited; and per-core falls
throughout, which is contention rather than linear scaling.

---

# 3. How we compare: Go and Node

The only outside comparison in this document, and the reason it is here: a
number with no reference is a number with no meaning. **Same machine, same
client (`wrk -t2 -c50`), same 1 KiB body, loopback.**

Ours serves `/cache?n=1024` from an **in-process** `TCacheStore`; Go and Node
each do one **Redis `GET`** of the same value over a pooled persistent
connection (hand-written RESP — no client library, no pipelining). **That is the
deployment difference being priced**: an in-process store needs no hop.

**Ours is single-threaded per worker; Go defaults to one OS thread per CPU.**

| stack | `/health` | `/cache` 1 KiB | PEAK RSS |
| --- | ---: | ---: | ---: |
| **ours, 1 worker** (1 thread, in-process) | **87.7k** | **88.0k** | **5.8 MB** |
| **ours, 4 workers** (supervisor + 4) | **191.1k** | **207.6k** | 22.9 MB |
| Go, `GOMAXPROCS=1` (1 thread) | 67.6k | 34.5k | 13.2 MB |
| Go, default (12 threads) | 156.4k | 76.7k | 17.6 MB |
| Node, default (1 thread) | 46.9k | 43.4k | 79.2 MB |

**Single-threaded, ours is faster at both routes** — 87.7k vs 67.6k at
`/health` (1.30×) and 88.0k vs 34.5k at `/cache` (**2.55×**). Go's `/cache` is
limited by Redis (saturated at ~93k ops/s unpipelined), not by its HTTP stack.

**Go needs 12 threads to reach 156k; we reach 191k with four workers** — and
at four workers our `/cache` is **2.7× Go's best** (207.6k vs 76.7k).

**The memory story is the one to quote:** 5.8 MB for the whole stack against
13.2 MB (Go, 1 thread) and 79.2 MB (Node). Ours loses on nothing measured here
except raw cores-per-thread, which is deliberate.

**Reproduce:** `make compare-bench` — `scripts/compare/compare.sh` plus the two
handlers in `scripts/compare/go-redis/` and `scripts/compare/node-redis/`, which
starts its own Redis on 6399, seeds the value, and runs all three stacks. Go is
run twice (`GOMAXPROCS=1` and default) so 12 threads are not compared against our
1. A stack whose runtime is absent is **skipped with a reason**.

**Caveats:** ×5% run-to-run; minimal hand-written handlers; ours is in-process
while Go/Node cross loopback to Redis; RSS sampled every 50 ms.

## 3.1 The cache as a RESP service, against Redis itself

The other half of the comparison: our cache speaking RESP, against the server
that defines the protocol. `redis-benchmark` vs `examples/cache_direct_bench.pas`,
64 clients, loopback:

| | Redis 8.12.2 (1 process) | ours, 1 worker | ours, 8 workers |
| --- | ---: | ---: | ---: |
| unpipelined (−P 1), SET | **93.4k** | 83.8k | **341.8k** |
| unpipelined, GET | 93.5k | — | — |
| pipelined (−P 16), SET | **900k** | 383k | **2.04M** |
| pipelined, GET | 1.17M | — | — |

**Per core Redis is ~11% faster unpipelined and 2.3× faster pipelined** — its
hand-rolled parser against our general `TSerializable` codec. The decomposed
decode cost: `DecodeResp3` 670–840 ns (a **fixed per-command cost**, not per
byte — a 4096-byte value decodes in the same time as a 1-byte one), of which
`ReadLine`'s CRLF scan is 11 ns; `TCacheStore.SetValue` 70 ns; `RespEncode +OK`
130 ns. **We answer by scaling out** (8 workers, 2.04M pipelined) rather than by
per-core speed.

**Redis is the wrong service to try to beat**, and the architecture's real
advantage is different: an in-process `TCacheStore.Get` is **64 ns** against
the **28.7 µs** loopback round trip a separate cache service costs, i.e. the hop
is 2.5× the whole request it serves.

---

# 4. Individual results

Everything that is not an HTTP endpoint table above: the connection-capacity
claims, the primitives, and the batteries. Each section is self-contained —
its method, its numbers, and its own caveats.

## 4.1 10,000 connections on one thread

`scripts/poc.sh` (and `holdconns.py` for the TLS arm): 10,000 open connections
with traffic, **one thread**, the architecture's central claim.

| | |
| --- | ---: |
| Established | **10,000** |
| Failures | **0** |
| Peak RSS | ~28–31 MB |
| Request rate while held | ~40k req/s |

**TLS at 10,000 connections** (`tlsload.py`, python asyncio + OpenSSL — a client
sharing no code with the server): **10,000 established, 0 failures, ~44–46
KB/conn**, one thread.

**The ceiling is handshake CPU, not capacity**: RSA-2048 signing admits ~310 new
handshakes/s per thread, so 10,000 handshakes is ~30 s of wall time. An
**unramped** 10k burst fails at the 10 s `HandshakeTimeoutMs`; **ramped over
30 s** it is a clean 10,000 with p99 handshake ~700 ms. ECDSA certificates are
the obvious next win. See `tls-instant-vs-ramped.md`.

## 4.2 WebSocket

`wsbench.py` — an independent client (Python sockets, hand-built frames):

| Config | msgs/s | p50 | p99 |
| --- | ---: | ---: | ---: |
| plain ws | **35,712** | 1.35 ms | 1.58 ms |
| wss (TLS) | **21,126** | 1.41 ms | 2.63 ms |

A **floor**, not a ceiling: the server sits at 36% of one core and the client is
the limit. See `websocket-throughput.md`.

## 4.3 What a per-request log line costs

| Run | req/s |
| --- | ---: |
| `warn` (line rejected by the level gate) | 80,639 |
| `info` (line emitted) | 67,149 |
| `warn` (repeated) | 81,277 |

**−16.7%, noise floor +0.8%.** A per-request log line costs roughly a sixth to a
quarter of throughput.

The component costs are much smaller (`make log-bench`): a **rejected** call is
1.5 ns and allocation-free, an accepted enqueue ~240 ns, the drain ~2.4 µs per
record. The gap is explained by where the drain runs: `Emit` only enqueues, but
`TLog.Drain` runs in `CoreOnTurn` **on the same reactor thread**. Fire-and-forget
means the publisher never blocks and no sink runs on the publish stack; it does
not make an emitted record free to the reactor.

## 4.4 Event bus

| Measurement | Number |
| --- | ---: |
| Supervisor read ceiling (`make bus-bench`, 2–8 pairs) | **1.40–1.73M events/s** |
| Per event, read side | **574 ns** (floor: 675 ns) |
| Full path, publish → route → deliver (`make buspath-bench`) | **165,563 events/s, ~6,040 ns** |
| Framing: 4-byte length prefix (`SOCK_STREAM`) | 574 ns/event |
| Framing: datagrams (`SOCK_SEQPACKET`) | 1,002 ns/event (**1.75× slower**) |

The framing choice is **measured, not aesthetic**: datagrams remove the prefix
and the reassembly state and are 1.75× slower, because a datagram costs an
sk_buff allocation per message. See `bus-framing-measured.md`.

6,040 ns is ~11× the 574 ns read-side floor. A round trip is at least two writes
and two reads; one request/response pair of unix syscalls is ~1.2 µs before any
bus logic runs.

## 4.5 The queue (`make queue-bench`)

`examples/queue_bench.pas` — loopback, ONE worker, one socket client, a TEMP
SQLite file. **The in-process arm runs until the `MaxPending` bound (100,000)**,
so it prices 100,000 real `Push`es, not refusals.

| Measurement | tmpfs (`/tmp`) | **real disk** (btrfs+LUKS) |
| --- | ---: | ---: |
| store `Push` **in-process** (no socket) | 49k/s · 20 µs | **7.0k/s · 143 µs** |
| `PUSH` unpipelined over a socket | 15.1k/s | **5.0k/s** |
| `PUSH` pipelined, 64 per batch | 40.8k/s | **6.6k/s** |
| `POP`+`NACK` unpipelined (a job processed) | 6.9k/s | **2.9k/s** |
| `BPOP` wakeup (push → parked consumer) | p50 134 µs | **p50 354 µs** |

**~6–7× slower on a real disk, and that is the number an operator on a disk
should expect.** A synchronous op is ~120–140 µs there, still affordable on the
reactor thread; a blocking call would have been 2,446 µs at `synchronous=FULL`.

**`synchronous=NORMAL` is the queue's setting**, because a commit measured
2,446 µs at `FULL` against 141 µs at `NORMAL` on this disk (both ~9–30 µs on
tmpfs). With WAL it is safe from corruption and survives a process crash, but a
**power loss can roll back the most recent commits** — stated in
`Wirthy.QueueStore`.

**Enqueue and dequeue are not symmetrical.** Store-level: `Push` 19.5 µs,
`Pop` 23.7 µs, `Nack` 17.5 µs, `Ack` 4.8 µs. A *processed* job is two operations
in an at-least-once queue (lease, then ack) where a push is one — so `POP`+`NACK`
at ~3.8k/s against `PUSH` at ~9k/s is the two-writes-per-job shape, not a bug.

**Pipelining helps 2.7×** (40.8k vs 15.1k) because a synchronous op answers
inline; before the synchronous path it did nothing, because every operation
parked the connection.

**Two bugs this bench found in our own code** (neither visible to the test
suite): `Push` counted its own backlog with an unindexable `SELECT COUNT(*)`
(3 µs at 0 rows → 592 µs at 10,000), and `Pop` sorted every ready job with a
temp b-tree (7,142 µs at 100,000 ready jobs). Both fixed; the queue got faster
as it filled, which is backwards.

**A third cost, in the reaper.** `Reap` runs once per turn and its three
conditional UPDATEs had no usable index — `EXPLAIN QUERY PLAN` said `SCAN jobs`
on all three, so with a backlog every turn walked the table three times
**holding the writer lock**, blocking the producer and the consumer too. The
A/B with `ReapEveryTurn := False` measured it: `PUSH` 1.8k/s → **11.1k/s**
unpipelined, `PUSH` pipelined 954/s → **18.2k/s**, `POP`+`NACK` 334–495/s →
**5.2k/s**, `BPOP` wakeup p50 1.5–3.0 ms → **201 µs**. Two indexes (schema v3:
`jobs(state, leased_until)` and `jobs(state, due_at)`) turn all three scans into
`SEARCH … USING INDEX`; the reaper still runs every turn and is cheap now.

### Against Redis

Redis 8.12.2, same machine, same `/tmp`, one client, 7-byte payload,
`redis-benchmark -n 20000 -c 1 -d 7`:

| | Redis 8.12.2 | ours |
| --- | ---: | ---: |
| enqueue, durable | **LPUSH 20,060/s** | **PUSH 8.6–9.3k/s** over a socket |
| the same, in-process (no socket) | — | **Push 42–53k/s** |
| dequeue / a job processed | RPOP **20,986/s** | POP+NACK 3.5–4.0k/s |
| Streams | XADD **20,000/s** | — (no streams surface) |

**Durability was matched** (`--appendonly yes --appendfsync always`) and makes no
difference at this size — identical within noise on tmpfs. **The gap is ~2× on
enqueue, and it is the park seam**: our in-process `Push` (42–53k/s) is *faster*
than Redis's own LPUSH, but every store operation over a socket is a pool job
plus a drain plus a resume.

**Not like-for-like**: `RPOP` removes on read with no ack; our `POP`+`NACK`
leases then gives the job back. Redis's at-least-once equivalent is Streams with
a consumer group, which we have no row for. **Kafka, Pulsar and RabbitMQ are three
orders of magnitude away and are not our class** — they pay nothing per message
for a durability guarantee.

**Where this sits in the published ranges** (order-of-magnitude guides only):
SQLite-backed embedded queues are reported at ~1,000–8,500 jobs/s for mixed
produce/consume and ~1,100–14,700 for a drain. Our `PUSH` is at the top of the
mixed band; our `POP`+`NACK` is inside it.

## 4.6 The cache-fill gate, in process (`make cache-fill-bench`)

`examples/cache_fill_bench.pas` — **no socket, no reactor, no HTTP.** N callers
miss one key at once; the gate makes one of them the leader and the other N-1
waiters.

**The headline is a COUNT, not a ratio.** A stampede gate does not make the
producer faster — it makes it run **fewer times**. `producer runs / burst` is
**1.00 with the gate and 64.00 without**, and that integer has no noise in it.

The producer is `DeriveFromFile` (real I/O, `O_DIRECT` in the disk arm, a byte
scan), not a Sleep. 64 callers, 20 bursts page-cached / 10 bursts `O_DIRECT`:

| | gate ON | gate OFF |
| --- | ---: | ---: |
| **producer runs / burst** | **1.00** | **64.00** |
| 1 MiB, page-cached (~1.3 ms a run) — p50 burst | **1.46 ms** | 52.08 ms |
| 64 MiB, `O_DIRECT` (~52 ms a run) — p50 burst | **52.14 ms** | 3,335 ms |
| waiter wakes per burst | 63 | 0 (no gate) |

**64 callers × one real 52 ms disk read = 3.3 seconds of work, and the gate
serves all of them in 52 ms.** The gate's own cost, measured directly: **0.28–0.29
µs per waiter**.

## 4.7 The cache-fill gate over HTTP (`/cached-slow`)

The same claim through a real socket — the rows in §2. 8 MiB file, TTL **50 ms**
`wrk -t2 -c50 -d5s`, one worker, one flag apart (`--no-fill-gate`).

**Why a TTL:** with no deadline the first request fills the key and every later
one is a hit, so a `wrk` run would price the hit path and call it a miss. The
short TTL makes the key **re-expire under load**, which is the realistic
stampede.

At 5 s, c=50: **GATE ON 76,964 req/s p99 13.8 ms with 84 producer runs; GATE
OFF 75,422 req/s p99 111.3 ms with 1,375 producer runs.** ~16× fewer producers,
~8× better p99, same throughput — a gate removes duplicate work, it is not a
speedup.

**A bug this row found, which no test did:** a cold request measured 0.100491 s
— exactly the multiplexer's 100 ms wait timeout. `TAsyncBridge.Post` queued work
and never woke the loop, so every posted answer was seen only on the next turn.
Fixed with an eventfd (`7e72cac`). The in-process probe could not have found it:
it has no reactor to wake.

## 4.8 The Postgres driver (`make pg-bench`)

**Postgres 19.0, SCRAM-SHA-256 auth, localhost, private cluster under
`build/pgbench`, port 54400.**

### The parse floor (in process)

`PgParseDataRow` on a recorded 16-column int4 `DataRow`, 20,000 iterations:

| | µs/row | rows/s |
| --- | ---: | ---: |
| 16 columns, int4 | **2.0–2.7** | 370,000–490,000 |

That is what OUR side costs per row: framing, decoding by type OID, building a
`TSerializable` map in the arena.

### The reactor claim: N connections on ONE thread

| connections | queries/s | failed |
| ---: | ---: | ---: |
| 1 | 18,239–22,377 (~19.4k median) | 0 |
| 2 | 46,131 | 0 |
| 4 | 77,572 | 0 |
| 8 | 78,211 | 0 |
| 32 | 77,378 | 0 |
| 64 | 76,734 | 0 |
| 128 | 74,385 | 0 |

**Concurrency pays (~19k → ~78k at four) and then plateaus.** The claim is true
in the sense that matters — one thread drives 64 in-flight connections with no
thread per connection — and false in the sense it might be read (more
connections do not mean more throughput). **The ceiling is Postgres, not us:**
the client process was at ~70% CPU at 8 and 64 connections, while the server is
process-per-connection on a 12-core machine.

### The reference client

`pgbench`, same query, `-M extended`, `-c 8`:

| | tps | latency |
| --- | ---: | ---: |
| pgbench (extended, c=8) | 95,290–96,388 | 0.083 ms |
| wirthy `pg-bench fanout` (8) | 78,211 | — |
| pgbench (extended, c=1) | 23,050 | 0.043 ms |
| wirthy `pg-bench fanout` (1) | ~19,400 | — |

**~15% behind pgbench at one connection, ~81% of it at eight.** **The caveat is
not small**: pgbench discards the row; we decode it into a `TSerializable` map
(2.0–2.7 µs/row). That 19% is the price of materialising rows, not overhead.
**What this is not:** a `libpq` comparison — there is no packaged client in this
tree.

**Reproduce:** `make pg-bench` (starts and stops the cluster), `make
pg-bench-parse` for the parse arm alone.

## 4.9 The MySQL driver (`make my-bench`)

`examples/my_bench.pas` — the CLASSIC protocol (3306), MySQL 9.7.4, root with
an empty password. The same arms as Postgres.

### Arm 1 — the parse floor (in process, no server)

`TMyQueryResult` fed a recorded 16-column result set (100 rows per set, column
definitions parsed once per set so the per-row number is comparable with the
Postgres arm):

| | µs/row | rows/s |
| --- | ---: | ---: |
| 16 columns, LONG | **2.17** | 460,000 |

Same order as the Postgres parse floor (2.0–2.7 µs/row) — expected, because both
do the same work: length/count reads, per-type decode, an arena map build.

### Arm 2 — sequential throughput, the **blocking** client

| | queries/s |
| --- | ---: |
| `my_bench seq` (1 conn, blocking) | **17,606–22,436** |
| mysqlslap (same query, 1 client) | **20,345** |

**At parity with the reference client** (86–110% across runs — the spread is the
measurement, not a difference).

### Arm 3 — N connections on ONE thread (the reactor claim)

`Wirthy.MyConnProtocol` is an `IConnectionProtocol` over `MyConn`, so the same
sweep as Postgres runs:

| connections | queries/s | | connections | queries/s |
| ---: | ---: | --- | ---: | ---: |
| 1 | 24,533 | | 32 | 93,792 |
| 2 | 54,177 | | 64 | 91,490 |
| 4 | 90,769 | | | |
| 8 | 94,830 | | (0 failed at every N) |

**Same shape as Postgres, ~18% higher:** it rises to ~90k by four connections
and then plateaus. **MySQL is faster than Postgres here** (92k vs 78k at 8
connections) — expected, since the protocol is simpler (one packet per message)
and the server was not the bottleneck in either.

**The reactor claim is now demonstrated for BOTH databases**: 64 connections in
flight, one thread, zero failed.

Prepared statements (`COM_STMT_PREPARE`/`EXECUTE`, parameters **bound** never
interpolated), binary-row parsing, and the `caching_sha2_password` full-auth
path over TLS and over a plaintext socket (RSA public-key exchange) are all
measured. The X Protocol is tabled — see `mysql-two-protocols.md`.

**Reproduce:** `make my-bench` (needs MySQL on 127.0.0.1:3306, root, no
password), `make my-bench-parse` (no server).

## 4.10 The data frame

Two in-process benches, no socket and no reactor: one settles the **layout**,
the other prices the **shipped type**.

### Does columnar storage pay? (`make transform-bench`)

5 columns × 200,000 rows, the same values in three layouts:

| layout | bytes/row | build ns | sum ns | filter ns | random row ns |
| --- | --- | --- | --- | --- | --- |
| `rowmap` — `array of vkMap` | 472.0 | 615.0 | 45.9 | 32.9 | 242.6 |
| `colmap` — column-major, boxed | 144.0 | 112.6 | 3.8 | 1.2 | 6.0 |
| `coltyped` — column-major, typed | 64.6 | 28.6 | 3.7 | 1.4 | 3.5 |

**`colmap` is 0.31× the memory, ~13× a column scan, ~40× a random row, ~5× the
build**; `coltyped` is 0.14×. **v1 ships `colmap`** (no new value types).

### What the shipped `TDataFrame` costs (`make dataframe-bench`)

The real class on 64 columns × 200,000 rows = 12.8M cells, best of 5:

```
BUILD     260,401 rows/s      16,665,660 cells/s
        memory 1805.5 B/row    28.2 B/cell   RSS +352,632 KiB
SCAN      808,430,311 rows/s   (F.Sum on an int64 column)
MEAN      274,480,580 rows/s   (F.Mean on a double column)
ROW           923,153 rows/s   (16 int columns of a random row)
CLONE         278,546 rows/s   (the only deep copy)
FILTER      4,539,958 rows/s   in place
SELECT      7,650,929 rows/s   in place
DERIVE      9,127,344 rows/s   in place
```

Memory is flat in row count (~1800 B/row at 200k and 1M). **A column scan is
0.8 billion rows/s** — cells are contiguous. A **random row costs ~1 µs** for 16
columns. The in-place transforms run at 4–9M rows/s against `CLONE`'s 279k:
**16–33× cheaper**.

**The `RowAt` finding:** SCAN read 2.4× lower until `5dfe9a3` — every cell read
went through a **non-inline** `RowAt`, so a scan paid a method call per row.
Adding `inline` restored 333M → 808M rows/s.

**Why not a pass/fail gate:** rows/s moves by tens of percent with the machine.
The phase fails on a **missing or crashing** binary, and its table is the record.

## 4.11 A fused pass vs the value model (`make transcode-bench`)

One JSON document, three arms — decode+encode through `TSerializable`, a fused
text-to-text span copier, and the `memcpy` floor. 40,587-byte mixed document,
20,000 iterations:

| arm | per pass | output |
| --- | ---: | --- |
| decode + encode (the value model) | **735.7 µs** | 39,787 B |
| fused span copier | **134.3 µs** | 40,587 B (compact) |
| `memcpy` floor | 0.71 µs | — |

**Fused is 5.48× faster.** It is **190× the memcpy floor**, so 133.6 µs of real
work remains — the candidate is for a payload only passing through, not a
replacement for the model. See `transcoding.md`.

## 4.12 Contracts — the runtime schema (`make contract-bench`)

What a `TContract` check costs, ns per check, release, 200,000 iterations, best
of 5:

| arm | ns | what it checks |
| --- | ---: | --- |
| SCALAR | **67** | `Check(Int64, 42)` — the floor |
| COERCE | 124 | `Coerce(Int64, "42")` |
| PATTERN | 266 | `Pattern(Text, '[a-z]+@[a-z]+')` |
| UNION | 564 | 4 branches, the last matching |
| GATE | 1,671 | `CheckRow` on a 10-column row |
| RECORD | 1,035 | a 10-field `int64` record |
| DEPTH | 1,214 | record > record > 10 fields |
| FAIL | 1,282 | a 10-field record, one field wrong |
| TEXTFORM | 10,098 | contract → `vkMap` → contract |
| ARRAY | 6,210 | array of 100 int64 |
| ALLOCS | **0 B** | across 200k passing checks |

**The two fixes that made the difference:** one pass over a record (was
O(fields × pairs) — RECORD 2.6 → 1.03 µs), and a lazy path (nested checks built
a path string even when they passed — ARRAY 220 → 62 ns/item). A third thing
measured while fixing: the first seen-array was a `SetLength` per check and cost
**224 bytes a check**; a bitset took it back to 0 B.

**Caveat on ALLOCS:** `GetHeapStatus.TotalAllocated` is **net heap growth**, so
"0 bytes" means nothing *stayed* allocated. The honest measure is `-gh` per call.

## 4.13 The pipeline, end to end (`make pipeline-bench`)

`examples/pipeline_bench.pas` prices the pieces TOGETHER on rows from a real
Postgres: query → contract gate → the frame's in-place transform → a second
contract gate → JSON. 50,000 rows, release, best of 5, **ns per row**:

| stage | ns/row | what |
| --- | ---: | --- |
| FETCH | 1,933 | the query itself (cold, for context) |
| GATE-IN | 1,256 | `CheckRow` every row's vkMap against a `TFrameContract` |
| TRANSFORM | 141 | `Filter(id even)` + `Derive(label)`, in place, on a clone |
| GATE-OUT | 812 | `CheckRow` the TRANSFORMED rows against a second contract |
| JSON | 653 | `ToSerializable` + `JsonEncode` (1,830,598 bytes out) |
| **TOTAL** | **2,862** | the four in-process stages |

**Validating a row costs about what decoding it from the wire does** (1.26 µs
against the 2.17 µs parse floor): **the gate roughly doubles the per-row cost** —
but it is the same order as the work the driver already does.

## 4.14 The `/pg` route: the query, gated and cached

§2 has the rows (15,701 req/s cache ON; 1,296 with `--no-cache`; 146 with
`--no-cache --no-fill-gate`, 0 failures — plain and TLS, at 1/2/4 workers).
This is what the route does and the three things worth knowing:

**The pipeline on every request**: a Postgres query → gate IN → `Filter` +
`Derive` → gate OUT → JSON, **off the reactor** on the work pool, answered from
`TCacheStore` when warm. **Payload 175,570 B per response** (5,000 rows → 2,500
after the even-id filter).

**Validation is a WRITE-time contract, not a read-time one.** A cache HIT is
served with no validation — the gates ran when the producer built the value. That
is deliberate and priced: `CheckRow` is 1,671 ns and the body is ~2,500 rows, so
re-gating per hit would be ~4.2 ms against a ~66 µs hit. It is also why each
route namespaces its own cache keys.

**Two flags that are not the same thing, and the middle arm is not what its
first label claimed:**

| flag | what it does |
| --- | --- |
| `--no-fill-gate` | turns the stampede gate off — **a hit is still a hit** (the `/cached-slow` arm) |
| `--no-cache` | the route never reads the store — **but the fill gate is still ON**, so concurrent callers still coalesce onto one producer (measured: `fill_misses` 1,362 → `producer_runs` 29) |
| both flags | every caller runs its own producer (`fill_misses` 69,969 → `producer_runs` 145) — and **most are refused by the connection pool**, see below |

So the cache is worth **12.1×** with the gate on. The `--no-cache`-only arm is
not "one producer per request"; it is one producer per expiry with the stampede
coalesced, which is why it sits between the two.

**What limits the two real arms is us, not Postgres.** One producer takes ~36 ms,
of which the query is 0.94 ms (2.6%) and our row decode + two contract gates +
JSON encode is ~26 ms (73%). `pg_stat_activity` sampled during the run was **0
active queries in 33 of 40 samples**. The per-worker ceiling is
`FProducer := TExecutorScheduler.Create(4)` — 4 threads.

**The both-flags arm needs a pool sized for its concurrency.** `/pg` borrows
from a `TDbPool` with `MaxWaiters = 0` (a borrow that finds none is **refused**
→ 503), so the pool is the route's ceiling. With the default 8 and every caller
borrowing, that arm once read 71,857 req/s with **71,758 failures**. The bench
now passes `--pg-pool-size $((BENCH_PG_POOL / workers))` (default total 64):
the arm is 146 req/s, 0 failures, 197 producers for 197 misses. **The total is
split across workers** — 4 × 64 = 256 exceeded the cluster's
`max_connections = 200`, and every `/pg` answered `502 database: no pooled
connection` (the pool could not open its clients).

**A defect found here, since fixed: `/pg` over TLS hung.** `TTlsProtocol.Pump`
overwrote the inner protocol's `paPark`, so a connection whose handler set
`TResponse.Await` never entered `ccWaiting` and the producer's `ResolveParked`
dropped the answer as a no-op. Fixed in `e64cecb`; the regression test is
`TNetTlsProtocolTest.AnInnerParkIsCarriedThroughTheDecorator`.

**These rows are phase 10 of `make bench`** — it starts and stops the private
cluster itself. `BENCH_ONLY=pg make bench` runs just this phase.

## 4.15 Binary size

Release, `-O2 -CX -XX -Xs`: baseline 129 KB, + mbedTLS 299 KB, minimal reactor
server 1.04 MB, **`wirthy-server` demo 1.62 MB**, debug 6.8 MB. See
`binary-size.md`.

---

# 5. Caveats — read these before quoting anything

- **The client is part of the measurement.** `ab` is single-threaded and saturates
  first; `wrk -t2` shifts the limit and `wrk -t4`/`-t8` more so. Comparing rows
  with different `T` measures the client. `scale_workers.sh` prints `T` per row.
- **`ab` understates TLS by ~27%** (57,334 with `ab` vs ~73,000 with wrk on the
  same route). Use wrk for TLS.
- **1 s measurements are noisy.** `SCALE=0.2` is a quick pass; the 5 s defaults
  are what the older figures used. Run-to-run spread on plain `/health` spans
  ~3,000 req/s.
- **Sampled RSS can step over a spike** — hence three memory columns: `PEAK`
  (sampled 50 ms), `HWM` (kernel high-water mark), `SETTLED` (0.5 s after the
  client stops). PEAK vs SETTLED distinguishes a route that returns its memory
  from one that leaks.
- **The 4-worker rows are partly client-limited** (`wrk -t2`): the `T`-8 sweep
  reached 254k on the same configuration, so the 4-worker table is a floor.
- **A TLS 1 MiB response is ~4.4 MB per connection at c=50** (peak 219 MB
  against 59 MB plaintext; settled back to ~12 MB, so it is per-response, not a
  leak). Not investigated why.
- **TLS responses past ~786 KB used to truncate** — fixed in `90a0781`:
  `TTlsProtocol.PushInnerOutput` counted total laps rather than
  laps-without-progress, so a body past 48 records failed the session with "TLS
  write made no progress" (curl: 200 with 786,253 of 1,048,576 bytes). The two
  TLS 1 MiB rows in §2.2 are measured after the fix.
- **`--no-cache` is not "no cache and no gate".** It skips the cache *read*;
  the fill gate still coalesces callers onto one producer, so `--no-cache` alone
  sits between the warm-cache arm and the truly uncached one. Only
  `--no-cache --no-fill-gate` is one producer per caller — and **that arm needs
  `--pg-pool-size` sized for its concurrency**: `/pg` borrows from a `TDbPool`
  and a borrow that finds none is refused (503), so with the default 8 the arm
  read 71,857 req/s with 71,758 failures. The bench sizes the pool
  (`BENCH_PG_POOL / workers`, total 64) and the arm is 146 req/s, 0 failures.
  The ceiling of the two real arms is our 4-thread producer pool and ~26 ms of
  in-process decode + gates, not Postgres (0 active queries in 33 of 40
  samples).
- **`scale_workers.sh`'s `SERVER%` column reads `?%`** — a dead measurement.
- **`ab` cannot benchmark chunked responses**; it reports failures against a
  healthy server. Use curl or wrk.
- **A TLS handshake burst is bounded by signing CPU** (~310/s per thread for
  RSA-2048), not by connection capacity. Ramp the clients.
- **The queue's numbers on tmpfs paid no fsync** — a real disk is 6–7× slower,
  and that row is in §4.5.
- **The queue's in-process arm stops at `MaxPending` (100,000)**, because past
  the bound `Push` answers `qrFull` at once.
- **The queue has no broker comparable**: Redis's at-least-once equivalent is
  Streams with a consumer group, which we have no row for.
- **Contract ALLOCS is net heap growth**, not allocated-and-freed.
- **Data frame and contract numbers are in-process, no socket** — they are not
  endpoint rates and must not be read against §2.

---

# 6. Where the numbers came from

- **Run it yourself**: `make bench` (§1). The tables in §2 are one `SCALE=0.2`
  pass; §4's sections name their own target.
- **Baselines and regressions** are recorded in the commit history and in the
  individual sections (e.g. the `RowAt` finding in §4.10, the two queue bugs in
  §4.5). They are kept **as the cause of a change**, not as a parallel set of
  numbers to compare against the current ones.
- **Superseded per-run snapshot documents** are consolidated here and kept only
  where they carry a measurement not recorded above: `benchmark-2026-12.md`,
  `benchmark-after-reactor-migration.md`, `benchmark-after-reactor-refactor.md`,
  `reactor-migration-benchmark.md`, `reactor-core-benchmark.md`,
  `throughput-tls-ws.md` (the `--ws` +3% finding), `poc-10k-connections.md` (the
  original 96 MB), `benchmark-10k-connections.md` (28.7 MB pooled),
  `benchmark-worker-scaling.md`, `tls-instant-vs-ramped.md`,
  `websocket-throughput.md`, `binary-size.md`.
- **Related, not benchmark snapshots**: `blocking-io.md`,
  `memory-per-connection.md`, `event-bus-ceiling.md`, `bus-framing-measured.md`,
  `number-parsing-cost.md`, `resp-vs-json-measured.md`, `ryu-float-formatting.md`.
