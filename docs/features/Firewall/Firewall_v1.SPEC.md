# Component Specification: Firewall v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** specced — no code.
**Unit:** `src/http/Wirthy.HttpFirewall.pas` (index 17, `uses: support, cache,
storage, auth, ...` — everything above it; it is a middleware link, and a
middleware link is HTTP-shaped).

## Purpose

A **live request gate**: a `TMiddleware` link that answers a request before the
router's handler runs, driven by **rules** that can be changed without a
recompile, target one dimension or several, and expire on their own.

The router is the **whitelist** (a declared route is open); a firewall rule is a
**guard applied to it** (a blacklist/condition). A path no route claims is the
router's 404, unchanged.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **One middleware link, in `src/http` — no new ladder slot** | The rule vocabulary is HTTP (method, route, query, header); there is no HTTP-free form to lift. A separate `src/firewall` would need the adapter in a second unit and shift every ladder index above it in 30+ docs. The store and the rate-limit counter, which *are* HTTP-free, already live in `storage`/`cache` |
| 2 | **The peer address is app-supplied, keyed on `ACtx.Slot`** | The core discards `fpAccept`'s sockaddr (`NetReactorCore.AcceptOne`) and `TRequest` has no peer. `OnAccept` hands the app `PCoreConnection` (with `Fd`), `fpGetPeerName` is bound in `sockets`, and `ACtx.Slot` reaches a link — so a slot-keyed peer table owned by the app is the same shape as Auth's slot-keyed principal store. Upgrade path: a `TCoreConnection.Peer` field |
| 3 | **`X-Forwarded-For` is honoured ONLY from a trusted proxy** | There is no proxy awareness in the tree. Behind a reverse proxy every socket peer is the proxy; trusting the header from any peer is trivially spoofable. The list is configured; the client is the first address from the right that is not trusted |
| 4 | **Default: open for declared routes; a rule narrows** | A path the router claims is allowed; a rule guards it. An unmatched path is the router's 404. This is a deny-shaped restriction layer — deliberately NOT Auth's closed-by-default (SP-1) |
| 5 | **Rules are ordered: first match wins; explicit priority, then insertion order** | Deterministic and explainable: the id in the answer is the id of the rule that fired, and reordering is data, not code |
| 6 | **All conditions of a rule must hold (AND); a rule may have one or many** | A single-dimension rule is the degenerate case; a combination is the common one. Conditions are data, never a callback |
| 7 | **Actions are a closed set**: `drop`, `gate`, `redirect`, `delay`, `rate-limit`, `rewrite` | Each has a different shape and is testable from a `TRequest` value. `observe` is a **mode** (a rule that counts, enforces nothing), not an action |
| 8 | **`drop` = `Result := False`, nothing written. `gate` = write a status, `Result := True`** | The dispatcher returns `False` to the protocol → `paClose` → `CloseSlot`: the socket goes with no bytes. Return `False` after writing a status and the bytes are never sent |
| 9 | **`delay` parks the connection; it never blocks the loop** | `TResponse.Await` + an app-supplied scheduler callback (the firewall cannot call `TReactor.ResolveParked` — `src/http` cannot use `src/server`). Capped at `FirewallMaxDelayMs`; past the cap it gates instead (503) |
| 10 | **A rate-limit counter is a `TCacheStore.IncrBy` with a deadline** | The counter primitive already exists (atomic inside the store, TTL preserved). **Per-worker in v1** — N workers enforce N× the limit; a shared tier (the RESP cache server) is named as the upgrade path |
| 11 | **Live reload: a shared version counter for in-family writers AND a polled version key for out-of-family writers** | See "How a rule change reaches every worker" below. Plus per-rule **expiry evaluated inline**, so a temporary rule lapses with no writer at all |
| 12 | **A rule may carry `ExpiresAtMs`; expiry is checked in the match** | An agent's block is *temporary* by construction — nobody has to remember to remove it. Monotonic ms, injected clock for tests (the `TCacheStore` convention) |
| 13 | **A load failure keeps the LAST GOOD rule set** | An empty rule set silently opens everything; a corrupt store must not do that. The failure is counted and logged with the reason, and the old set keeps enforcing |
| 14 | **The rule store is the authority (`IStorage`); the in-memory set is the fast path** | Exactly Auth's validity-layer shape: issue/change writes the store; a worker reads on a version change. The store is never read in the match path |
| 15 | **TLS-level blocking lives at the accept hook, by peer IP** | Before a handshake there is no HTTP request. The accept hook can close a slot before any byte is read. **SNI-based** gating needs the server-side SNI callback, which is not bound (mbedtls exposes `set_hostname` for the client) — named as deferred |
| 16 | **IP reputation is a pluggable provider, not a shipped database** | A `IFirewallReputation` (score for an address, cached) as a rule condition. The library ships no data file, no GeoIP dependency |
| 17 | **`rewrite` builds a NEW `TRequest` and passes it to `ANext`** | `ARequest` is `const`; the link copies the record, points its header array at firewall-owned storage and calls `ANext(NewReq, ...)`. Lifetime: until the request completes |
| 18 | **A rule can close an ALREADY-OPEN connection (and a WebSocket)** | The gate ran at the 101; a live socket needs a push. The app supplies a close callback (`TFirewallCloseSlot`); `TReactorCore.Close(ASlot)` is public but `TReactor` does not expose it, so **`TReactor.CloseSlot(ASlot)` is the one small `src/server` addition this needs** |
| 19 | **A kill switch is a rule, not a flag** | `TAllowList` + a single persisted rule: every path except the allow list gets a gate. Persisted like any other rule so every worker sees it, and it expires like any other rule |
| 20 | **Every decision is a value: `TFirewallDecision`** | `RuleId`, `Action`, `Reason`, `Matched`. Counted per rule; logged; an optional response header names the rule that fired (off by default — a gate that advertises itself is a map) |

