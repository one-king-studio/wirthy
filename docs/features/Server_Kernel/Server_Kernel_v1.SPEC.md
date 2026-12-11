# Component Specification: Middleware Chain and Graceful Shutdown

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

Two components that belong together because both are about *owning* a request's
lifetime:

1. **`TMiddlewareChain`** (`src/http`) — an ordered list of links around a
   handler, each able to short-circuit.
2. **Graceful shutdown** (`src/server`) — draining in-flight work instead of
   closing descriptors under it.

---

# Part 1 — Middleware Chain

## Requirements

### Functional

- [ ] Links run in registration order; the first registered is outermost.
- [ ] Each link receives the request, the response and the next link, and may
      return without calling it (short-circuit).
- [ ] A short-circuited chain still yields a response; nothing "falls through".
- [ ] A link may set headers and status BEFORE the terminal runs. It may read the
      response after, but header mutation after the body starts RAISES — see the
      correction below.
- [ ] Global middleware and per-route middleware compose: global outermost.
- [ ] An exception from a link becomes a 500 and does not escape to the reactor.

### Non-Functional

- Performance: a chain with zero links must cost one branch, not an allocation.
- Reliability: an exception in a link must not leak the response's arena state.
- Portability: `src/http` only; no server, no sockets.

## Contracts

```pascal
type
  { The next link in the chain. Calling it runs the rest of the chain and
    eventually the terminal handler. NOT calling it short-circuits.

    A method reference (of object) rather than a plain procedure so a chain can
    carry bound state without a global. }
  TNextLink = function(const ARequest: TRequest;
    var AResponse: TResponse; const ACtx: TRequestContext): Boolean of object;

  { One middleware.

    Deliberately the SAME SHAPE as TNextLink plus a `Next` parameter - which is
    what lets a chain be assembled by closing over the next link, with no
    per-request allocation and no interface. Compare TRouteAction, which this
    mirrors so a route action is a valid terminal link. }
  TMiddleware = function(const ARequest: TRequest;
    var AResponse: TResponse; const ACtx: TRequestContext;
    const ANext: TNextLink): Boolean of object;

  TMiddlewareChain = class
  public
    { Append a link. Registration order is execution order, outermost first. }
    procedure Add(const AMiddleware: TMiddleware);
    { Wrap ATerminal in the registered links and return the outermost callable.
      With no links this returns ATerminal UNCHANGED - the default path costs
      nothing, and that is asserted rather than assumed. }
    function Build(const ATerminal: TNextLink): TNextLink;
    function Count: Integer;
  end;
```

### CORRECTION — headers cannot be set on the way back out

This SPEC originally claimed a link could "modify the response on the way out".
**That is wrong, and writing the test is what showed it.** `TResponse` closes its
headers when the body starts, deliberately: HTTP cannot express a header after a
body, so `SetHeader` raises rather than silently dropping it.

The consequence for middleware design is real, not pedantic: a link that wants to
add `X-Response-Time` must either

- set it BEFORE calling next (so it cannot carry timing), or
- have the terminal build its body lazily (a streaming producer), or
- be the thing that serialises the response.

The implemented tests assert both directions: a header set before the chain runs
survives, and setting one after the body raises. `ASetHeaderAfterTheBodyRaises`
pins the constraint so a future change to `TResponse` cannot quietly remove it.

### Why a chain and not lifecycle operators

The `TSubject<TRequestStage>` in `HttpLifecycle.pas` is hot and already wired. It
is the wrong tool for middleware, for one decisive reason: **an observer cannot
short-circuit.** A stage subscriber is told what happened; a middleware decides
whether the handler runs at all. Auth is the canonical case — it must be able to
answer 401 *instead of* the handler, not after it.

The two compose rather than compete: middleware runs inside `rsHandling`, and the
lifecycle continues to publish stages for metrics.

## Architecture

### Prior Art & Reuse

- **`TSubject<TRequestStage>`** exists and is used — for observation, not control
  flow. Kept.
- **`TRouteAction`** already has the exact call shape needed for a terminal link.
  `Build` takes a `TNextLink`, so a route action needs only a thin adapter at the
  reactor boundary (`src/server` may adapt; `src/http` may not know the reactor).
- **`TServiceContainer`** is available through `TRequestContext`, so a middleware
  can resolve a service (an auth guard) with no new plumbing.
- **Nothing in the RTL** provides this; a chain is a linked list of closures, and
  FPC has no closure syntax. Hence `TNextLink` as a method reference and a
  build-time assembly step.

**The gap:** the chain type, the build step, and the reactor call site.

### Component Boundaries

- **Owns:** the ordered link list and the assembled callable.
- **Depends on:** `HttpTypes`, `HttpResponse`, `HttpContext` only.
- **Side effects:** none. It calls what it is given.

### Data Flow

1. App registers links (global) and per-route links.
2. At boot, `Build` produces one `TNextLink` per distinct composition, closing
   over the next link. This is where the ordering becomes a call graph.
