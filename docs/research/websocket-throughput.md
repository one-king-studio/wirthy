# WebSocket frame throughput

`scripts/wsbench.py` — an INDEPENDENT client (Python sockets, hand-built frames),
so a bug in our framing cannot cancel out against itself. Echo messages only: a
message counts when its echo returns, so a server dropping frames shows a low rate
rather than a fast one.

Release build, `/health`-class payloads of 32 bytes, `/ws` echo endpoint.

## Results

| Config | conns × msgs | echoed | msgs/s | p50 | p99 |
| --- | --- | --- | --- | --- | --- |
| **plain ws** | 50 × 200 | 10,000/10,000 | **35,712** | 1.35 ms | 1.58 ms |
| **wss (TLS)** | 50 × 200 | 10,000/10,000 | **21,126** | 1.41 ms | 2.63 ms |
| plain ws | 50 × 100 | 5,000 | 32,431 | 1.34 ms | — |
| plain ws | 100 × 100 | 10,000 | 28,327 | 3.59 ms | — |
| plain ws | 200 × 100 | 20,000 | 35,921 | 5.40 ms | — |

**TLS costs 41% on frames** (21,126 vs 35,712) — close to the 44% measured for
HTTP, which is what you would expect when the per-frame work is dominated by the
TLS record layer rather than by framing.

## THE HONEST CAVEAT: these are client-bound, not server ceilings

Server CPU during the plain run was **36% of ONE core** — nowhere near saturated.
Raising concurrency did not raise the rate (32k → 28k → 36k), which is the
signature of a benchmark limited by its own client, not by the server.

Python's asyncio on one GIL is doing a per-message `perf_counter` call, a mask XOR
over the payload, and a frame parse, all serialised. So **35,712 msgs/s is a FLOOR
for what the server can do, not its ceiling** — the true figure needs a client that
can saturate a core.

Reporting any of this as "the server's WebSocket throughput" would be wrong in the
same way the earlier TLS latency work was wrong. It is a lower bound.

## What would measure a real ceiling

- Multiple independent client PROCESSES (each with its own GIL), which the TLS
  load client already established as the workaround for exactly this.
- Or a native client — but sharing framing with the server is the very thing this
  benchmark exists to avoid, so separate processes are the better answer.

Both are a small change to `wsbench.py`; the current single-process form is left
as the honest, reproducible baseline rather than a number that flatters.
