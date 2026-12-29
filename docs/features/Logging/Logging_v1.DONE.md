# Implementation Plan: Logging v1

**Related Specification:** `Logging_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)
**Library half:** [`docs/features/Log_Core/`](../Log_Core/Log_Core_v1.DONE.md)

> **Split from one chain into two on 2026-12-29.** This chain carries the
> application phases — the container accessor, the service and the facade, the
> call sites, and the wiring. The library phases (types, dispatcher, sinks,
> fire-and-forget) and their measurements are in `Log_Core`.

## Overview

Three units, in dependency order: the container accessor, then the pure library,
then the service and facade. Each implementation task started with a failing
test. Order matters here beyond habit: the facade cannot be tested until the
accessor exists.

## Implementation Tasks

### Phase 0: Setup

- [x] Register the test units in the `uses` clause of `tests/WirthyTests.pas` —
      FPC does not auto-link test units, so a test that never runs looks like a
      test that passed.

### Phase 1: The container accessor (smallest, unblocks the facade)

- [x] **Test**: `CurrentIsNilBeforeBoot` — red first (5 × `Identifier idents no
      member "Current"`)
- [x] **Implement**: `TServiceContainer.Current`, set in `Boot`, cleared in
      `Shutdown` **only if still this container**
- [x] **Test**: `BootSetsCurrentAndShutdownClearsIt`
- [x] **Test**: `ShutdownOfAnotherContainerDoesNotClearCurrent` — the guard the
      "only if" rule exists for
- [x] **Run** `make test SUITE=TContainerTest`; 27 tests, 0 failures

      **Two FPC traps hit** (both in `fpc-gotchas.md`): `class var` must be
      declared **after** every instance field in the same section; and a `class
      function` body needs the real `class` keyword.

### Phase 2: The service and the facade — DONE

- [x] **Define** `TLogConfig`, `TLogSinkKinds`, `TLogService`, `TLog`
- [x] **Test**: `FacadeIsInertWithNoContainer` — before any boot, and must not
      fault
- [x] **Test**: `FacadeIsInertAfterShutdown` — the `finalization` case, which is
      the one that would turn a clean exit into a crash
- [x] **Implement**: the facade's cached dispatcher (`FActive`), and its
      clearing on the service's `Shutdown` — guarded by
      `if FActive = FDispatcher`, the same "only if still mine" rule
      `TServiceContainer.Current` uses
- [x] **Test**: `FacadeReachesTheServiceDispatcher` — asserts it is the SERVICE's
      dispatcher, not a second one, which would mean two sink sets
- [x] **Test**: `ServiceIsSingleton` — two resolves, same instance
- [x] **Test**: `FacadeDeliversAsyncAndDrains` — the reactor's path, through the
      facade, so the wiring is covered and not just the dispatcher
- [x] **Implement**: `LogConfigFromStore` — level, sink list, file path, mode
- [x] **Test**: `ConfigDefaultsToWarn`, `ConfigReadsLevelAndSinks`,
      `ConfigRejectsUnknownLevel`, `ConfigRejectsFileSinkWithoutPath`
- [x] **Test**: `ServiceFlushesQueuedRecordsOnShutdown`

      **A test bug the leak build caught.** The first version read
      `Svc.Dispatcher.Stats` *after* `FC.Shutdown` — but
      `TServiceContainer.Shutdown` **frees** every singleton, so that is a
      use-after-free. It **passed in the normal build and failed under heaptrc**
      with an access violation. Fixed by asserting before shutdown and calling
      `Dispatcher.Flush` directly. The lesson: a green normal build is not
      evidence about lifetime.

      **Two FPC traps hit** (both in `fpc-gotchas.md`): a class declaration
      cannot follow a procedure declaration in the same `type` section; and
      `TServiceBuilder` is `of object`, so an anonymous closure that captures a
      local will not bind to it — use a method reference.

### Phase 3: Absorb the 13 existing call sites — DONE

- [x] Replace `WriteLn(StdErr, ...)` in `src/server/Wirthy.ServerCluster.pas` (2)
      and `src/server/Wirthy.ServerHttpReactor.pas` (5) with the facade
- [x] **`NetReactorCore` handled WITHOUT the edge.** `src/net` is index 2 and
      `src/log` is index 6, so the reactor cannot log. `TReactorCore.Listen` now
      records the reason in a `LastError` property and `src/server` logs it once
      with the port — `architecture.md`'s "pass a value, not a dependency". A
      property rather than `Listen(out AError)`, which would change a signature
      with **thirty** call sites.
- [x] All 13 routed; the only `WriteLn(StdErr, ...)` left in `src/` is inside
      `LogCore`'s own console sink, which is where it belongs.
- [x] Field-bearing calls rather than interpolated sentences, so a line is
      filterable: `bind failed port=8080 reason=...` greps by port.
- [x] **Verified against the real binary**: a genuine bind conflict was
      inconclusive on Linux because `SO_REUSEPORT` lets a second server bind the
      same port, so the app-level path was proven by `examples/logsmoke.pas`
      instead.

### The regression this phase introduced, and how it was found

The first version of the conversion replaced thirteen working `WriteLn` calls
with `TLog.*` calls in an app that **never registered the logging service**. With
no service, `FActive` is nil and every call is a silent no-op — so all thirteen
diagnostics became silence, and **every test still passed**, because the tests
boot their own container.

Found by asking "is anything draining this queue?" rather than by a failing gate.
Two halves to the fix: `TLogService` registered in `TDemoApp.Create`, and
`TLog.Drain(64)` called from `CoreOnTurn` — without the second the queue fills in
`lmAsync` and nothing is ever written.

The lesson worth keeping: **wiring a feature into the app it is for is a separate
task from testing it.** A green gate is evidence about the units, not about the
deployment.

### Phase 4: Docs and gates — DONE

- [x] `ROADMAP.md`'s `Io_Reactor` row corrected — it listed `log` as a dependency
      the reactor cannot have
- [x] `make check` green four times through the phases; final: **798 tests, 0
      failures, leak and isolation clean**
- [x] Renamed to `Logging_v1.DONE.md`; the `FEATURES.md` row updated with
      measured figures
- [x] `examples/logsmoke.pas` — end-to-end: exactly two lines reach real stderr,
      the pre-boot / sub-threshold / post-shutdown lines are absent, exit 0

## Dependencies & Ordering

### Must Complete Before Starting

- The container accessor (Phase 1) before the facade — it has nothing to resolve
  without it
- `Log_Core`'s dispatcher (its Phase 2) before the service
- The service (Phase 2) before the call sites (Phase 3)

### Critical Path

1. `Current` accessor
2. `Log_Core` dispatcher
3. Service and facade
4. Call-site absorption and the reactor drain

## Files to Create/Modify

```
src/log/Wirthy.LogFacade.pas
src/log/Wirthy.LogFacade.Test.pas
src/container/Wirthy.ContainerRegistry.pas   (add Current; set in Boot, clear in Shutdown)
tests/WirthyTests.pas                 (add the test units to uses)
src/server/Wirthy.ServerCluster.pas          (2 call sites)
src/server/Wirthy.ServerHttpReactor.pas      (5 call sites)
src/net/Wirthy.NetReactorCore.pas            (1 call site — see the Phase 3 note)
apps/server/WirthyServer.lpr                 (register the service; call Drain from CoreOnTurn)
ROADMAP.md                            (correct the Io_Reactor dependency row)
docs/features/FEATURES.md             (status)
```

## Success Criteria

- [x] All tasks above checked
- [x] Every acceptance criterion maps to a passing test
- [x] `make check` passes (tests + leak gate)
- [x] A sink can be added without touching either unit — proven by test
- [x] `LogCore` has no `uses` of `container`, `config` or `server`

## Notes & Considerations

- **The Phase 3 trap.** The FEATURE says the 13 sites "route through the seam",
  but `NetReactorCore` sits at index 2 and `log` at index 6, so the reactor's
  single `WriteLn(StdErr, 'bind failed on port ...')` **cannot** call the facade
  without breaking the one-way rule — and `TestArchitecture` will fail the gate.
  Resolve it by moving the message to the caller that already knows better, or by
  injecting a sink. Do not add the edge.
- **Fork ordering.** `Boot` precedes the fork, so `Current` and the singleton are
  built in the parent and inherited by every worker. A file sink's fd is
  therefore shared by all workers. Documented, not a bug.
- **Known gap, deliberately not closed:** `--log-level` is not honoured.
  `TDemoApp` is constructed after `Config.Boot` with no reference to the store,
  so the service is built from `DefaultLogConfig` (console at `warn`). Wiring it
  means passing the store or a `TLogConfig` into the app's constructor.