## Contracts

```pascal
unit Wirthy.HttpFirewall;

type
  { HOW a request came in, as many conditions as a rule may test. NOT a
    TRequest: the rule engine is pure and testable without one. }
  TFirewallFacts = record
    Path: string;              { decoded path }
    RawPath: string;           { as it arrived: a rule may match either }
    Method: string;
    Query: string;             { without the '?' }
    Peer: string;              { the client address }
    Headers: TStringArray;     { "Name: value", one per header }
    RouteId: string;           { the matched route pattern, '' when none }
    Principal: TPrincipal;     { from Auth's link when it is in front }
  end;

  { WHAT A RULE CAN LOOK AT. One kind per condition; all must hold. }
  TFirewallConditionKind = (
    fcAny, fcPeer, fcPeerCidr, fcMethod, fcPathPrefix, fcPathGlob,
    fcRoute, fcQueryParam, fcRouteParam, fcHeader, fcPrincipal, fcScope,
    fcTimeWindow, fcReputation);

  TFirewallCondition = record
    Kind: TFirewallConditionKind;
    { One open string per kind, parsed by the kind: an IP, a CIDR, a pattern,
      "name=value" for a parameter or header, a subject or scope, a window
      "22:00-06:00". }
    Value: string;
  end;

  { WHAT FIRES when every condition of a rule holds. }
  TFirewallActionKind = (
    faDrop, faGate, faRedirect, faDelay, faRateLimit, faRewrite, faCloseOpen);

  TFirewallAction = record
    Kind: TFirewallActionKind;
    Status: Word;              { faGate / faRedirect: the status }
    Body: string;              { faGate: optional }
    Location: string;          { faRedirect }
    DelayMs: Integer;          { faDelay, capped at FirewallMaxDelayMs }
    Limit: Integer;            { faRateLimit: requests per window }
    WindowMs: Integer;         { faRateLimit }
    RetryAfterSec: Integer;    { faRateLimit: the header value; 0 = derived }
    HeaderName: string;        { faRewrite: the header to set }
    HeaderValue: string;
  end;

  TFirewallMode = (fmEnforce, fmObserve);

  { ONE RULE. }
  TFirewallRule = record
    Id: string;                { unique; the id that is logged and counted }
    Priority: Integer;         { lower runs first; ties by insertion order }
    Conditions: array of TFirewallCondition;   { AND; empty = matches all }
    Action: TFirewallAction;
    Mode: TFirewallMode;
    ExpiresAtMs: Int64;        { 0 = never; MONOTONIC ms, injected clock }
  end;

  { WHAT THE LINK DECIDED, for the log, the counter and a test. }
  TFirewallDecision = record
    Matched: Boolean;
    RuleId: string;
    Action: TFirewallActionKind;
    Reason: string;
  end;

  { THE PEER ADDRESS SOURCE (decision 2): the app fills a slot-keyed table. }
  TFirewallPeerLookup = function(ASlot: Integer; out APeer: string): Boolean
    of object;

  { THE DELAY SCHEDULER (decision 9): the app parks and resumes. }
  TFirewallSchedule = procedure(ASlot: Integer; ADelayMs: Integer;
    const AStatus: Word; const ABody: string) of object;

  { THE LIVE-CONNECTION CLOSE (decision 18). }
  TFirewallCloseSlot = procedure(ASlot: Integer) of object;

  { AN OPTIONAL REPUTATION PROVIDER (decision 16). }
  IFirewallReputation = interface
    ['{7E4B1C9A-2D63-4F05-8B71-0C9E3A5D2F16}']
    { A score for an address: 0 clean, higher worse. ACached may be True when
      the provider itself caches. }
    function Score(const APeer: string; out AScore: Integer): Boolean;
  end;

  { THE FIREWALL. One per worker, owned by the app. }
  TFirewall = class
  public
    constructor Create(const ARouter: TRouter; const AStore: IStorage);
    destructor Destroy; override;

    { THE MECHANISM. Assign to the app's middleware chain; register it FIRST so
      it is outermost. Covering /ws is automatic: /ws is a route. }
    function AsMiddleware: TMiddleware;

    { THE LAST DECISION this link made — for a test or a log. }
    function LastDecision: TFirewallDecision;

    { ---- rule management (the store is the authority; these write it) ---- }
    function AddRule(const ARule: TFirewallRule; out AError: string): Boolean;
    function RemoveRule(const ARuleId: string; out AError: string): Boolean;
    { Reload from the store now. Normally called on a turn; exposed so a test
      does not have to wait for one, and so an app can force it on a signal. }
    function Reload(out AError: string): Boolean;
    { Once per turn: compare the version, poll when due, and re-read if the
      rules changed. False is never returned — a reload failure keeps the last
      good set (decision 13). }
    function OnTurn: Boolean;

    { ---- the knobs ---- }
    property PeerLookup: TFirewallPeerLookup;   { decision 2 }
    property Schedule: TFirewallSchedule;       { decision 9 }
    property CloseSlot: TFirewallCloseSlot;     { decision 18 }
    property Reputation: IFirewallReputation;   { decision 16 }
    property TrustedProxies: TStringArray;      { decision 3 }
    property AllowList: TStringArray;           { decision 19: the kill switch }
    property PollMs: Integer;                   { decision 11: default 1000 }
    property AnnounceRule: Boolean;             { the decision-20 header }
  end;

const
  FirewallMaxDelayMs = 10000;
  FirewallMaxRules = 1024;
  FirewallDefaultPollMs = 1000;
```

