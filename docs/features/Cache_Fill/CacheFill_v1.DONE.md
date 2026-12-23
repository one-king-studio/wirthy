# Implementation Plan: Cache Fill v1

**Related Specification:** `CacheFill_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Task breakdown for the fill gate (`TCacheFill`, `src/cache/Wirthy.CacheFill.pas`).
Tasks are checkboxes; each implementation task started with a failing test.

**Built, 2026-12-23.** One unit and one colocated test unit. `make check` green,
**1175 tests** (was 1153; +22), leak gate and all three isolation gates
included. The RESP surface is unchanged — no new command.

## What was built

| Unit | What it is |
| --- | --- |
| `Wirthy.CacheFill` | `TCacheFill` — the fill gate. An array of open fills, each with an owned key copy, its own absolute deadline, and a waiter list of `(Slot, DeadlineMs)`. `BeginFill` decides leader / waiter / refused; `Complete` / `Fail` answer every waiter and close the fill; `Abandon` drops a closed connection's waiter; `Expire` is the per-turn sweep; `InFlight` / `WaiterCount` / `OpenFills` / `Stats` are the read-only side. |
| `Wirthy.CacheFill.Test` | 22 tests, colocated. No socket, no reactor, no sleep — the clock is injected and the wake is a recorded call. |

### The decisions that shaped the code

- **The gate is pure bookkeeping.** `Wake` is nil in every test and every
  transition still happens. The unit's only dependencies are `Wirthy.Slice` and
  `Wirthy.CacheStore` (for the clock type), so it stays inside the `cache`
  closure and `make cache-isolation` still passes.
- **The hit path never calls the gate.** A `Get` hit is answered by the store;
  `BeginFill` runs on a miss only. That is what keeps the existing `/cache`
  benchmark rows untouched and the gate off the hot path.
- **A fill holds keys, never values.** The leader writes into `TCacheStore` and
  then calls `Complete`; a woken waiter reads the value from the store through
  the ordinary `Get`. The pairing test
  (`TheLeaderStoresTheValueAndTheWaiterReadsItFromTheStore`) pins this.
- **The table is an array, linearly scanned** (SPEC decision 12). The HIT path
  never scans it and open fills are few; the stated upgrade path is the store's
  own bucket shape if a profile ever shows the scan.
- **Consistent before any wake fires.** `Complete`, `Fail`, `Expire` and
  `ExpireFill` remove the entry (or detach the waiter list) *before* calling the
  wake handler, so a handler that re-enters the gate sees a settled table —
  `AWakeHandlerMayReEnterTheGate` proves it.
- **A full table is not a refusal for a key already being filled.** The fill
  lookup is checked BEFORE the `MaxFills` bound (the mutation check below shows
  what inverting that does).

### Two honesty checks (both mutation-tested)

1. **Lazy expiry** — disabled the `DeadlineMs <= Now` branch: `BeginFillLazilyExpiresAnOverdueFill`
   failed (`expected cfLeader, got cfWaiter`). The test can fail.
2. **Bound-before-lookup** — moved the `MaxFills` check above the fill lookup:
   `TheFillTableFullAnswersRefusedAndChangesNothing` and
   `ARefusedKeyThatIsAlreadyBeingFilledIsStillAwaiter` both failed. The tests
   can fail.

## Implementation Tasks

### Phase 1: Setup & Foundation

- [x] **Feature directory**: `docs/features/Cache_Fill/` — FEATURE, SPEC, TODO
- [x] **Types** in `src/cache/Wirthy.CacheFill.pas`:
      `TCacheFillRole`, `TCacheFillOutcome`, `TCacheFillWake`, `TCacheFillConfig`,
      `TCacheFillStats`, `TCacheFillWaiter`, `TCacheFillEntry`,
      `CacheFillDefaultDeadlineMs`, `CacheFillMaxFills`
- [x] **Add the test unit** to `tests/WirthyTests.pas`
      (`Wirthy.CacheFill.Test`)

### Phase 2: Core Implementation

- [x] **Test**: `AFirstCallerIsTheLeader`
- [x] **Implement**: the fill table, `BeginFill` absent-key path, `InFlight`,
      `OpenFills`
- [x] **Test**: `ASecondCallerForTheSameKeyIsAwaiter`,
      `ADifferentKeyGetsItsOwnFill`
- [x] **Implement**: the waiter list, `WaiterCount`
- [x] **Test**: `CompleteAnswersEveryWaiterOnceAndClosesTheFill`,
      `CompleteWithNoWaitersStillClosesTheFill`,
      `AfterCompleteANewCallerIsTheLeader`
- [x] **Implement**: `Complete`
- [x] **Test**: `FailAnswersEveryWaiterAndLetsTheNextCallerRetry`,
      `FailOnAKeyWithNoFillIsANoOp`
- [x] **Implement**: `Fail`
- [x] **Test**: `AbandonRemovesOnlyThatWaiter`,
      `AbandonOfASlotThatIsNotWaitingIsFalse`, `AbandonDoesNotAbortTheFill`
- [x] **Implement**: `Abandon`

### Phase 3: Deadlines, the bound, and the copy rule

- [x] **Test**: `ExpireAnswersAWaiterWhoseDeadlinePassed`,
      `ExpireClosesAFillWhoseDeadlinePassed`, `ExpireDoesNothingBeforeTheDeadline`
- [x] **Implement**: `Expire`
- [x] **Test**: `BeginFillLazilyExpiresAnOverdueFill`
- [x] **Implement**: lazy expiry inside `BeginFill`
- [x] **Test**: `TheFillTableFullAnswersRefusedAndChangesNothing`,
      `ARefusedKeyThatIsAlreadyBeingFilledIsStillAwaiter`
- [x] **Implement**: the `MaxFills` bound, `cfRefused`, `Refusals`
- [x] **Test**: `AKeyWithACopyOutlivingTheCallerIsStillFound`
- [x] **Implement**: the owned key copy

### Phase 4: The wake contract and the counters

- [x] **Test**: `AWakeHandlerMayReEnterTheGate`
- [x] **Implement**: consistent-before-wake ordering
- [x] **Test**: `StatsCountEveryTransition`
- [x] **Implement**: every counter
- [x] **Test**: `DestroyWithOpenFillsIsLeakClean`
- [x] **Implement**: `Destroy` releases key copies and waiter lists
- [x] **Test**: `TheLeaderStoresTheValueAndTheWaiterReadsItFromTheStore`

### Phase 5: Documentation & validation

- [x] **Grep gate**: no `TCriticalSection`, `TThread`, `TEvent`, `SyncObjs` in
      `Wirthy.CacheFill.pas`
- [x] **Doc comments** on the public interface
- [x] **Update the SPEC** — no divergence: the implementation matches it
- [x] **Update `docs/features/FEATURES.md`** — the `Cache_Fill` row
- [x] **Run**: `make test SUITE=TCacheFillTest`
- [x] **Run**: `make test`
- [x] **Run**: `make test-leak`
- [x] **Run**: `make check` — **1175 tests, all gates green**

### Phase 6: The consumer (separate deliverable, NOT done)

Tracked as its own task. Needs the park-awaiting seam first:

- [ ] `IProtocolHost.ParkAwaiting` (or an equivalent) — park a slot with nothing
      submitted, and a way for the app to resolve it
- [ ] an offload outcome the app can see, so a leader can store the body into
      `FCache` and `Complete` the fill
- [ ] `ActCachedSlow` in `apps/server/WirthyServer.lpr`, registered
      `FRouter.Get('/cached-slow', …)`, and the two `scripts/bench.sh` rows
- [ ] The doc says: the "database" is a Sleep across three queries (it prices
      the cache's contribution, not a query's variance), and that
      **N concurrent misses pay the producer once** — the gate, priced

## Deviations from the spec

- **One, and it is in the spec's favour.** `TWorkItem`, `TWorkPool` and the
  HTTP reactor are untouched: the gate was written with no dependency on
  `src/work` or `src/net`, so the consumer (Phase 6) is genuinely additive.
- **`Abandon` does NOT fire a wake.** The spec's *Output guarantees* says a
  waiter is answered "by `Complete`, `Fail`, `Expire`, or not at all if
  `Abandon` removed it first" — so dropping the waiter and firing nothing is the
  contract. (The first draft fired a wake; it was removed.)
- **A waiter's deadline is separate from the fill's.** The spec allows a caller
  to pass its own absolute deadline; `ExpireAnswersAWaiterWhoseDeadlinePassed`
  pins that a short waiter is released while the fill stays open for the leader.

## Files created/modified

```
docs/features/Cache_Fill/FEATURE.md
docs/features/Cache_Fill/CacheFill_v1.SPEC.md
docs/features/Cache_Fill/CacheFill_v1.DONE.md
src/cache/Wirthy.CacheFill.pas          NEW
src/cache/Wirthy.CacheFill.Test.pas     NEW
tests/WirthyTests.pas                   (uses: + Wirthy.CacheFill.Test)
docs/features/FEATURES.md               (+ the Cache_Fill row)
```

## Success criteria

- [x] All tasks above checked (except the separately-tracked consumer)
- [x] Every FEATURE acceptance criterion maps to a passing test
- [x] `make check` passes — 1175 tests, leak gate, all isolation gates
- [x] No lock, no thread, no `TThread` in the unit
- [x] The RESP surface is unchanged

## Notes & Considerations

- **The gate is not on the hit path.** Nothing in `TCacheStore` calls it; a
  consumer must call `BeginFill` only on a miss. That is why the existing cache
  benchmark numbers are unchanged by this commit.
- **Per process, not global.** `--workers 4` can fill one key four times. The
  SPEC states this; a cluster-wide gate is a future consideration.
- **`Expire` fires wakes after the table is settled.** A handler that re-enters
  the sweep would otherwise see the array shift under it; that ordering is
  deliberate and is what makes `AWakeHandlerMayReEnterTheGate` pass.
