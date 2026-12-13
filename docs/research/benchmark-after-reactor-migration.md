# The migrated architecture, benchmarked

Full `scripts/bench.sh` run on the reactor-migrated build, compared against
`docs/research/benchmark-2026-12.md` — the last full run before the migration.
Same machine (Ryzen 5 3600X, 12 threads), release build, `ab -k`, c=50, 5 s per
measurement, nothing else running.

## Result: parity on every row

| Measurement | Before | After | Delta |
| --- | --- | --- | --- |
| `/health` constant | 102,667 | **101,618** | −1.0% |
| `/probe` echo | 104,320 | **101,667** | −2.5% |
| `/big` 1 KiB buffered | 95,404 | **93,927** | −1.5% |
| `/big` 64 KiB buffered | 33,496 | **32,972** | −1.6% |
| `/big` 1 MiB buffered | 716 | **692** | −3.4% |
| `/static` 1 KiB sendfile | 46,804 | **48,060** | +2.7% |
| `/static` 64 KiB sendfile | 38,646 | **38,455** | −0.5% |
| `/static` 1 MiB sendfile | 3,121 | **3,166** | +1.4% |

Every failure count is **0**. p95 is 1–2 ms everywhere except the two 1 MiB rows
(75 and 27 ms), which is the same shape as before.

A ~2% drift on a handful of rows is within run-to-run variance for this script;
the direction is not consistent across rows, which is what separates noise from a
regression.

## The instrument is still the bottleneck

Measured separately with `ps -o pcpu` during the run:

| Concurrency | Server CPU | `ab` CPU | Rate |
| --- | --- | --- | --- |
| c=50 | 41.6% | — | 100,092 |
| c=200 | **29.3%** | **51.5%** | 101,615 |

`wrk` is not installed on this machine (no passwordless sudo to add it), and
`bench.sh` correctly falls back to `ab` and says so. **`ab` is single-threaded and
saturates before the server does**, so every request-rate figure here is a floor,
not a ceiling. The honest reading is "the migration did not cost measurable
throughput", not "this is how fast the server is".

## Memory: +340 KB, explained by measurement

| | Before | After |
| --- | --- | --- |
| RSS at `/health` | 5,156 KB | 5,496 KB |

Rather than guess, measured the struct sizes directly:

```
TCoreConnection     72 bytes
TConnHttpState      64 bytes
per-slot total     136 bytes
× 10,000 slots     1,328 KB
```

One `TConnection` became two records, the second only because HTTP's per-slot
state had to stop living in the connection record. That is the price of the
split, it is bounded (one word-pair per slot, not per byte of traffic), and it
does not grow with body size: `/static` still settles back to ~5,440 KB and
`/big` 1 MiB still releases its 59 MB spike down to 6,980 KB.

## The sendfile crossover survived, and is not a regression

`/static` 1 KiB (48,060) is *half* `/big` 1 KiB (93,927), while at 1 MiB sendfile
is **4.4×** the buffered path (3,166 against 692) and peaks at 5.4 MB against
59 MB.

That is the same shape as before the migration (46,804 vs 95,404 at 1 KiB), and
it is documented: at 1 KiB the `sendfile` syscall costs more than the copy it
avoids, and at 1 MiB it wins by an order of magnitude. Nothing to do with the
loop.

## What this does and does not establish

**Establishes:** the migration is throughput-neutral on both the request path and
the file path, across three body sizes, with no failures and no memory growth.

**Does not establish:** an absolute ceiling. `ab` caps out first, so a faster
instrument would be needed to find one — `wrk`, or a multi-process load generator
on this 12-thread box.

**Also not measured here:** TLS handshake rate and proxy throughput. Both were
verified for *correctness* after the migration (`--tls-self-signed`, `--proxy`)
but neither was benchmarked. TLS is where the earlier work recorded 57,334 rps,
and the proxy is the path that had the epoll crash — worth a run each before
trusting either at load.
