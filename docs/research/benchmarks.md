# Benchmarks — the complete record

**This is THE benchmarks document.** Every number the project quotes, the
measurement that produced it, and the caveats that decide how far to trust it.
The per-run snapshot documents it replaces are listed at the end.

Machine: 12 cores (6 physical), 15.9 GB, `ulimit -n` 524288,
`net.core.somaxconn` 4096. Binary: `build/release/bin/wirthy-server`
(`-O2 -CX -XX -Xs`, stripped, ~1.5 MB). Nothing else running — a leftover server
once read 378k where the same config read 246k an hour later.

## How to run it

```sh
make bench              # everything, ~3 minutes
make bench SCALE=0.2   # quick pass: 1 s per measurement
```

`scripts/bench_all.sh` runs six phases in a fixed order and prints a summary of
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

Individual pieces also run standalone: `make bench` (whole set), `make poc`,
`make bus-bench`, `make log-bench`, `make buspath-bench`, or the scripts directly.
`BENCH_TLS=1` runs the endpoint table over https; `BENCH_WORKERS=N` runs it on a
cluster; `BENCH_BIN` overrides the binary.

## The headline claims

| Claim | Number | Produced by |
| --- | --- | --- |
| Requests/sec, constant route, 1 worker | **87,641** (1 s run) / **101,312** (5 s, `ab`) | `bench.sh` |
| Requests/sec at 2 workers | **154,352** | `BENCH_WORKERS=2 bench.sh` |
| Requests/sec at 4 workers | **199,381** (client-limited — see caveats) | `BENCH_WORKERS=4 bench.sh` |
| 10,000 connections, ONE thread | **10,000 established, 0 failures, 27.9 MB** | `poc.sh` |
| TLS at 10,000 connections | **10,000 established, 0 failures, ~44.8 KB/conn** | `tlsload.py` |
| TLS cost per request | **−29.7%** (wrk) | phase 2 |
| Zero-copy 1 MiB | **5.43 GB/s, flat ~5.5 MB RSS** | `bench.sh` `/static` |
| Protocol seam (`--ws`) | **+3%, within noise** | `throughput-tls-ws` (archived) |
| A per-request log line | **−17.7% to −23.5%** of throughput | `logcost.sh` |
| Supervisor bus read ceiling | **1.4–1.7M events/s, 574 ns/event** | `make bus-bench` |
| Bus, full path | **165,563 events/s, ~6,040 ns round trip** | `make buspath-bench` |
| Binary size, release | **1.49 MB** (demo app) | `docs/research/binary-size.md` |

## The endpoint table (1 worker, `SCALE=0.2` pass)

| Measurement | REQ/s | BYTES/s | p95 | Fails | Peak KB | Settled KB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `/health` (constant) | 87,641 | 11.1 MB | 0.93 ms | 0 | 5,500 | 5,500 |
| `/probe` (echo) | 85,682 | 11.2 MB | 0.91 ms | 0 | 5,500 | 5,500 |
| `/json` (POST, codec) | 72,069 | 11.1 MB | 1.05 ms | 0 | 5,512 | 5,512 |
| `/big` 1 KiB buffered | 74,872 | 86 MB | 0.98 ms | 0 | 5,696 | 5,696 |
| `/big` 64 KiB buffered | 30,104 | 1.98 GB | 2.72 ms | 0 | 9,232 | 6,156 |
| `/big` 1 MiB buffered | 656 | 688 MB | 157.93 ms | 0 | 58,436 | 6,984 |
| `/static` 1 KiB sendfile | 42,623 | 49.7 MB | 1.75 ms | 0 | 5,460 | 5,460 |
| `/static` 64 KiB sendfile | 34,972 | 2.30 GB | 2.34 ms | 0 | 5,520 | 5,520 |
| `/static` 1 MiB sendfile | **5,181** | **5.43 GB/s** | 11.03 ms | 0 | 5,496 | 5,496 |

**`/static` 1 MiB is 7.9× the throughput of `/big` at 1 MiB, with flat memory** —
5.5 MB peak against 58 MB. That is the zero-copy path doing what it is for.

### By worker count

