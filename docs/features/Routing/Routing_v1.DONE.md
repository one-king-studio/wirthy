# Implementation Plan: Routing v1

**Related Specification:** `Routing_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

## Overview

One unit, `src/http/Wirthy.HttpRouter.pas`, plus its suite. The suite needs no socket
and no thread — the payoff the architecture doc promises for keeping routing in
`src/http`.

## Phase 0: The artifact chain

- [x] `FEATURE.md`
- [x] `SPEC.md`
- [x] `DONE.md` (this file)
- [x] Add the row to `docs/features/FEATURES.md`

## Phase 1: Types and a flat node store

- [x] **Add the test unit** to `uses` in `tests/WirthyTests.pas`
- [x] **Test**: `MatchesAStaticRoute`
- [x] **Implement**: `TRouteAction`, `TRouteParam`, `TRouteParams`,
      `TRouteMatch`, `TRouteNode`, `TRouter` over a flat `FNodes` array
- [x] **Test**: `MissesAnUnknownPath`

## Phase 2: Segments without allocating

- [x] **Test**: `TrailingSlashIsTheSameRoute`
- [x] **Implement**: `NextSegment` — empty segments discarded so `/users/` and
      `/users` cannot diverge
- [x] **Test**: `RootPathMatchesTheRootRoute`

## Phase 3: Parameters

- [x] **Test**: `BindsAPathParameter`
- [x] **Implement**: `:name` child bound as a slice
- [x] **Test**: `StaticBeatsParameter`
- [x] **Test**: `BindsAWildcardRemainder`
- [x] **Test**: `ParametersAreSlicesNotCopies`
- [x] **Test**: `TooManyParamsFailTheMatch`

## Phase 4: Method dispatch and 405

- [x] **Test**: `DistinguishesWrongMethodFromUnknownPath`
- [x] **Implement**: `Actions`/`HasAction` at the terminal; `Allowed` on a
      path-only match
- [x] **Test**: `AllowedNamesOnlyTheRegisteredVerbs`

## Phase 5: Registration guards

- [x] **Test**: `DuplicateRouteRaises`
- [x] **Test**: `PatternWithoutLeadingSlashRaises`
- [x] **Test**: `EmptyPatternRaises`

## Phase 6: Mounting

- [x] **Test**: `MountedRoutesAreFlattened`
- [x] **Implement**: append-only route log; `Mount` replays it under the prefix
- [x] **Test**: `MountAppliesThePrefixOnce`
- [x] **Test**: `MountingTwiceUnderDifferentPrefixesWorks`

## Phase 7: The property that justifies the trie

- [x] **Test**: `MatchCostIsIndependentOfRouteCount` — 1,000 noise routes
- [x] **Test**: `MatchAllocatesNothing`

## Phase 8: Gate

- [x] `make check` — 333 tests, leak check clean, isolation gate clean
- [ ] Wire the demo app's `if SliceEq` chain through the router — deferred, see
      Deviations
- [ ] Publish `rsMatched` from the reactor — deferred, see Deviations

## Files

```
src/http/Wirthy.HttpRouter.pas        the trie, matching, mounting
tests/TestHttpRouter.pas       19 tests, no socket
```

## Deviations from the specification

- **`THttpMethodSet` added.** The spec assumed one existed; it did not. Declared
  in `HttpRouter` rather than `HttpTypes`, because only routing needs it and the
  wire types should stay free of routing concerns.
- **`MethodName` removed in favour of `HttpTypes.VerbName`.** I wrote a second
  verb-name table before noticing one already existed — a duplicate that would
  have drifted. It also caused a compile error worth recording: **`TObject.MethodName`
  is a real method**, so a unit-level `MethodName` is shadowed inside any class
  method and the compiler resolves it to the RTL's reflection helper. Reuse the
  existing name; inventing a generic one collides.
- **`TRouter.Delete` shadows `System.Delete`.** Inside the class, `Delete(s, i, n)`
  resolved to the route-registration method. Qualified as `System.Delete`. This is
  the same class of trap as `MethodName` — short, generic method names on a class
  capture calls that look like RTL routines.
- **The demo app's dispatch is NOT yet routed.** The router is complete and
  tested, but swapping `WirthyServer.lpr`'s `if SliceEq` chain for a mounted
  router is an app-layer change that also needs `rsMatched` published from the
  reactor to be worth doing in one step. Left deliberately, and listed as the
  next task rather than claimed here.
- **`rsMatched` is still unreachable.** The router *can* answer "was a route
  selected", but the reactor has no router, so nothing publishes it yet. Recorded
  so the stage does not look implemented on the strength of this feature alone.
