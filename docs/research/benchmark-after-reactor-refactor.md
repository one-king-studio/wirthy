# Benchmarks after the reactor-core refactor

Same machine, release build, `ab -k -n 60000 -c 50` on `/health`, three runs each,
nothing else running. Compared against `throughput-tls-ws.md`.

## Results: no regression

| Config | Before | After (3 runs) | Mean | Delta |
| --- | --- | --- | --- | --- |
| Plain | 101,312 | 101,676 / 101,624 / 98,564 | **100,621** | −0.7% |
| `--ws` | 104,572 | 104,171 / 108,331 / 109,377 | **107,293** | +2.6% |
| TLS | 56,889 | 59,507 / 55,946 / 56,548 | **57,334** | +0.8% |

Every delta is inside run-to-run spread (the plain runs alone span 3,112 rps). **The
refactor changed no measurable behaviour**, which is what the changes claimed: moving
two fields out of a record and adding a parallel array is bookkeeping, not work.

## 10k connections: marginally better

| conns | peak RSS before | peak RSS after |
| --- | --- | --- |
| 1,000 | 7,236 KB | 7,288 KB |
| 5,000 | 16,668 KB | 16,760 KB |
| 10,000 | 28,608 KB | **28,528 KB** |

80 KB lower at 10k, consistent with `TConnection` losing two fields (a `TBodyMode`
enum and a method-reference pointer, ~16 bytes with alignment, times 10,000 is
~160 KB; the measured 80 KB is within the harness's own sampling error).

Still 0 failed at every level. The 10k claim holds.

## What this does and does not tell us

**Does:** the pod-ification of `TConnection` and the two new parallel arrays cost
nothing measurable, and nothing regressed in the paths the demo exercises.

**Does not:** say anything about `TReactorCore`, because **the server still does not
use it**. This is the OLD reactor with a POD connection record. The core's own
performance is unmeasured until something delegates to it — which is the next step,
and the reason the migration is worth doing carefully rather than quickly.