| Measurement | 1 worker | 2 workers | 4 workers | 4-worker multiple |
| --- | ---: | ---: | ---: | ---: |
| `/health` | 87,641 | 154,352 | 199,381 | 2.28× |
| `/probe` | 85,682 | 150,408 | 203,163 | 2.37× |
| `/json` | 72,069 | 137,084 | 192,243 | 2.67× |
| `/big` 1 KiB | 74,872 | 145,637 | 193,507 | 2.58× |
| `/big` 64 KiB | 30,104 | 50,486 | 62,338 | 2.07× |
| `/big` 1 MiB | 656 | 1,260 | 2,091 | **3.19×** |
| `/static` 1 KiB | 42,623 | 80,572 | 127,990 | 3.00× |
| `/static` 64 KiB | 34,972 | 58,324 | 58,048 | **1.66× — plateaus** |
| `/static` 1 MiB | 5,181 | 4,968 | 4,915 | **0.95× — flat** |

**Two rows do not scale, and that is the result.** Large-file `/static` is
bandwidth-bound, not CPU-bound: 1 MiB pins at ~5.2 GB/s regardless of worker
count. Every CPU-bound row scales — memory copy most of all (`/big` 1 MiB, 3.19×).
Latency improves where throughput scales: `/health` p95 0.93 ms → 0.584 → 0.304.

**Memory per worker falls as workers are added** (5,500 → 5,530 → **4,537** KB):
the supervisor is amortised across the table.

## TLS

| Config | req/s | vs plain |
| --- | ---: | ---: |
| plain | 79,446 | — |
| `--tls-self-signed` | 55,852 | **−29.7%** |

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
with the server): **10,000 established, 0 failures, ~44.8 KB/conn**, one thread.
Handshake wall time 29.5 s ramped over 10 s, p50 9,838 ms — because 10,000
handshakes on one thread at ~300/s is ~30 s. **The ceiling is handshake CPU, not
capacity.**

That distinction is the point of `tls-instant-vs-ramped.md`: an unramped 10k burst
fails at 10 s `HandshakeTimeoutMs`, and **ramping is what makes it succeed** (see
that doc for the rate table). `scripts/sweep_latency.sh` measures the handshake
latency per connection across worker counts, which is the figure that decides
whether a configuration is safe — not the wall clock.

## 10,000 connections on one thread

| Connections | Threads | Established | Peak RSS | Requests | Failures | req/s |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | 1 | 1,000 | 7,768 KB | 20,000 | 0 | 67,095 |
| 5,000 | 1 | 5,000 | 17,144 KB | 20,000 | 0 | 38,438 |
| **10,000** | **1** | **10,000** | **27,908 KB** | 20,000 | **0** | 15,074 |

`Threads: 1` in `/proc/<pid>/status` sampled while all 10,000 sockets were
established. **2.8 KB per connection.** The comparable historical figure was 96 MB
for 10,000 connections; the pooled-buffer work made it 28.7 MB.

Multiple workers: 2 workers × 18,000 connections = **114,939 req/s**, 0 failures;
connections distribute near-perfectly, which is what `SO_REUSEPORT` is supposed
to do.

## Worker scaling (`scale_workers.sh`, wrk, plaintext)

| Workers | req/s | Per-core | Client threads T | Fails |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 75,901 | 75,901 | 8 | 0 |
| 2 | 145,517 | 72,759 | 8 | 0 |
| 4 | 254,552 | 63,638 | 8 | 0 |
| **6** | **328,434** | 54,739 | 6 | 0 |
| 8 | 324,567 | 40,571 | 4 | 0 |
| 12 | 177,433 | 14,786 | 2 | 0 |

Scaling holds to **6 workers at 328k req/s**, then flattens. Two caveats visible
in the table itself: the **T column falls** as workers rise (8 → 6 → 4 → 2), so
the high-worker rows are partly client-limited; and per-core falls throughout,
which is contention rather than linear scaling.

**The main scaling table is PLAINTEXT.** TLS moves handshake and record framing
into the worker, so it is the case most likely to scale differently. The TLS
scaling numbers are in `benchmark-worker-scaling.md`.

## Logging cost to the request path

| Run | req/s |
| --- | ---: |
| `warn` (per-request line rejected by the level gate) | 79,123 |
| `info` (line emitted) | 65,137 |
| `warn` (repeated) | 80,106 |

**−17.7%, noise floor +1.2%** (a second run measured −23.5% with a −0.9% floor).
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

## Binary size

Release, `-O2 -CX -XX -Xs`: baseline 129 KB, + mbedTLS 299 KB, minimal reactor
server 1.04 MB, `wirthy-server` demo **1.49 MB**, debug 6.3 MB. See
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
(the codec comparisons).
