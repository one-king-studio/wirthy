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

### Phase 4: The cluster — real fork

- [ ] **Test**: `TwoWorkersExchangeAnEvent`
- [ ] **Test**: `DeadWorkerDoesNotStallTheSurvivor`
- [ ] **Test**: `EachWorkerHoldsExactlyOneBusFd` — assert by fd count, which is
      what catches a leaked end
- [ ] **Implement**: socketpairs **before fork** in `TCluster.Run`; each side
      closes what it does not own
- [ ] **Implement**: the supervisor registers each bus fd via `AddExternal`
- [ ] **Implement**: the worker registers its own fd and sends `fkHello`

### Phase 5: Benchmarks

- [ ] **Verify** `make bus-bench` still ≥ 1.0M events/s after the
      `CoreMaxExternal` change — this is the regression gate for Phase 0
- [ ] **Add** a full-path benchmark: publish → route → deliver, which the
      existing `bus_bench.pas` does **not** cover (it measures the read side
      only, and says so)
- [ ] **Record** the figures in `docs/research/event-bus-ceiling.md` as the
      practical number, keeping 675 ns as the floor it is

### Phase 6: Docs and gates

- [ ] Update `docs/design/supervisor-as-reactor.md`: the per-worker outbox bound
      and drop policy were left undecided there; record what this implements
- [ ] Update `FEATURES.md` status
- [ ] **Run**: `make test SUITE=TestEventWire`, `TestEventBus`, `TestEventIpc`,
      `TestBusCluster`
- [ ] **Run**: `make check`
- [ ] Rename this file to `Events_v1.DONE.md`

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
