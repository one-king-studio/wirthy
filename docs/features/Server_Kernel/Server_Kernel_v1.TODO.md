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

- [ ] Define `TNextLink`, `TMiddleware`, `TMiddlewareChain` in
      `src/http/HttpMiddleware.pas`
- [ ] Add `TestMiddleware` to `tests/WirthyTests.pas`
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
- [ ] Leak check on both paths

## Phase 4 — Validation

- [ ] `make check` green
- [ ] By hand: `kill -TERM` mid-benchmark, assert no truncated response
- [ ] Update `FEATURES.md`; rename this file to `.DONE.md`

## Deviations

(record as they happen)
