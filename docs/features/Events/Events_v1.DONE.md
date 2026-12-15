# Implementation Plan: Events v1

**Related Specification:** `Events_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Four units in dependency order, each testable before the next: framing (pure),
the local bus (no socket), the IPC transport (socketpair, no fork), then the
cluster (real fork). The order is deliberate — every layer is fully tested
without the layer above it, so a failure in the fork machinery cannot be
confused with a framing bug.

**Prerequisite already satisfied:** the supervisor must be a `TReactorCore`
application (`docs/design/supervisor-as-reactor.md`). The bus registers its fds
as externals on that reactor, so a polling supervisor would have nothing to
attach to.

## Implementation Tasks

### Phase 0: Setup

- [ ] **Create branch**: `feature/events/events`
- [ ] **Register the test units** in `tests/WirthyTests.pas` — `TestEventWire`,
      `TestEventBus`, `TestEventIpc`, `TestBusCluster`
- [ ] **Raise `CoreMaxExternal` 8 → 256** in `src/net/NetReactorCore.pas`, with
      the comment explaining that a supervisor watches one fd per worker and
      `ResolveWorkerCount` permits 256
- [ ] **Run** `make check`; the constant change alone must not break anything

### Phase 1: Framing (`EventWire`) — pure, no socket

- [ ] **Test**: `FrameRoundTripsEveryKind` — red
- [ ] **Test**: `TruncationIsNeedMoreAtEveryOffset` — a **loop** over every
      truncation point, not one case. This is the property the reader's retry
      loop depends on.
- [ ] **Test**: `TwoFramesDecodeTheFirstOnly` — consumed length is exact
- [ ] **Test**: `CorruptLengthIsAnErrorAndConsumesNothing`
- [ ] **Test**: `OverMaxFrameIsRefusedAtEncode`
- [ ] **Test**: `BinaryPayloadRoundTrips` — embedded NUL, high bytes
- [ ] **Test**: `EmptyPayloadRoundTrips`
- [ ] **Implement**: `FrameEncode`, `FrameDecode`
- [ ] **Note**: 4-byte little-endian length is **measured** as the right choice
      (`docs/research/bus-framing-measured.md`). Do not "simplify" to datagrams.

### Phase 2: The route index and the local bus — no socket

- [ ] **Test**: `RouteIndexCountsOnlyMatchingListeners` (including `'*'`)
- [ ] **Test**: `DuplicateSubscribeIsIdempotent`
- [ ] **Test**: `UnsubscribeStopsDelivery`
- [ ] **Test**: `RaisingListenerDoesNotStopTheNext` — counted, not propagated
- [ ] **Implement**: `TRouteIndex`
- [ ] **Test**: `LocalBusDeliversToSubscriber` (`bmInline`)
- [ ] **Test**: `DeferredBusDeliversNothingUntilPump` — the absence-of-work
      assertion; this is the one that fails if deferred delivery regresses to
      inline
- [ ] **Test**: `NoRouteCountsAndQueuesNothing`
- [ ] **Test**: `OverflowDropsOldestAndCounts`
- [ ] **Test**: `StatsReconcile` — `Published = Delivered + NoRoute + Dropped`
- [ ] **Implement**: `TLocalBus`
- [ ] **Note**: reuse `TBoundedQueue<TBusEvent>` from `src/async` for the
      deferred queue. It is already bounded, drop-oldest and drop-counted.

### Phase 3: The IPC transport — socketpair, no fork

Testable entirely with `fpSocketPair`, which is what makes this phase cheap. No
cluster, no processes.

- [ ] **Test**: `WorkerPublishReachesSupervisorListener`
- [ ] **Test**: `FanOutToSelf` — a worker publishing an event it subscribes to
      receives it back. An acceptance criterion in the FEATURE, deliberately.
- [ ] **Test**: `WorkerWithNoListenerIsNotWrittenTo` — assert the peer fd stays
      unreadable, which is stronger than counting bytes written
- [ ] **Test**: `SupervisorOwnListenerFires`
- [ ] **Test**: `NoListenersAnywhereWritesNothingAndCountsNoRoute`
- [ ] **Test**: `PartialWriteIsRetainedAndCompleted` — shrink `SO_SNDBUF`,
      publish a frame larger than it, assert the worker eventually receives the
      whole frame after `PumpOutboxes`
- [ ] **Test**: `OutboxOverflowDropsWholeFrames` — the frame AFTER a drop still
      decodes cleanly, proving no drop split a frame
- [ ] **Test**: `CorruptFrameClosesOnlyThatWorker`
- [ ] **Test**: `DrainStopsAtEagain`
- [ ] **Implement**: `TBusSupervisor` (fd per worker, reassembly, routing, outbox)
- [ ] **Implement**: `TWorkerBus` (publish, receive, hello)

      **The one design decision to get right:** the supervisor writes
      immediately and keeps only a **frame suffix** in the outbox on a partial
      write. `AddExternal` watches read interest only, so there is no write
      re-arm — and the outbox makes that unnecessary. Do not add core surface for
      write interest; the ceiling on the cost is one turn of latency for a worker
      that is already not keeping up.

### Phase 4: The cluster — implemented, tested without fork

- [x] **Implement**: socketpairs **before fork** in `TCluster.Run`; each side
      closes what it does not own
- [x] **Implement**: the supervisor registers each bus fd via `AddExternal`
- [x] **Implement**: the worker registers its own fd and sends `fkHello`
- [x] **Test**: `TestBusCluster` — 7 tests of the PAIR BOOKKEEPING, no fork

      **The fork tests are NOT written, and that is deliberate.** A forked
      fpcunit test is a hanging test: the child ends in `Halt` and the runner
      waits forever. So the suite asserts the part that is easy to get wrong and
      hard to see, through a public seam — the same approach
      `BuildWorkerReactor` gave the settings propagation:

      - `ChildKeepsExactlyOneEnd` — after the child closes what it does not own,
        exactly ONE descriptor in the whole table is open. The load-bearing one.
      - `ChildClosesEverySiblingPair`, `ChildClosesTheSupervisorEndOfItsOwnPair`,
        `CloseIsIdempotent`, `PairsAreDistinct`, `PairsAreCreatedForEveryWorker`

      **The fork test exists as an example: `examples/bus_cluster.pas`
      (`make bus-cluster`).** Two real workers, a real request to `/publish`
      makes whichever worker serves it publish, and each listener appends
      `<pid> <name> <payload>` to a file:

      ```
      lines: 2
        1906953 probe hello
        1906954 probe hello
      distinct pids: 2
      bus-cluster: OK - an event crossed a process boundary
      ```

      Two distinct pids is the proof; two lines total is fan-out to self.

      **Three things had to exist first, none of which did:**
      `TBusConfigure` (a worker could not subscribe at all — `TReactorConfigure`
      fires before the bus is created), `TCluster.DeadlineMs` (`--once-ms` never
      bounded a cluster run, and that hung `make check` once), and a joined
      recipe line so the backgrounded cluster and the driving `curl` share one
      shell.

      **The dying-worker criterion is now covered** — `DeadWorkerLinkIsRetiredOnEof`
      in `TestEventIpc`, and it found a real bug. `OnReadable` treated `N <= 0`
      as one event, but EOF (`N = 0`) and EAGAIN (`N < 0`) are different: an EOF
      fd stays READABLE for ever, so a dead worker's link would be dispatched on
      every loop turn and the supervisor would spin while writing into a pipe
      nobody reads. Now `N = 0` retires the link and the survivor is untouched.
      The test was verified to FAIL without the fix (expected -1, got 3).

      **A real bug this phase's test found:** there was NO supervisor-side close
      at all. The supervisor kept every worker end forever — meaning it held both
      halves of each pipe, so it held a writer open on its own reader and could
      never observe a worker dying. `CloseSupervisorEnds` is a separate step
      because the children must INHERIT the worker ends at fork, so the supervisor
      can only drop its copies afterwards.

### Phase 5: Benchmarks

- [x] **Verify** `make bus-bench` still ≥ 1.0M events/s after the
      `CoreMaxExternal` change — measured 1.40–1.73M across 2/4/8 pairs
- [x] **Add** a full-path benchmark: `examples/buspath_bench.pas`
      (`make buspath-bench`) — publish → frame → route → fan out → decode →
      pump, which `bus_bench.pas` explicitly does **not** cover
- [x] **Record** the figures in `docs/research/event-bus-ceiling.md`

      **Measured, release, 200,000 iterations:** 165,563 events/s, **~6,040 ns
      per round trip**, 0 dropped, 0 NoRoute, both listeners fired 200,000 times.
      The correctness counters matter as much as the timing — every event reached
      both listeners, so the figure is a real path rather than one that quietly
      no-ops. 6,040 ns is ~11× the 574 ns read-side floor, and that ratio is the
      useful number: a round trip is at least two writes and two reads.

### Phase 6: Docs and gates

- [x] Update `docs/design/supervisor-as-reactor.md`: the per-worker outbox bound
      (`BusOutboxLimit`, 64 KiB), the drop policy (whole frames, counted), the
      direct use of `TReactorCore`, and why SIGCHLD is still on a timer — all
      recorded as RESOLVED there
- [x] Update `FEATURES.md` status
- [x] **Run**: `make test SUITE=TestEventWire`, `TestEventBus`, `TestEventIpc`,
      `TestBusCluster` — 11, 14, 8, 7 tests
- [x] **Run**: `make check` — 840 tests, 0 failures, leak and isolation clean
- [x] Renamed this file to `Events_v1.DONE.md`

### What is still open, stated rather than implied

**One acceptance criterion has no test: "A worker that dies while holding a bus
fd does not stall delivery to the others."** The example does not kill a worker
mid-run. Everything else in the FEATURE is exercised — routing, fan-out to self,
at-most-once, the bound, the outbox, the fork, the pair bookkeeping.

**SIGCHLD is still reaped on a timer**, not through the self-pipe
`supervisor-as-reactor.md` describes. Recorded there with a `ponytail:` and an
upgrade path; reaping is not on the hot path.

## Dependencies & Ordering

### Must Complete Before Starting

- Phase 0's `CoreMaxExternal` change before Phase 4 — the supervisor cannot
  watch more than 8 fds until it is raised
- Phase 1 before Phase 3 — a transport cannot be tested without a frame
- Phase 2 before Phase 3 — the route index is shared by both transports
- Phase 3 before Phase 4 — the fork path must wrap a transport that already works

### Can Be Done in Parallel

- Phase 1 and Phase 2 are independent (framing vs routing)
- Phase 5's full-path benchmark can be written against Phase 2's local bus while
  Phase 3 is in progress

### Critical Path

1. `CoreMaxExternal`
2. Framing
3. Route index + local bus
4. IPC transport
5. Fork wiring
6. Benchmarks and docs

## Files to Create/Modify

### New Files

```
src/events/EventWire.pas
src/events/EventBus.pas
src/events/EventIpc.pas
tests/TestEventWire.pas
tests/TestEventBus.pas
tests/TestEventIpc.pas
tests/TestBusCluster.pas
examples/seqcost_bench.pas     (already added; the framing evidence)
```

### Modified Files

```
src/net/NetReactorCore.pas        (CoreMaxExternal 8 -> 256)
src/server/ServerCluster.pas      (socketpairs before fork; supervisor reactor)
tests/WirthyTests.pas             (the four test units)
docs/features/FEATURES.md         (status)
docs/design/supervisor-as-reactor.md  (outbox bound and drop policy, recorded)
Makefile                          (a bus full-path bench target)
```

## Success Criteria

- [ ] All tasks checked; every acceptance criterion maps to a passing test
- [ ] `make check` green (tests + leak gate + isolation)
- [ ] `make bus-bench` ≥ 1.0M events/s
- [ ] `EventBus` has no `uses` of `net` or `server`
- [ ] The same application code runs at `--workers 1` and `--workers N`

## Notes & Considerations

- **The framing decision is measured, not aesthetic.** `SOCK_SEQPACKET` removes
  the prefix and the reassembly state and is **1.75× slower** (1002 vs 574
  ns/event) because a datagram costs an skb allocation per message. If a future
  reader proposes it, point them at `docs/research/bus-framing-measured.md`
  before they re-run the experiment.
- **At-most-once must stay visible.** The API returns False on a drop rather than
  raising, `Stats` separates `Dropped` from `NoRoute`, and the totals reconcile.
  The queue is the escalation path named in the FEATURE; the bus must not drift
  toward reliability it does not have.
- **Supervisor listeners dispatch, they do not compute.** There is one delivery
  loop for every worker; a slow listener stalls all of them. Convention now,
  offload pool later.
- **Record the deviation if any.** The outbox design in particular is a
  consequence of `AddExternal` being read-only, and if that changes the spec
  should say so rather than silently retaining a workaround.
