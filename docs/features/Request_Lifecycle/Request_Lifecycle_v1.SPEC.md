# Specification: Request Lifecycle v1

**Related Feature:** `FEATURE.md`
**Related Implementation:** `src/http/Wirthy.HttpLifecycle.pas`,
`src/server/Wirthy.ServerHttpReactor.pas`

## 1. Scope

Define the lifecycle type and the stages, and specify **exactly which reactor
paths advance or finish it**. The type is implemented; the reactor wiring is the
work this specification governs.

## 2. The Stage Enumeration

```pascal
TRequestStage = (
  rsReceived,    { headers parsed; a body stream is available }
  rsMatched,     { a route was selected }
  rsHandling,    { the handler began }
  rsResponded,   { response bytes queued - NOT the end }
  rsFollowup,    { background work started after the response }
  rsCompleted    { genuinely done; the subject completes here }
);
```

Ordinal order **is** the intended order. A lifecycle may skip stages (a route
table that matches before parsing a body may legitimately jump from `rsReceived`
to `rsHandling`), but it may never go backwards, and nothing may `Advance` after
`Finish`.

`StageName` returns a lowercase name for logging and for the `Advance`-after-
`Finish` message. It initialises its result before an exhaustive `case`, because
`-Sew` makes an unreachable `else` an error.

## 3. The Type Contract

### 3.1 `TLifecycle`

| Member | Contract |
| --- | --- |
| `Subscribe(ANotify): ISubscription` | Adds an observer. After `Finish`, returns an already-closed subscription and delivers nothing. The caller owns the returned subscription. |
| `Advance(AStage)` | Sets `Current`, broadcasts. Raises if `Finished`. |
| `Finish` | Idempotent. Sets `Current := rsCompleted`, broadcasts `rsCompleted`, completes the subject, sets `Finished`, then runs the terminal hook **once**. |
| `SetTerminal(ATerminal)` | Installs the terminal hook. Runs on whatever thread calls `Finish`. Not run by the destructor backstop in the same way — see 3.4. |
| `Current` | The last stage reached. |
| `Finished` | Whether `Finish` has run. |

### 3.2 Ordering inside `Finish`

The order is load-bearing and must not be rearranged:

1. `FStage := rsCompleted`
2. `FSubject.OnNext(rsCompleted)` — **before** completing, or the final value is
   dropped by the closed subject
3. `FSubject.OnComplete`
4. `FFinished := True`
5. terminal hook

`FFinished` is set at step 4 so a terminal hook that (wrongly) advanced would
raise rather than re-enter `Finish`.

### 3.3 `TStageListener`

`TStageObserver` is `procedure(const AStage: TRequestStage) of object` — a method
pointer, not a `reference to`. This is not a stylistic choice: `TSubject` takes
`IObserver<T>`, so the observer must be a class, and the class holds a method
pointer rather than a closure because method pointers are what a class-based app
already has. (`TNotify` in `AsyncBase` has the same signature shape for the same
reason — see `docs/guidelines/fpc-gotchas.md`.)

### 3.4 The destructor backstop

If `Destroy` runs with `Finished = False`, it broadcasts `rsCompleted` and
completes the subject before freeing it. This keeps subscribers from leaking, but
it is **not** the contract: a test (`DestructorCompletesIfTheOwnerForgot`)
asserts the backstop works *and* `TestHttpReactor` asserts the owner finishes
properly, so the backstop never becomes the habit.

The destructor does **not** run the terminal hook. Consequence, stated
explicitly: **a lifecycle whose terminal hook releases memory must be finished
by its owner**, or the release never happens. The reactor satisfies this by
finishing in `ReleaseSlot`, which every close path already reaches.

## 4. Reactor Wiring (normative)

### 4.1 One lifecycle per request, not per connection

`TSubject` is one-shot: `OnComplete` latches `FStopped` and clears its observer
list, and nothing resets it. So a lifecycle **cannot** serve two keep-alive
requests. The reactor therefore holds one `TLifecycle` per **slot**, destroys it
at `Finish`, and creates a fresh one when the next request begins.

Rejected alternative: reusing the object by rebuilding its internal subject.
That would need a reset hook inside the vendored `TSubject`, i.e. editing the
pinned library to serve one caller.

Cost: one object allocation per request. Accepted — it is the same order as the
response object already allocated per request in the `TResponseHandler` path, and
it is measurable if it ever matters (it is not, at 100k rps on `/health`).

### 4.2 Transitions

