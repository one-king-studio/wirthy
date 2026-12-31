# Implementation Plan: Firewall v1

**Related Specification:** [Firewall_v1.SPEC.md](Firewall_v1.SPEC.md)
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

One middleware link in `src/http`, driven by rules that reload at runtime.
**Phase 1–2** build the pure rule engine (facts → rule → decision, no HTTP at
all, testable from values); **Phase 3** wraps it in the `TMiddleware` link and
its actions; **Phase 4** the rule store, the reload and the shared cache
counter; **Phase 5** validation and the gate. Every task starts with a failing
test.

## Implementation Tasks

### Phase 0 — the artifact chain and the file

- [x] `FEATURE.md`, `Firewall_v1.SPEC.md`, this file (22 decisions)
- [x] Rows in `docs/features/FEATURES.md` (Application layer) and `ROADMAP.md`
- [x] **No `wirthy.mk` change**: the link lives in `src/http` (decision 1) —
      there is no new library root to register
- [x] Create `src/http/Wirthy.HttpFirewall.pas`, and register
      `Wirthy.HttpFirewall.Test` in the `uses` clause of `tests/WirthyTests.pas`
      — FPC does not auto-link test units (suite `TFirewallEngineTest`, 9 tests)

### Phase 1 — the pure rule engine (no HTTP)

- [x] **Define** in the interface section only: `TFirewallFacts`,
      `TFirewallConditionKind`, `TFirewallCondition`, `TFirewallGroupMode`,
      `TFirewallGroup`, `TFirewallActionKind`, `TFirewallAction`,
      `TFirewallMode`, `TFirewallRule`, `TFirewallDecision`, the constants
- [x] **Test**: `FirstMatchWinsAndPriorityIsHonoured` — two rules both match;
      the lower priority wins, ties by insertion order
- [x] **Implement**: the decision function over `TFirewallFacts` — lowest
      priority first, first match wins
- [x] **Test**: `AllConditionsOfARuleMustHold` (a `gmAll` group),
      `AnyConditionInAnAnyGroupIsEnough` (a `gmAny` group)
- [x] **Implement**: group evaluation — ANY-of groups, ALL-of/ANY-of within
- [x] **Test**: `ANegatedConditionIsTheException` — `peer /24 AND NOT path
      /login` blocks the range except the login path
- [x] **Implement**: `TFirewallCondition.Negate`
- [x] **Test**: `AHostRuleMatchesTheHostHeaderOnly` — port stripped,
      case-insensitive
- [x] **Implement**: `fcHost`, `fcMethod`, `fcPathPrefix`, `fcPathGlob`
- [x] **Test**: `ACidrRuleMatchesTheRangeAndNotTheNeighbour` — IPv4 CIDR;
      an IPv6 literal parsed, not crashed
- [x] **Implement**: `fcPeer`, `fcPeerCidr` (a bounded parser)
- [x] **Test**: `ATemporaryRuleExpiresWithoutAWriter` — the injected clock past
      `ExpiresAtMs` and the rule no longer matches
- [x] **Implement**: the expiry check inline in the match (decision 12)
- [~] **Implement**: `fcRoute`, `fcQueryParam`, `fcRouteParam`, `fcHeader`,
      `fcPrincipal`, `fcScope`, `fcTimeWindow`, `fcReputation` — **PARTIAL in
      `4fafcf2`**: route, query param, header, principal and scope are in (the
      facts carry them); `fcRouteParam`, `fcTimeWindow` and `fcReputation`
      parse but answer `False` because their inputs (the route params, a clock,
      the provider) are not on `TFirewallFacts` yet — that is the next Phase 1
      bullet

### Phase 1.5 — compile the rule set (DONE, `66d074a`)

The measurements in `docs/research/firewall-rule-cost.md` (`make firewall-bench`)
found the per-call sort (O(N^2) with reversed priorities: 25 ms at 6,000 rules)
and the per-evaluation condition parsers (`fcPeerCidr` 935 ns, `fcHeader` 439,
`fcQueryParam` 385). `TFirewallRuleSet` fixes both — sort once at load,
pre-parse every condition, no allocation on the match path.

