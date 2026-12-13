# The supervisor's bus ceiling

**Hypothesis under test:** because the bus is a local, unencrypted, length-prefixed
call, one supervisor draining it can absorb more events than N workers can
collectively produce.

**Verdict: true for modest event rates, false if each request emits many events.**
The supervisor has a hard ceiling of roughly **1.5 million events/second**, and it
does not scale with worker count.

## Method

`build/bench/bus_ceiling.pas` — a `TReactorCore` loop with **no listener**
(`Listen` is never called, so `FListenFd` stays -1 and the tag-0 accept branch
never fires), reading N `socketpair(AF_UNIX)` fds via `AddExternal`, parsing
4-byte-length-prefixed 16-byte frames, and counting them. That is the
supervisor's per-event cost and nothing else.

Writers are deliberately blocking, so if the reader falls behind the writers
stall and total throughput drops — the failure mode under test.

**Not measured:** the listener invocation itself (a callback in the same loop,
same cost class), and cross-server P2P (out of scope).

## Result

4 seconds per row, release-ish build (`-O2 -Crtio`):

| Pairs | Dispatched | Events/s | Per reader |
| --- | --- | --- | --- |
| 1 | 3,534,996 | 883,749 | 883,749 |
| 2 | 7,011,804 | **1,752,951** | 876,475 |
| 4 | 5,855,563 | 1,463,890 | 365,972 |
| 6 | 5,911,521 | 1,477,880 | 246,313 |
| 8 | 5,921,660 | 1,480,415 | 185,051 |

## Reading it

Two ceilings, and the table shows both:

- **Writer ceiling ≈ 880k/s each.** At 1 and 2 pairs the per-reader rate is
  identical (883,749 vs 876,475), which means the reader was *not* the limit —
  the writer thread was.
- **Reader (supervisor) ceiling ≈ 1.5M/s total.** At 4, 6 and 8 pairs the total
  pins at ~1.47M while per-reader collapses (366k → 246k → 185k). The single
  reader loop is now the bottleneck, and adding readers only divides a fixed
  budget.

So the supervisor costs roughly **675 ns per event**, and that figure is
independent of N. Two pairs is the peak because 2 × 880k just fits under the
1.5M reader ceiling; beyond that the writers queue against a reader that cannot
go faster.

## What this means for the design

The supervisor is **one thread on one core**. The workers are N processes on N
cores. So the two sides scale differently:

| | Scales with cores? |
| --- | --- |
| Worker production | **yes** — N single-threaded reactors |
| Supervisor absorption | **no** — fixed ~1.5M/s |

The hypothesis is therefore true only while aggregate worker event rate stays
under ~1.5M/s. Concretely, against the measured `/health` rate of ~86k req/s per
worker:

| Events per request | 6 workers emit | vs 1.5M ceiling |
| --- | --- | --- |
| 1 | 516k/s | OK — 35% of ceiling |
| 3 | 1.5M/s | **at the ceiling** |
| 10 | 5.2M/s | **3.5× over** |

**So the bus is free headroom for a few events per request, and a bottleneck if
every request emits many.** That is the honest boundary, and it is worth
design-time attention rather than discovering it in production.

### It also means the supervisor is a single point of throughput

Not just of failure. If it cannot keep up, every application built on the bus
inherits the limit — and unlike the reactor, it cannot be scaled by adding a
worker. This is why the **supervisor-side filter** decision matters: filtering in
the supervisor is cheap when it *drops* an event early (one comparison, no
listener invocation) and expensive when it *dispatches* one. Topic matching
before invocation is therefore not an optimisation, it is the mechanism that
keeps the ceiling meaningful.

### And the number is a floor, not the real ceiling

This probe parses and counts. It does not invoke listeners, allocate context, or
serialise anything. A real listener doing work costs more than 680 ns, so the
practical ceiling is **lower** than 1.5M/s.

The mitigation that follows: listeners in the supervisor must be small and hand
real work to the offload pool. That is the same discipline the reactor already
enforces for handlers, applied one layer up.

## Reproducing

```sh
make bus-bench        # builds examples/bus_bench.pas and sweeps 1/2/4/8 pairs

# or one configuration at a time:
./build/debug/bin/bus-bench 4 4
```

The probe lives in `examples/bus_bench.pas` with a `make bus-bench` target,
because this measurement is load-bearing for the events feature rather than a
one-off. The second argument is seconds.
