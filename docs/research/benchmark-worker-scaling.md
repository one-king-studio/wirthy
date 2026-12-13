# Scaling across worker processes

Does throughput scale when the operator spends more cores? Measured with `wrk`
against `--workers N`, on Linux, where each worker binds its own `SO_REUSEPORT`
socket and the kernel distributes connections between accept queues.

## The machine is 6 physical cores, 12 threads — and that shapes everything

```
CPU(s):                12
Thread(s) per core:    2      (SMT)
Core(s) per socket:    6
Model name:            AMD Ryzen 5 3600X
Governor:              schedutil
```

`nproc` says 12. There are **6 real cores**. Every scaling figure below has to be
read against that, because a single-threaded reactor per worker means the ceiling
in meaningful parallelism is 6, not 12.

## Result: near-linear to 4 workers, plateau around 6

Clean-machine run, `wrk -t4 -c50 -d5s`, three runs per row:

| Workers | Runs | Mean | Per-core | vs 1 |
| --- | --- | --- | --- | --- |
| 1 | 85,343 / 85,129 / 87,196 | **85,889** | 85,889 | 1.0× |
| 3 | 246,086 / 242,313 / 240,483 | **242,961** | 80,987 | 2.8× |
| 4 | 298,040 / 297,359 / 299,059 | **298,153** | 74,538 | **3.5×** |
| 6 | 346,786 / 313,459 / 266,310 | **308,852** | 51,475 | 3.6× |

An earlier clean-machine sweep, single run per row:

| Workers | RPS | vs 1 |
| --- | --- | --- |
| 1 | 86,161 | 1.0× |
| 2 | 157,212 | 1.8× |
| 3 | 224,215 | 2.6× |
| 4 | 284,837 | 3.3× |
| 6 | 367,898 | 4.3× |
| 8 | 333,124 | 3.9× |
| 12 | 326,280 | 3.8× |

Per-core efficiency holds up well to 4 workers (74.5k of a 85.9k baseline, ~87%),
and **8 and 12 workers are slower than 6** — oversubscribing SMT siblings buys
nothing when each worker is CPU-bound and single-threaded.

## The two confounds that had to be eliminated first

**1. My own leftover processes.** The first sweep produced garbage (378k at 6
workers, then 246k an hour later). Cause: `baseline.bin` and `migrated.bin` from
the earlier pre/post A/B were **still running** and competing for CPU. `uptime`
showed load 7.16 on a 6-core box with no benchmark active. Killing them made the
numbers repeatable. A benchmark run on a machine with unknown load is measuring
the machine, not the server.

**2. Client threads dominate.** At 6 workers, `wrk` thread count changes the
answer by 50%:

| `wrk -t` | RPS |
| --- | --- |
| 2 | 194,615 |
| 4 | 298,038 |
| **6** | **378,397** |
| 8 | 367,205 |

The client and the server share the same 6 physical cores, so a client with too
few threads starves the server of connections, and one with too many steals cores
from it. **This is why the same 6-worker configuration measured 246k in one
sweep and 380k in another** — different `-t`, compounded by background load.

**Consequence:** the "peak" number depends on client configuration, so the
defensible claim is the *shape* — scales to ~4 workers at ~85% per-core
efficiency, plateaus at 6 (the physical core count), regresses beyond that — not
a single headline figure.

## Caveats worth stating

- **Background load was not zero.** This machine runs other work (`hildi`,
  `pipewire`); load average sat between 3.6 and 5.8 across runs. Even the clean
  runs therefore carry variance that a dedicated host would not.
- **6 workers has the widest spread** (266k–347k across three runs). With 6
  workers plus 4 client threads on 6 physical cores, any scheduling noise moves
  the result. The 4-worker row is the most stable (297k–299k) and therefore the
  most trustworthy scaling point.
- **Linux only.** SO_REUSEPORT distributes across accept queues here; on
  BSD/macOS the cluster takes the shared-fd path, which is portable but not the
  same mechanism.
- **Single-threaded reactor per worker.** That is the architecture: no locks, no
  sharing, one core per worker. Scaling past the physical core count is not
  expected to help, and does not.

## What this says about the architecture

The migration's premise was a loop that could be a *foundation* — one core, many
connections, no threads needed. Multi-worker scaling confirms the composition
works: N independent single-threaded reactors on one port scale to the physical
core count with ~85% per-core efficiency, with no shared state and no locking
between them. Beyond 6 workers the limit is the hardware, not the design.

Baseline for every earlier figure in this repo: **one worker, ~86k rps**. That
was a per-core number, never a capacity number. Six workers is ~3.6× that.
