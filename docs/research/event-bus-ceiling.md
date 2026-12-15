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
worker. That is what makes the **supervisor-side filter** the right place for
routing, despite the argument below having gone both ways.

The deciding frame is that **routing is not processing**. A topic match against
a listener index is a lookup; it does not run user code. Done well it is a hash
probe or a trie walk — the same shape as `HttpRouter`'s measured **104 ns/match,
flat from 7 to 10,000 routes** — which is an order of magnitude under the 675 ns
it already costs to read the event off the socket. Filtering on the worker
instead would require the supervisor to write every event to every worker, so an
N-worker deployment pays N writes per event to let N workers each read and
discard most of them.

Memory is the exchange rate, and it is favourable here: an index of
event-name → listener-slots is small and rebuilt at boot. Paying a few hundred KB
in the supervisor to keep the fan-out at one write per interested worker is worth
it. This is a deliberate exception to the project's memory discipline, scoped to
routing only.

What must NOT happen in the supervisor is **processing**: a listener that does
real work stalls delivery for every worker, because there is one delivery loop.
Supervisor listeners dispatch; they do not compute.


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

## The full path, measured (publish → route → deliver)

The ceiling above is the supervisor's **read side only** — the probe parses and
counts frames. It does not include the frame encode, the write, the
supervisor's reassembly, the route lookup, the fan-out decision, the second
encode, the write back, the worker's decode, or the deferred pump.

`examples/buspath_bench.pas` (`make buspath-bench`) covers that whole path. One
socketpair, one worker, one supervisor, one listener — the smallest
configuration that exercises every step. Release build, 200,000 iterations,
publish and drain interleaved one-for-one:

| Metric | Value |
| --- | --- |
| events/s | **165,563** |
| ns/event | **~6,040** |
| dropped / NoRoute | 0 / 0 |
| supervisor listener fired | 200,000 |
| worker listener fired | 200,000 |

**6,040 ns is ~11× the 574 ns read-side floor**, and that ratio is the useful
number: the framing and the syscalls are a small part of the cost. One
request/response pair of unix-datagram syscalls costs about 1.2 µs before any
of the bus logic runs, and a publish-plus-deliver round trip is at least two
writes and two reads.

Read it as the **round-trip cost of a publish that is also delivered to the
publisher**, which is what the benchmark does (fan-out to self is deliberate).
A one-way publish to a *different* worker is cheaper, and a publish with no
listener is cheaper still — it is dropped at the routing decision with no write.

The correctness counters matter as much as the timing: every event reached both
listeners and nothing was dropped, so the figure is a real path rather than a
path that quietly no-ops.

**So the honest statement is:** ~165k events/s through the full path in one
process pair, ~1.4M/s for the supervisor's read ceiling in isolation, and 675 ns
as the floor the design was budgeted against. The gap between them is the price
of doing the work rather than measuring the easiest slice of it.
