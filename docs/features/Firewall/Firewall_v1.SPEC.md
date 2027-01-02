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
| 6 | **A rule is a small boolean: groups of conditions combined ANY-of, each group ALL-of or ANY-of, each condition negatable** | `peer 1.2.3.0/24 OR host api.example.com` needs OR, and `peer 1.2.3.0/24 AND NOT path /login` is the carve-out a block needs — negation means an exception is a condition, not a second action. One level of grouping covers every real rule; a nested tree is deferred. Conditions are data, never a callback |
| 7 | **Actions are a closed set**: `drop`, `gate`, `redirect`, `delay`, `rate-limit`, `rewrite` | Each has a different shape and is testable from a `TRequest` value. `observe` is a **mode** (a rule that counts, enforces nothing), not an action |
| 8 | **`drop` = `Result := False`, nothing written. `gate` = write a status, `Result := True`** | The dispatcher returns `False` to the protocol → `paClose` → `CloseSlot`: the socket goes with no bytes. Return `False` after writing a status and the bytes are never sent |
| 9 | **`delay` parks the connection; it never blocks the loop** | `TResponse.Await` + an app-supplied scheduler callback (the firewall cannot call `TReactor.ResolveParked` — `src/http` cannot use `src/server`). Capped at `FirewallMaxDelayMs`; past the cap it gates instead (503) |
| 10 | **Rate-limit counters live in ONE dedicated cache worker** | The limit must be constant across every web worker. That is exactly what a **single-worker** cache gives: `CacheOwnerOf` returns 0 for a worker count of 1 (`Wirthy.CacheStore.pas:627`), so that one worker owns the **whole keyspace** and its `INCR` **is** the global count — the "each worker owns its own heap" rule (Cache SPEC 7/15) is a *multi-worker* caveat and does not apply here. The cache's worker count is its own dial (`TCacheClusterSupervisor.Create(APort, AWorkers)`), **independent of the web workers**, and for the routing + firewall cache the value is **1**. A counter is a cache key: `IncrBy` inside the store (atomic, TTL preserved) with the window's deadline. v1's counter is an **in-process** `TCacheStore` behind `IFirewallRateCounter` (decision 22) — no RESP client exists yet; the non-blocking one over `TTcpConnect` + `Wirthy.Resp` is the cluster phase's first task, and leasing a block of tokens is the optimisation after that |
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
| 21 | **That one cache worker is SHARED: firewall counters, the auth/session validity cache and the config cache are all tenants of it, kept apart by key prefix** | The single-worker cache owns the whole keyspace (decision 10) — so it is the natural home for every small hot thing the web workers need to agree on, not a firewall-only server. **Tenancy is by key prefix**, and it is load-bearing: `apps/server/WirthyServer.lpr:738` already had to namespace per route (`cache:body:`) because an un-prefixed key written by one tenant is servable by another (one route answered another's bytes as the wrong Content-Type). Prefixes: `fw:` rate-limit counters, `auth:` validity grants, `cfg:` resolved config. **No routing whitelist tenant**: the whitelist IS the router's own match (`TRouter.Match`) — a declared route is open, an unmatched path is its 404 (decision 4) — so there is nothing to cache and no second whitelist to build. A **shared** cache means the budget is shared too: a tenant that fills it evicts its neighbours (the waterfall is `allkeys-lru`), so a tenant that must survive eviction says so rather than assuming, and the auth allow-list already fails **closed** on a miss by design (Auth decision 13) — an eviction is a 401, never a reopened door |
| 22 | **v1's rate counter is an IN-PROCESS `TCacheStore`; the RESP client is deferred to the cluster phase** | No RESP client exists in the tree yet (only the `Wirthy.Resp` codec and the `TTcpConnect`/`IOutboundCall` socket seam). `IFirewallRateCounter` is the seam, so v1 ships a counter over an in-process `TCacheStore` — correct for a single cache worker, which is what a single-web-worker deployment IS. The non-blocking RESP client (`TTcpConnect` + `IOutboundCall`) is the first task of the cluster phase and replaces the implementation behind the same interface; nothing in the contract changes when it lands |
| 23 | **The firewall is a PLUGGABLE module with NO router dependency — the app supplies the route match through `TFirewallRouteLookup`, and a rule that needs one is refused when there is none** | The router is optional too: a server that serves a single JSON-RPC handler needs no route table, and an app may use the firewall, the router, both or neither. So the firewall does not `uses Wirthy.HttpRouter`: `Create(AStore, ARate)` takes no router, and `RouteLookup` (the same shape as `PeerLookup`) is how it asks — the link runs outermost, so the router has not run yet and a route condition cannot read a dispatcher-made match. One callback yields both the pattern and the bound params, gated on `NeedsRoute`. With no lookup, a `route` or `route-param` condition is refused at ADD and at LOAD (`FirewallRuleNeedsRouter`) rather than left inert — the fail-loud shape a rate-limit rule with no counter takes. `--no-router --firewall` leaves the lookup nil, so a route rule cannot fire on a pattern the dispatch never consults |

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
    Host: string;              { the Host header, lowercase, port stripped }
    Peer: string;              { the client address }
    Headers: TStringArray;     { "Name: value", one per header }
    RouteId: string;           { the matched route pattern, '' when none }
    Principal: TPrincipal;     { from Auth's link when it is in front }
  end;

  { WHAT A RULE CAN LOOK AT. One kind per condition. }
  TFirewallConditionKind = (
    fcPeer, fcPeerCidr, fcHost, fcMethod, fcPathPrefix, fcPathGlob,
    fcRoute, fcQueryParam, fcRouteParam, fcHeader, fcPrincipal, fcScope,
    fcTimeWindow, fcReputation);

  { ONE TEST OVER THE FACTS. Negate inverts it, so an exception is a condition
    ("peer 1.2.3.0/24 AND NOT path /login") rather than a second action. }
  TFirewallCondition = record
    Kind: TFirewallConditionKind;
    { One open string per kind, parsed by the kind: an IP, a CIDR, a host
      name, a pattern, "name=value" for a parameter or header, a subject or
      scope, a window "22:00-06:00". }
    Value: string;
    Negate: Boolean;           { NOT this condition }
  end;

  { A GROUP IS ALL-OF OR ANY-OF, never both. One level: a rule holds GROUPS,
    and a group holds CONDITIONS. }
  TFirewallGroupMode = (gmAll, gmAny);

  TFirewallGroup = record
    Mode: TFirewallGroupMode;
    Conditions: array of TFirewallCondition;
  end;

  { WHAT FIRES when a rule holds (any of its groups, per the group's Mode). }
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

  { ONE RULE. The rule holds when ANY of its GROUPS holds; a group holds
    according to its own Mode (gmAll = every condition, gmAny = one of them).
    No groups means the rule matches every request — the kill-switch shape.
    One level of grouping is enough for every real rule: "a country OR a host",
    "this range AND NOT this path". A nested tree is deferred (decision 6). }
  TFirewallRule = record
    Id: string;                { unique; the id that is logged and counted }
    Priority: Integer;         { lower runs first; ties by insertion order }
    Groups: array of TFirewallGroup;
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

  { THE RATE COUNTER (decision 10). A counter is ONE CACHE KEY in the dedicated
    cache worker — `INCR` inside its store is atomic and its `PEXPIRE` is the
    window — so the count is global because that worker owns the whole keyspace
    (`CacheOwnerOf` returns 0 for a worker count of 1). No shared memory: the
    web workers are N separate processes and the cache worker is a different
    count of them entirely.

    The interface, not the wire: v1's implementation is an IN-PROCESS
    `TCacheStore` counter (decision 22) — No RESP client exists in the tree yet;
    a non-blocking one over `TTcpConnect` + `IOutboundCall` is the first task of
    the cluster phase, and it replaces the in-process counter behind this same
    interface. A full store (the cache's `-OOM` refusal) fails OPEN — the
    request is allowed and the refusal is counted. }
  IFirewallRateCounter = interface
    ['{3A9F7C21-5E84-4D6B-9B02-7C1E5A8D3F64}']
    { Count one hit for AKey within AWindowMs against ALimit. True when the
      count is allowed; False when it is over — ARetryAfterMs is then the
      window's remainder for the Retry-After header. A transport failure or a
      full store answers True (fail open) with AError set. }
    function Hit(const AKey: string; ALimit, AWindowMs: Integer;
      out ARetryAfterMs: Integer; out AError: string): Boolean;
  end;

  { THE FIREWALL. One per worker, owned by the app. ARate is the counter over
    the dedicated cache worker (decision 10); nil means rate-limit rules are
    refused at load with a reason rather than silently allowing. }
  TFirewall = class
  public
    constructor Create(const ARouter: TRouter; const AStore: IStorage;
      const ARate: IFirewallRateCounter = nil);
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

  { THE RULE STORE (decision 14) — the `IStorage` keyspace, NOT the cache's.
    One key per rule, so `List` enumerates the set and a writer touches exactly
    one file; the version key beside them is what the poll reads. The id is a
    key SEGMENT, so an id containing `/`, `..`, a newline or a NUL is refused at
    validation rather than allowed to walk out of the prefix. }
  FirewallRuleKeyPrefix = 'firewall/rules';   { + '/<id>.rule' }
  FirewallVersionKey = 'firewall/version';    { one Int64, bumped on a write }

  { THE TENANTS OF THE ONE CACHE WORKER (decision 21). Each is a key prefix in
    the SAME keyspace — the single worker owns it all — so an operator scanning
    it can tell a rate counter from a session grant from a route entry. The
    prefixes are contract, not decoration: `apps/server/WirthyServer.lpr:738`
    already had to namespace per route because an un-prefixed key written by
    one tenant is servable by another. }
  FirewallRateKeyPrefix = 'fw:';     { rate-limit counters (this feature) }
  AuthValidityKeyPrefix = 'auth:';   { the auth/session validity grants }
  ConfigCacheKeyPrefix = 'cfg:';     { resolved configuration }
```

### Recorded divergences from the contract block above

Added while implementing Phase 2; the contracts above were written before the
code and these are what it settled on.

- **`TFirewall.Clock`** — the injected monotonic clock (decision 12's "injected
  clock for tests", the `TCacheStore` convention). Without it a test of expiry or
  of the poll interval has to sleep.
- **`TFirewallSharedVersion`** — decision 11's in-family counter, as a small
  class beside the firewall (`7e435b2`): ONE Int64 in an anonymous `MAP_SHARED`
  block, created by the app BEFORE the fork, bumped with one
  `InterLockedExchangeAdd64`. `TFirewall.SharedVersion` takes it; nil falls back
  to the poll alone. The worker compares the block against what it last SAW
  (`FSharedSeen`), not against the store's version key — the block counts
  *bumps*, and the two numbers do not start equal. `AddRule`/`RemoveRule` bump
  it after the store write, so an in-family writer is obeyed on the next turn.
- **`TFirewall.Rules`**, **`LoadFailures`**, **`Reloads`**, **`LastError`** —
  read-only accessors: the compiled set for a test, and the decision-13 "counted
  and logged" counters with the reason the last load failed. The app's log line
  reads them; `src/http` has no logger of its own.
- **The rule text form** (`FirewallRuleToText` / `FirewallRuleFromText`) is
  line-oriented `key=value` with sequence values backslash-escaped, so a gate
  body containing a newline round-trips. `FirewallValidateRule` refuses a rule
  at load with its id and position; `FirewallRuleFromText` refuses an unknown
  field, an unknown kind or action, a bad polarity or a dangling escape.
- **A missing rules directory is an empty rule set, not a failure** — an
  unused firewall has no rules and the router answers as it always did
  (decision 4). Any *other* listing refusal fails the load and keeps the last
  good set.
- **`TFirewall`'s constructor does not raise** on an unreadable store: the
  failure is recorded in `LastError`/`LoadFailures` and the set is empty, so a
  caller can retry.
- **`TFirewall.DecisionLog`**, **`HitCount`**, **`Hits`**, **`Observing`** —
  decision 20's "counted per rule; logged". `src/http` owns no logger, so the
  firewall keeps the per-rule counts (a parallel array: the ids are few and a
  hit is a short linear scan) and hands the decision to an app callback, called
  **before** the action runs so a drop can still report itself.
- **`TFirewallRuleSet.EvaluateRule`** — the same walk as `Evaluate`, also
  handing back the matched rule's `Action` and `Mode`. The link needs both, and
  a second lookup by id would be a linear scan on every matched request.
- **`TFirewallFacts.RouteId` is the matched route pattern**, from
  `TRouteMatch.Pattern` (`02dcd25`, `e35d6f7`). The link is outermost, so the
  router has not run when the facts are built — this is a second `TRouter.Match`
  (104 ns, flat to 10k routes), paid only when a rule carries an `fcRoute`
  condition (`TFirewallRuleSet.NeedsRoute`, the same gate `FNeedsPeer` is for
  the CIDR parse). An unanswered match is `''`, including the 405 case where
  the path matched but no method did.
- **`TRouteMatch.Pattern`** — a slice into the router's own pattern string, so a
  match stays a plain copy. `TRouteNode.Patterns` is per **method**, not per
  node: `/a/:x` GET and `/a/:y` POST reach the same param kid, so a node-level
  pattern would answer the wrong one.
- **`TFirewallFacts.RouteParams`** — the bound params as `"name=value"`, one per
  entry, filled from the SAME `TRouteMatch` that yields `RouteId` (one match,
  two facts). `fcRouteParam` compares `name=value` against it, so
  `RouteParamMatches` (readable) and `RouteParamMatchesNoAlloc` (compiled twin)
  agree.
- **`TFirewallFacts.TimeOfDayMinutes`** — minutes since midnight, 0..1439, for
  `fcTimeWindow`; **-1 means unknown and a window then never matches**. The
  link fills it only when a rule carries a window
  (`TFirewallRuleSet.NeedsClock`), so a rule set without one pays no
  wall-clock call per request. A wrapping window (`22:00-06:00`) is the
  half-open `>= from or < to`; a non-wrapping one is end-exclusive, so
  `09:00-17:00` does not include 17:00. The window is parsed AT COMPILE, so
  the match path is two integer compares and no `Copy`.
- **An action whose callback is not assigned fails CLOSED with a 503 and a
  reason** — a rule that fired and was ignored is a gate that silently opened,
  which is the one failure this feature must not have. All seven action kinds
  are now implemented; the `case` has no `else`, so `-Sew` makes a future kind
  nobody wired up a compile error.
- **`TFirewallCacheRateCounter`** — the v1 `IFirewallRateCounter` over an
  in-process `TCacheStore` (decision 22). One cache key per (rule, client):
  `IncrBy` for the atomic count, `SetDeadline` for the window. The window is
  set by the hit that CREATES the key, so it does not slide — a sliding window
  would let a steady stream of requests keep a client locked out forever. A
  full store (or a key it cannot hold) fails **open** and is counted in
  `Failures`: a rate limiter that cannot count must not become a second outage.
- **`FirewallRateKeyPrefix = 'fw:ratelimit:'`** and the counter key
  `fw:ratelimit:<ruleId>:<peer>` (the path when there is no peer) — decision
  21's tenant prefix, so a counter is distinguishable from an auth grant or a
  config entry in the shared keyspace.
- **`FirewallRateLimitStatus = 429`** — not in `HttpTypes`' status table (that
  table is the parser's and the responder's); a firewall answer, named in this
  unit.
- **`ApplyAction` takes the rule id and the facts** — the rate-limit arm keys
  its counter on both, so a second lookup to recover them would be work the
  compile already had.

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
| `rate-limit` | 429 + `Retry-After` | one key in the dedicated cache worker (decision 10): `INCR` + `PEXPIRE` in its store, so the count is **global** — the limit is the same in every web worker |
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
| The cache worker is unreachable, or its store refuses the write (`-OOM`) | the request is **allowed** and the failure is counted — rate limiting fails **open**, never closed |
| A delay past the cap | 503 instead of a park |

## Testing requirements

- [x] `AWildcardRuleDropsTheConnection` — `Result := False`, **no bytes** on the
      sink, counted and logged with the rule id.
- [x] `AGateAnswersAStatusAndTheHandlerDoesNotRun` — 404 with a body,
      `Result := True`.
- [x] `ARedirectSetsTheLocationHeader`.
- [x] `ADelayParksAndResumesThroughTheCallback` — the handler runs after the
      resume; a delay over the cap is a 503.
- [x] `ARateLimitAnswers429WithRetryAfter` — over the limit ⇒ 429; under ⇒ the
      handler runs; the counter's deadline expires and the next request passes.
- [x] `ARewriteIsSeenByTheHandler` — the handler reads the changed header; the
      original `TRequest` is untouched.
- [x] `FirstMatchWinsAndPriorityIsHonoured`.
- [x] `AllConditionsOfARuleMustHold` — one false condition and the rule does
      not fire.
- [x] `AnyConditionInAnAnyGroupIsEnough` — an ANY group fires on one match,
      and an ALL group still needs every one.
- [x] `ANegatedConditionIsTheException` — `peer /24 AND NOT path /login` blocks
      the range except the login path.
- [x] `AHostRuleMatchesTheHostHeaderOnly` — the port is stripped and the name
      is compared case-insensitively.
- [x] `ARateLimitIsTheSameInEveryWorker` — an integration test: two web
      workers against ONE cache worker; N requests spread across both are
      counted once, not twice (the count is a cache key, not a worker-local int).
      **In v1's shape**: two `TFirewall`s over ONE `TCacheStore`, eight requests
      alternating between them against a limit of four — exactly four pass. That
      IS the claim in the parenthetical (the count is a cache key, not a
      worker-local int). The two-OS-processes-over-the-network topology needs the
      RESP client, which is the deferred cluster-phase item.
- [x] `ARateLimitFailsOpenWhenTheCacheIsUnreachable` — a refused connection
      allows the request and counts the failure.
- [x] `ACidrRuleMatchesTheRangeAndNotTheNeighbour`.
- [x] `ATrustedProxyIsTheOnlyOneWhoseForwardedHeaderIsRead` — the header from
      an untrusted peer is ignored.
- [x] `ATemporaryRuleExpiresWithoutAWriter` — advance the injected clock past
      `ExpiresAtMs`; the rule no longer matches.
- [x] `AReloadFailureKeepsTheLastGoodSet` — a corrupt store does not open the
      gate.
- [x] `ObserveModeCountsAndNeverApplies`.
- [x] `TheKillSwitchGatesEverythingExceptTheAllowList`.
- [x] `ACloseOpenRuleClosesTheMatchingLiveConnection` (via the callback).
- [x] `TheSameLinkGuardsWsAndTheApi` — a `/ws` upgrade is gated before any 101.
- [x] `ARuleChangeReachesEveryWorker` — an integration test: two reactors, one
      shared store, a rule added in one; the other obeys within `PollMs`.
- [x] `TheStoreIsNotReadOnTheMatchPath` — a counting store: a request with no
      version change performs zero store reads.
- [x] `TestArchitecture` green: `src/http` may use `storage`, `cache`, `auth`;
      it never uses `src/server`.
- [x] `make test-leak` clean: no rule set, counter or park survives.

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
- **Rate limiting fails open** (an unreachable cache or a full store allows),
  and the counter is one key in the dedicated single cache worker, so the limit
  is the same in every web worker (decision 10).

## Success criteria

All met; each names what verifies it.

- [x] Every action in the table works on the HTTP API and the `/ws` upgrade —
      seven actions, each with a test in `TFirewallEngineTest`;
      `TheSameLinkGuardsWsAndTheApi` covers the upgrade path (the link is
      outermost, so it gates a `/ws` handshake before the 101 is built). The
      end-to-end run is `scripts/firewall_example.sh`.
- [x] A rule added at runtime is obeyed by every worker within one poll
      interval (or the next turn for an in-process writer) —
      `ARuleChangeReachesEveryWorker` (the poll) and
      `ASharedVersionBumpReachesAWorkerOnItsNextTurn` (the shared counter, with
      `PollMs` at 60 s so the poll cannot be what delivers it).
- [x] A temporary rule lapses with no writer — `ATemporaryRuleExpiresWithoutAWriter`.
- [x] A reload failure keeps the last good rules — `AReloadFailureKeepsTheLastGoodSet`.
- [x] `make check` green.
