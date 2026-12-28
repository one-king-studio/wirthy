# Benchmarks — the complete record

**This is THE benchmarks document.** Every number the project quotes, the
measurement that produced it, and the caveats that decide how far to trust it.
The per-run snapshot documents it replaces are listed at the end.

Machine: 12 cores (6 physical), 15.9 GB, `ulimit -n` 524288,
`net.core.somaxconn` 4096. Binary: `build/release/bin/wirthy-server`
(`-O2 -CX -XX -Xs`, stripped, ~1.5 MB). Nothing else running — a leftover server
once read 378k where the same config read 246k an hour later.

**Last full re-measure: 2026-12-16**, `make bench SCALE=0.2`, after the
serialization change (JSON and TOML now refuse what they cannot hold instead of
translating it). All eight phases passed. `/health` reads ~6% lower than the pass
before it, so read the endpoint table's absolute figures against that run-to-run
spread rather than as a like-for-like comparison.

**A second pass the same day** — the `ServerHttpReactor` extraction's step-3 gate
(the dispatch cascade moved to `THttpDispatcher`, 2,898 → 2,708 lines). All eight
phases passed and **every figure is within the run-to-run spread above**: `/health`
80,851 / 153,380 / 202,146 at 1/2/4 workers (the table below says 82,321 /
151,397 / 198,505), `/json` 70,925 / 141,181 / 194,275, `/static` 1 MiB 5,109 at
5.36 GB/s, TLS −29.5% (85,341 → 60,196), 10,000 connections on one thread
27,956 KB / 0 failures, worker scaling 77,291 → 300,990 at 6 → 314,322 at 8,
logging −22.9% (floor −4.3%). **The extraction is throughput-neutral**; the
tables below are not rewritten for it, because a second 1 s pass that matches the
first to within its own noise is the result, not a new record.

**Last full re-measure: 2026-12-17**, `make bench` at **SCALE=1** (5 s per
measurement, `build/bench/full-2026-12-17-final.txt`), after `Http_As_Protocol`
closed out: one HTTP path (every connection is a `THttpProtocol`) and TLS as a
decorator around it. All eight phases passed. **The figures below are not
rewritten** — this is a snapshot, and the per-run document supersedes nothing —
but three things changed and are recorded here because they are corrections, not
noise:

- **TLS cost per request reads −16.6% here** (plain 84,660 → tls 70,611), not the
  −28.5% in the table below. Two bugs were found by this re-measure and fixed:
  `TTlsProtocol.Pump` spun to its 64-lap guard on every request (`699f52c`), and
  the pull loop's 16-iteration cap dropped write interest with a body still
  pending (`e898189`, which was `/static` 1 MiB reading **0 req/s** — it now
  reads 1,244 / 2,294 / 4,585 at 1/2/4 workers).
- **`/static` is no longer sendfile.** The file hook serves through a bounded
  buffer (`src/http/Wirthy.HttpFileBody.pas`, `TFileBody`), so the `/static` rows are
  buffered too and the `sendfile` column label in the table below is stale. The
  zero-copy 1 MiB claim ("5.30 GB/s, flat ~5.6 MB RSS") no longer describes the
  code: `/static` 1 MiB is now 1,244 req/s at 5.98 MB peak (1 worker), 4,585 at
  4 workers (4.81 GB/s) — the copy is CPU work, so it now scales with workers.
- **The `--ws` seam entry is historical.** `ProtocolFactory` is no longer the
  opt-in to a second path; there is only one path.


**Last full re-measure: 2026-12-19**, `make bench` at the default scale (5 s per
measurement), all **eight phases PASS**. Machine quiet (load 0.08), release
`-O2 -CX -XX -Xs`. The tables below are **not rewritten** (a snapshot, per the
convention above); this is what the pass read and what changed:

- **The `/cache` rows are new** (added by `e7e85b9`, not in the endpoint table
  below). At 1 worker: `/cache 1 KiB` **79,873** req/s, `/cache 64 KiB`
  **31,407**, `/cache 1 MiB` **2,381** req/s at p95 41.3 ms — the last is the
  `SetBodyView` borrow (`29ede88`), which cut a 1 MiB hit from 651 to 2,392.
  For comparison: `/big` 81,995 / 27,941 / 686 and `/static` 48,842 / 16,237 /
  1,240.
- **`/health` and the other 1-worker rows are within the ~6% spread** of the
  table below: `/health` 85,147, `/probe` 86,023, `/json` 76,618, `/big 1 KiB`
  81,995, `/static 1 KiB` 48,842.
- **TLS cost per request reads −18.3%** (the table's −28.5% is the stale figure
  the 12-17 note already qualified).
- **Worker scaling** (`scale_workers.sh`, wrk): 1 → **82,790**, 2 → 158,782,
  4 → 276,046, **6 → 345,938**, 8 → 329,892, 12 → 178,102 req/s — the 6-worker
  row is the peak again (the 12-17 pass read 312,960 at 6), and per-core falls
  throughout, as before.
- **10,000 connections on one thread**: 10,000 established, 0 failures,
  **31,464 KB** peak RSS, 40,506 req/s (the 12-17 pass read 27,956 KB — read
  both against the run-to-run spread, nothing in this pass touched connection
  memory).
