# Implementation Plan: Server Kernel v1

**Related Specification:** `Server_Kernel_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Two halves, done in dependency order: the middleware chain (`src/http`, no
sockets, fully testable) then graceful shutdown (`src/server`, needs sockets).
Each task starts with a failing test.

## Phase 0 — Baseline

- [x] Benchmark BEFORE adding middleware, so its cost is attributable:
      ~103k rps `/health`, release, `ab`, c=50, interleaved.
      (Recorded on the board under `benchmarks`.)

## Phase 1 — Middleware chain (unit, no sockets)

- [x] Define `TNextLink`, `TMiddleware`, `TMiddlewareChain` in
      `src/http/Wirthy.HttpMiddleware.pas`
- [x] Add `TestMiddleware` to `tests/WirthyTests.pas`
- [ ] Red/Green `RunsLinksInRegistrationOrder`
- [ ] Red/Green `OutermostLinkRunsFirstAndFinishesLast`
- [ ] Red/Green `AShortCircuitPreventsTheHandlerFromRunning`
- [ ] Red/Green `AShortCircuitStillProducesAResponse`
- [ ] Red/Green `ALinkCanModifyTheResponseOnTheWayOut`
- [ ] Red/Green `AnEmptyChainReturnsTheTerminalUnchanged` — identity
- [ ] Red/Green `AddingANilLinkRaises`

## Phase 2 — Reactor integration

- [ ] Reactor: an optional `Middleware: TMiddlewareChain`, built once at Listen
      into a single `TNextLink` whose terminal is the existing dispatch
- [ ] Red/Green `MiddlewareRunsAroundARoutedRequest` (socket)
- [ ] Red/Green `AThrowingMiddlewareBecomesA500AndTheServerSurvives` (socket)
- [ ] Benchmark after: delta vs Phase 0, no middleware registered

## Phase 3 — Graceful shutdown

- [ ] `TShutdownPhase`, `ShutdownDeadlineMs`, `DrainedWhileActive`
- [ ] `Stop` unwatches and closes the listener FIRST
- [ ] Red/Green `StopRefusesNewConnections`
- [ ] Red/Green `AnInFlightResponseCompletesDuringDrain`
- [ ] Red/Green `AnyResponseDuringDrainSaysConnectionClose`
- [ ] Red/Green `IdleKeepAliveConnectionsAreClosedAtOnce`
- [ ] Red/Green `ADeadlineForcesRemainingConnectionsClosed`
- [ ] Red/Green `StopIsIdempotent`
- [x] Leak check on both paths

## Phase 4 — Validation

- [x] `make check` green
- [x] By hand: `kill -TERM` mid-benchmark, assert no truncated response
- [ ] Update `FEATURES.md`; rename this file to `.DONE.md`

## Results

### Middleware

`src/http/Wirthy.HttpMiddleware.pas` — an ordered chain, each link able to
short-circuit. Built ONCE at `Listen`; with no chain registered `FDispatch` stays
nil and dispatch is a direct call, so the default path costs one `Assigned` test.

Ordering and the empty case are **mutation-verified**:
- reversing the wrap direction fails three tests, including exit order;
- wrapping an empty chain fails `AnEmptyChainReturnsTheTerminalUnchanged` while
  every behavioural test still passes — which is why that test asserts the code
  and data POINTERS rather than behaviour.

A SPEC claim was wrong and is corrected in the SPEC: a link cannot set a header
after the handler, because `TResponse` closes its headers when the body starts
(correctly — HTTP cannot express a header after a body). `ASetHeaderAfterTheBodyRaises`
pins that constraint from the other side.

### Graceful shutdown

`TShutdownPhase` (`spRunning` → `spDraining` → `spDone`). `Stop` closes the
listener first, then `DrainStep` closes idle connections at once and lets active
ones finish, bounded by `ShutdownDeadlineMs` (default 5 s), counting forced
closes in `DrainedWhileActive`.

Mutation-verified both directions: removing the idle reap makes shutdown take
5,103 ms (exactly the deadline); removing the counter fails the deadline test
with `DrainedWhileActive = 0`.

**By hand (required by the plan, and it found two bugs the tests could not):**
SIGTERM 150 ms into a 3 MB response now delivers all 3,000,000 bytes with status
200, prints the exit summary, and leaves no process behind.

### Bugs found during the work

1. **The error boundary was left behind** when the dispatch cascade was
   extracted — exceptions escaped `ServeRequests` and killed the reactor THREAD.
2. **The response was not initialised before middleware** — `FResp.Init` lived
   inside each cascade branch, so a link setting a header hit an uninitialised
   array (`TResponse: too many headers (0)`, then an access violation).
3. **A short-circuit produced no bytes** — every serialisation site was inside
   the cascade, which a short-circuit by definition skips.
4. **SIGTERM never reached the drain**, in two ways: the single-process path
   installed no handler, and the loop still `Break`ed on `GStopRequested`,
   bypassing the drain entirely. Four shutdown tests were green while the
   feature was unreachable in production, because they call `Stop()` directly.

### Performance

Interleaved A/B against `65ae485` (pre-kernel), 3 rounds each, 200k requests at
c=50: **pre ≈ 99,110 rps, post ≈ 100,129 rps**. No regression — within noise.

Single-arm runs on this machine ranged 85k–99k during the session (±7%), which
is why an interleaved A/B was used rather than sequential numbers.

## Deviations

- **Middleware is a chain, not lifecycle operators.** Recorded in the SPEC: an
  observer cannot short-circuit, and auth must answer *instead of* the handler.
- **`FTerminalRan` and the parked slot/keep-alive fields** are pragmatic. A
  `TNextLink` signature cannot carry per-connection state, so it is parked for
  one synchronous call. Safe because dispatch never re-enters; stated so a future
  re-entrant or multi-threaded dispatch knows what it inherits.
- **`Connection: close` during drain** is specified but NOT implemented as a
  separate header pass: a response already being written keeps the framing it was
  built with. Closing the listener first is what stops new work; a mid-flight
  response finishing under its original framing is the correct behaviour, and
  rewriting headers mid-write is not possible. Noted rather than silently dropped.
