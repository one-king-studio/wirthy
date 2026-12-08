# Request Lifecycle

## Overview

A request's life as one hot, in-progress stream of stages
(`rsReceived` → `rsMatched` → `rsHandling` → `rsResponded` → `rsFollowup` →
`rsCompleted`), so that anything in a request can observe it, middleware can
compose over it, and — the point — the *request* can outlive the *connection*
without leaking either.

## Problem Statement

In a callback server the response object is welded to the socket. `res` is a
socket handle, so "the client disconnected" and "the request ended" are the same
event, and any work started after the response (a webhook, a cache warm, an
analytics write) either has nowhere to belong or keeps the connection alive to
hold it.

Two concrete costs in this codebase drive the feature:

1. **Nothing observes a request.** A handler is a function call. There is no
   place to hang a metric, a logger, or a middleware that runs before *and*
   after the handler. Bolting callbacks onto the reactor would make the reactor
   grow one field per concern.
2. **Per-request resources have no defined end.** The reactor's request arena is
   reset at the start of the next request rather than released at the end of this
   one, which works only because the arena is fixed-size and per-reactor. Give a
   request anything with a real lifetime — an arena, a session, an open
   transaction — and "when does this die?" has no answer in the type system.

Ponytail first rung: does this need to exist? A `procedure` hook per stage would
answer (1) cheaply. It does not answer the *multicast* requirement (three
middleware all want `rsResponded`) and it cannot express "this lifecycle is
over" as a value anyone can subscribe to late. That is what the stream buys.

## Goals

- Six named stages with one documented ordering.
- **Multicast:** every subscriber sees every stage, exactly once per stage.
- **Hot:** subscribing never re-runs the request.
- **Completion is an invariant, not a convention:** `rsCompleted` fires exactly
  once on every path — success, rejection, timeout, disconnect, exception.
- A terminal hook that runs exactly once at completion, for releasing
  per-request resources.
- Safe from a worker thread via the bridge (the subject is internally locked),
  so a follow-up stage can be posted rather than run inline.

## User Stories

- As a middleware author, I want to observe every stage of a request, so that I
  can time the handler, log the outcome, and count follow-ups without touching
  the reactor.
- As a handler, I want to queue work that runs after the response, so that the
  client is not kept waiting for my analytics write.
- As a framework author, I want a request to have a defined end, so that
  per-request memory can be released there rather than opportunistically at the
  start of the next request.
- As a test author, I want to assert the completion invariant directly, so that
  a subject which never completes is caught by CI rather than by a memory graph
  hours later.

## Acceptance Criteria

### Functional

- [x] `TRequestStage` has exactly the six stages above, in that order.
- [x] `Advance` broadcasts to every current subscriber.
- [x] `Finish` broadcasts `rsCompleted` *before* completing the subject, so the
      final value is not dropped by an already-closed subject.
- [x] `Finish` is idempotent; a terminal hook runs exactly once.
- [x] A subscriber that attaches after `Finish` receives nothing.
- [x] `Advance` after `Finish` raises rather than silently dropping a sequencing
      bug.
- [x] The destructor completes the subject if the owner forgot, and delivers
      `rsCompleted` too — an abandoned request must not look clean.
- [ ] `rsCompleted` fires on every path in the reactor, including the paths that
      never reach a handler (see SPEC §4).
- [x] `rsReceived`, `rsHandling`, `rsResponded`, `rsFollowup` and `rsCompleted`
      are all published by the reactor.
- [ ] `rsMatched` is **not** published: it requires a router, which does not
      exist yet (`Routing` is `planned`). Declared and documented, deliberately
      unreachable.

### Non-Functional

- [x] `make test-leak` clean: a finished lifecycle frees its listeners.
- [x] No allocation per `Advance` beyond what `TSubject.Broadcast` does (a
      snapshot array; one refcount bump per listener).
- [x] Not reusable: `TSubject` is one-shot, so a keep-alive connection gets a
      fresh lifecycle per request. Documented rather than fought.

## Success Metrics

### Quantitative

- Stage broadcast cost is bounded by the subscriber count; the reactor has zero
  subscribers on the default path, so the default path pays nothing beyond the
  `Finish` call.
- No measurable throughput change on `/health` at c=50 (measured before/after,
  release build).

### Qualitative

- The `rsResponded` / `rsFollowup` / `rsCompleted` split is visible in the type,
  so "the response is queued" cannot be mistaken for "the request is over".

## Constraints

- FPC 3.3.1, `{$mode delphi}`, `-Sew` (warnings are errors — so no `else` on an
  exhaustive `case` and no uninitialised result).
- Lives in `src/http`: the stages are HTTP's vocabulary, and `src/support` may
  not know them.
- Uses the vendored Async Core (`AsyncSubject`) and nothing else.

## Dependencies

- Internal: `src/async` (`AsyncBase`, `AsyncObservable`, `AsyncSubject`).
- External: none.

## Risks

- **An unfired `Finish`.** A missed path leaks every subscriber and whatever the
  terminal hook holds. Mitigation: `Finish` is idempotent so error paths can call
  it unconditionally; the destructor is a backstop; the reactor wiring puts
  `Finish` in `ReleaseSlot`, which every close path already funnels through.
- **`Advance` after `Finish` inside a callback.** A subscriber responding to
  `rsCompleted` by advancing would raise. Mitigation: the raise is deliberate —
  it is a sequencing bug, and the message names the stage.
- **Work posted to a closed request.** A worker finishing after the client is
  gone must not advance a finished lifecycle. Mitigation: the reactor checks the
  connection state before advancing from the drain path (SPEC §4.3).

## Out of Scope

- Middleware *implementation* (RPC operators, pipeline composition). This
  feature supplies the stream they compose over; the pipeline is `Server_Kernel`.
- Request-scoped dependency injection lifetimes. `Service_Container` scoping
  attaches to the terminal hook.
- Distributed tracing / span propagation.
- Replay for late subscribers. Deliberately none — see `ALateSubscriberSeesNothing`.

## Future Considerations

- Replacing the internal `TSubject` with a non-allocating broadcast loop if
  subscriber counts grow beyond a handful.
- A `rsFailed` stage, if error observability outgrows `OnError`.
- Exposing the lifecycle through the `IConnectionProtocol` seam so protocols
  other than HTTP can publish stages.