| Reactor point | Action |
| --- | --- |
| `ServeRequests`, after `ParseRequest` returns `poAccepted` | create the lifecycle; `Advance(rsReceived)` |
| `ServeRequests`, after `ParseRequest` returns `poRejected` | create the lifecycle; `Advance(rsReceived)` — a 400 goes through the same write path, so it has a lifecycle too |
| `ServeRequests`, file-hook branch, after `ServeFromFile` succeeds | `Advance(rsResponded)` |
| `ServeRequests`, offload branch, after `Submit` succeeds | `Advance(rsFollowup)` — the work now outlives the response |
| `ServeRequests`, offload branch, `Submit` refused (503) | `Advance(rsResponded)` |
| `ServeRequests`, after `BuildResponseFrom` / `BuildResponse` succeeds | `Advance(rsResponded)` |
| `ServeRequests`, immediately before the inline handler runs | `Advance(rsHandling)` — **after** the offload branch, because offloaded work is not handled inline and publishes `rsFollowup` instead |
| `DrainWork`, offload result delivered | `Advance(rsResponded)` on the *waiting* slot's lifecycle, **after** the state guard |
| `OnWritable`, response fully flushed (keep-alive branch) | `Finish` |
| `ReleaseSlot` | `Finish` — **unconditionally**, including `csFree` re-entry and a `Connection: close` flush |

**Why `Finish` is in two places, not one.** An earlier draft of this
specification put it only in `ReleaseSlot`, on the reasoning that every close path
funnels through it. That reasoning is correct for a disconnect, a timeout and a
write error — and **wrong for keep-alive**, where the socket stays open for the
next request and `ReleaseSlot` is not reached until the client eventually hangs
up. A completed request would then sit unfinished for the life of the connection.

So the rule is: **a request finishes when its response is fully on the wire.**
That is the `OnWritable` exit which returns the connection to `csReading` — on
both the `WantClose` and keep-alive branches — and `ReleaseSlot` keeps a `Finish`
as well, because it is idempotent and it is the funnel for the requests that never
reach a flush: an abandoned connection, a timeout, a failed stream, a refused
offload.

`ReleaseSlot` and the flush point are the only two, and they are ordered: a
keep-alive request finishes at the flush and `ReleaseSlot` finds nothing to do
later; a close-after-write request reaches both and the second call is a no-op.

### 4.3 The guard order in `DrainWork`

A worker's result may arrive after the slot was closed and *reused*. The existing
guard (`State <> csWaiting` → `Continue`) already protects reactor state. The
lifecycle needs the mirror of that guard: advance only when the slot still holds
the lifecycle that submitted the work.

`TWorkOutcome` carries no request identity today, and adding one is a larger
change than this feature needs (there is exactly one in-flight request per slot,
and `csWaiting` is only set by the offload branch). So the rule is: **advance
only after the state guard passes**, i.e. only on a slot still known to be
waiting on that offload. This is sound because a slot in `csWaiting` cannot have
started a new request — `ServeRequests` is not called while waiting.

### 4.4 Observability, not participation

`OnStage` is an optional `TStageObserver` property. The default is `nil` and the
default path costs one `Assigned` test per transition. The lifecycle is **not**
consulted to decide behaviour: the reactor reads keep-alive from the parsed
request, not from the lifecycle, so a subscriber that raises is the subscriber's
bug and cannot change what is written to the socket.

## 5. Tests (normative)

Unit (`tests/TestHttpLifecycle.pas`, 9 — already green): broadcast, ordering of
`rsCompleted` after `rsResponded`/`rsFollowup`, idempotent `Finish`, late
subscriber sees nothing, `Advance`-after-`Finish` raises, terminal hook once,
multicast, destructor backstop.

Socket (`tests/TestHttpReactor.pas`, new):

| Test | Asserts |
| --- | --- |
| `LifecycleObservesAServedRequest` | a request yields `received`, `responded`, `completed`, in order |
| `LifecycleCompletesOnARejectedRequest` | a malformed request still yields `completed` |
| `LifecycleCompletesWhenTheClientDisconnects` | a client that vanishes mid-response still yields `completed` |
| `LifecycleIsPerRequestNotPerConnection` | two requests on one connection yield **two** complete lifecycles, not one |
| `LifecycleReportsFollowupForOffloadedWork` | the offload path yields `followup` then `responded` |

## 6. Error Handling

- `Advance` after `Finish` raises `Exception` with the stage name. Not caught by
  the reactor: a sequencing bug must fail loudly (see FEATURE Risks).
- An observer that raises propagates out of `Broadcast` into the reactor loop.
  Accepted for v1 — the alternative is a `try/except` per transition on the hot
  path, paying for a failure mode that only a bad subscriber creates. Recorded as
  a `ponytail:` note at the call site if the cost ever shows.

## 7. Rejected Designs

- **Cold `TObservable<TRequestStage>`.** Subscribing would run the request again
  per subscriber. A request is in flight; nothing may re-execute it.
- **A `rsFailed` stage.** `TSubject.OnError` already exists; adding a stage
  duplicates it and complicates the exhaustive `case`.
- **Per-connection lifecycle with a `Reset`.** Would require editing the vendored
  `TSubject`. See 4.1.
- **Callback list instead of a subject.** Loses `ISubscription` and its
  automatic unsubscribe on free, which is the mechanism that keeps a freed
  middleware from being called.
