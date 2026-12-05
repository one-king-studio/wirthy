# Implementation Plan: Arena Allocator v1

**Related Specification:** `Arena_Allocator_v1.SPEC.md`
**Related Feature:** `../FEATURE.md`

## Overview

A bump allocator in `src/support`, the leaf-most piece the request model and the
reactor's connection table both build on. TDD: each behaviour is a failing test
first.

## Phase 1: Setup & Foundation

- [x] **Add the test unit** to `uses` in `tests/WirthyTests.pas`
- [x] **Define the type** `TArena` (a plain POD record with methods) and
      `EArenaExhausted` in `src/support/SupportArena.pas`

## Phase 2: Core Implementation

- [x] **Test**: `AllocationsAreSequentialAndNonOverlapping` - fails (red)
- [x] **Implement**: `Init` + `Alloc` bump pointer - passes (green)
- [x] **Test**: `EveryPointerIsAligned`
- [x] **Implement**: alignment rounding in `Alloc`
- [x] **Test**: `ResetReclaimsEverythingAndKeepsHighWater`
- [x] **Implement**: `Reset`
- [x] **Test**: `AllocZeroedIsZeroIncludingPadding`
- [x] **Implement**: `AllocZeroed`
- [x] **Test**: `FreshArenaReportsZeroUsed`
- [x] **Implement**: `Used`, `HighWater`, `Capacity`

## Phase 3: Failure Modes

- [x] **Test**: `ExhaustionRaisesTypedError`
- [x] **Implement**: the capacity check and `EArenaExhausted`
- [x] **Test**: `GrowableDoublesInsteadOfFailing`
- [x] **Test**: `GrowPreservesLiveData`
- [x] **Implement**: growable growth (new block, copy used prefix, free old)
- [x] **Test**: `RejectsNonPositiveCapacity`
- [x] **Test**: `RejectsCapacityAboveCeiling`
- [x] **Test**: `RejectsZeroSizeAllocation`
- [x] **Test**: `AllocBeforeInitRaises`
- [x] **Test**: `DoneIsIdempotent`

## Phase 4: Verification

- [x] **Test**: no leak under `make test-leak`
- [x] **Verify**: `mem-probe` still reports <= 240 B/connection
- [x] **Verify**: `make check` green
- [x] Rename this file to `Arena_Allocator_v1.DONE.md`
- [x] Add the row to `docs/features/FEATURES.md`

## Files

```
src/support/SupportArena.pas        the unit
tests/TestSupportArena.pas          the suite
tests/WirthyTests.pas               (add TestSupportArena to uses)
```

## Deviations from the specification

- **`New` renamed to `Alloc`, and `NewRecord` dropped.** `New` reads as the
  System procedure at a call site (`A.New(16)` vs `A.Alloc(16)`), and
  `NewRecord` was a duplicate of `AllocZeroed` - a second name for one
  behaviour. Deletion over addition.
- **`CheckReady` added as a private helper.** Both `Alloc` and `AllocZeroed`
  need the same two preconditions; the shared guard is smaller than two copies
  and keeps the error messages identical.