- [x] **Implement**: `TFirewallRuleSet` — sorted at Create, every condition
      pre-parsed (CIDR to net/mask, host and header name lowercased, query
      param split), in-place matching (`HeaderMatchNoAlloc`,
      `QueryParamMatchesNoAlloc`, `PrefixEq`, `HostEqLower`), no `Split`, no
      `SetLength`, no `Reason` string on the match path
- [x] **Test**: `TheCompiledSetAgreesWithTheReferencePath` (the differential
      oracle), `TheCompiledSetDoesNotAllocateOnTheMatchPath` (`GetHeapStatus`
      over 1,000 evaluations), `TheCompiledSetSortsOnceAtLoad`,
      `TheCompiledSetParsesACidrOnce` (a malformed CIDR fails closed),
      `TheCompiledSetMatchesQueryParamsAndHeaders`
- [x] **Bench**: the COMPILED arm in `examples/firewall_bench.pas` — 2.4–7.9x
      per condition, 5.32x on a 100-rule no-match scan (4,988 -> 938 ns)
- [x] **Parse the request side once** (`81992e7`): `TFirewallParsed` carries
      the peer's LongWord down the walk; `FNeedsPeer` keeps `ParseIPv4` off a
      set with no CIDR rule (unconditional it cost ~340 ns and turned a 34 ns
      `fcPeer` into 375 ns — the bench caught it)
- [ ] **Still open**: a discriminator index (bucket by method / first segment
      / peer /24) if a deployment has enough rules for the scan to show
- [ ] **Phase 3 must consume `TFirewallRuleSet`**, not the raw
      `TFirewallRuleArray`; `FirewallEvaluate` stays as the reference and the
      differential oracle

### Phase 2 — the rule store, the reload and the version (DONE)

- [x] **Test**: `AReloadFailureKeepsTheLastGoodSet` — a corrupt store does not
      open the gate
- [x] **Implement**: the rule set loaded from `IStorage` (a key per rule, a
      small text/JSON form), validated on load — an unknown kind or a malformed
      pattern refuses the set and keeps the previous one (decision 13)
- [x] **Test**: `TheStoreIsNotReadOnTheMatchPath` — a counting store, one
      request, zero reads (measured: 0 store calls over 100 evaluations)
- [x] **Implement**: `Reload`, the version compare in `OnTurn` (decision 11)
- [x] **Test**: `ARuleChangeReachesEveryWorker` — two reactors, one shared
      store, a rule added in one, the other obeys within `PollMs`
- [x] **Implement**: `AddRule` / `RemoveRule` (write the store, bump the
      version) and the `PollMs` poll
- [x] **Test**: `ARuleTextRoundTripsAndRefusesAMalformedRule`,
      `ARuleIsRemovedFromTheStoreAndTheSet` (5 tests in this phase)
- [ ] **NOT DONE — the shared `MAP_SHARED` version counter.** Only the polled
      store version key exists. The counter is the in-family optimisation: it
      needs a block created before the fork, which is `apps/server`'s to own
      (`TReactor`/the supervisor), so it belongs with the integration wiring
      rather than in `src/http`. Until it lands, every writer is out-of-family
      and `PollMs` bounds staleness for all of them — correct, just slower to
      notice (one poll interval rather than the next turn)
- [ ] **NOT DONE — `TFirewall.AsMiddleware` and the knobs.** `TFirewall` here
      has the authority side only (`Rules`, `Reload`, `OnTurn`, `AddRule`,
      `RemoveRule`, `Evaluate`); `LastDecision`, `PeerLookup`, `Schedule`,
      `CloseSlot`, `Reputation`, `TrustedProxies`, `AllowList`, `AnnounceRule`
      and `AsMiddleware` are Phase 3
