# Component Specification: Cache Fill (the stampede gate) v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** planned — no code.
**Unit:** `src/cache/Wirthy.CacheFill.pas`, beside the store it serves.

## Purpose

`TCacheFill` is the cache's **fill gate**: the bookkeeping that makes one caller
produce a missing value while every other caller for that key waits for it. It
is a library primitive — an application calls it from a cache-aside read path
instead of writing its own map of futures and its own mutex.

It owns **who is allowed to produce**, and nothing else. It never touches the
value: the leader writes the value into `TCacheStore` and then reports that the
fill is complete; a woken waiter reads the value from the store like any other
reader. That keeps the gate's per-entry cost at one key copy and one integer.

## Settled decisions

| # | Decision | Value |
| --- | --- | --- |
| 1 | Scope | **Per process.** One worker per key means a gate is per worker: `--workers 4` can fill one key up to four times. Stated, not solved (Cache SPEC decision 7). |
| 2 | Threading | **Reactor thread only. No lock, no critical section, no thread, no `TThread`** — the same rule as `TCacheStore` (Cache SPEC decision 7). A lock in `src/cache` is a spec violation. |
| 3 | Waiting | **A parked connection, not a blocked thread.** The gate records a slot; the reactor stops watching it until the gate resolves it (the queue's BPOP rule, `Queue_v1.SPEC` § *The blocking pop*). |
| 4 | The value | **Not carried by the gate.** The leader writes it to the store and then completes the fill; the waiter reads it from the store. The gate holds keys, never values. |
| 5 | The key | **Owned copy.** The gate copies the key out of the caller's slice, because a slice into a connection buffer dies with the connection. |
| 6 | The wake | **One callback, fired on the reactor thread, exactly once per waiter**, after the gate is already consistent — so a handler may call back into the gate. |
| 7 | Deadlines | **Absolute monotonic ms**, like the store's TTLs. A fill and each waiter have one; expiry is **lazy on the way in** (a new caller for an expired fill expires it first) plus a **per-turn sweep**. |
| 8 | Bound | `MaxFills` open fills. A `BeginFill` with the table full answers `cfRefused` — the caller refuses the request; it never starts a N-th producer. Waiters are bounded by the connection table, which is the natural bound. |
| 9 | A failed fill | **Not converged into a value and not cached.** `Fail` answers every waiter `foFailed` and closes the fill so the next caller retries. |
| 10 | A leader's connection closing | **Does NOT abort the fill.** The producer is already running; the value is still worth storing and its waiters still worth answering. The fill is released by `Complete`, `Fail` or its deadline. |
| 11 | A waiter's connection closing | **`Abandon(slot)`** removes that one waiter; the fill is unaffected. A gate that resumed a recycled slot would answer a connection that never asked — the queue's `ResumeIfParked` rule. |
| 12 | Storage | The key dictionary is a **plain array**, linear-scan on a miss. Fills are rare (one per miss that costs something), the array is `MaxFills` long, and a hash table here would be a second data structure to keep consistent with the waiter lists. `ponytail:` ceiling and upgrade path stated in this table. |

**On decision 12, the ceiling and the upgrade path, stated as the ladder
requires:** a linear scan of `MaxFills` entries costs `MaxFills` key comparisons
per `BeginFill`, which is O(256) on a cold cache and O(1) in the case that
matters (a warm cache never calls `BeginFill` at all — see *The hit path*).
If a deployment ever shows the scan in a profile, the upgrade is the store's own
bucket shape: an open-chained array addressed by `CacheKeyHash`. Nothing else
about the contract changes, because no caller can see the dictionary.

## Requirements

### Functional

- [ ] **Leader / waiter decision.** `BeginFill` for a key with no fill in
      flight makes the caller the leader and opens a fill. For a key with a
      fill in flight it registers the caller's slot as a waiter.
- [ ] **One fill per key.** A second leader for the same key while a fill is
      open is impossible: `BeginFill` answers `cfWaiter`.
- [ ] **Complete.** Answers every waiter for that key with `foFilled` and
      closes the fill. Returns how many waiters were answered.
- [ ] **Fail.** Answers every waiter with `foFailed` and closes the fill.
      Nothing is stored; the next `BeginFill` is a leader.
- [ ] **Abandon.** Removes one waiter by slot, without affecting the fill.
- [ ] **Expire.** Answers any waiter past its deadline with `foExpired`, and
      closes any fill past its own deadline (answering its remaining waiters
      `foExpired`). Returns how many waiters it answered.
- [ ] **Lazy expiry.** `BeginFill` for a key whose fill has passed its deadline
      expires that fill first (answering its waiters) and then decides afresh —
      a new caller is the leader, never joined to a dead fill.
- [ ] **Refusal.** `cfRefused` when the fill table is full and the key has no
      fill. The gate's state is unchanged on a refusal.
- [ ] **Introspection.** `InFlight(key)`, `WaiterCount(key)`, `OpenFills`,
      `Stats`.
- [ ] **A `Wake` of nil is legal**: the gate is then pure bookkeeping, which is
      how the unit tests drive it. Every state transition still happens.

### Non-Functional

- [ ] **No lock, no thread** anywhere in the unit (see decision 2).
- [ ] **Codec/file dependencies**: `Wirthy.CacheStore` (for the clock type),
      `Wirthy.Slice` — nothing else, so `make cache-isolation` still passes.
- [ ] **Leak-clean**: no `GetMem` without a matching `FreeMem`; no object owned
      by the gate that `Destroy` does not release.
- [ ] **Re-entrancy-safe**: any `Wake` handler may call `BeginFill`, `Complete`,
      `Fail`, `Abandon` or `Expire` on the same gate.
- [ ] `-Sew` clean: every `case` arm of `TCacheFillRole` / `TCacheFillOutcome`
      handled explicitly in the tests and the unit; no bare `else`.

## Contracts & Interfaces

```pascal
unit Wirthy.CacheFill;
{ The cache's fill gate: one caller produces a missing value, every other
  caller for that key waits for it.

  REACTOR-THREAD ONLY, like the store it serves. No lock, no critical section,
  no thread: waiting is a PARKED CONNECTION the gate records by slot, not a
  blocked thread. The gate holds keys, never values - the leader writes the
  value into TCacheStore and then reports the fill complete, and a waiter
  reads it from the store like any other reader.

  SCOPE: per process. One worker per key means one gate per worker, so N
  workers can fill one key N times. That is the existing sharding model
  (Cache_v1.SPEC decision 7), not a new limitation. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.CacheStore;

const
  { How long a fill may stay open before its waiters are released. 500 ms is
    generous for an in-process cache-aside fill - it is a backstop for a
    producer that hung, not the normal path. Overridden by the config. }
  CacheFillDefaultDeadlineMs = 500;
  { Open fills. An array, linearly scanned (decision 12). }
  CacheFillMaxFills = 256;

type
  { The decision BeginFill returns.

    cfLeader   this caller produces the value; complete or fail the fill
    cfWaiter   a fill is in flight; the caller PARKS the slot and waits
    cfRefused  the fill table is full; the caller refuses the request. It
               must NOT start a second producer. }
  TCacheFillRole = (cfLeader, cfWaiter, cfRefused);

  { How a waiter was resolved.

    foFilled   the value is in the store; read it
    foFailed   the leader's producer failed, or gave up on the fill
    foExpired  the waiter's or the fill's deadline passed first }
  TCacheFillOutcome = (foFilled, foFailed, foExpired);

  { Invoked on the reactor thread for ONE resolved waiter, exactly once.

    AKey is the gate's own copy of the key and is valid only for the duration
    of the call. The VALUE is not passed: it is in the store, and the waiter
    reads it from there (decision 4).

    The gate is already consistent when this fires, so the handler MAY call
    back into the gate - but it must not free the gate. }
  TCacheFillWake = procedure(ASlot: Integer; AOutcome: TCacheFillOutcome;
    const AKey: TSlice) of object;

  TCacheFillConfig = record
    { Absolute-deadline budget for a fill and, by default, for its waiters.
      0 means CacheFillDefaultDeadlineMs. }
    DeadlineMs: Int64;
    { Open fills. 0 means CacheFillMaxFills. }
    MaxFills: Integer;
    { The host's resume. NIL makes the gate pure bookkeeping: every transition
      still happens, no connection is resumed. This is what the unit tests
      drive, and what a consumer that polls the gate wants. }
    Wake: TCacheFillWake;
  end;

  TCacheFillStats = record
    FillsStarted: Int64;
    FillsCompleted: Int64;      { Complete answered at least one waiter, or none }
    FillsFailed: Int64;         { Fail }
    FillsExpired: Int64;        { the fill's own deadline passed }
    WaitersJoined: Int64;
    WaitersAnswered: Int64;     { foFilled + foFailed, by Complete/Fail }
    WaitersExpired: Int64;
    WaitersAbandoned: Int64;    { the connection closed first }
    Refusals: Int64;            { cfRefused: the table was full }
  end;

  TCacheFill = class
  public
    { AClock nil means GetTickCount64, as the store does. }
    constructor Create(const AConfig: TCacheFillConfig;
      AClock: TCacheClockMs = nil);
    destructor Destroy; override;

    { THE DECISION. AKey is copied. ASlot is the connection to park, and is
      used only for cfWaiter; pass -1 when there is no slot (a background
      filler). ADeadlineMs is absolute on this gate's clock; 0 means the
      config's budget from now.

      Lazy expiry: if AKey's fill has already passed its deadline, that fill
      is expired first - answering its waiters - and the caller is then
      decided afresh, as the leader. }
    function BeginFill(const AKey: TSlice; ASlot: Integer;
      ADeadlineMs: Int64): TCacheFillRole;

    { The leader put the value in the store. Answer every waiter with foFilled
      and close the fill. Returns how many waiters were answered; 0 when there
      was no fill for the key (a leader that gave up, or a duplicate call). }
    function Complete(const AKey: TSlice): Integer;

    { The leader could not produce a value. Answer every waiter with foFailed
      and close the fill, so the next caller starts a fresh one. Nothing is
      stored. Returns how many waiters were answered. }
    function Fail(const AKey: TSlice): Integer;

    { A waiter's connection closed. Remove that one waiter. False when ASlot
      was not waiting on any fill - which is the normal case for a close. The
      fill itself is unaffected (decision 11). }
    function Abandon(ASlot: Integer): Boolean;

    { THE TURN SWEEP, the same contract as the store's TTL sweep. Answers every
      waiter whose own deadline has passed, and closes every fill whose
      deadline has passed (answering its remaining waiters). Returns how many
      waiters it answered. }
    function Expire: Integer;

    { Read-only checks, for tests and for an operator's INFO. }
    function InFlight(const AKey: TSlice): Boolean;
    function WaiterCount(const AKey: TSlice): Integer;
    function OpenFills: Integer;
    property Stats: TCacheFillStats read FStats;
  end;
```

## The mechanism, and where each piece comes from

| Piece | How |
| --- | --- |
| The decision | one array of open fills, keyed by an owned copy of the key |
| The waiting | a waiter list per fill: `(Slot, DeadlineMs)`. No thread, no poll |
| The wake | `Wake(slot, outcome, key)` — the host's resume, called on the reactor thread |
| The expiry | a per-turn `Expire`, plus lazy expiry inside `BeginFill` |
| The bound | `MaxFills`, refused rather than grown |
| The recycled slot | `Abandon(slot)` on the connection's close |

**The waiter list is per FILL, not global.** A fill knows its waiters; a waiter
therefore does not need a back-pointer to its fill, and `Complete(key)` can
answer every waiter without scanning anything else. `Abandon(slot)` is the one
operation that has to search — it scans the open fills' waiter lists, which is
bounded by the fill count and only runs when a connection closes.

**The order inside a wake-bearing call.** `Complete`, `Fail` and `Expire`
each: (1) close the fill, (2) detach its waiter list, (3) fire the wakes. Steps
1 and 2 happen before any handler runs, so a handler that re-enters the gate
sees a consistent one — and a handler that calls `Complete` for the same key is
a no-op, not an infinite loop.

**The hit path costs nothing.** A cache HIT never calls the gate: the consumer
does `store.Get`, and only on a miss does it call `BeginFill`. That is what
keeps the gate off the hot path and out of the existing cache benchmark rows.

## The consumer (a task, not this primitive)

The gate is pure bookkeeping so that the reactor integration can be built on
top of it without the unit depending on `src/net` or `src/server`:

1. a cache-aside route does `store.Get(key)`; on a hit, answer as today;
2. on a miss it calls `BeginFill(key, slot, 0)`:
   - `cfLeader` — submit the producer to the work pool, park the slot, and when
     the outcome drains: write the value into the store and `Complete(key)`;
     on a producer error, `Fail(key)`;
   - `cfWaiter` — park the slot and wait. The wake handler resumes it, and the
     resumed handler answers from the store (or from the outcome);
   - `cfRefused` — answer 503, do not stampede;
3. the connection's close calls `Abandon(slot)`; `Expire` runs from the
   reactor's per-turn hook, beside the store's `Sweep` and `Trim`.

Steps 2 and 3 need the **park-awaiting seam** the HTTP host does not have yet
(`IProtocolHost` can only park on something it submits). That is tracked as its
own task and is where the benchmark route `/cached-slow` comes in: with the
seam and the gate, N concurrent misses pay the producer's cost **once**, which
is the row that prices the gate.

## Prior art (Ponytail, rung by rung)

- **Rung 1 — build it at all?** Yes. `TCacheStore` has no notion of a loader, so
  a miss cannot be coalesced; the behaviour is what a cache is expected to have
  once a miss is expensive. See FEATURE.md § *Problem Statement*.
- **Rung 2 — reuse:** the STRUCTURE of the queue's waiter registry
  (`src/queue/Wirthy.QueueHost.pas`): `FWaiters` with `(slot, key, absolute
  deadline)`, a wake that runs on the reactor thread in the same turn the
  completion drains, `ExpireWaiters` as a per-turn sweep, `ForgetSlot`/`Abandon`
  for a closed connection. Copy the shape, not the unit: `Wirthy.QueueHost`
  lives in `src/queue`, which is ABOVE `src/cache` and may not be used from it.
- **Rung 3 — RTL/FCL:** none. A `TMultiReadExclusiveWriteSynchronizer` or a
  `TEvent` would be a blocked thread, which is the wrong design (see the
  measurement in `Wirthy.WorkPool`'s header).
- **Rung 4/5/6 — platform / deps / one-liner:** nothing; the mechanism is three
  arrays and a callback.

## Validation rules

### Input

- A key is a `TSlice`; an empty key is legal (the store accepts one) and the
  gate must not treat it specially.
- `ASlot` is an opaque integer to the gate: it never dereferences it. `-1`
  means "no slot".
- `ADeadlineMs` is an absolute monotonic millisecond value; `0` asks for the
  config's budget. A deadline in the past is not an error — the fill or waiter
  is simply expired on the next sweep (and lazily, on the next `BeginFill`).
- `MaxFills < 1` in the config means `CacheFillMaxFills`; `DeadlineMs <= 0`
  means `CacheFillDefaultDeadlineMs`.

### Output guarantees

- `Complete`/`Fail` return the number of waiters they answered; a call for a
  key with no fill returns 0 and changes nothing.
- A waiter is answered **exactly once**: by `Complete`, `Fail`, `Expire`, or
  not at all if `Abandon` removed it first.
- The gate is consistent before any `Wake` fires (see *The mechanism*).
- `InFlight` is false after `Complete`, `Fail`, or an expiring `Expire`.

## Error handling

No exceptions are raised by the gate other than from `Create` (nothing) and
none are caught. The failure modes are the outcomes:

| Situation | The gate's answer |
| --- | --- |
| The table is full and the key has no fill | `cfRefused`; state unchanged; `Refusals` incremented |
| The producer failed | `Fail` → every waiter `foFailed` → the next caller is a leader |
| The producer hung | `Expire` (or lazy expiry) → every waiter `foExpired` → the next caller is a leader |
| A waiter's client left | `Abandon(slot)` → that waiter is dropped; the fill continues |
| The leader's client left | nothing to the gate (decision 10); the fill finishes or expires |
| A duplicate `Complete` for the same key | 0, no state change |

## Testing requirements

Colocated: `src/cache/Wirthy.CacheFill.Test.pas`, dotted unit `Wirthy.CacheFill.Test`,
added to the `uses` clause of `tests/WirthyTests.pas`. No socket, no reactor, and
**no sleeps** — the clock is injected, exactly as the store's tests do it. The
wake is a test method pointer that records calls into an array.

Each item is one named `TTestCase` method:

- [ ] `AFirstCallerIsTheLeader` — `BeginFill` on an absent key → `cfLeader`,
      `InFlight` true, `OpenFills` 1.
- [ ] `ASecondCallerForTheSameKeyIsAwaiter` — wait, two `BeginFill`s, the
      second is `cfWaiter` and `WaiterCount` is 1.
- [ ] `ADifferentKeyGetsItsOwnFill` — the second key is an independent leader.
- [ ] `CompleteAnswersEveryWaiterOnceAndClosesTheFill` — two waiters, one
      `Complete`; both wakes fire with `foFilled` and the same key; returns 2.
- [ ] `CompleteWithNoWaitersStillClosesTheFill` — the leader answers its own
      request; `InFlight` false; returns 0.
- [ ] `AfterCompleteANewCallerIsTheLeader` — the next `BeginFill` is a leader.
- [ ] `FailAnswersEveryWaiterAndLetsTheNextCallerRetry` — both waiters get
      `foFailed`; the next `BeginFill` is a leader.
- [ ] `FailOnAKeyWithNoFillIsANoOp` — returns 0, nothing changes.
- [ ] `AbandonRemovesOnlyThatWaiter` — two waiters; `Abandon` one; `Complete`
      returns 1 and only the other slot is woken.
- [ ] `AbandonOfASlotThatIsNotWaitingIsFalse`.
- [ ] `AbandonDoesNotAbortTheFill` — the fill still completes for the others.
- [ ] `ExpireAnswersAWaiterWhoseDeadlinePassed` — the waiter's deadline passes
      by the injected clock; `Expire` answers it `foExpired`, the fill stays
      open for the leader.
- [ ] `ExpireClosesAFillWhoseDeadlinePassed` — the fill's deadline passes;
      `Expire` answers its waiters `foExpired` and `InFlight` becomes false.
- [ ] `ExpireDoesNothingBeforeTheDeadline` — returns 0, waiters intact.
- [ ] `BeginFillLazilyExpiresAnOverdueFill` — the fill's deadline has passed;
      the next `BeginFill` answers the old waiters and makes ITSELF leader.
- [ ] `TheFillTableFullAnswersRefusedAndChangesNothing` — `MaxFills = 2`;
      a third key → `cfRefused`, `OpenFills` still 2, `Refusals` 1.
- [ ] `ARefusedKeyThatIsAlreadyBeingFilledIsStillAwaiter` — the table is full
      but THIS key has a fill: `cfWaiter`, not `cfRefused`.
- [ ] `AKeyWithACopyOutlivingTheCallerIsStillFound` — the caller's key buffer is
      overwritten after `BeginFill`; `Complete` with a fresh equal slice finds
      the fill (proves the gate made its own copy).
- [ ] `AWaitersOwnKeyBufferIsNotRetained` — the key slice passed to `Wake` is
      valid during the call and does not dangle afterwards; `Destroy` is
      leak-clean under `make test-leak`.
- [ ] `TheHitPathNeverTouchesTheGate` — a test-harness-level assertion: with a
      filled store, the consumer's read path calls `Get` and not `BeginFill`.
- [ ] `StatsCountEveryTransition` — one of each: a fill that completed, one
      that failed, one that expired, one waiter abandoned, one refusal; assert
      every counter.
- [ ] `AWakeHandlerMayReEnterTheGate` — the wake handler calls `Complete` for a
      key and `BeginFill` for another during a `Complete`; no crash, no
      double-answer.
- [ ] `DestroyWithOpenFillsIsLeakClean` — a gate freed with open fills and
      waiters (no leak under heaptrc, no dangling key memory).

### What the tests must NOT need

- A socket, a reactor, or a work pool. The gate is pure bookkeeping.
- A sleep. Every deadline is driven by the injected clock.
- The store — except to prove the copy rule (one test builds a `TCacheStore`
  and reads the value back, which is the contract decision 4 rests on).

## Performance targets

- A cache HIT: **unchanged** — the gate is not called (`BeginFill` only on a
  miss).
- `BeginFill` on an absent key: one string copy and one array slot, O(1) for
  the common case (no open fill); O(`MaxFills`) when the table is populated.
- `Complete`/`Fail`: O(waiters for that key) plus the size of the fill array.
- No allocation per hit; no allocation per wake.

## Security considerations

- A key is copied with `SetLength` + `Move`, as the store does; the length is
  the slice's, and the store's `MaxKeyBytes` cap is the caller's to enforce
  (the gate accepts what the store accepts).
- Waiters are connection slots; the gate never dereferences one, so a stale or
  recycled slot cannot be used to reach memory through the gate. The consumer
  is the one that must guard the resume (the queue's `ResumeIfParked`).
- The bound exists so mountains of concurrent misses cannot make the gate itself
  the allocation the attacker is asking for.

### Validation happens at WRITE time, not at READ time

Stated here because it is a property of the hit path this gate exists to keep
free, and it has been misread once:

- **A cache HIT is served with NO validation.** The consumer answers from the
  store directly (`store.Get` → `SetBodyView` → the response). There is no
  contract check, no JSON decode, no digest on the way out. The gates ran when
  the **producer built the value** (e.g. `TPgJob.Produce`: query → gate IN →
  transform → gate OUT → encode), and what was cached is that post-gate bytes.
- **This is deliberate and priced.** A `CheckRow` on a 10-column row is 1,671 ns
  (`contract-bench`); the `/pg` body is ~2,500 rows of a 175 KB JSON, so
  re-validating per hit would be ~4.2 ms against a ~66 µs hit (~60× slower).
  Validation is therefore a **write-time contract**: whoever writes a key is
  responsible for what it means; a reader trusts the store.
- **The corollary, and why keys are namespaced per route.** Because the hit
  path validates nothing and one `TCacheStore` is shared by every route, a key
  written by one route must not be readable by another. Before namespacing,
  warming `/cache?n=1024` (stores 1024 `'x'` under `body:1024`) and asking
  `/pg?k=body:1024` answered **200 with `Content-Type: application/json`** and
  1024 bytes of `x`. Each route now prefixes its own keys (`cache:`, `pg:`,
  `slow:`), so a route can only ever read its own. The check is
  `scripts/boot_smoke.sh`, which warms `/cache` and asserts `/pg` for the same
  key is NOT a 200.

## Success criteria

### Functional

- [ ] Every contract above is implemented.
- [ ] Every named test above exists and passes.
- [ ] `make check` green: tests, leak gate, `async-isolation`,
      `cache-isolation`, `queue-isolation`, boot smoke.
- [ ] The cache's 20-command RESP surface is UNCHANGED — no new command, no new
      reply. (The gate is a library primitive for an application's read path.)

### Quality

- [ ] No lock, no thread, no `TThread` in `Wirthy.CacheFill` (grep-able, and
      the same rule the store's tests already assert).
- [ ] The SPEC records the divergences, if the implementation found a better
      shape.

## Future considerations

- **A hash dictionary** if a profile ever shows the linear scan (decision 12).
- **Refresh-ahead / stale-while-revalidate**: the gate already names the leader,
  so serving a stale value to waiters instead of parking them is an additive
  outcome (`foStale`) and a different consumer policy.
- **A gate across workers**, via `src/events` or `src/queue`, for a deployment
  whose back end cannot tolerate N per-worker fills.
