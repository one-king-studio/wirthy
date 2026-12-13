# TLS admission: instant 10k burst vs ramped

Does a TLS server care whether 10,000 connections arrive at once or spread over
seconds? Yes — by an order of magnitude in handshake latency, at zero difference
in failure count.

Measured on the migrated reactor, release build, `scripts/tlsload.py` (asyncio +
OpenSSL, sharing no code with the server). Deadline is `HandshakeTimeoutMs =
10000` ms.

## The result

**4 workers**, 10,000 connections:

| Mode | Rate | Established | Failed | p50 | p95 | p99 | max |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Instant** | burst | 10,000 | **0** | 5,933 | 9,004 | **9,280** | 9,497 |
| Ramp 2 s | ~5,000/s | 10,000 | 0 | — | — | 1,427 | 1,485 |
| Ramp 4 s | ~2,500/s | 10,000 | 0 | — | — | 1,444 | 1,533 |
| **Ramp 8 s** | ~1,250/s | 10,000 | 0 | 178 | 288 | **417** | 440 |

**Same worker count, same connection count, same zero failures — p99 differs by
22× (9,280 ms vs 417 ms).**

## Why this is the number that matters

`HandshakeTimeoutMs` is enforced **per connection**, not per run. So:

- The instant burst **passes** — 0 failures — while sitting at **93% of the
  deadline** (p99 9,280 of 10,000 ms).
- That is not a margin you can ship on. One slower machine, one competing
  process, or a slightly larger burst flips it into mass handshake timeouts.
- The ramped run at the same 4 workers sits at **4% of the deadline**. That is a
  margin.

**Failure count is therefore a bad acceptance test.** A run that reports
"10,000 established, 0 failed" tells you nothing about whether you are 5% or 95%
from the cliff. The p99 against the deadline is the figure to size on.

This confirms the pre-migration finding in `benchmark-2026-12.md` — the same
shape, and it survives the reactor migration.

## Ramp rate vs latency is not linear

| Ramp | Rate | p99 |
| --- | --- | --- |
| 2 s | ~5,000/s | 1,427 ms |
| 4 s | ~2,500/s | 1,444 ms |
| 8 s | ~1,250/s | 417 ms |
| instant | — | 9,280 ms |

Halving the rate from 5,000/s to 2,500/s changes nothing (1,427 → 1,444) — the
queue is already saturated in both. The knee is between 2,500/s and 1,250/s. That
is consistent with a service rate of roughly **~2,500 handshakes/s across 4
workers** (~620/s per worker), above which latency is pure queueing: intrinsic
RSA-2048 signing is ~3 ms, so a 5.9 s p50 is ~2,000× overhead from queueing, not
from crypto.

## More workers barely helps an instant burst

| Workers | Established | Failed | p50 | p99 |
| --- | --- | --- | --- | --- |
| 4 | 10,000 | 0 | 5,933 | 9,280 |
| 6 | 10,000 | 0 | 6,495 | 8,251 |
| 8 | 10,000 | 0 | 7,145 | 7,658 |

p99 improves only from 9,280 → 7,658 going from 4 to 8 workers (a 2× spend for
17%), and p50 **got worse** from 4 to 6 workers (5,933 → 6,495), which is inside
this machine's noise but certainly not an improvement.

The honest reading: **the instant burst is not a throughput problem that more
workers solve.** It is a queue, and the queue is the arrival rate exceeding the
service rate for a few seconds. Adding workers raises the service rate only until
they contend for the same 6 physical cores — which is exactly what
`benchmark-worker-scaling.md` already measured.

Plus the client: one `tlsload.py` process saturates a core under a 10k burst. The
historical note in `benchmark-2026-12.md` recommends four parallel clients for
this reason; these runs used one, so the instant-burst latency figures may be
**worse than the server alone would produce**. That biases the conclusion in the
direction of pessimism, which is the safe direction, but it is not a clean
isolation of server admission.

## What to size on

For an unramped 10k TLS burst on this hardware:

- **Do not** accept "0 failures".
- **Do** require p99 comfortably under `HandshakeTimeoutMs` — the pre-migration
  guidance was 6–8 workers, or 4 workers with a client-side ramp of ~1,500/s.
- With ramping, 4 workers is ample: p99 417 ms against a 10 s deadline.

If connections genuinely arrive instantly (a flash crowd, a load balancer
failing over), the protection that matters is the **client-side ramp or a
larger `HandshakeTimeoutMs`**, not more workers.

## Reproducing

```sh
make release
./build/release/bin/wirthy-server --port 18600 --workers 4 --tls-self-signed &

# instant
python3 scripts/tlsload.py 18600 10000 --hold 2

# ramped to ~1,250/s
python3 scripts/tlsload.py 18600 10000 --ramp 8 --hold 2
```

Read `hs_latency_p99_ms` against the 10,000 ms deadline, not `conns_failed`.