## How a rule change reaches every worker (decision 11)

This is the part the design has to get right, and the two mechanisms answer
different questions.

**A version counter** is one `Int64` in a `MAP_SHARED` block created *before*
the fork — the `TCacheBudget` shape (`Wirthy.CacheStore`). A writer bumps it
with a single atomic add; every worker's `OnTurn` compares its own copy against
the shared one and re-reads the rules when they differ.

- Cost per turn when nothing changed: **one compare**.
- Latency: the next turn (≤ the loop's 100 ms wait, or the next event).
- **Limitation:** it only works for a writer inside the same fork family. The
  shared block exists only in the process that created it and in children forked
  after it — an **external agent process** (a different parent, a different
  lifetime) cannot map it.

**A poll** reads a small version key from the store on a timer
(`PollMs`, default 1 s) and reloads when it changes.

- Cost: one small read per worker per `PollMs`; **bounded staleness** of one
  poll interval.
- Works for **any** writer: an agent in another process, an operator's CLI, a
  second node.

**Both, because the agent may be either.** An in-process agent (the embedded
monitor calling `AddRule`) bumps the shared counter and every worker obeys on
its next turn. An out-of-process agent writes the store's version key and every
worker picks it up within `PollMs`. And **expiry needs neither**: a rule with
`ExpiresAtMs` stops matching when its deadline passes because the match checks
it inline — so a temporary rule lapses with no writer, no bump and no poll.

```
agent in-process:  AddRule -> store write -> shared counter++ -> next turn: reload
agent out-of-proc: store write -> version key++ -> next poll: reload
temporary rule:    ExpiresAtMs reaches now  -> the match skips it (no reload)
```

## The action table

| action | how it answers | notes |
| --- | --- | --- |
| `drop` | `Result := False`, nothing written | the socket closes with no bytes (a FIN, not an RST); counted and logged **before** the close |
| `gate` | status + optional body, `Result := True` | 404 (a false front), 403, 429, 451, 503 |
| `redirect` | 3xx + `Location` | 301 / 302 / 307 / 308 |
| `delay` | `TResponse.Await`, resumed by the app scheduler | capped at `FirewallMaxDelayMs`; past the cap → 503 |
| `rate-limit` | 429 + `Retry-After` | a `TCacheStore.IncrBy` counter with a `WindowMs` deadline; per worker |
| `rewrite` | a NEW `TRequest` passed to `ANext` | sets/changes one header; the record is `const`, so the link builds a copy |
| `close-open` | closes matching **live** connections | via `CloseSlot`; the app enumerates its peer table |

`observe` is `Mode = fmObserve`: the rule matches, is counted and logged, and
**nothing is applied**.

## Error handling

| Situation | Answer |
| --- | --- |
| A rule with an unknown condition kind or action | refused at load with the rule id and the position; **the previous rule set stays** |
| A malformed pattern / CIDR / window | refused the same way |
| A rule set over `FirewallMaxRules` | refused; the previous set stays |
| The store is unreadable | the last good set keeps enforcing; counted and logged |
| No rule matches | `ANext` runs — the request is answered by the router as today |
| `RateLimit` store full (`-OOM`, evictable) | the counter is best-effort: the request is **allowed** and a count is reported — rate limiting fails **open**, like a cache |
| A delay past the cap | 503 instead of a park |

## Testing requirements

- [ ] `AWildcardRuleDropsTheConnection` — `Result := False`, **no bytes** on the
      sink, counted and logged with the rule id.
- [ ] `AGateAnswersAStatusAndTheHandlerDoesNotRun` — 404 with a body,
      `Result := True`.
- [ ] `ARedirectSetsTheLocationHeader`.
- [ ] `ADelayParksAndResumesThroughTheCallback` — the handler runs after the
      resume; a delay over the cap is a 503.
- [ ] `ARateLimitAnswers429WithRetryAfter` — over the limit ⇒ 429; under ⇒ the
      handler runs; the counter's deadline expires and the next request passes.
- [ ] `ARewriteIsSeenByTheHandler` — the handler reads the changed header; the
      original `TRequest` is untouched.
- [ ] `FirstMatchWinsAndPriorityIsHonoured`.
- [ ] `AllConditionsOfARuleMustHold` — one false condition and the rule does
      not fire.
- [ ] `ACidrRuleMatchesTheRangeAndNotTheNeighbour`.
- [ ] `ATrustedProxyIsTheOnlyOneWhoseForwardedHeaderIsRead` — the header from
      an untrusted peer is ignored.
- [ ] `ATemporaryRuleExpiresWithoutAWriter` — advance the injected clock past
      `ExpiresAtMs`; the rule no longer matches.
- [ ] `AReloadFailureKeepsTheLastGoodSet` — a corrupt store does not open the
      gate.
- [ ] `ObserveModeCountsAndNeverApplies`.
- [ ] `TheKillSwitchGatesEverythingExceptTheAllowList`.
- [ ] `ACloseOpenRuleClosesTheMatchingLiveConnection` (via the callback).
- [ ] `TheSameLinkGuardsWsAndTheApi` — a `/ws` upgrade is gated before any 101.
- [ ] `ARuleChangeReachesEveryWorker` — an integration test: two reactors, one
      shared store, a rule added in one; the other obeys within `PollMs`.
- [ ] `TheStoreIsNotReadOnTheMatchPath` — a counting store: a request with no
      version change performs zero store reads.
- [ ] `TestArchitecture` green: `src/http` may use `storage`, `cache`, `auth`;
      it never uses `src/server`.
- [ ] `make test-leak` clean: no rule set, counter or park survives.

## Performance targets

- **No allocation** on the match path for the common case (no rule matches).
- One extra `TRouter.Match` only when a rule carries a `route` condition — the
  match is 104 ns and flat to 10k routes; the result is computed once per
  request and shared across rules.
- A turn with no rule change costs one integer compare.

## Security considerations

- **A gate that advertises itself is a map**: the rule-id response header is off
  by default (`AnnounceRule`).
- **A drop is indistinguishable from a network fault** — that is the point for
  a probe, and the reason the drop is counted and logged before the socket goes.
- **Rules are configuration**: the store must be written only by a trusted
  caller. There is no "rule from a request" path; an admin route that writes
  rules is the app's, behind `Auth`.
- **The proxy header is attacker-controlled input** unless the peer is a
  trusted proxy (decision 3), and parsing it is bounded.
- **Rate limiting fails open** (a full cache allows), and the per-worker
  multiplication is stated rather than hidden (decision 10).

## Success criteria

- [ ] Every action in the table works on the HTTP API and the `/ws` upgrade.
- [ ] A rule added at runtime is obeyed by every worker within one poll
      interval (or the next turn for an in-process writer).
- [ ] A temporary rule lapses with no writer.
- [ ] A reload failure keeps the last good rules.
- [ ] `make check` green.