- **TLS at 10,000 connections**: 10,000 established, 0 failures, 273,200 KB.
- **Logging cost**: warn→info **−23.4%** (the table's −22.9%, the same).

What this pass **did** change in the cache path since 12-17: the reply buffer
grows from 256 B instead of allocating the whole 1 MiB cap (`b7d69c1`), the
per-connection arena shrinks back after a big command (`dd939f6`), `SetBodyView`
(`29ede88`), and the `/cache` route itself (`e7e85b9`). None of them changes a
row outside `/cache` beyond the spread above.

**Last full re-measure: 2026-12-23**, `make bench` at **SCALE=1** (5 s per
measurement), **nine phases**, all PASS, at `08e244b` — after the cache-fill gate
(`TCacheFill`), its `/cached-slow` route and the park-await seam. (This note
read "ten phases" until 2026-12-26: `08e244b`'s script had nine invocations —
eight callsites plus the 2/4-worker loop — and `build/bench/full-run.log` shows
nine PASS lines. The **tenth** phase, `cache-fill-bench`, landed 42 minutes
later in `dbae72a`; the **eleventh**, the data frame, is `7ce6e6b`.) The tables
below are **not rewritten** (a snapshot, per the convention above); this is what
the pass read and what changed:

- **Two NEW rows in the endpoint table: `/cached-slow GATE ON` and
  `GATE OFF`** — the gate, measured over HTTP in the full run for the first
  time (see *The cache-fill gate over HTTP* below for the dedicated measurement
  and what the numbers mean). 1 worker: ON 76,548 req/s p95 10.70 ms,
  **producer_runs 87**; OFF 72,506 req/s p95 95.85 ms, **producer_runs 1,550**.
  2 workers: ON 129,043 / OFF 121,952, 86 vs 966 runs. 4 workers: ON 180,610 /
  OFF 129,182, 85 vs 690 runs. ~18× fewer producer runs and ~9× better p95.
- **`/health` 82,761 at 1 worker** (the table below says 82,321 — inside the
  spread), `/probe` 81,824, `/json` 72,406, `/cache` 1 KiB 78,541,
  `/static` 1 KiB 50,475.
- **TLS cost −25.0%** (plain 91,348 → tls-self-signed 68,477).
- **10,000 connections on one thread**: 10,000 established, 0 failures,
  **31,760 KB** peak RSS, 40,235 req/s.
- **TLS at 10,000 connections**: 10,000 established, **0 failures**, 279,624 KB
  peak, p99 handshake 704.8 ms.
- **Worker scaling**: 1 → 82,929, 2 → 158,325, 4 → 268,918, **6 → 335,466**,
  8 → 322,766, 12 → 174,071 req/s — the 6-worker row is the peak again.
- **Logging cost**: warn→info **−21.5%** (the table's −22.9%, the same).
- **What changed since 12-19**: the cache-fill gate (`81b54f2`, `c8df664`), the
  park-await seam (`ce98f6a`), the `/cached-slow` route (`3adccde`), a bridge
  wake fix (`7e72cac` — `Post` now breaks the multiplexer wait, a posted answer
  used to be up to 100 ms late), the SIGCHLD self-pipe (`0829d33`), the
  socket-less outbound sweep (`8a9b97a`) and the supervisor's bus-end close
  (`08e244b`). None of them moves a row outside `/cached-slow` beyond the spread.
- **A tenth phase** (`cache-fill-bench`, `dbae72a`) — the in-process gate probe
  is now part of the suite; both arms, `producer runs / burst` 1.00 vs 64.00.

## How to run it

```sh
make bench              # everything, ~3 minutes
make bench SCALE=0.2   # quick pass: 1 s per measurement
```

`scripts/bench_all.sh` runs twelve phases in a fixed order and prints a summary of
PASS / SKIP-with-reason per phase. **A skipped phase must not read as a passed
one**, so a missing tool is named rather than silently omitted.

| Phase | Script | Question |
| --- | --- | --- |
| 1 | `bench.sh` | request rate, file serving, the `/json` codec, memory |
| 1b | `bench.sh` at 2 and 4 workers | the same table on a cluster |
| 2 | `bench_all.sh` | TLS vs plain, one flag apart |
| 3 | `poc.sh` | 10,000 connections on one thread |
| 4 | `tlsload.py` | TLS at 10,000 connections |
| 5 | `scale_workers.sh` | does throughput scale with worker processes |
| 6 | `logcost.sh` | what a per-request log line costs the request path |
| 7 | `queue-bench` | what the queue costs (its own worker, a temp SQLite file) |
| 8 | `cache-fill-bench` | what the cache-fill gate buys (in-process, no socket) |
| 9 | `transform-bench`, `dataframe-bench` | what the data frame costs (in-process, no socket) |
| 10 | `bench.sh` `BENCH_ONLY=pg`, twice (plain, `BENCH_TLS=1`) | the `/pg` route over HTTP: query → contracts → JSON, cache ON/OFF, TLS — starts and stops the private cluster itself |
| — | `pg-bench`, `my-bench` | what each database driver costs, and whether N connections scale on one thread |
| — | `contract-bench` | what a contract check costs (in-process, no socket) |
| — | `pipeline-bench` | the whole path on PG rows: contract gate, transform, gate, JSON (needs the private cluster) |

Phase 8 is the stampede gate priced in the process: it asserts the **count**
(`producer_runs` per burst, 1.00 with the gate and 64.00 without), so a defect
that stopped the gate coalescing fails the phase on the number rather than on
an exit code.

Individual pieces also run standalone: `make bench` (whole set), `make poc`,
`make queue-bench`, `make cache-fill-bench`, `make bus-bench`, `make log-bench`,
`make buspath-bench`, or the scripts directly. `BENCH_TLS=1` runs the endpoint
table over https; `BENCH_WORKERS=N` runs it on a cluster; `BENCH_BIN` overrides
the binary.

`make cache-fill-bench` is phase 8 standalone — the gate priced in-process (no
socket, no reactor): `producer runs / burst` is **1.00** with the gate and
**64.00** without, with a page-cached 1 MiB arm and a 64 MiB `O_DIRECT` arm. Its
own table is under *The cache-fill gate* below.

`make pg-bench` is not a `make bench` phase (it needs a Postgres cluster, which
the bench phases do not). It starts a private SCRAM cluster under
`build/pgbench` on port 54400, runs an in-process parse arm and a concurrency
sweep, runs `pgbench` beside them as the reference client, and stops the
cluster. `make pg-bench-parse` is the parse arm alone and needs no server.

**The `/pg` OVER-HTTP 2×2 IS a `make bench` phase** (phase 10) — it starts and
stops that same private cluster itself. Below, `make pg-bench` stays the
driver-level bench (parse floor, fan-out, pgbench); the `/pg` rows are the
route under HTTP.

## The headline claims

| Claim | Number | Produced by |
| --- | --- | --- |
| Requests/sec, constant route, 1 worker | **82,321** (1 s run) | `bench.sh` |
| Requests/sec at 2 workers | **151,397** | `BENCH_WORKERS=2 bench.sh` |
| Requests/sec at 4 workers | **198,505** (client-limited — see caveats) | `BENCH_WORKERS=4 bench.sh` |
| 10,000 connections, ONE thread | **10,000 established, 0 failures, 27.95 MB** | `poc.sh` |
| TLS at 10,000 connections | **10,000 established, 0 failures, ~43.7 KB/conn** | `tlsload.py` |
| TLS cost per request | **−28.5%** (wrk) | phase 2 |
| Zero-copy 1 MiB | **5.30 GB/s, flat ~5.6 MB RSS** | `bench.sh` `/static` |
| Protocol seam (`--ws`) | **+3%, within noise** | `throughput-tls-ws` (archived) |
| A per-request log line | **−16.7% to −23.5%** of throughput | `logcost.sh` |
| Supervisor bus read ceiling | **1.4–1.7M events/s, 574 ns/event** | `make bus-bench` |
| Bus, full path | **165,563 events/s, ~6,040 ns round trip** | `make buspath-bench` |
| Queue `Push`, in-process (durable) | **42–53k jobs/s, 19–24 µs each** | `make queue-bench` |
| Queue `PUSH`, over a socket | **8.6–9.3k jobs/s** | `make queue-bench` |
| Queue `POP`+`NACK`, over a socket | **3.5–4.0k jobs/s** | `make queue-bench` |
| Queue `BPOP` wakeup, push → parked consumer | **p50 237–321 µs** | `make queue-bench` |
| Cache-fill gate: producer runs per burst (64 callers) | **1.00 with the gate, 64.00 without** | `make cache-fill-bench` (phase 8) |
| Cache-fill gate over HTTP (`/cached-slow`, 50 ms TTL) | **87 vs 1,550 producer runs; p95 10.7 vs 95.9 ms** (1 worker) | `bench.sh` rows |
| Columnar vs a row map (`TDataFrame`'s layout) | **0.31× the memory, ~13× a column scan, ~40× a random row** | `make transform-bench` (phase 9) |
| A frame's column scan | **808M rows/s** (one int column, 200k × 64; 588M at 1M rows) | `make dataframe-bench` (phase 9) |
| A frame in memory | **28.2 B/cell, 1805.5 B/row** at 64 columns (boxed `colmap`) | `make dataframe-bench` (phase 9) |
| A fused JSON pass vs the value model | **5.48× faster** (40.6 KB document) | `make transcode-bench` |
| A contract check (the runtime schema) | **67 ns scalar, 1.03 µs a 10-field record, 0 B allocated** | `make contract-bench` |
| The whole pipeline on PG rows (gate, transform, gate, JSON) | **2.9 µs/row** (gate-in 1.26 µs, transform 141 ns, gate-out 812 ns, JSON 653 ns) | `make pipeline-bench` |
| `/pg` over HTTP: cache ON vs OFF | **14,881 vs 1,149 req/s** (13×); p50 2.59 vs 43.62 ms; 175,570 B body | `bash scripts/bench.sh` rows |
| Binary size, release | **1.62 MB** (demo app) | `docs/research/binary-size.md` |

## The endpoint table (1 worker, `SCALE=0.2` pass)

| Measurement | REQ/s | BYTES/s | p95 | Fails | Peak KB | Settled KB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `/health` (constant) | 82,321 | 10.5 MB | 0.94 ms | 0 | 5,516 | 5,516 |
| `/probe` (echo) | 79,235 | 10.4 MB | 0.94 ms | 0 | 5,516 | 5,516 |
| `/json` (POST, codec) | 70,447 | 10.9 MB | 1.07 ms | 0 | 5,528 | 5,528 |
| `/big` 1 KiB buffered | 79,523 | 91.6 MB | 0.99 ms | 0 | 5,712 | 5,712 |
| `/big` 64 KiB buffered | 27,537 | 1.80 GB | 2.70 ms | 0 | 9,244 | 5,908 |
| `/big` 1 MiB buffered | 647 | 678 MB | 143.29 ms | 0 | 59,032 | 6,864 |
| `/static` 1 KiB sendfile | 44,433 | 51.8 MB | 1.71 ms | 0 | 5,620 | 5,620 |
| `/static` 64 KiB sendfile | 35,324 | 2.32 GB | 2.59 ms | 0 | 5,580 | 5,580 |
| `/static` 1 MiB sendfile | **5,059** | **5.30 GB/s** | 11.37 ms | 0 | 5,616 | 5,616 |

**`/static` 1 MiB is 7.8× the throughput of `/big` at 1 MiB, with flat memory** —
5.6 MB peak against 59 MB. That is the zero-copy path doing what it is for.

**`/json` is 86% of `/health`** — the cost of decoding a request body into the
value model and re-encoding a reply, priced by the same instrument. The refusal
change did not move it: the row reads 70,447 against 72,069, inside the ~6% spread
of this run, and the change was subtractive.

### By worker count

| Measurement | 1 worker | 2 workers | 4 workers | 4-worker multiple |
| --- | ---: | ---: | ---: | ---: |
| `/health` | 82,321 | 151,397 | 198,505 | 2.41× |
| `/probe` | 79,235 | 156,579 | 195,629 | 2.47× |
| `/json` | 70,447 | 136,081 | 192,876 | 2.74× |
| `/big` 1 KiB | 79,523 | 147,901 | 192,715 | 2.42× |
| `/big` 64 KiB | 27,537 | 49,078 | 62,638 | 2.27× |
| `/big` 1 MiB | 647 | 1,235 | 2,111 | **3.26×** |
| `/static` 1 KiB | 44,433 | 81,339 | 133,843 | 3.01× |
| `/static` 64 KiB | 35,324 | 57,269 | 61,440 | **1.74× — plateaus** |
| `/static` 1 MiB | 5,059 | 4,997 | 4,911 | **0.97× — flat** |

**Two rows do not scale, and that is the result.** Large-file `/static` is
bandwidth-bound, not CPU-bound: 1 MiB pins at ~5.2 GB/s regardless of worker
count. Every CPU-bound row scales — memory copy most of all (`/big` 1 MiB, 3.26×).
Latency improves where throughput scales: `/health` p95 0.94 ms → 0.584 → 0.315.

**Memory per worker falls as workers are added** (5,516 → 5,562 → **4,467** KB):
the supervisor is amortised across the table.

## TLS

| Config | req/s | vs plain |
| --- | ---: | ---: |
| plain | 80,293 | — |
| `--tls-self-signed` | 57,387 | **−28.5%** |

`BENCH_TLS=1` runs the whole endpoint table over https — added because TLS had
previously only ever been measured on `/health`, so the per-endpoint cost was
unknown. `/static` is the row that matters most, because **sendfile cannot work
under TLS** (the kernel moves those bytes without userspace involvement). The
TLS file path reads through a 16 KiB bounce buffer instead, so it is a different
code path with its own costs.

### TLS by worker count

`BENCH_TLS=1` and `BENCH_WORKERS=N` compose, so the table runs on a cluster too.
1 s per measurement, c=50, `wrk -t2`:

| Measurement | 1 worker | 2 workers | 4 workers | 4-worker multiple |
| --- | ---: | ---: | ---: | ---: |
| `/probe` | 61,725 | 121,336 | 136,509 | 2.21× |
| `/json` | 51,458 | 107,810 | 144,709 | **2.81×** |
| `/big` 1 KiB | 47,355 | 92,726 | 140,208 | 2.96× |
| `/big` 64 KiB | 3,191 | 6,116 | 13,422 | **4.21×** |
| `/static` 1 KiB | 26,875 | 59,287 | 88,922 | 3.31× |
| `/static` 64 KiB | 2,727 | 6,524 | 12,583 | **4.61×** |
| `/static` 1 MiB | 190 | 451 | 871 | **4.58×** |
| `/health` p95 | 91.02 ms | 33.49 ms | **18.08 ms** | — |

**TLS scales with workers where plaintext does not.** Under TLS, `/static` 1 MiB
goes 190 → 451 → 871 req/s (**4.58×**), where the plaintext row is flat
(5,181 → 4,968 → 4,915). The reason is in the code: plaintext `/static` uses
sendfile, which is bandwidth-bound and scales with nothing, while TLS cannot use
sendfile and copies through a 16 KiB bounce buffer — that copy is **CPU work, and
CPU is what workers add**. So the TLS path scales while the zero-copy path does
not, which is the opposite of what the absolute numbers suggest.

Note `/health` p95 falls 91 ms → 18 ms — the single-threaded handshake and
encrypt cost is what dominated at one worker.

**A real bug was found by that table**: a file served over TLS was silently
truncated (Content-Length 65536, body 65532). The TLS loop advanced `FileOffset`
by bytes *sent* — so a would-block or partial send lost bytes and the next read
skipped past them. Fixed by seeking to `FileOffset` before each read. Fixed case
verified: 65536 of 65536 bytes.

**TLS at 10,000 connections** (`tlsload.py`, asyncio + OpenSSL, sharing no code
with the server): **10,000 established, 0 failures, ~43.7 KB/conn**, one thread.
Handshake wall time 29.75 s ramped over 10 s, p50 latency 9,920 ms, p95 19,676 ms
— because 10,000 handshakes on one thread at ~300/s is ~30 s. **The ceiling is
handshake CPU, not capacity.** (The previous pass read 29.5 s / 9,838 ms /
~44.8 KB/conn; the difference is run-to-run.)

That distinction is the point of `tls-instant-vs-ramped.md`: an unramped 10k burst
fails at 10 s `HandshakeTimeoutMs`, and **ramping is what makes it succeed** (see
that doc for the rate table). `scripts/sweep_latency.sh` measures the handshake
latency per connection across worker counts, which is the figure that decides
whether a configuration is safe — not the wall clock.

## 10,000 connections on one thread

| Connections | Threads | Established | Peak RSS | Requests | Failures | req/s |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | 1 | 1,000 | 7,696 KB | 20,000 | 0 | 65,377 |
| 5,000 | 1 | 5,000 | 17,020 KB | 20,000 | 0 | 39,590 |
| **10,000** | **1** | **10,000** | **27,952 KB** | 20,000 | **0** | 14,777 |

`Threads: 1` in `/proc/<pid>/status` sampled while all 10,000 sockets were
established. **2.8 KB per connection.** The comparable historical figure was 96 MB
for 10,000 connections; the pooled-buffer work made it ~28 MB.

Multiple workers: 2 workers × 18,000 connections = **114,939 req/s**, 0 failures;
connections distribute near-perfectly, which is what `SO_REUSEPORT` is supposed
to do.

## Worker scaling (`scale_workers.sh`, wrk, plaintext)

| Workers | req/s | Per-core | Client threads T | Fails |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 78,722 | 78,722 | 8 | 0 |
| 2 | 145,331 | 72,666 | 8 | 0 |
| 4 | 253,496 | 63,374 | 8 | 0 |
| **6** | **312,960** | 52,160 | 6 | 0 |
| 8 | 320,397 | 40,050 | 4 | 0 |
| 12 | 178,005 | 14,834 | 2 | 0 |

Scaling holds to **6 workers at 313k req/s** (8 workers read 320k, within noise),
then flattens. Two caveats visible
in the table itself: the **T column falls** as workers rise (8 → 6 → 4 → 2), so
the high-worker rows are partly client-limited; and per-core falls throughout,
which is contention rather than linear scaling.

**The main scaling table is PLAINTEXT.** TLS moves handshake and record framing
into the worker, so it is the case most likely to scale differently. The TLS
scaling numbers are in `benchmark-worker-scaling.md`.

## Logging cost to the request path

| Run | req/s |
| --- | ---: |
| `warn` (per-request line rejected by the level gate) | 80,639 |
| `info` (line emitted) | 67,149 |
| `warn` (repeated) | 81,277 |

**−16.7%, noise floor +0.8%** (an earlier run measured −17.7% / −23.5% with a
+1.2% / −0.9% floor).
A per-request log line costs roughly a sixth to a quarter of throughput.

The component costs are much smaller (`make log-bench`): a rejected call is
**1.5 ns and allocation-free**, an accepted enqueue **~240 ns**, the drain
**~2.4 µs** per record. The gap is explained by where the drain runs: `Emit` only
enqueues, but `TLog.Drain` runs in `CoreOnTurn` **on the same reactor thread**.
Fire-and-forget means the publisher never blocks and no sink runs on the publish
stack; it does not make an emitted record free to the reactor.

## Event bus

| Measurement | Number |
| --- | ---: |
| Supervisor read ceiling (`make bus-bench`, 2–8 pairs) | **1.40–1.73M events/s** |
| Per event, read side | **574 ns** (floor: 675 ns) |
| Full path, publish → route → deliver (`make buspath-bench`) | **165,563 events/s, ~6,040 ns** |
| Framing: 4-byte length prefix (`SOCK_STREAM`) | 574 ns/event |
| Framing: datagrams (`SOCK_SEQPACKET`) | 1,002 ns/event (**1.75× slower**) |

The framing choice is **measured, not aesthetic**: datagrams remove the prefix and
the reassembly state and are 1.75× slower, because a datagram costs an sk_buff
allocation per message. See `bus-framing-measured.md`.

6,040 ns is ~11× the 574 ns read-side floor. A round trip is at least two writes
and two reads; one request/response pair of unix syscalls is ~1.2 µs before any
bus logic runs.

## WebSocket

`wsbench.py` — an independent client (Python sockets, hand-built frames):

| Config | msgs/s | p50 | p99 |
| --- | ---: | ---: | ---: |
| plain ws | **35,712** | 1.35 ms | 1.58 ms |
| wss (TLS) | **21,126** | 1.41 ms | 2.63 ms |

A **floor**, not a ceiling: the server sits at 36% of one core and the client is
the limit. See `websocket-throughput.md`.

## The cache against Redis, Go+Redis and Node+Redis (2026-12-19)

A separate comparison, not part of `make bench`: Redis 8.12.2, Go 1.27.5 and
Node v24.23.0 on the same 12-core machine, loopback, `wrk -t2 -c50 -d3s`, a
1 KiB body. Ours is the `wirthy-server` `/cache?n=1024` route (in-process
`TCacheStore`); the others are a minimal HTTP handler doing one Redis `GET` of
the same 1 KiB value over a persistent pooled connection (hand-written RESP —
no `go-redis`/`redis` npm package, no pipelining).

**Ours is single-threaded per worker; Go defaults to one OS thread per CPU.**

| stack | `/health` | `/cache` 1 KiB | p50 at /cache | PEAK RSS | SETTLED RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| **ours, 1 worker** (1 thread, in-process) | 85.3k | **80.7k** | 623 µs | **17.9 MB** | 15.4 MB |
| **ours, 4 workers** (supervisor + 4) | ~198k | **200.9k** | — | 29.2 MB | 26.7 MB |
| **Go, `GOMAXPROCS=1`** (1 thread) | 61.2k | 34.1k | — | — | — |
| **Go, default (12 threads)** | 160.7k | 77.6k | 547 µs | 30.0 MB | 26.9 MB |
| **Node, default (1 thread)** | 50.5k | 43.8k | 1.07 ms | 103.7 MB | 101.5 MB |
| Redis 8.12.2 on 6399 (server side) | — | — | — | 10.2 MB | 10.2 MB |

So Go+Redis totals **40.2 MB** and Node+Redis **113.9 MB**, against ours at
**17.9 MB** for the whole stack.

**Single-threaded, ours is faster at both routes** — 85.3k vs 61.2k at `/health`
(1.4×) and 80.7k vs 34.1k at `/cache` (**2.4×**). The earlier "Go's HTTP is 1.8×
faster" impression came from Go using all 12 cores against our one.

**The cache access, isolated by the `/health` → `/cache` delta**:
+0.7 µs ours (in-process), **+13.0 µs** Go+Redis (the loopback round trip), ~+3 µs
Node (async overlap — not a true service-time delta).

**Redis is the ceiling once Go touches it.** Go 1 → 12 threads lifts `/health`
2.6× (61.2k → 160.7k) but `/cache` only 2.3× (34.1k → 77.6k), because
`redis-benchmark` itself measures 93.4k ops/s unpipelined at 64 clients — Redis
is saturated. Ours at 4 workers (200.9k) is **2.6× Go+Redis's best**. Our one
worker (80.7k) already matches Go+Redis's best (77.6k).

### The cache as a RESP service, against Redis itself

`redis-benchmark` vs `examples/cache_direct_bench.pas`, 64 clients, loopback:

| | Redis 8.12.2 (1 process) | ours, 1 worker | ours, 8 workers |
| --- | ---: | ---: | ---: |
| unpipelined (−P 1), SET | **93.4k** | 83.8k | **341.8k** |
| unpipelined, GET | 93.5k | — | — |
| pipelined (−P 16), SET | **900k** | 383k | **2.04M** |
| pipelined, GET | 1.17M | — | — |

Per core Redis is ~11% faster unpipelined and **2.3× faster pipelined** (its
hand-rolled parser against our general `TSerializable` codec). The decomposed
decode cost: `DecodeResp3` 670–840 ns (a **fixed per-command cost**, not per
byte — a 4096-byte value decodes in the same time as a 1-byte one), of which
`ReadLine`'s CRLF scan is 11 ns; `TCacheStore.SetValue` 70 ns; `RespEncode +OK`
130 ns. We answer by scaling out (8 workers 2.04M pipelined) rather than by
per-core speed.

**Redis is the wrong service to try to beat**, and the architecture's real
advantage is different: an in-process `TCacheStore.Get` is **64 ns** against
the **28.7 µs** loopback round trip a separate cache service costs (measured
in `poc-10k-connections.md`'s floor test), i.e. the hop is 2.5× the whole
request it serves.

**Caveats for this section:** single runs, ±5%; the Go/Node handlers are minimal
hand-written RESP over pooled persistent connections; ours serves from an
in-process store while Go/Node hit a separate Redis (the deployment difference
being priced); Go used all 12 cores unless `GOMAXPROCS=1` is noted; RSS sampled
every 50 ms (no kernel HWM column collected).

**Reproduce:** `make compare-bench` — `scripts/compare/compare.sh` plus the two
handlers in `scripts/compare/go-redis/` and `scripts/compare/node-redis/`. The
script starts its own Redis on **6399**, seeds the 1 KiB `body:1024` value both
handlers GET, runs all three stacks through `wrk -t2 -c50`, and samples RSS
during each arm. `COMPARE_DUR=5` sets the per-arm duration; a stack whose
runtime is absent is **SKIPPED WITH A REASON**, never reported as a zero.

The handlers were moved here from `build/compare/` (where they were created on
2026-12-19 and left untracked until 2026-12-28 — a `make clean` would have
deleted the only cross-runtime comparable in the project). The Go one is run
twice: `GOMAXPROCS=1` and the default (one OS thread per CPU — the arm that
misled once into reading Go as 1.8× faster), so 12 threads are not compared
against our 1.

**Re-run 2026-12-28** (2 s arms, same machine, same shape): ours 1 worker
91,956 `/health` / 76,850 `/cache`; ours 4 workers 207,390 / 205,980; Go
`GOMAXPROCS=1` 66,566 / 32,938; Go default 154,683 / 77,031; Node 49,567 /
43,457. The same ordering as the 2026-12-19 table. The script's `SETTLED_KB`
column measures only the server it names, so the doc's Go+Redis / Node+Redis
totals add the Redis process's 10.2 MB by hand.

## The queue (`make queue-bench`, 2026-12-22)

`examples/queue_bench.pas` — loopback, ONE worker, one blocking socket client,
a TEMP SQLite file (`-O2`, `make queue-bench`, 3 s per measurement). **The
in-process arm runs until the `MaxPending` bound (100,000) and stops**, so it
prices 100,000 real `Push`es, not refusals.

**Re-measured after `60ef75f`** (the synchronous path + `synchronous=NORMAL` +
the statement cache; see *Synchronous ops* below). Four columns:

| Measurement | first run | after the two O(n) fixes | after the reaper indexes | **synchronous ops** |
| --- | ---: | ---: | ---: | ---: |
| store `Push` **in-process** (no socket, no reactor) | 3.1k/s · 322 µs | 53k/s · 19 µs | 42–53k/s · 19–24 µs | **49k/s · 20 µs** |
| `PUSH` unpipelined over a socket | 1.3–1.6k/s | 1.7–2.0k/s | 8.6–9.3k/s | **15.1k/s** |
| `PUSH` pipelined, 64 per batch | 565–745/s | 919–1,064/s | 9.2–11.0k/s | **40.8k/s** |
| `POP`+`NACK` unpipelined (a job processed) | 320–440/s | 343–495/s | 3.5–4.0k/s | **6.9k/s** |
| `BPOP` wakeup (push → parked consumer) | p50 3.4 ms | p50 1.4–2.3 ms | p50 237–321 µs | **p50 134 µs, p99 318 µs** |

### Synchronous ops — and why the bench had to change

Every store operation ran on the work pool and parked the connection; that was
the ~5× between in-process and socket. Removing it needed one measurement
first: at `synchronous=FULL` a **commit** measured **2,446 µs** on this
btrfs+LUKS disk against **141 µs** at `NORMAL` (on tmpfs both are ~9–30 µs —
which is why no earlier number ever showed it). `synchronous=NORMAL` is now the
queue's setting: with WAL it is safe from corruption and survives a process
crash, but a **power loss can roll back the most recent commits**. That is the
trade the synchronous path makes, and it is stated in `Wirthy.QueueStore`.

With that, `PUSH`/`POP`/`ACK`/`NACK`/`QLEN` run inline on the reactor thread,
`BPOP` **short-circuits** (one inline pop, park only when empty), and a
synchronous push wakes a waiter from `WakeWaiterFor`. Also added: a
**prepared-statement cache** (`prepare+finalize` measured 1.55 µs each, ~3 µs
of a 16 µs `Pop`).

**A bench bug, not a queue bug, the re-measure caught:** the pipelined arm
pushed past the **global** `MaxPending` (100,000), so the BPOP arm's push was
refused `qrFull` and the parked consumer waited out its timeout — the bench
hung. The bench now raises `MaxPending`. The BPOP path was verified correct
with a two-connection probe (park → push `:2` → woken with the job).

**The real disk, end to end (`queue-bench 2 127.0.0.1 build`).** `queue-bench`
takes a database directory as its third argument; every socket figure above is
**tmpfs** (`/tmp`), where no fsync is ever paid. On the real disk
(**btrfs + LUKS**, `synchronous=NORMAL`), one run, 2 s:

| arm | tmpfs | **real disk** |
| --- | ---: | ---: |
| in-process `Push` | 49k/s · 20 µs | **7.0k/s · 143 µs** |
| `PUSH` unpipelined | 15.1k/s | **5.0k/s** |
| `PUSH` pipelined ×64 | 40.8k/s | **6.6k/s** |
| `POP`+`NACK` | 6.9k/s | **2.9k/s** |
| `BPOP` wakeup p50 | 134 µs | **354 µs** (p99 18.7 ms) |

**~6–7× slower, and that is the number an operator on a disk should expect.**
A synchronous op is ~120–140 µs there, still affordable on the reactor thread —
a blocking call would have been 2,446 µs at `FULL` — so the synchronous path
holds on a real disk, it just runs at a few thousand ops/s rather than tens of
thousands. Note the pipelined arm gains only 1.3× on disk (5.0k → 6.6k) against
2.7× on tmpfs: on a disk the commit, not the hand-off, is the cost.

**The floor is the in-process figure, 19–24 µs — and raw SQLite on this machine
inserts at 11 µs.** So the store is within ~2× of the engine and the rest is
the reactor, the park seam and the socket. `/tmp` is **tmpfs**: no real fsync
was paid, so on a disk with `synchronous=FULL` every one of these numbers is
lower — the shape of the table is what is comparable, not the absolute rate.
The 100,000-job in-process arm took ~2 s for 100,000 durable inserts.

**Pipelining now helps — 2.7× — and it did not before, for a reason that is
worth keeping.** With the park on every op, a batch could not be in flight at
once: the driver consumed one command, returned `paPark`, and the rest waited
in the input buffer, so 64-in-flight read 9.2–11.0k against 8.6–9.3k for one
at a time — almost nothing. Now that an op is answered inline, the drain loop
serves a whole batch per turn: **40.8k/s pipelined against 15.1k/s unpipelined.**
The earlier reading — "pipelining hurts a queue" — was the reaper's full
scans, and then the park; neither is true any more.

### What the reaper was doing

`Reap` runs **once per turn** and its three conditional UPDATEs had no usable
index — `EXPLAIN QUERY PLAN` said `SCAN jobs` on all three. So with a backlog
of N, every turn walked the table three times **holding the writer lock**: the
scans blocked the producer and the consumer as well.

An A/B with `ReapEveryTurn := False` measured the whole of it:

| arm | reaper on | reaper off |
| --- | ---: | ---: |
| `PUSH` unpipelined | 1.8k/s | **11.1k/s** |
| `PUSH` pipelined ×64 | 954/s | **18.2k/s** |
| `POP`+`NACK` | 334–495/s | **5.2k/s** |
| `BPOP` wakeup p50 | 1.5–3.0 ms | **201 µs** |

Two indexes (schema v3: `jobs(state, leased_until)` and `jobs(state, due_at)`)
turn all three `SCAN`s into `SEARCH … USING INDEX` — verified against a real v3
database — and the table above shows what that recovered. The reaper still
runs every turn; it is just cheap now.

**Enqueue and dequeue are not symmetrical, and two of the reasons are
structural.** Store-level, in-process, no socket and no reaper:

| store operation | µs each |
| --- | ---: |
| `Push` — one INSERT | 19.5 |
| `Pop` — SELECT + UPDATE to leased | 23.7 |
| `Nack` — SELECT attempts + UPDATE | 17.5 |
| `Ack` — DELETE | 4.8 |

A *processed* job is two operations in an at-least-once queue (lease it, then
ack it) where a push is one — so `POP`+`NACK` at ~3.8k/s against `PUSH` at ~9k/s
is the two-writes-per-job shape, not a bug. That also means the Redis row above
is **not** like-for-like: `RPOP` removes on read with no ack at all, so it
prices a one-operation dequeue against our two.

### What the first run actually measured — two bugs in our own code

The first table said 322 µs per `Push` and attributed it to "SQLite on a disk
with `synchronous=FULL`". **That was wrong**, and finding out why is the most
useful thing this benchmark did:

1. **`Push` counted its own backlog before every insert.** `SELECT COUNT(*) …
   WHERE state IN (…)` cannot seek the `(queue, state, due_at)` index (no
   `queue` prefix), so it walked the whole index — **3 µs at 0 rows, 592 µs at
   10,000**. The queue got slower the fuller it got, which is backwards. The
   bound is policy, so the count is now a field maintained by every transition.
2. **`Pop` sorted every ready job.** `due_at <= ?` is a **range** predicate, so
   the index was not ordered by `id` and SQLite built a temp b-tree for
   `ORDER BY id LIMIT 1` — **7,142 µs at 100,000 ready jobs**. The filter was
   redundant (a *ready* job always has `due_at = 0`), and a v2 index on
   `(queue, state, id)` makes it a seek: **5 µs**.

Neither was visible to the test suite (both preserve behaviour); the benchmark
is what exposed them. The explicit `BEGIN IMMEDIATE … COMMIT` in `Push` was
**not** the cost and is gone anyway — a lone statement is atomic (13 µs vs
11 µs measured).

**Pipelining does not help a queue, and here it hurts.** Every store operation
parks the connection, so a 64-command batch cannot be in flight at once: the
driver consumes one command, returns `paPark`, and the rest of the batch sits
in the input buffer until that outcome is drained and resumed. The cost is one
park round trip per command either way — and the batch adds buffering and a
per-turn loop on top, which is the ~2× difference. *The pipelining a cache gets
for free is not available to a queue*, because a queue's every command is a
wait. (A deeper batch would amortise the park only if the driver could park N
commands at once, which it cannot: one park is one outcome.)

**The `BPOP` wakeup is the waiter registry's own cost** — p50 237–321 µs, p99
344–503 µs from a `PUSH` landing to a parked consumer being answered. It is a
chain of four offloaded operations (the push's write, its drain, the woken
pop's lease, its drain), each on the pool, so the sub-millisecond figure is the
serialization of two SQLite operations plus two pool wakeups. A parked pop
holds **no** thread, so this is the whole price of the blocking pop — and it is
the number to compare against a polling design, not against a futex.

**Where this sits in the published ranges** (order-of-magnitude guides only):
SQLite-backed embedded queues are reported at **~1,000–8,500 jobs/s** for mixed
produce/consume and **~1,100–14,700** for a drain. Our `PUSH` at 8.6–9.3k is
**at the top of the mixed band** and our `POP`+`NACK` at 3.5–4.0k is inside it
— remembering that pop+nack is two SQLite writes per job against a push's one.
Streaming brokers (Kafka ~1.2M msg/s, Redis Streams ~650k, RabbitMQ ~450k) are
two orders of magnitude away and are not our class: they pay nothing per
message for a durability guarantee.

### The Redis comparable (2026-12-23, same machine)

Redis 8.12.2, same box, same `/tmp` (tmpfs), one client, a **7-byte payload**
(matched to the queue bench's `'payload'`), `redis-benchmark -n 20000 -c 1 -d 7`:

| | Redis 8.12.2 | ours (after the reaper indexes) |
| --- | ---: | ---: |
| enqueue, durable | **LPUSH 20,060/s** | **PUSH 8.6–9.3k/s** over a socket |
| the same, in-process (no socket) | — | **Push 42–53k/s** |
| dequeue / a job processed | RPOP **20,986/s** | POP+NACK 3.5–4.0k/s |
| Streams | XADD **20,000/s** | — (no streams surface) |
| p50 per command | 0.047 ms | — |

**Durability was matched, and it makes no difference at this size.** Redis ran
with `--appendonly yes --appendfsync always` — durable before ack, the same
guarantee ours gives. At the default payload it measured **25,773 LPUSH /
26,596 RPOP**; the same server with persistence off measured **25,813 / 24,987**.
Identical within noise: on tmpfs neither is paying a real fsync. (Not
investigated further: whether Redis batches `appendfsync always` with more
clients than one. One client is the matched arm either way.)

**The gap is now ~2× on enqueue, and it is the park seam.** Our in-process
`Push` (42–53k/s) is *faster* than Redis's own LPUSH (20k/s) — SQLite is not
the problem. What separates 53k in-process from 9k over a socket is that every
store operation is a pool job plus a drain plus a resume: two thread hand-offs
before the reply is serialised, where Redis answers LPUSH on the connection
that sent it.

That is the price of the decision taken for the cache's disk mode
(`docs/research/blocking-io.md`): **the reactor never blocks on SQLite.** It is
a deliberate trade — a blocking queue would answer at in-process speed and hold
the loop for the duration of every statement.

**The dequeue row is not like-for-like, and must not be read as if it were.**
`RPOP` removes on read with no ack at all; our `POP`+`NACK` leases and then
gives the job back, which is **two SQLite writes per job** (measured in-process
at 23.7 µs + 17.5 µs against a 19.5 µs push). Redis's equivalent of at-least-once
is Streams with a consumer group — `XREADGROUP` plus `XACK`, also two
operations — and that is the row we do not have.

**What this is not:** a broker comparison. Redis Streams with consumer groups
(ack, pending-entry lists, `XREADGROUP BLOCK`) is the wider like-for-like we do
not have — our `XADD` row is the enqueue alone, not a consumer group. Kafka,
Pulsar and RabbitMQ are three orders of magnitude away and are not our class.

The `make bench` phases (HTTP) do not cover the queue — this target is
separate, like `bus-bench` and `log-bench`.

## The cache-fill gate (`make cache-fill-bench`, 2026-12-23)

`examples/cache_fill_bench.pas` — **in-process: no socket, no reactor, no HTTP.**
The floor the gate is measured against, like the queue's in-process store arm.
N callers miss one key at once; the gate makes one of them the leader and the
other N-1 waiters.

**The headline is a COUNT, not a ratio.** A stampede gate does not make the
producer faster — it makes it run **fewer times**. `producer runs / burst` is
1.00 with the gate and 64.00 without, and that integer has no noise in it.

**The producer is `DeriveFromFile`, not a Sleep**: open the file, read it in
256 KiB chunks, scan every byte counting lines and printable characters. Real
I/O (with `O_DIRECT` defeating the page cache, and a `direct_io=yes` note that
makes a silent cache hit impossible) and real CPU. It is the same function the
`/file` route offloads, so a number here is comparable with `blocking-io.md`.

64 callers, 20 bursts (page-cached) / 10 bursts (O_DIRECT):

| | gate ON | gate OFF |
| --- | ---: | ---: |
| **producer runs / burst** | **1.00** | **64.00** |
| 1 MiB, page-cached (~1.3 ms a run) — p50 burst | **1.46 ms** | 52.08 ms |
| 64 MiB, `O_DIRECT` (~52 ms a run) — p50 burst | **52.14 ms** | 3,335 ms |
| 64 MiB, `O_DIRECT` — mean burst | **52.39 ms** | 3,333 ms |
| waiter wakes per burst | 63 | 0 (no gate) |

The 64 MiB row is the stampede stated plainly: **64 callers × one real 52 ms
disk read = 3.3 seconds of work, and the gate serves all of them in 52 ms.**
That is 64× less work and ~63.6× less wall time — the ratio is bounded by the
count, which is the point.

**The gate's own cost, measured directly** (a third arm: N `BeginFill`s and one
`Complete` on a gate whose wake does nothing): **0.28–0.29 µs per waiter**. So
a burst of 64 costs the producer once (52.1 ms) **+ 0.02 ms of gate**.

That arm exists because the first attempt tried to *derive* the overhead by
subtracting one producer sample from a burst mean — and got **−1.80 µs**, a
negative number, because a single 0.97 ms sample is not the mean of a 0.86 ms
burst. A derived number that can be negative is not a measurement; measure the
thing directly.

**What this is not.** It is not a database: a warm SQLite point query on this
box measured **0.007 ms** (and a 2000-row aggregate 0.139 ms), which is too
cheap to show a stampede — a database producer would need a deliberately heavy
query, and then the framing would be about the query, not the cache.

## The cache-fill gate over HTTP (`/cached-slow`, 2026-12-23)

The same claim, through a real socket — the consumer half. `scripts/bench.sh`
rows `"/cached-slow GATE ON"` / `"/cached-slow GATE OFF"`, 8 MiB file, TTL
**50 ms**, `wrk -t2 -c50 -d5s`, one worker. The two arms are the same route and
the same producer, one flag apart (`--no-fill-gate`).

**WHY A TTL.** With no deadline the first request fills the key and every later
one is an ordinary hit — a `wrk` run would price the hit path and call it a
miss. The short TTL makes the key **re-expire under load**, which is the
realistic stampede (a hot key aging out) and the only way an HTTP row can
measure the gate at all.

| 5 s, c=50, TTL 50 ms | REQ/s | p50 | p99 | **producer_runs** |
| --- | ---: | ---: | ---: | ---: |
| **GATE ON** | 76,964 | 505 µs | 13.8 ms | **84** |
| **GATE OFF** (`--no-fill-gate`) | 75,422 | 540 µs | 111.3 ms | **1,375** |

**The gate ran the producer ~16× fewer times for the same throughput** — and the
tail tells the same story: p99 **13.8 ms vs 111.3 ms**, because the gate arm
parks its callers on ONE producer while the ungated arm serves each with its
own 8 MiB read.

**Read the req/s together, not alone.** The two arms are nearly equal here
because the machine is not saturated by either; the difference the gate makes is
in WORK DONE (16×) and in tail latency (8×), not in throughput. A gate is not a
speedup — it removes duplicate work.

**A BUG THIS ROW FOUND, which no test did.** A cold request measured
**0.100491 s** while the producer takes ~1 ms, and a second cold key measured
the same — the number was suspicious because it is EXACTLY the multiplexer's
100 ms wait timeout. `TAsyncBridge.Post` queued work and never woke the loop,
so every posted answer was seen only on the next turn (fixed in `7e72cac` by an
eventfd, the mechanism `TWorkPool` already used). After the fix: **cold 10.25
ms, hit 0.14 ms**. The in-process probe could not have found this — it has no
reactor to wake.

**What is still not measured:** a *cold* disk producer (this file is
page-cached; `--direct` exists but the bench rows do not pass it), and any
worker count above one — the gate is per process, so `--workers 4` can fill one
key up to four times while `/stats` reports one worker's counters.

## The Postgres driver (`make pg-bench`, 2026-12-24)

`examples/pg_bench.pas` — two arms, because they answer two questions.
**Measured on Postgres 19.0 (SCRAM-SHA-256 auth) on localhost, private cluster
under `build/pgbench`, port 54400, `max_connections=200`.**

### Arm 1 — the parse floor (in process, no server)

`PgParseDataRow` on a recorded 16-column int4 `DataRow`, 20,000 iterations,
arena reset each time:

| | us/row | rows/s |
| --- | ---: | ---: |
| 16 columns, int4 | **2.0–2.7** | 370,000–490,000 |

That is what OUR side costs per row: framing, decoding each column by type OID,
building a `TSerializable` map in the arena. A 1000-row result set is ~2 ms of
client CPU — small next to the round trip, so the client is not the thing to
optimise first.

### Arm 2 — the reactor claim: N connections on ONE thread

The feature's headline is *"thousands of queries in flight on one thread, no
thread per connection, which a blocking client library hides"*. So the
measurement is a sweep: if the number is flat in N, the single thread is the cap
and the claim is false.

| connections | queries/s | failed |
| ---: | ---: | ---: |
| 1 | 18,239–22,377 (5 runs, ~19.4k median) | 0 |
| 2 | 46,131 | 0 |
| 4 | 77,572 | 0 |
| 8 | 78,211 | 0 |
| 32 | 77,378 | 0 |
| 64 | 76,734 | 0 |
| 128 | 74,385 | 0 |

**What this says.** Concurrency does pay — ~19k on one connection to ~78k at
four — and then it **plateaus**. That is the honest reading: at four
connections one thread already saturates, so 64 and 128 connections buy
nothing. The claim is true in the sense that matters (one thread drives 64
in-flight connections with no thread per connection) and false in the sense it
might be read (more connections do not mean more throughput).

**Where the ceiling is, measured not guessed:** the client process was at
**~70% CPU** at both 8 and 64 connections (`/usr/bin/time`), so our thread is
NOT the cap. The plateau is the server: Postgres is process-per-connection, so
64 connections is 64 backend processes on a 12-core machine, and the server is
what runs out.

### The reference client

`pgbench`, same query, `-M extended` (the protocol mode we speak), `-c 8`:

| | tps | latency |
| --- | ---: | ---: |
| pgbench (extended, c=8) | 95,290–96,388 | 0.083 ms |
| wirthy `pg_bench fanout` (8) | 78,211 | — |
| pgbench (extended, c=1) | 23,050 | 0.043 ms |
| wirthy `pg_bench fanout` (1) | 18,239–22,377 | — |

**At one connection we are ~15% behind pgbench (19.4k vs 23.0k); at eight we
are ~81% of it.**

**Caveat, and it is not small:** the two arms do not do the same work. pgbench
reads the answer and discards it; our arm decodes every row into a
`TSerializable` map (2.0–2.7 µs/row measured above). So the 19% is not a fair
"overhead" figure — it is the price of materialising rows, which pgbench does
not pay and an application does. A like-for-like would need a pgbench arm that
built a map, or a wirthy arm that discarded the row. **Not done — stated rather
than papered over.**

**What this is not:** a comparison against `libpq`. There is no packaged client
in this tree to compare with. `pgbench` is the reference because it is the
Postgres project's own and is the equivalent of using `ab` for the HTTP numbers.

**Reproduce:** `make pg-bench` (starts and stops the cluster itself),
`make pg-bench-parse` for the parse arm alone.

## The MySQL driver (`make my-bench`, 2026-12-24)

`examples/my_bench.pas` — the CLASSIC protocol (3306), MySQL 9.7.4 on
localhost, root with an empty password. Two arms, the same two the Postgres
bench asks.

### Arm 1 — the parse floor (in process, no server)

`TMyQueryResult` fed a recorded 16-column result set (100 rows per set, column
definitions parsed once per set so the per-row number is comparable with the
Postgres arm):

| | us/row | rows/s |
| --- | ---: | ---: |
| 16 columns, LONG | **2.17** | 460,000 |

Same order as the Postgres parse floor (2.0–2.7 µs/row) — expected, because
both do the same work: length/count reads, per-type decode, an arena map build.

### Arm 2 — sequential throughput, the **blocking** client

| | queries/s |
| --- | ---: |
| `my_bench seq` (1 conn, blocking) | **17,606–22,436** |
| mysqlslap (same query, 1 client) | **20,345** (20,000 in 0.983 s) |

**At parity with the reference client** (86–110% across runs — the spread is the
measurement, not a difference).

### Arm 3 — N connections on ONE thread (the reactor claim)

`Wirthy.MyConnProtocol` now exists (an `IConnectionProtocol` over `MyConn`), so
the same sweep as Postgres runs:

| connections | queries/s | | connections | queries/s |
| ---: | ---: | --- | ---: | ---: |
| 1 | 24,533 | | 32 | 93,792 |
| 2 | 54,177 | | 64 | 91,490 |
| 4 | 90,769 | | | |
| 8 | 94,830 | | (0 failed at every N) |

**Same shape as Postgres, ~18% higher:** it rises to ~90k by four connections
and then plateaus. **MySQL is faster than Postgres here** (92k vs 78k at 8
connections) — expected, since the protocol is simpler (one packet per message,
no framing rewrite) and the server was not the bottleneck in either.

The reactor claim is now demonstrated for **both** databases: 64 connections in
flight, one thread, zero failed.

**Reproduce:** `make my-bench` (needs MySQL on 127.0.0.1:3306, root, no
password), `make my-bench-parse` (no server).

## The data frame (`make transform-bench`, `make dataframe-bench`, 2026-12-26)

Two in-process benches, no socket and no reactor: one settles the LAYOUT, the
other prices the SHIPPED type. They are **phase 9** of the suite since
`7ce6e6b` — before that they had make targets and no phase, which is why the
`RowAt` regression below sat unnoticed.

### Arm 1 — does columnar storage pay? (`make transform-bench`)

`examples/transform_bench.pas`, 5 columns × 200,000 rows, the same values in
three layouts: a row map (what the database drivers build), column-major with
boxed cells, column-major with typed arrays.

| layout | bytes/row | build ns | sum ns | filter ns | random row ns |
| --- | --- | --- | --- | --- | --- |
| `rowmap` — `array of vkMap` | 472.0 | 615.0 | 45.9 | 32.9 | 242.6 |
| `colmap` — column-major, boxed | 144.0 | 112.6 | 3.8 | 1.2 | 6.0 |
| `coltyped` — column-major, typed | 64.6 | 28.6 | 3.7 | 1.4 | 3.5 |

**`colmap` is 0.31× the memory, ~13× a column scan, ~40× a random row, ~5× the
build**; `coltyped` is 0.14×. **v1 ships `colmap`** (no new value types, `vkNull`
is a valid cell); `coltyped` is the measured follow-up behind the same API.
Decision table: `docs/features/Data_Frame/DataFrame_v1.SPEC.md`.

### Arm 2 — what the shipped `TDataFrame` costs at scale (`make dataframe-bench`)

`examples/dataframe_bench.pas` drives the **real class**, not a model, on 64
columns × 200,000 rows = 12.8M cells. Best of 5 (the bench re-runs each arm —
a single pass is milliseconds and noise-dominated).

```
BUILD     260,401 rows/s      16,665,660 cells/s
        memory 1805.5 B/row    28.2 B/cell   RSS +352,632 KiB

SCAN      808,430,311 rows/s   (F.Sum on an int64 column)
MEAN      274,480,580 rows/s   (F.Mean on a double column)
ROW           923,153 rows/s   (16 int columns of a random row)
CLONE         278,546 rows/s   (F.Clone — the only deep copy)
FILTER      4,539,958 rows/s   in place
SELECT      7,650,929 rows/s   in place
DERIVE      9,127,344 rows/s   in place
```

At **1M rows × 64** (64M cells): BUILD 313,510 rows/s, 1796.1 B/row, SCAN
588,141,192, MEAN 264,164,501, ROW 888,772, CLONE 310,025, FILTER 4,039,517,
SELECT 7,517,421, DERIVE 8,978,354. Memory is flat in row count (~1800 B/row at
both sizes) — the arena is allocated per frame, not per batch.

**One row.** 28.2 B a cell is the honest boxed cost (24-byte `TSerializable` plus
arena slack). A **column scan is 0.8 billion rows/s** — cells are contiguous and
the kind check is the only branch. A **random row costs ~1 µs** for 16 columns
(one subscript per field) — the "row is a view" cost. The in-place transforms run
at 4–9M rows/s against `CLONE`'s 279k: **16–33× cheaper**, because `Filter`
moves the 24-byte cell records and `Select`/`Derive` move column arrays by
pointer, where the pre-mutable transforms deep-copied every cell.

**The `RowAt` finding (2026-12-26, `5dfe9a3`).** These numbers read **2.4× lower
for SCAN** until that commit: SCAN was 333,835,199 rows/s, and the 200k arm
recorded here was 723,157,305 at `9789a8d`. The cause was decision 19's view
indirection — every cell read routes through `RowAt(I)`, and `RowAt` was **not
`inline`**, so a column scan paid a method call per row. 9789a8d's measurement
predates `689a8ce`, which introduced `RowAt`, so the regression was invisible to
the record. Adding `inline` to `RowAt`'s declaration restored it:
**333,835,199 → 808,430,311** rows/s at 200k × 64 and **321,183,910 → 588,141,192**
at 1M × 64 (DERIVE also rose, 8.22M → 9.13M).

**Why this is not a pass/fail gate:** rows/s moves by tens of percent with the
machine. The phase fails on a **missing or crashing** bench binary, and its table
is the record — asserting a rate would fail a slow box rather than a regression.

**Reproduce:** `make transform-bench`, `make dataframe-bench` (rows/cols/reps
overridable), or `scripts/bench_all.sh 0.2` (phase 9, reps=1).

## A fused pass vs the value model (`make transcode-bench`)

`examples/transcode_bench.pas`: one JSON document, three arms — decode+encode
through `TSerializable`, a fused text-to-text span copier (no arena, no graph),
and the `memcpy` floor. On a 40,587-byte mixed document, 20,000 iterations:

| arm | per pass | output |
| --- | ---: | --- |
| decode + encode (the value model) | **735.7 µs** | 39,787 B |
| fused span copier | **134.3 µs** | 40,587 B (compact) |
| `memcpy` floor | 0.71 µs | — |

**Fused is 5.48× faster** (the research baseline read 5.40×; re-runs 5.43–5.48×,
stable). It is **190× the memcpy floor**, so 133.6 µs of real work remains — the
candidate is for a payload only passing through, not a replacement for the model.
Full analysis: `docs/research/transcoding.md`.

## Contracts — the runtime schema (`make contract-bench`, 2026-12-28)

`examples/contract_bench.pas`: what a `TContract` check costs. A contract is
**data** — a kind tag plus an arena-owned node, walked to check a value — so the
number that matters is ns per check for the shapes a caller actually checks.
Release, 200,000 iterations, best of 5.

**The second pass (after the two fixes)** — the first pass exposed them:

| arm | first | after | what it checks |
| --- | ---: | ---: | --- |
| SCALAR | 70 | **67** | `Check(Int64, 42)` — the floor |
| COERCE | 130 | **124** | `Coerce(Int64, "42")` |
| PATTERN | 297 | **266** | `Pattern(Text, '[a-z]+@[a-z]+')` |
| UNION | 538 | **564** | 4 branches, the last matching |
| GATE | 1,887 | **1,671** | `CheckRow` on a 10-column row |
| RECORD | 2,638 | **1,035** | a 10-field `int64` record (**−2.6×**) |
| DEPTH | 3,448 | **1,214** | record > record > 10 fields (**−2.8×**) |
| FAIL | 2,839 | **1,282** | a 10-field record, one field wrong (**−2.2×**) |
| TEXTFORM | 10,308 | **10,098** | contract → `vkMap` → contract |
| ARRAY | 21,977 | **6,210** | array of 100 int64 (**−3.5×**) |
| ALLOCS | 0 B | **0 B** | across 200k passing checks |

**The two fixes that made the difference:**

1. **One pass over a record.** The record arm called `MapField` per *field*,
   walking the whole `vkMap` each time — a 10-field record did ~100 key
   comparisons (O(fields × pairs)). Now one walk of the map with a field-name
   scan and a `QWord` bitset for the seen fields (a dynamic array past 64).
   **RECORD 2.6 µs → 1.03 µs**; the SPEC's "under 1 µs for a depth-3 record"
   target is met (DEPTH 1.21 µs).
2. **A lazy path.** Every nested check built `'[' + IntToStr(i) + ']'` even when
   it PASSED. Now a step is pushed onto the registry's stack and the path text
   is formatted only inside `Fail`. **ARRAY 220 ns/item → 62 ns.**

*A third thing measured while fixing:* the first version of the seen-array was
a dynamic `SetLength` per check and cost **224 bytes a check**; the bitset
took the allocation back to 0 B. The bench now warms the step stack before its
allocation arm (its first push allocates once).

**A caveat on the ALLOCS row:** `GetHeapStatus.TotalAllocated` is **net heap
growth** (a probe of 1,000,000 string concats reported 64 bytes), so "0 bytes"
is evidence that nothing *stayed* allocated, not that nothing was allocated.
The honest measure would be `-gh` (heaptrc) per call.

## The pipeline, end to end (`make pipeline-bench`, 2026-12-28)

`examples/pipeline_bench.pas` prices the pieces TOGETHER on rows that came from
a real Postgres: a query → contract gate → the frame's in-place transform →
a second contract gate → JSON. 50,000 rows of (id int8, name text, amount
float8, active bool) via `generate_series`, release, best of 5, ns per row:

| stage | ns/row | what |
| --- | ---: | --- |
| FETCH | 1,933 | the query itself (cold, for context) |
| GATE-IN | 1,256 | `CheckRow` every row's vkMap against a `TFrameContract` |
| TRANSFORM | 141 | `Filter(id even)` + `Derive(label)`, in place, on a clone |
| GATE-OUT | 812 | `CheckRow` the TRANSFORMED rows against a second contract |
| JSON | 653 | `ToSerializable` + `JsonEncode` (1,830,598 bytes out) |
| **TOTAL** | **2,862** | the four in-process stages |

**Reading it.** Validating a row against a contract costs about what decoding
it from the wire does (1.26 µs a row against the 2.17 µs parse floor): **the
gate is not free — it roughly doubles the per-row cost** — but it is the same
order as the work the driver already does. The transform is 141 ns/row (the
frame's mutable design), and the whole four-stage path is 2.9 µs/row.

## `/pg` over HTTP — the 2×2: TLS × cache (`scripts/bench.sh`, 2026-12-28)

The demo server's `/pg` route runs the same path inside a request: a real
query → contract gates → the frame transform → JSON, off the reactor on the
work pool, and answered from `TCacheStore` when warm.

**Two flags, and they are NOT the same thing** — this is the thing that made an
earlier pass of these numbers wrong:

| flag | what it does | |
| --- | --- | --- |
| `--no-fill-gate` | turns the **stampede gate** off — a HIT IS STILL A HIT | the `/cached-slow` contrast arm |
| `--no-cache` | the route never reads the store — **every request runs the producer** | the true **without-cache** arm |

An earlier table here read `15,677 vs 12,821` on `--no-fill-gate`, with
`fill_hits=50,947` in the "OFF" arm: that was gate-on vs gate-off-with-a-warm-cache,
not cache vs no cache. Corrected below.

`wrk -t2 -c50 -d4s`, 5000 rows, TTL 200 ms, one arm at a time.
**Payload 175,570 B per response** (5000 rows → 2500 after the id-even filter,
as JSON):

| arm | req/s | p50 | p99 | cache hits |
| --- | ---: | ---: | ---: | ---: |
| plain **CACHE ON** | **14,881** | 2.59 ms | 54.2 ms | 57,953 |
| plain **CACHE OFF** (`--no-cache`) | **1,149** | 43.62 ms | 72.0 ms | 0 |
| TLS **CACHE ON** | **1,079** | — | 136.1 ms (p95) | 2,713 |
| TLS **CACHE OFF** (`--no-cache`) | **600** | — | 154.1 ms (p95) | 0 |

**The TLS arm, measured after the `paPark` fix** (`BENCH_TLS=1`, same script,
same 3 s / c=50, re-run 2026-12-28 at 09:0x UTC): the TLS cache-ON arm now
serves the route instead of hanging — 1,079 req/s, 189.7 MB/s, p95 136 ms,
2,713 fill_hits and 14 producer_runs (one producer per TTL expiry, the gate
working over TLS too). TLS cache-OFF: 600 req/s, 0 fill_hits, 1,853 misses,
39 producer_runs. So over TLS the cache is worth **1.8× throughput** (not the
13× plaintext shows) — the mbedTLS record cost is the dominant term once the
body is 175 KB. Peak RSS on the TLS `/pg` arms is 62 MB against 32 MB plain.

**13× on throughput and 17× on p50** (plaintext) — the cache is the difference
between a 175 KB JSON body per request and a query + two contract gates + a
transform + a JSON encode per request.

### A defect found here, since FIXED: `/pg` over TLS hung

`/health` over TLS returned 200, but `GET /pg` over TLS **timed out at 10 s and
returned 0 bytes**. Fixed in `e64cecb` (`src/net/Wirthy.NetTlsProtocol.pas`):
`TTlsProtocol.Pump` ended with `if not FUpgradeReady then AAction := paContinue`
— it **overwrote the inner protocol's `paPark`**, so a connection whose handler
set `TResponse.Await` never entered `ccWaiting` and the producer's
`ResolveParked` dropped the answer as a no-op. `OnData` also turned a
`paPark` into `paRespond` (the `FOutLen > 0` branch came first).

With the fix, `/pg` over TLS answers 200, 69,235 bytes in 48 ms. The TLS arms
below were measured after it.

**Regression test:** `TNetTlsProtocolTest.AnInnerParkIsCarriedThroughTheDecorator`
(`src/net/Wirthy.NetTlsProtocol.Test.pas`) — a `TParkingProto` inner returns
`paPark` and the wrapper must carry it through; it fails with `expected: <4>
but was: <0>` when either half of `e64cecb` is reverted.

**The arms are SKIPPED WITH A REASON** when no Postgres is up (they reuse the
private cluster `make pg-bench` starts; `BENCH_PG_PORT`/`BENCH_PG_ROWS`/
`BENCH_PG_TTL_MS` override). The TLS rows come from `BENCH_TLS=1` — the same
flag every other row uses.

**These rows are now a `make bench` PHASE** (`scripts/bench_all.sh`, phase 10,
"the /pg route over HTTP"), not only a standalone `scripts/bench.sh` run. They
were NOT before, and that is why the TLS arm's `paPark` hang went unnoticed
until a hand run: `bench_all.sh` never set `BENCH_TLS` and never started the
cluster, so the phase was skipped whenever no cluster was up.

- the phase starts the private cluster itself (`build/pgbench`, port 54400) and
  stops it after;
- `bench.sh` gained `BENCH_ONLY=pg` so the phase runs ONLY the `/pg` arms —
  bench_all.sh runs it twice (plain, then `BENCH_TLS=1`) and re-running the
  whole endpoint table for that would triple the cost of `make bench`;
- a `stat_of` (the `/stats` counter reader) that sat inside the block
  `BENCH_ONLY` guards was moved above it — a pg-only run had been dying with
  `stat_of: command not found`.

Standalone: `BENCH_ONLY=pg make bench` (or `BENCH_ONLY=pg BENCH_TLS=1 ...`).

## Binary size

Release, `-O2 -CX -XX -Xs`: baseline 129 KB, + mbedTLS 299 KB, minimal reactor
server 1.04 MB, `wirthy-server` demo **1.62 MB**, debug 6.8 MB. See
`binary-size.md`.

## Caveats — read these before quoting anything

- **The client is part of the measurement.** `ab` is single-threaded and saturates
  first; `wrk -t2` shifts the limit and `wrk -t4`/`-t8` more so. Comparing rows
  with different `T` measures the client. `scale_workers.sh` prints `T` per row
  for that reason.
- **`ab` understates TLS by ~27%** (57,334 measured with `ab` vs ~73,000 with
  wrk on the same route). Use wrk for TLS; `bench.sh` refuses `BENCH_TLS=1` with
  only `ab` installed.
- **1 s measurements are noisy.** `SCALE=0.2` is a quick pass; the 5 s defaults
  are what the older figures used. Run-to-run spread on plain `/health` spans
  ~3,000 rps.
- **`ps -o pcpu` is a lifetime average.** Use `/proc/<pid>/stat` tick deltas.
- **Sampled RSS can step over a spike** — hence three memory columns: `PEAK`
  (sampled 50 ms), `HWM` (kernel high-water mark), `SETTLED` (0.5 s after the
  client stops). PEAK vs SETTLED distinguishes a route that returns its memory
  from one that leaks.
- **The 4-worker table was client-limited** (`wrk -t2`): the T=8 sweep reached
  254k on the same configuration, so 199k is a floor, not a ceiling.
- **`scale_workers.sh`'s `SERVER%` column reads `?%`** — a dead measurement, not
  a zero.
- **`ab` cannot benchmark chunked responses**; it reports failures against a
  healthy server. Use curl or wrk.
- **A TLS handshake burst is bounded by signing CPU** (~310/s per thread for
  RSA-2048), not by connection capacity. Ramp the clients.
- **The queue's numbers were measured on tmpfs** (`/tmp`), so no real fsync was
  paid — a disk with `synchronous=FULL` makes every queue figure lower. The
  in-process `Push` is the only one that has no socket and no reactor in it;
  read the socket rows against it, not against SQLite's raw 11 µs.
- **The queue's in-process arm stops at `MaxPending` (100,000)**, because past
  the bound `Push` answers `qrFull` at once — a loop that kept calling priced
  the refusal at 1.9M jobs/s once.
- **The queue has no comparable** (Redis, Kafka, RabbitMQ) measured here.
  `redis-benchmark` is installed and is the obvious next arm; do not read the
  embedded-queue range as a comparison to a broker that does not fsync.

## Superseded documents

This file consolidates the per-run snapshots below. Where a snapshot disagrees
with this document, **this one wins**; the snapshot is kept only where it carries
a measurement not recorded here.

| Document | What it was | Status |
| --- | --- | --- |
| `benchmark-2026-12.md` | the first full release-build table (`ab`) | **superseded** — `ab` figures, folded in here |
| `benchmark-after-reactor-migration.md` | re-measured with `wrk` after the migration | **superseded** — folded in here |
| `benchmark-after-reactor-refactor.md` | A/B before/after the reactor-core refactor | **superseded** — folded in here |
| `reactor-migration-benchmark.md` | the loop migration, measured back-to-back | **superseded** — folded in here |
| `reactor-core-benchmark.md` | `TReactorCore` at parity and degrading better under load | **superseded** — folded in here |
| `throughput-tls-ws.md` | plain vs `--ws` vs TLS on `/health` | **kept** — the `--ws` +3% finding and the `wss://` verification |
| `poc-10k-connections.md` | the original 10k proof (96 MB) | **kept** — the historical before/after |
| `benchmark-10k-connections.md` | 10k with pooled buffers (28.7 MB) | **kept** — memory-per-connection history |
| `benchmark-worker-scaling.md` | worker scaling incl. TLS | **kept** — the TLS scaling numbers |
| `tls-instant-vs-ramped.md` | handshake admission: burst vs ramped | **kept** — the only place that table exists |
| `websocket-throughput.md` | WebSocket echo throughput | **kept** |
| `binary-size.md` | binary size breakdown | **kept** |

Related, not benchmark snapshots, and left untouched: `blocking-io.md` (the cost
of a blocking call on the reactor), `memory-per-connection.md` (the 240 B/conn
calibration), `event-bus-ceiling.md` and `bus-framing-measured.md` (the bus),
`number-parsing-cost.md`, `resp-vs-json-measured.md` and `ryu-float-formatting.md`
(the codec comparisons), and `codec-cost-and-asm.md` (the RESP decode's cost
breakdown and the inline-assembly verdict).
