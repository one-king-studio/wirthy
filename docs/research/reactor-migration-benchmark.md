# The migrated loop, measured

`TReactor` now runs on `TReactorCore`. This records what the migration cost or
gained, measured **back-to-back on the same machine**, and — just as important —
what this measurement cannot tell you.

## Method

Release build, `ab -k -n 40000`, `/health`, nothing else running, both builds
measured in the same session minutes apart. The baseline is the pre-migration
server (`HEAD`); the candidate is the migrated one. Same ports range, same host.

## Result: parity, inside the noise

| Concurrency | Baseline | Migrated |
| --- | --- | --- |
| c=50 | 96,027 | 99,997 |
| c=200 | 102,000 | 99,866 |
| c=400 | 99,696 | 96,061 |

**Run-to-run noise is larger than the differences.** Three repeats of the
migrated build:

| Concurrency | Repeats | Spread |
| --- | --- | --- |
| c=50 | 92,638 / 98,825 / 100,165 | **7.5k (8%)** |
| c=400 | 97,666 / 98,022 / 97,489 | 0.5k (0.5%) |

So the honest reading at c=50 and c=200 is **no measurable difference**. At c=400
the migrated build sits slightly lower than the baseline in this session
(96.1k vs 99.7k) but the c=400 repeat spread is tight (97.5k–98.0k), which would
make that gap look real — except for the confound below, which says neither
number is trustworthy as a statement about the loop.

## The confound: this is client-bound

Per the methodology this project already learned the hard way (*if server CPU
isn't saturated, you are measuring the client*):

```
ps -o pcpu= -p <server>    →     7.4
```

The server is at **7.4% CPU** while `ab` struggles. At ~100k rps on this
hardware, `ab` is the bottleneck, not the reactor. **This measurement cannot
distinguish the two loops**, because neither is being stressed by it.

That is not a failed benchmark, it is the correct conclusion from it: the
migration did not make the server slower in any way `ab` can see, and `ab` is not
the instrument that would find a difference either way.

## What this does not say

- It does not say the core is faster. The earlier spike measurement
  (`reactor-core-benchmark.md`) compared the *spike* (no router, no container, no
  lifecycle) against the full server, and found a gap that grew with concurrency.
  That gap was between two different **feature sets**, and this migration changes
  neither feature set.
- It does not exercise the paths the migration actually rewrote: TLS handshakes,
  the offload pool, outbound (`--proxy`), or protocol upgrade (`wss://`). Those
  were verified for **correctness**, separately, not for throughput.

## What the migration did buy

Not throughput — structure, and one real bug:

1. `src/server` no longer owns a loop, so a cache or any other protocol can be
   built on `TReactorCore` at `src/net` without depending on HTTP.
2. The proxy path was **crashing the reactor** on this codebase
   (`epoll_ctl(MOD) → ENOENT`, a stale registration map after an outbound socket
   was closed without unwatching). It only reproduced with an outbound call plus
   fd-number reuse, which is why 659 tests and every prior `/health` benchmark
   missed it. It is fixed in two places: the core un-watches before closing, and
   `Watch` now recovers from a stale map by retrying with `ADD`.

## If you want a number that means something

Saturate the server first, then measure. Options: raise concurrency until server
CPU pins a core; use a benchmark client that is not `ab` (`scripts/wsbench.py`
for frames, `scripts/tlsload.py` for TLS); or measure the paths the migration
touched — TLS handshake rate and proxy throughput — where the client is much less
likely to be the limit.
