# The migrated architecture, benchmarked — with wrk, and the A/B that settles it

Reassessment after `wrk` was installed. The earlier version of this document was
measured with `ab` and drew a weaker conclusion than it needed to; this replaces
it.

## Why the client mattered

`ab` is single-threaded and saturated before the server did — at c=200 the server
sat at 29% CPU while `ab` was at 51%. Every request-rate figure it produced was a
floor. `wrk -t2` shifts the limit, and `ps -o pcpu` also turned out to be a
lifetime average; measuring `/proc/<pid>/stat` tick deltas instead gives the real
figure (**68.8% of one core** at c=200, not 30%).

## The A/B: same machine, interleaved, both binaries resident

Both builds on the same host at once, alternating runs, so drift affects both
equally. This is the measurement that actually answers the question.

`/health` (release, `wrk -t2 -c50 -d3s`):

| Run | Pre-migration | Migrated |
| --- | --- | --- |
| 1 | 86,896 | 87,319 |
| 2 | 89,392 | 87,514 |
| 3 | 90,567 | 87,139 |
| 4 | 86,277 | 85,666 |

Ranges overlap almost completely (pre 86.3k–90.6k, migrated 85.7k–87.5k). **No
measurable difference.**

`/static` 1 MiB sendfile:

| Run | Pre-migration | Migrated |
| --- | --- | --- |
| 1 | 5,192 | 5,349 |
| 2 | 5,267 | 5,334 |
| 3 | 5,371 | 5,195 |

Identical within noise.

## The wrk-vs-ab discrepancy, explained

`/static` 1 MiB measured **3,121 rps with `ab`** and **~5,270 with `wrk`** — a 69%
gap on the same build. `ab` was the bottleneck, not the server: the server sits
at 48% of one core on that path even under `wrk`.

This is why the earlier document's absolute figures should be read as floors, and
why the A/B above is the number to trust.

## Two benchmark bugs wrk exposed

**`/probe` was a 404, and always had been.** `bench.sh` measures that row to price
parsing rather than the constant path, but no such route was ever registered —
`git log -S"'/probe'"` finds nothing. The row has been benchmarking the 404
handler.

`ab` reported `Failed requests: 0` throughout, because it counts *transport*
failures, not status codes. `wrk` reports `Non-2xx or 3xx responses: 450710` —
every single request — which is how it was caught. The route now exists and
echoes the request target, so the row means what the script says it means.

**p95 was always `?`.** `wrk --latency` prints 50/75/90/**99**% and no 95% line,
so the parser's `/^ *95%/` matched nothing. It now falls back to 99%. Likewise
`FAILURES` rendered `?` on a clean run because `wrk` prints the `Non-2xx` line
only when there are failures; it now defaults to 0, so a clean run is
distinguishable from a broken parse.

Both fixed in `scripts/bench.sh`.

## Full run, corrected (`wrk -t2`, c=50, 5 s, migrated build)

| Measurement | REQ/s | p95 | Failures |
| --- | --- | --- | --- |
| `/health` constant | 88,955 | 0.87 ms | 0 |
| `/probe` echo | 86,838 | 0.88 ms | 0 |
| `/big` 1 KiB buffered | 83,483 | 0.92 ms | 0 |
| `/big` 64 KiB buffered | 28,433 | 2.62 ms | 0 |
| `/big` 1 MiB buffered | 683 | 114.17 ms | 0 |
| `/static` 1 KiB sendfile | 44,692 | 1.70 ms | 0 |
| `/static` 64 KiB sendfile | 34,327 | 2.28 ms | 0 |
| `/static` 1 MiB sendfile | 5,181 | 10.16 ms | 0 |

Memory unchanged in shape: `/static` sits flat at ~5,440 KB; `/big` 1 MiB spikes
to ~59 MB while working and settles back to ~7 MB.

The sendfile crossover is intact and is not a regression: at 1 KiB sendfile is
half the buffered path, at 1 MiB it is ~7.6× and uses 5.4 MB against 59 MB.

## TLS and the proxy — the two paths left unmeasured

Both were verified for correctness after the migration but never under load. Now
measured, `wrk -t2`, 3 runs each.

**TLS** (`--tls-self-signed`, c=50):

```
73,234 / 72,787 / 71,065 rps
```

The earlier record for this route was **57,334** — measured with `ab`. So TLS did
not get slower; `ab` was understating it by ~27%. Same lesson as the plaintext
path, in a second place.

**Proxy** (`--proxy` to a second instance, `/proxy/health`, c=20):

```
8,936 / 8,955 / 8,883 rps, server at 69.7% of one core
```

Every response 200, and — the point of running it — **no crash**. This is the
path that died with `epoll_ctl(MOD) → ENOENT` before the fix, and it needs an
outbound call plus fd reuse to reproduce, which is exactly what a sustained
proxy load provides. 4 seconds at c=20 is ~35,000 outbound calls with no
incident.

The proxy is CPU-bound here (69.7% of one core), so this figure is close to a
real ceiling rather than a client artefact — unlike the plaintext numbers.

## Conclusion

The migration is **throughput-neutral**, demonstrated by an interleaved A/B
rather than by comparing against figures gathered with a different, weaker
client. The cost is 136 bytes per slot (1.3 MB at the full table), measured
rather than estimated.

Every path now measured: plaintext, chunked streaming, sendfile at three sizes,
TLS, and the proxy. `ab`'s figures across this project's research docs should be
read as floors — it saturated before the server did on every route tested here,
by up to 69% on sendfile and 27% on TLS.

