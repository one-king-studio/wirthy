# Benchmark results — release build

Machine: 12 cores, 15.9 GB, `ulimit -n` 524288, `net.core.somaxconn` 4096.
Binary: `build/release/bin/wirthy-server` (`-O2 -CX -XX -Xs`, stripped, 1.56 MB).
Nothing else running — checked with `pgrep -x` for `wirthy-server`,
`wirthy-tests` and any probe binaries before each run, because a crashed test
left running pins a core and silently poisons every figure.

## Throughput (`scripts/bench.sh`, 5 s per measurement, c=50, `ab`)

| measurement | req/s | bytes/s | p95 ms | failures | peak KB | settled KB |
| --- | --- | --- | --- | --- | --- | --- |
| `/health` constant | 102,667 | 13.0 MB | 1 | 0 | 5,156 | 5,156 |
| `/probe` echo | 104,320 | 14.9 MB | 1 | 0 | 5,156 | 5,156 |
| `/big` 1 KiB buffered | 95,404 | 110 MB | 1 | 0 | 5,340 | 5,340 |
| `/big` 64 KiB buffered | 33,496 | 2.20 GB | 2 | 0 | 8,972 | 5,680 |
| `/big` 1 MiB buffered | 716 | 751 MB | 71 | 0 | 59,000 | 6,572 |
| `/static` 1 KiB sendfile | 46,804 | 54.6 MB | 1 | 0 | 4,968 | 4,972 |
| `/static` 64 KiB sendfile | 38,646 | 2.54 GB | 2 | 0 | 4,968 | 4,972 |
| `/static` 1 MiB sendfile | 3,121 | 3.27 GB | 27 | 0 | 5,012 | 5,016 |

At 1 MiB, sendfile is **4.4× the throughput** of the buffered path and retains
**5.0 MB instead of 6.6 MB**, peaking at 5 MB against the buffered path's 59 MB.
That is the zero-copy path doing exactly what it claims. `ab` cannot dechunk, so
the streaming route is measured by hand elsewhere.

## Concurrency (`scripts/poc.sh`, 200,000 requests per level)

| conns | threads | established | peak RSS | failed | req/s |
| --- | --- | --- | --- | --- | --- |
| 1,000 | 1 | 1,000 | 7,236 KB | 0 | 91,284 |
| 5,000 | 1 | 5,000 | 16,668 KB | 0 | 64,268 |
| 10,000 | 1 | 10,000 | 28,608 KB | 0 | 52,339 |

The 10k claim holds: 10,000 established on **one thread**, zero failures,
**28.6 MB**. (The older 23.5 MB figure did not reproduce and has been corrected.)

## TLS admission (`scripts/sweep_latency.sh`, unramped 10,000-connection burst)

Four parallel clients so the client side never saturates. Per-handshake latency,
worst client, against `HandshakeTimeoutMs = 10000`:

| workers | established | failed | p50 ms | p95 ms | p99 ms | max ms | p99 vs deadline |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 4 | 10,000 | 0 | 5,285 | 8,194 | 8,453 | 8,528 | **85%** |
| 5 | 10,000 | 0 | 4,952 | 6,894 | 7,026 | 7,087 | 70% |
| 6 | 10,000 | 0 | 3,738 | 5,814 | 6,084 | 6,161 | 61% |
| 7 | 10,000 | 0 | 3,428 | 5,756 | 6,356 | 6,473 | 64% |
| 8 | 10,000 | 0 | 3,272 | 5,383 | 5,709 | 5,852 | **57%** |

**A 10k burst "finishing in 10 s" is not the same as 10k handshakes taking 10 s.**
Individual handshakes take 3–9 s, dominated by queueing: intrinsic crypto is
~3 ms, so a p50 of 4–5 s is ~1,500× overhead from queueing, not signing. Every
worker runs at roughly its service rate (~240/s under load, ~313/s idle) and the
latency *is* the queue.

**This makes failure count a bad acceptance test.** Four workers "passes" with
zero failures while sitting at 85% of the deadline — one slower machine, or any
competing load, flips it. Size to a **p99 comfortably below `HandshakeTimeoutMs`**,
not to "no failures this run": that means **6–8 workers** for an unramped 10k
burst on this machine, or 4 workers plus a ~1,500/s client-side ramp.

## Traps that produced wrong numbers before being caught

- **`ps -o pcpu` is a LIFETIME AVERAGE.** Idle workers holding 10k TLS
  connections showed 27–36% in `ps` and **0% actual CPU** by `/proc/PID/stat`
  field 14+15 deltas. Use `ps` to *find* a stray; use `/proc` to measure.
- **A stray `wirthy-tests` from a crashed run burned 99.5% of a core** for many
  minutes. `pgrep -x wirthy-server` cannot see it. Check all names.
- **One Python client saturates at ~74% of a core** under a 10k burst and
  inflates the server's apparent latency. Four clients at ~30% each are honest.
- **An in-tree load generator lies about our own server** — `ab` is the reference
  client for plaintext; `tlsload.py` (asyncio + OpenSSL) for TLS, sharing no code
  with the server.