3. At request time the reactor calls the outermost link once.

**Why build at boot, not per request:** assembling a chain per request would
allocate a closure per link per request. Building once makes the hot path a
sequence of method calls.

### Integration Patterns

Synchronous, single-threaded, no ownership transfer. The chain holds method
references; it does not own the objects they point at. A middleware object must
outlive the chain — documented, because freeing one early is a dangling call.

## Validation Rules

- A nil link is refused at `Add` (a nil entry would be a crash at request time).
- `Build` on an empty chain returns the terminal unchanged, never nil.
- `Build` called twice with the same terminal returns an equivalent callable;
  the chain is immutable after build in practice but not enforced.

## Error Handling

- An exception escaping a link is caught at the **reactor**, not inside the
  chain: the reactor already owns the response arena and knows how to turn a
  failure into a 500. Catching inside the chain would need per-link cleanup and
  would still have to re-raise.
- `TResponse` state after a failed link is discarded with `ReleaseBody` before a
  500 is built — the existing path for a failed handler.

## Testing Requirements

### Unit (`tests/TestMiddleware.pas`)

- [ ] `RunsLinksInRegistrationOrder`
- [ ] `OutermostLinkRunsFirstAndFinishesLast` — asserts entry AND exit order.
- [ ] `AShortCircuitPreventsTheHandlerFromRunning`
- [ ] `AShortCircuitStillProducesAResponse`
- [ ] `ALinkCanModifyTheResponseOnTheWayOut`
- [ ] `AnEmptyChainReturnsTheTerminalUnchanged` — identity, not equivalence.
- [ ] `AddingANilLinkRaises`
- [ ] `GlobalMiddlewareWrapsPerRouteMiddleware`

### Socket (`tests/TestHttpReactor.pas`)

- [ ] `MiddlewareRunsAroundARoutedRequest` — end to end, via a real request.
- [ ] `AThrowingMiddlewareBecomesA500AndTheServerSurvives` — the connection
      closes with a 500 and the NEXT request on a new connection still works.

---

# Part 2 — Graceful Shutdown

## Requirements

### Functional

- [ ] `Stop` stops **accepting** first: the listener is unwatched and its fd
      closed. A new connection is refused by the kernel, not accepted then
      dropped.
- [ ] Idle keep-alive connections are closed immediately.
- [ ] A connection with a response in progress is allowed to finish it.
- [ ] Any response written during shutdown carries `Connection: close`.
- [ ] A deadline bounds the drain. Past it, remaining connections are closed.
- [ ] `Stop` can be called twice without harm (a second SIGTERM).
- [ ] `Drained` reports how many connections were closed while still active, so
      a deploy can tell "clean" from "forced".

### Non-Functional

- A drain that finishes immediately must not sleep: poll, do not wait a fixed
  interval.
- No leak on any path, including forced. `make test-leak` covers it.

## Contracts

```pascal
type
  TShutdownPhase = (spRunning, spDraining, spDone);

  { On the reactor. Default deadline is a policy, not a protocol constant. }
  property ShutdownDeadlineMs: Integer;   // default 5000
  property ShutdownPhase: TShutdownPhase; // read-only
  property DrainedWhileActive: Integer;   // closed mid-response, for reporting
```

### Why not just close everything (the current behaviour)

Because a truncated body is indistinguishable from a network fault. A client that
sees `Content-Length: 5000` and receives 3,000 bytes has no way to tell a deploy
from a bug. `Connection: close` plus a finished body is the honest signal.

## Data Flow (drain)

1. `Stop` sets phase `spDraining`, unwatches and closes the listener.
2. The loop continues to run, serving, but refuses to start a NEW request on a
   connection whose peer could keep sending. (Keep-alive is disabled.)
3. Each turn, count connections still active. When zero, phase `spDone`, exit.
4. If `Now - drainStart > ShutdownDeadlineMs`, close everything remaining,
   incrementing `DrainedWhileActive`, then exit.

## Testing Requirements

- [ ] `StopRefusesNewConnections`
- [ ] `AnInFlightResponseCompletesDuringDrain` — the body arrives whole.
- [ ] `AnyResponseDuringDrainSaysConnectionClose`
- [ ] `IdleKeepAliveConnectionsAreClosedAtOnce`
- [ ] `ADeadlineForcesRemainingConnectionsClosed` — a stalled peer cannot hang
      shutdown forever.
- [ ] `StopIsIdempotent`
- [ ] `DrainClosesCleanlyUnderHeaptrc` — no leak on either path.

## Success Criteria

- [ ] All contracts implemented, all tests green, `make check` passes.
- [ ] No-middleware path measured within noise of the pre-change baseline.
- [ ] Shutdown under load verified by hand: `kill -TERM` mid-benchmark, no
      truncated responses.

## Future Considerations

- Per-route middleware groups (auth, api).
- A bundled library of common middleware (CORS, compression) — built on this
  chain, not part of it.
- Readiness/liveness endpoints driven off `TShutdownPhase`.