- [ ] **Recorded divergences** (also in the SPEC): the store's rule keys are
      `firewall/rules/<id>.rule` with `firewall/version` beside them — the SPEC
      named the cache-tenant prefix `fw:` but never the *storage* keyspace; and
      `TFirewall` gained `Clock` (the injected clock, decision 12) and counters
      `LoadFailures` / `Reloads` / `LastError` (decision 13's "counted and
      logged")

### Phase 3 — the middleware link and the actions (DONE)

Every bullet is ticked below: the link, all seven actions (`drop`, `gate`,
`redirect`, `rewrite`, `delay`, `close-open`, and `rate-limit` is Phase 4),
the allow list, the trusted-proxy rule, the peer table and the per-rule
counter with its decision log. 12 tests, suite 30.

- [x] **Test**: `AWildcardRuleDropsTheConnection` — `Result := False`, **no
      bytes** on the sink, counted and logged with the rule id
- [x] **Test**: `AGateAnswersAStatusAndTheHandlerDoesNotRun` — 404 with a body,
      `Result := True`
- [x] **Test**: `ARedirectSetsTheLocationHeader`
- [x] **Implement**: `AsMiddleware`, `LastDecision`, and the `drop` / `gate` /
      `redirect` actions
- [x] **Test**: `ARewriteIsSeenByTheHandler` — the handler reads the changed
      header; the original `TRequest` is untouched
- [x] **Implement**: `faRewrite` — copy the record, point `Headers` at
      firewall-owned storage, call `ANext(NewReq, …)` (decision 17)
- [x] **Test**: `ObserveModeCountsAndNeverApplies`
- [x] **Implement**: the per-rule counter (`HitCount` / `Hits`) and the
      `DecisionLog` callback — decision 20's "counted per rule; logged",
      reported before the action runs so a drop can still be seen
- [x] **Implement**: `TFirewallRuleSet.EvaluateRule` — the same walk as
      `Evaluate`, but it also hands the link the matched rule's `Action` and
      `Mode`. A second lookup by id would be a linear scan per matched request
- [x] **Implement**: `TFirewallFacts` built from a `TRequest` (`BuildFacts`),
      and the peer resolution (`ClientOf`) with the trusted-proxy rule
- [x] **Implement**: `faDelay` — `TResponse.Await` + the app `Schedule`
      callback (decision 9). Past `FirewallMaxDelayMs` it gates with a 503
      instead of parking; with no `Schedule` assigned it fails closed with a
      reason rather than parking a connection nobody will resume
- [x] **Test**: `ADelayParksAndResumesThroughTheCallback` — the request is
      parked (Await set, the handler has NOT run), the scheduler is called with
      the rule's delay/status/body, and an over-cap delay is a 503 with no park
- [x] **Test**: `ATrustedProxyIsTheOnlyOneWhoseForwardedHeaderIsRead` — the
      header from an untrusted peer is ignored; behind a trusted proxy the
      client is the first address from the right that is not itself trusted,
      so a forged left-hand entry does not promote the client
- [x] **Test**: `TheKillSwitchGatesEverythingExceptTheAllowList` — a gate with
      no groups gates everything; an allow-listed path still answers; a path
      that only shares a prefix (`/healthz` for `/health`) is still gated
- [x] **Implement**: `AllowList` — the exemption the kill-switch rule consults
      (decision 19). Applied to a GATING action only: exempting a drop would
      be a bypass
- [x] **Test**: `APeerRuleMatchesTheSlotKeyedAddress` — the app's `PeerLookup`
      is consulted; a missing slot and a nil lookup both answer no match
- [x] **Implement**: `faCloseOpen` — the app `CloseSlot` callback; **and the one
      `src/server` addition**: `TReactor.CloseSlot(ASlot)` (decision 18). The
      reactor's method is a one-line exposure of the ONE close funnel
      (`CloseConnection` → `FCore.Close`), not a second close path; the current
      request is dropped too (`Result := False`, nothing written), and with no
      callback assigned the rule fails closed with a 503 rather than passing
- [x] **Test**: `ACloseOpenRuleClosesTheMatchingLiveConnection` (via the
      callback) — the slot is closed exactly once, a non-matching path is not
      closed, and a nil callback answers 503 instead of silently passing
- [x] **Test**: `TheSameLinkGuardsWsAndTheApi` — a `/ws` upgrade is gated before
      any 101. The fixture is checked with `WsCheckUpgrade` first, so a refusal
      can only come from the firewall; the drop wrote nothing and the handler
      never ran; the same link gated the API path too

**Recorded divergence — `TFirewallFacts.RouteId` is always `''`.** `TRouter.Match`
answers *whether* a path matched, not *which* pattern, and `TRouteMatch` carries
no pattern field. So an `fcRoute` condition matches nothing through the link
until the router exposes the matched pattern. The engine's `fcRoute` still works
(a test sets `RouteId` directly).

### Phase 4 — the rate limiter (in-process, v1) (DONE but the RESP client)

- [x] **Test**: `ARateLimitAnswers429WithRetryAfter` — over the limit ⇒ 429;
      under ⇒ the handler runs; the window expires and the next request passes
- [x] **Implement**: the v1 counter — an `IFirewallRateCounter` over an
      in-process `TCacheStore` (`IncrBy` + `SetDeadline`), **not** the
      RESP client (decision 22): `TFirewallCacheRateCounter`
- [x] **Test**: `ARateLimitFailsOpenWhenTheCounterRefuses` — a full store allows
      the request and counts the failure
- [x] **Test**: `ARateLimitRuleNeedsACounter` — a rate-limit rule is refused at
      load (and at write) with a reason naming the counter when `ARate` is nil,
      rather than silently allowing (the SPEC's contract block)
- [x] **Implement**: the `faRateLimit` arm — 429 + `Retry-After` (the rule's
      `RetryAfterSec` when set, else the window's remainder in seconds,
      rounded up). The counter key is `fw:ratelimit:<ruleId>:<peer>` (or the
      path when there is no peer), so the tenant prefix is decision 21's
- [ ] **Test**: `ARateLimitIsTheSameInEveryWorker` — an integration test, the
      one that only becomes true with the RESP client; mark it and name it
- [ ] **Implement** (cluster phase, deferred): the non-blocking RESP client over
      `TTcpConnect` + `IOutboundCall`, replacing the in-process counter behind
      the same interface

### Phase 5 — the peer address, the example, validation

- [ ] **Test**: `APeerRuleMatchesTheSlotKeyedAddress` — the app's `PeerLookup`
      is consulted and a missing slot answers `''` (no rule matches)
- [ ] **Implement**: `PeerLookup` — the app fills a slot-keyed table from the
      core's `OnAccept` with `fpGetPeerName` (decision 2); no `src/net` change
- [ ] An example: a route guarded by a `drop` rule, a `gate` rule and a
      rate-limit rule, with a rule added at runtime
- [ ] `make test SUITE=Wirthy.HttpFirewall.Test` (green)
- [ ] `make test` whole suite
- [ ] `make test-leak` — no rule set, counter, park or middleware link survives
- [ ] `make check` — `TestArchitecture` green (`src/http` never uses `src/server`)
- [ ] Update the SPEC on any divergence; rename this file to `Firewall_v1.DONE.md`

## Dependencies & Ordering

- Phase 1 before 3 — the engine is pure; the link is a wrapper over it
- Phase 2 before 4 — the reload carries the rate-limit rules too
- Phase 3 before 5 — the peer lookup feeds a condition the link evaluates
- **Not blocking**: the RESP client (Phase 4's last task) — decision 22 ships v1
  over an in-process `TCacheStore`

## Files to Create/Modify

```
src/http/Wirthy.HttpFirewall.pas
src/http/Wirthy.HttpFirewall.Test.pas
src/server/Wirthy.ServerHttpReactor.pas   (TReactor.CloseSlot(ASlot) — decision 18)
tests/WirthyTests.pas                     (add Wirthy.HttpFirewall.Test to uses)
docs/features/Firewall/Firewall_v1.TODO.md -> Firewall_v1.DONE.md
docs/features/FEATURES.md                 (Firewall row -> done)
```

## Notes & Considerations

- `ARequest` is `const` — a rewrite copies the record and passes the copy to
  `ANext`; the original stays valid for the rest of the chain.
- A drop is `Result := False` with **nothing written**; a gate is a status plus
  `Result := True`. Returning `False` after writing a status sends nothing.
- `TReactor.CloseSlot(ASlot)` is the one `src/server` addition decision 18
  names; the app's `CloseSlot` callback receives it as `TFirewallCloseSlot`.
- The rate counter in v1 is per-process; the cluster-wide number arrives with
  the RESP client and needs no contract change.
- Record any deviation from the SPEC here.
