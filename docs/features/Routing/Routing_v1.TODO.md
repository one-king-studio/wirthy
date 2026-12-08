# Implementation Plan: Routing v1

**Related Specification:** `Routing_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

## Overview

One unit, `src/http/HttpRouter.pas`. TDD: every behaviour below starts as a
failing test. The suite needs no socket and no thread — that is the payoff the
architecture doc promises for putting routing in `src/http`.

## Phase 0: The artifact chain

- [x] `FEATURE.md`
- [x] `SPEC.md`
- [x] Add the row to `docs/features/FEATURES.md`
- [x] Add `HttpRouter.pas` to the `TestArchitecture` order expectations (it lives
      in `src/http`, so no new directory)

## Phase 1: Types and a flat node store

- [ ] **Add the test unit** to `uses` in `tests/WirthyTests.pas`
- [ ] **Test** (red): `MatchesAStaticRoute`
- [ ] **Implement**: `TRouteAction`, `TRouteParam`, `TRouteParams`,
      `TRouteMatch`, `TRouteNode`, `TRouter` with a flat `FNodes` array
- [ ] **Test**: `MissesAnUnknownPath` — `PathMatched = False`

## Phase 2: Segments without allocating

- [ ] **Test**: `TrailingSlashIsTheSameRoute`
- [ ] **Implement**: `NextSegment` — walk a path yielding slices, discarding
      empty segments so `/users/` and `/users` cannot diverge
- [ ] **Test**: `RootPathIsASingleEmptySegment`

## Phase 3: Parameters

- [ ] **Test** (red): `BindsAPathParameter`
- [ ] **Implement**: `:name` child, bound as a slice into the request
- [ ] **Test**: `StaticBeatsParameter` — `/users/new` over `/users/:id`
- [ ] **Test**: `BindsAWildcardRemainder` — `*rest` keeps separators
- [ ] **Test**: `ParametersAreSlicesNotCopies` — pointer inside the path
- [ ] **Test**: `TooManyParamsFailsTheMatch`

## Phase 4: Method dispatch and 405

- [ ] **Test** (red): `DistinguishesWrongMethodFromUnknownPath`
- [ ] **Implement**: `Actions`/`HasAction` per terminal; `Allowed` filled on a
      path-only match
- [ ] **Test**: `AllowedNamesOnlyTheRegisteredVerbs`
- [ ] **Test**: `HeadIsNotImpliedByGet` (documented, not magic)

## Phase 5: Registration guards

- [ ] **Test**: `DuplicateRouteRaises`
- [ ] **Test**: `PatternWithoutLeadingSlashRaises`
- [ ] **Test**: `EmptyPatternRaises`

## Phase 6: Mounting

- [ ] **Test** (red): `MountedRoutesAreFlattened`
- [ ] **Implement**: the append-only route log plus `Mount` replaying it
- [ ] **Test**: `MountAppliesThePrefixOnce` — `/api` + `/users` ⇒ `/api/users`
- [ ] **Test**: `MountingTwiceUnderDifferentPrefixesWorks`
- [ ] **Test**: `RoutesAddedAfterMountAreNotVisibleToTheParent` (documented)

## Phase 7: The property that justifies the trie

- [ ] **Test**: `MatchCostIsIndependentOfRouteCount` — 1,000 irrelevant routes
      give the same result and do not change the hit
- [ ] **Test**: `MatchAllocatesNothing` — run a match with the arena active and
      assert `Used` is unchanged

## Phase 8: Gate and integration

- [ ] `make check` — tests + leak + isolation
- [ ] Wire the demo app's `if SliceEq` chain through the router (app-side; the
      reactor is untouched)
- [ ] Publish `rsMatched` from the reactor once a route is selected — closes the
      last declared-but-unreachable stage
- [ ] Update `FEATURES.md` with the test count

## Acceptance

- Every test in SPEC §8 exists and passes.
- `make check` green, tree clean, one commit.
- The demo app's dispatch has no `if SliceEq` chain left for routed paths.
