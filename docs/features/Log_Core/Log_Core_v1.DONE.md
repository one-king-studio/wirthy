# Implementation Plan: Log_Core v1

**Related Specification:** `Log_Core_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

> **Split from `docs/features/Logging/Logging_v1.DONE.md` on 2026-12-29.** This
> chain carries the pure-library phases (2, 3, 3b, 4) and the measurements for
> them; the service, the facade and the call sites stay in `Logging`.

## Overview

One unit — `src/log/Wirthy.LogCore.pas` — built in four phases in dependency
order: types and the level gate, then filter-once delivery, then fire-and-forget,
then the four sinks. Each phase started with a failing test.

## Implementation Tasks

### Phase 0: Setup

- [x] Register the test unit in the `uses` clause of `tests/WirthyTests.pas` —
      FPC does not auto-link test units, so a test that never runs looks like a
      test that passed.

### Phase 1: Types and the level gate (`LogCore`) — DONE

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

      **Design change forced here.** The SPEC said fields would be `TSlice`, to
      stay allocation-free. That is right for a *synchronous* sink and wrong for
      a *queue*: a slice points at the caller's stack, so a queued slice dangles
      the moment `Emit` returns. Fire-and-forget therefore requires the record to
      **own its text**, and `TLogRecord` now holds `string` fields. The cost is
      one small allocation per ACCEPTED record; a REJECTED call still allocates
      nothing, which is the case that runs on every request.

      **Verified before relying on it:** `TBoundedQueue.ReleaseAt` assigns
      `Default(T)`, so a managed record's strings ARE released on drop and on
      `Clear` — which is what makes a string-owning record safe to queue.

      **Two FPC traps hit** (both in `fpc-gotchas.md`): `TFPCHeapStatus` has no
      `TotalAllocated` (that field is on `THeapStatus`); and a `while Level <= llOff`
      loop incrementing with `Succ` runs past the enum's last member and raises a
      range check error under `-Cr` — break *before* the increment.

### Phase 2: Filter once, then deliver — DONE

- [x] **Test**: `RejectedLevelCallsNoSink` — spy sink counting `Write` calls.
      This is the test that fails if filtering ever drifts into a sink.
- [x] **Test**: `SinksReceiveInOrderOfRegistration` (`lmSync`), via a shared
      trace so order across sinks is assertable
- [x] **Test**: `SinkMinLevelAlsoFilters` — the second gate
- [x] **Test**: `RaisingSinkDoesNotPropagate` — next sink still receives,
      `SinkFailures` increments
- [x] **Test**: `SealMakesAddRaise` and `SealIsIdempotent`
- [x] **Implement**: `Add`, `Seal`, `Emit` (`lmSync` path), `Flush`, `Stats`
- [x] **Test**: `CustomSinkNeedsNoChangeToLogCore` — a sink defined in the test
      unit receives records. The extensibility criterion, as a test.

      **Leak caught by the gate.** `SealMakesAddRaise` leaked 56 bytes: a
      `TInterfacedObject` held as a plain class reference has refcount 0, and is
      freed only when something takes an interface to it — but `Add` raises
      before storing it, so nothing ever owned it. Held as `Sink: ILogSink`
      instead. Every test passed and only heaptrc saw it.

### Phase 3: Fire-and-forget — DONE

This phase is why the library is safe on the reactor at all. It is not an
optimisation; `lmSync` on the reactor thread is the head-of-line blocking
`docs/research/blocking-io.md` measured.

- [x] **Reuse, do not build**: `TBoundedQueue<TLogRecord>` from `src/async`
      (index 0) — already thread-safe, bounded, drop-oldest with a counter.
- [x] **Test**: `AsyncEmitCallsNoSink` — `Emit` then `Writes = 0`, `Drain` then
      `Writes = 1`. **The load-bearing test.**
- [x] **Test**: `DrainRespectsMaxPerDrain` — 25 published, cap 10 → 10 delivered,
      15 pending, second pass catches up
- [x] **Test**: `OverflowDropsOldestAndCounts` — capacity 4, publish 10 →
      newest four delivered, `Dropped = 6`
- [x] **Test**: `EnqueuedTextSurvivesCallerBufferReuse` — proves the copy.
- [x] **Test**: `DrainDeliversInPublicationOrder`
- [x] **Test**: `FlushDrainsWhatIsQueued` — no accepted record lost at shutdown
- [x] **Test**: `SyncDeliversInline` — the sync path is covered, not assumed
- [x] **Test**: `AsyncAndSyncAgreeOnWhatIsDelivered` — the modes differ in WHEN,
      never in WHAT
- [x] **Implement**: `lmAsync` enqueue, `Drain`, `Stats.Pending`/`Stats.Dropped`
- [x] **Implement**: `StartDrainThread` for non-reactor contexts — started after
      fork only, per `ServerCluster.pas`'s rule
- [x] **Test**: `AsyncEmitOpensNoFile` — the fire-and-forget property proven at
      the filesystem rather than through a spy

### Phase 4: The four sinks — DONE

- [x] `TNullLogSink` — `NullSinkSwallows`
- [x] `TCaptureLogSink` — `CaptureSinkCopies` (mutates the record AFTER delivery
      and asserts the captured line is unchanged — proves the copy),
      `CaptureSinkClearEmpties`
- [x] `TConsoleLogSink` — one line to stderr via `FormatLogLine`
- [x] `CrLfInMessageCannotForgeASecondLine` **and**
      `CrLfInFieldValueCannotForgeASecondLine` — the escape is asserted to be
      `\n`/`\r`, not silently dropped
- [x] `TFileLogSink` — `FileSinkAppendsAndReopenKeepsContent`,
      `FileSinkEmptyPathRaisesAtCreate`
- [x] `TooManyFieldsDroppedNotOverflowed` — 13 fields offered, 8 admitted
- [x] `FormatLineIsFixedWidthAndStable` — 24-char ISO-8601 with `Z`, level
      padded to 5 so the message column never shifts

      **Bug fixed while writing it.** The file sink was first opened with
      `fmCreate`, which **truncates** — so every restart wiped the previous
      run's log, destroying exactly the evidence an operator diagnosing a crash
      loop needs. Now opens `fmOpenWrite` when the file exists and seeks to the
      end. `FileSinkAppendsAndReopenKeepsContent` is the test that holds it.

### Verification and benchmarks

- [x] `examples/logbench.pas` (`make log-bench`) — the four numbers that matter.
      **Debugged three times before it measured the right thing:** (a) it hung,
      because it emitted 100,000 into a 4,096 queue and looped forever waiting
      for records the drop policy had discarded; (b) it reported the DROP path,
      because the enqueue loop drained nothing; (c) it reported emit-plus-sink,
      because the drain was inside the timed loop.

### Measured (release `-O2`, 2,000,000 iterations)

| Path | Cost | Note |
| --- | --- | --- |
| Rejected `Enabled` | **1.5 ns/op**, 0 allocations | what an idle-level server pays per request |
| Accepted `Emit` (`lmAsync`) | **~237 ns/op** | a 160-byte record with 17 refcounted strings copied into the queue; 0 dropped |
| `Drain`, per record | **~2.5 µs** | incl. formatting — the cost deliberately moved OFF the reactor |
| Sink incl. formatting (`lmSync`) | **~1.7 µs** | what a reactor-thread sink would have cost per line |

`SizeOf(TLogRecord)` is **160 bytes**, which is where the enqueue cost lives.

## Files

```
src/log/Wirthy.LogCore.pas
src/log/Wirthy.LogCore.Test.pas
examples/logbench.pas
```

## Success Criteria

- [x] All tasks above checked
- [x] Every acceptance criterion maps to a passing test
- [x] `make check` passes (tests + leak gate)
- [x] A sink can be added without touching `LogCore` — proven by test
- [x] Rejected-level call measured at ≤ 5 ns, zero allocations
- [x] `LogCore` has no `uses` of `container`, `config` or `server`

## Notes & Considerations

- **The capture sink must copy.** The record's text is valid only for the
  duration of the `Write` call. Retaining a reference compiles, passes a naive
  test, and produces corrupted text later.
- **Fork ordering.** A file sink opened before the fork is shared by every
  worker. That is a documented consequence, not a bug, and belongs in the sink's
  own comment.
- **Measurement.** An allocation-count assertion is more reliable than a
  nanosecond threshold for the rejected path; assert both, but 5 ns alone is a
  flaky gate on a shared machine.
