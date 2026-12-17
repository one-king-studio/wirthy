# Implementation Plan: Logging v1

**Related Specification:** `Logging_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Three units, in dependency order: the container accessor, then the pure library,
then the service and facade. Each implementation task starts with a failing test.
Order matters here beyond habit: the facade cannot be tested until the accessor
exists, and the library cannot be trusted until its filtering is tested from
outside.

## Implementation Tasks

### Phase 0: Setup

- [ ] **Create branch**: `feature/logging/logging`
- [ ] **Register the test units** in the `uses` clause of `tests/WirthyTests.pas`
      — `TestLogCore`, `TestLogFacade`. FPC does not auto-link test units, so a
      test that never runs looks like a test that passed.

### Phase 1: The container accessor (smallest, unblocks the facade)

- [x] **Test**: `CurrentIsNilBeforeBoot` in `tests/TestContainerRegistry.pas` — red
      (5 × `Identifier idents no member "Current"`)
- [x] **Implement**: `TServiceContainer.Current`, set in `Boot`, cleared in
      `Shutdown` **only if still this container**
- [x] **Test**: `BootSetsCurrentAndShutdownClearsIt`
- [x] **Test**: `ShutdownOfAnotherContainerDoesNotClearCurrent` — the guard
      that the "only if" rule exists for
- [x] **Run** `make test SUITE=TContainerTest`; 27 tests, 0 failures
      (`make check` at this point: 754 tests, 0 failures, leak + isolation clean)

      **Two FPC traps hit, both recorded in `fpc-gotchas.md`:**
      1. `class var` must be declared **after** every instance field in the same
         section — once it appears, every field after it becomes a class var, and
         the compiler reports "Illegal symbol for property access" on the
         properties that read them rather than naming the cause.
      2. A `class function` body needs the real `class` keyword; a placeholder
         comment in its place gives `"BEGIN" expected but identifier ... found`.

### Phase 2: Types and the level gate (`LogCore`) — DONE

- [x] **Define** `TLogLevel`, `TLogField`, `TLogRecord`, `ILogSink`,
      `TLogStats`, `LogMaxFields` in the interface section only
- [x] **Test**: `ParseLogLevelAcceptsEveryName`, `ParseLogLevelIsCaseInsensitive`,
      `ParseLogLevelRejectsUnknown` — red first (`idents no member`)
- [x] **Implement**: `ParseLogLevel`, `LogLevelName`, `NowUnixMs`, `LogField`,
      `MakeLogRecord`
- [x] **Test**: `OffAdmitsNothing`
- [x] **Test**: `EnabledIsAllocationFree` — **measured**, not asserted: one
      million rejected calls against `GetHeapStatus.TotalAllocated`, delta must
      be 0. Passing at 8 ms for the whole million.
- [x] **Implement**: `TLogDispatcher.Enabled`, the level field
- [x] **Run**: 763 tests, 0 failures; `make check` green (leak + isolation)

      **Design change forced here, recorded because it contradicts the SPEC's
      first draft.** The SPEC said fields would be `TSlice`, to stay
      allocation-free. That is right for a *synchronous* sink and wrong for a
      *queue*: a slice points at the caller's stack, so a queued slice dangles
      the moment `Emit` returns. Fire-and-forget therefore requires the record to
      **own its text**, and `TLogRecord` now holds `string` fields. The cost is
      one small allocation per ACCEPTED record; a REJECTED call still allocates
      nothing, which is the case that runs on every request. The SPEC's
      "Contracts" section is updated to match.

      **Verified before relying on it:** `TBoundedQueue.ReleaseAt` assigns
      `Default(T)`, so a managed record's strings ARE released on drop and on
      `Clear` — which is what makes a string-owning record safe to queue.
      `TLogDispatcher.Destroy` calls `Clear` explicitly rather than depending on
      destructor ordering.

      **Two FPC traps hit** (both now in `fpc-gotchas.md`):
      1. `TFPCHeapStatus` has no `TotalAllocated` — that field is on `THeapStatus`
         (`GetHeapStatus`).
      2. A `while Level <= llOff` loop that increments with `Succ` runs past the
         enum's last member and raises a **range check error** under `-Cr`. Break
         *before* the increment.

### Phase 3: Filter once, then deliver — DONE

- [x] **Test**: `RejectedLevelCallsNoSink` — spy sink counting `Write` calls.
      This is the test that fails if filtering ever drifts into a sink.
- [x] **Test**: `SinksReceiveInOrderOfRegistration` (`lmSync`), via a shared
      trace so order across sinks is assertable
- [x] **Test**: `SinkMinLevelAlsoFilters` — the second gate
- [x] **Test**: `RaisingSinkDoesNotPropagate` — next sink still receives,
      `SinkFailures` increments
- [x] **Test**: `SealMakesAddRaise` and `SealIsIdempotent`
- [x] **Implement**: `Add`, `Seal`, `Emit` (`lmSync` path), `Flush`, `Stats`
- [x] **Test**: `CustomSinkNeedsNoChangeToLogCore` — a sink defined **in the test
      unit** receives records. The extensibility criterion, as a test.

      **Leak caught by the gate, worth the detail.** `SealMakesAddRaise` leaked
      56 bytes: a `TInterfacedObject` held as a plain class reference has
      refcount 0, and is freed only when something takes an interface to it —
      but `Add` **raises before** storing it, so nothing ever owned it. Held as
      `Sink: ILogSink` instead. This is the failure mode the leak gate exists
      for: every test passed and only heaptrc saw it.

### Phase 3b: Fire-and-forget — CORE DONE

This phase is why the feature is safe to use on the reactor at all. It is not an
optimisation; `lmSync` on the reactor thread is the head-of-line blocking
`docs/research/blocking-io.md` measured.

- [x] **Reuse, do not build**: `TBoundedQueue<TLogRecord>` from `src/async`
      (index 0) — already thread-safe, bounded, drop-oldest with a counter.
      Confirmed on the `-Fu` path; `architecture.md` updated to record the edge.
- [x] **Test**: `AsyncEmitCallsNoSink` — `Emit` then `Writes = 0`, `Drain` then
      `Writes = 1`. **The load-bearing test of the whole feature.** Passing.
- [x] **Test**: `DrainRespectsMaxPerDrain` — 25 published, cap 10 → 10 delivered,
      15 pending, second pass catches up
- [x] **Test**: `OverflowDropsOldestAndCounts` — capacity 4, publish 10 →
      newest four delivered (`m6..m9`), `Dropped = 6`
- [x] **Test**: `EnqueuedTextSurvivesCallerBufferReuse` — overwrites BOTH the
      caller's string and the record after `Emit`, asserts the queued text is
      still the original. Proves the copy.
- [x] **Test**: `DrainDeliversInPublicationOrder`
- [x] **Test**: `FlushDrainsWhatIsQueued` — no accepted record lost at shutdown
- [x] **Test**: `SyncDeliversInline` — the sync path is covered, not assumed
- [x] **Test**: `AsyncAndSyncAgreeOnWhatIsDelivered` — the modes differ in WHEN,
      never in WHAT
- [x] **Implement**: `lmAsync` enqueue, `Drain`, `Stats.Pending`/`Stats.Dropped`

**Still open in this phase (blocked on Phase 4 and Phase 5):**

- [ ] **Test**: `AsyncEmitOpensNoFile` — needs `TFileLogSink` (Phase 4)
- [ ] **Implement**: `StartDrainThread` for non-reactor contexts — started
      **after** fork only, per `ServerCluster.pas`'s rule
- [ ] **Wire**: `TLogService` exposes the `Drain` the reactor calls from
      `OnTurn`, so the reactor needs no thread of its own

### Phase 4: The four sinks — DONE

- [x] `TNullLogSink` — `NullSinkSwallows`
- [x] `TCaptureLogSink` — `CaptureSinkCopies` (mutates the record AFTER delivery
      and asserts the captured line is unchanged — proves the copy),
      `CaptureSinkClearEmpties`
- [x] `TConsoleLogSink` — writes one line to stderr via `FormatLogLine`.
      Tested through the shared formatter rather than by capturing stderr, since
      the escaping and column layout are the testable properties.
- [x] `CrLfInMessageCannotForgeASecondLine` **and**
      `CrLfInFieldValueCannotForgeASecondLine` — the escape is asserted to be
      `\n`/`\r`, not silently dropped, because dropping would lose the content
      an operator needs
- [x] `TFileLogSink` — `FileSinkAppendsAndReopenKeepsContent`,
      `FileSinkEmptyPathRaisesAtCreate`
- [x] `TooManyFieldsDroppedNotOverflowed` — 13 fields offered, 8 admitted, the
      ninth asserted ABSENT, no memory corruption
- [x] `FormatLineIsFixedWidthAndStable` — 24-char ISO-8601 with `Z`, level
      padded to 5 so the message column never shifts

      **Bug fixed while writing it, worth recording.** The file sink was first
      opened with `fmCreate`, which **truncates** — so every restart wiped the
      previous run's log, destroying exactly the evidence an operator diagnosing
      a crash loop needs. Now opens `fmOpenWrite` when the file exists and seeks
      to the end. `FileSinkAppendsAndReopenKeepsContent` is the test that holds
      it.

      **Deferred case now closed:** `AsyncEmitOpensNoFile` — the fire-and-forget
      property proven at the FILESYSTEM rather than through a spy, so a future
      sink that writes from somewhere unexpected cannot fool it.

### Phase 5: The service and the facade — DONE

- [x] **Define** `TLogConfig`, `TLogSinkKinds`, `TLogService`, `TLog`
- [x] **Test**: `FacadeIsInertWithNoContainer` — before any boot, and must not
      fault
- [x] **Test**: `FacadeIsInertAfterShutdown` — the `finalization` case, which
      is the one that would turn a clean exit into a crash
- [x] **Implement**: the facade's cached dispatcher (`FActive`), and its
      clearing on the service's `Shutdown` — guarded by `if FActive = FDispatcher`,
      the same "only if still mine" rule `TServiceContainer.Current` uses
- [x] **Test**: `FacadeReachesTheServiceDispatcher` — asserts it is the SERVICE's
      dispatcher, not a second one, which would mean two sink sets
- [x] **Test**: `ServiceIsSingleton` — two resolves, same instance
- [x] **Test**: `FacadeDeliversAsyncAndDrains` — the reactor's path, through the
      facade, so the wiring is covered and not just the dispatcher
- [x] **Implement**: `LogConfigFromStore` — level, sink list, file path, mode
- [x] **Test**: `ConfigDefaultsToWarn`, `ConfigReadsLevelAndSinks`,
      `ConfigRejectsUnknownLevel`, `ConfigRejectsFileSinkWithoutPath`
- [x] **Test**: `ServiceFlushesQueuedRecordsOnShutdown`

      **A test bug the leak build caught, worth recording.** The first version of
      `ServiceFlushesQueuedRecordsOnShutdown` read `Svc.Dispatcher.Stats` *after*
      `FC.Shutdown` — but `TServiceContainer.Shutdown` **frees** every singleton,
      so that is a use-after-free. It **passed in the normal build and failed
      under heaptrc** with an access violation, because the recycled memory no
      longer held the object. Fixed by asserting before shutdown and calling
      `Dispatcher.Flush` directly (the exact call `TLogService.Shutdown` makes).
      The lesson: a green normal build is not evidence about lifetime.

      **Two FPC traps hit** (both in `fpc-gotchas.md`):
      1. A class declaration cannot follow a procedure declaration in the same
         `type` section — the section has ended. A stray-indented
         `TLogService = class` was read as the unknown directive "TLOGSERVICE".
      2. `TServiceBuilder` is `of object`, so an anonymous closure that captures
         a local will not bind to it. Use a method reference.

### Phase 6: Absorb the 13 existing call sites — DONE

- [x] Replace `WriteLn(StdErr, ...)` in `src/server/Wirthy.ServerCluster.pas` (2) and
      `src/server/Wirthy.ServerHttpReactor.pas` (5) with the facade
- [x] **`NetReactorCore` handled WITHOUT the edge.** `src/net` is index 2 and
      `src/log` is index 5, so the reactor cannot log. `TReactorCore.Listen` now
      records the reason in a new `LastError` property and `src/server` logs it
      once with the port — `architecture.md`'s "pass a value, not a dependency".
      A property rather than `Listen(out AError)`, which is tidier in the
      abstract but changes a signature with **thirty** call sites across `src/`,
      `tests/` and `examples/`.
- [x] All 13 routed; the only `WriteLn(StdErr, ...)` left in `src/` is inside
      `LogCore`'s own console sink, which is where it belongs.
- [x] Field-bearing calls rather than interpolated sentences, so a line is
      filterable: `bind failed port=8080 reason=...` greps by port.
- [x] **Verified against the real binary**, not only by unit test: a genuine
      bind conflict was inconclusive on Linux because `SO_REUSEPORT` lets a
      second server bind the same port, so the app-level path was proven by
      `examples/logsmoke.pas` instead.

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

The lesson is the one worth keeping: **wiring a feature into the app it is for is
a separate task from testing it.** A green gate is evidence about the units, not
about the deployment.

### Phase 7: Docs and gates — DONE

- [x] `ponytail:` on the console sink, naming the blocking ceiling and the
      ring-buffer upgrade path (a thread started after fork)
- [x] `ponytail:` on the flat field model, naming the nesting ceiling and the
      `TSerializable` overload as the upgrade path
- [x] `ROADMAP.md`'s `Io_Reactor` row corrected — it listed `log` as a dependency
      the reactor cannot have
- [x] `make check` green four times through the phases; final: **798 tests, 0
      failures, leak and isolation clean**
- [x] Renamed to `Logging_v1.DONE.md`; `FEATURES.md` row updated with measured
      figures

### Verification and benchmarks added

- [x] `examples/logbench.pas` (`make log-bench`) — the four numbers that matter.
      **Debugged three times before it measured the right thing**, which is worth
      recording: (a) it hung, because it emitted 100,000 into a 4,096 queue and
      looped forever waiting for records the drop policy had discarded; (b) it
      reported the DROP path, because the enqueue loop drained nothing and
      1,995,904 of 2,000,000 were evicted; (c) it reported emit-plus-sink,
      because the drain was inside the timed loop. Each wrong version produced a
      quotable number for the wrong path.
- [x] `examples/logsmoke.pas` — end-to-end: exactly two lines reach real stderr,
      the pre-boot / sub-threshold / post-shutdown lines are absent, exit 0.

### Measured (release `-O2`, 2,000,000 iterations)

| Path | Cost | Note |
| --- | --- | --- |
| Rejected `Enabled` | **1.5 ns/op**, 0 allocations | what an idle-level server pays per request |
| Accepted `Emit` (`lmAsync`) | **~237 ns/op** | a 160-byte record with 17 refcounted strings copied into the queue; 0 dropped |
| `Drain`, per record | **~2.5 µs** | incl. formatting — the cost deliberately moved OFF the reactor |
| Sink incl. formatting (`lmSync`) | **~1.7 µs** | for contrast: this is what a reactor-thread sink would have cost per line |

`SizeOf(TLogRecord)` is **160 bytes**, which is where the enqueue cost lives: the
record owns its strings because a queued `TSlice` would dangle, so each push is
17 reference-count operations. It only runs on records the level admits.

**Known gap, deliberately not closed:** `--log-level` is not honoured. `TDemoApp`
is constructed after `Config.Boot` with no reference to the store, so the service
is built from `DefaultLogConfig` (console at `warn`) — the behaviour this
replaces, so nothing regresses. Wiring it means passing the store or a
`TLogConfig` into the app's constructor, which is a change to the boot sequence
rather than a line.

## Dependencies & Ordering

### Must Complete Before Starting

- Phase 1 before Phase 5 — the facade has nothing to resolve without the accessor
- Phase 2 before Phase 3 — `Enabled` before `Emit`
- Phase 3 before Phase 4 — a sink cannot be tested against a dispatcher that
  does not deliver
- Phase 5 before Phase 6 — the call sites need somewhere to go

### Can Be Done in Parallel

- Phase 4's four sinks are independent of each other
- The two `ponytail:` comments alongside their code

### Critical Path

1. `Current` accessor (Phase 1)
2. Types and `Enabled` (Phase 2)
3. Filter-then-deliver (Phase 3)
4. Facade (Phase 5)
5. Call-site absorption (Phase 6)

## Files to Create/Modify

### New Files

```
src/log/Wirthy.LogCore.pas
src/log/Wirthy.LogFacade.pas
tests/TestLogCore.pas
tests/TestLogFacade.pas
```

### Modified Files

```
src/container/Wirthy.ContainerRegistry.pas   (add Current; set in Boot, clear in Shutdown)
tests/TestContainerRegistry.pas       (3 new tests)
tests/WirthyTests.pas                 (add the two test units to uses)
src/server/Wirthy.ServerCluster.pas          (2 call sites)
src/server/Wirthy.ServerHttpReactor.pas      (5 call sites)
src/net/Wirthy.NetReactorCore.pas            (1 call site — see Phase 6 note)
docs/guidelines/architecture.md       (only if the Phase 6 decision needs it)
ROADMAP.md                            (correct the Io_Reactor dependency row)
docs/features/FEATURES.md             (status: planned → building → done)
```

## Success Criteria

- [ ] All tasks above checked
- [ ] Every acceptance criterion maps to a passing test
- [ ] `make check` passes (tests + leak gate)
- [ ] A sink can be added without touching `LogCore` — proven by test
- [ ] Rejected-level call measured at ≤ 5 ns, zero allocations
- [ ] `LogCore` has no `uses` of `container`, `config` or `server`

## Notes & Considerations

- **The Phase 6 trap.** The FEATURE says the 13 sites "route through the seam",
  but `NetReactorCore` sits at index 2 and `log` at index 5, so the reactor's
  single `WriteLn(StdErr, 'bind failed on port ...')` **cannot** call the facade
  without breaking the one-way rule — and `TestArchitecture` will fail the gate.
  Resolve it by moving the message to the caller that already knows better, or by
  injecting a sink. Do not add the edge; that is the mistake `architecture.md`
  records having made once already with the events/log ordering.
- **The capture sink must copy.** The record's slices are valid only for the
  duration of the `Write` call. Retaining them compiles, passes a naive test, and
  produces corrupted text later.
- **Fork ordering.** `Boot` precedes the fork, so `Current` and the singleton are
  built in the parent and inherited by every worker. A file sink's fd is
  therefore shared by all workers. That is a documented consequence, not a bug,
  but it should be stated in the sink's own comment.
- **Measurement.** An allocation-count assertion is more reliable than a
  nanosecond threshold for the rejected path; assert both, but 5 ns alone is a
  flaky gate on a shared machine.
