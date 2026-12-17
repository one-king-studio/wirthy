# Implementation Plan: Request Lifecycle v1

**Related Specification:** `Request_Lifecycle_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

## Overview

The type was already implemented and green (9 unit tests) before this feature had
an artifact chain — it had been built ahead of its specification. This phase
supplied the chain and then wired the type into the reactor, which is what makes
the completion invariant true outside tests.

## Phase 0: The artifact chain

- [x] `FEATURE.md` — objective, acceptance criteria, risks, out-of-scope
- [x] `SPEC.md` — the type contract and the normative reactor transitions
- [x] `DONE.md` — this file
- [x] Add the row to `docs/features/FEATURES.md`

## Phase 1: The type (`src/http/Wirthy.HttpLifecycle.pas`)

- [x] `TRequestStage`, `StageName`
- [x] `TStageListener`, `TLifecycle` with `Subscribe`/`Advance`/`Finish`/`SetTerminal`
- [x] `Finish` broadcasts before completing, is idempotent, runs the hook once
- [x] Destructor backstop broadcasts `rsCompleted` and completes
- [x] `Attach` — an anchored subscription the lifecycle owns
- [x] 9 unit tests

## Phase 2: Reactor wiring (`src/server/Wirthy.ServerHttpReactor.pas`)

- [x] **Test**: `LifecycleObservesAServedRequest`
- [x] `HttpLifecycle` in `uses`; `FRequestLifecycles: array of TLifecycle`
- [x] `EnsureLifecycle` — creates only when an observer is assigned
- [x] `AdvanceStage` / `FinishLifecycle` — null-safe
- [x] `ServeRequests` — `rsReceived` after a successful parse, and after a
      rejection (400), because that response uses the same write path
- [x] `rsResponded` after `BuildResponseFrom` / `BuildResponse`, and after
      `ServeFromFile` succeeds
- [x] 5 unit + 5 socket tests

### Phase 2b: The offload path

- [x] **Test**: `LifecycleReportsFollowupForOffloadedWork`
- [x] `rsFollowup` after `Submit` — the work now outlives the response
- [x] `rsResponded` from `DrainWork`, **after** the `csWaiting` state guard

## Phase 3: The invariant under failure

- [x] **Test**: `LifecycleCompletesOnARejectedRequest`
- [x] **Test**: `LifecycleCompletesWhenTheClientDisconnects`
- [x] **Test**: `LifecycleIsPerRequestNotPerConnection` — two requests on one
      keep-alive connection yield TWO complete lifecycles
- [x] `Finish` at the `OnWritable` flush-complete point (keep-alive branch)
- [x] `Finish` in `ReleaseSlot` — the funnel for every close path

## Phase 4: Gate and measurement

- [x] `make check` — tests + leak check + isolation, all green
- [x] `/health` at c=50, release build: **113,821 rps** vs 114,947 before (1%,
      within run-to-run noise), with `OnStage` unassigned
- [x] Update `FEATURES.md`

## Files

```
src/http/Wirthy.HttpLifecycle.pas            the type (+ Attach)
src/server/Wirthy.ServerHttpReactor.pas      per-slot lifecycles and the transitions
tests/TestHttpReactor.pas             TStageRecorder + 5 socket tests
docs/features/Request_Lifecycle/      this chain
```

## Deviations from the specification

- **`Finish` runs in two places, not one.** The first draft put it only in
  `ReleaseSlot`, reasoning that every close path funnels through it. True for a
  disconnect, a timeout and a write error — and wrong for **keep-alive**, where
  the socket stays open and `ReleaseSlot` is not reached until the client hangs
  up, leaving a completed request unfinished for the life of the connection. A
  test (`LifecycleIsPerRequestNotPerConnection`) pins the corrected rule: a
  request finishes when its response is fully on the wire. `ReleaseSlot` keeps
  its `Finish` for the paths that never reach a flush.
- **`Attach` added to the type.** `TClosureSubscription.Destroy` frees its lock
  and does **not** fire the unsubscribe action, so discarding the `ISubscription`
  returned by `Subscribe` happens to keep the observer attached — correct today
  by accident, wrong the moment the library makes destruction unsubscribe. The
  lifecycle now holds the subscription for its own lifetime, and the intent is
  stated in the type rather than depending on that detail.
- **No lifecycle at all when nobody observes.** The first version created a
  `TLifecycle` per request, which is a `TSubject` plus a `TCriticalSection` —
  a mutex init and two allocations per request to serve nobody, on the exact hot
  path that was measured at 114,947 rps. `EnsureLifecycle` now returns `nil`
  when `OnStage` is unassigned. The invariant exists because an uncompleted
  subject leaks its subscribers; with no subscriber there is nothing to leak.
- **`AwaitCompletions` added to the test harness.** The first version waited on a
  raw stage count, which returns after `rsReceived` — so the assertion read a
  half-finished lifecycle and three tests failed spuriously. Waiting on the
  condition being asserted is the fix.
- **`rsMatched` and `rsHandling` are never advanced.** Both are declared and
  documented, but routing does not exist yet, so nothing can legitimately publish
  them. They become reachable with the `Routing` feature.
