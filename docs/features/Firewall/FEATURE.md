# Feature: Firewall (a live, agent-drivable request gate)

**Status:** specced — no code. **See:** [Firewall_v1.SPEC.md](Firewall_v1.SPEC.md)
(the design).

## Overview

A **request gate** that sits ahead of the router's own answers and can be
changed **without a recompile**: rules that drop a connection, answer it, delay
it, redirect it or rate-limit it, applied by peer address, route, method,
parameter, header or principal — and **reloadable at runtime**, so an embedded
AI (or an operator) can react to what it observes.

It shares the **middleware seam** with [`Auth`](../Auth/FEATURE.md) — the same
`TMiddleware` link, the same per-request context — but it is **not** an
authentication layer and does not share its default:

| | `Auth` | `Firewall` |
| --- | --- | --- |
| the question | *who are you?* | *may this request reach the code at all?* |
| default | **closed** (a forgotten route is closed) | **open for declared routes** (a rule narrows) |
| failure mode | fails closed | fails open (a rule that vanishes stops blocking) |
| answer | 401 (`WWW-Authenticate`) / 403 | drop / 404 / 403 / 429 / redirect / delay |

## Problem Statement

The server can already answer 401/403/404/429 per route, but the answer is
decided by **code**, which means it is decided at compile time. Two situations
have no answer today:

1. **Zero-trust hosting.** An attack surface (an API route, an MCP endpoint, a
   WebSocket upgrade) must have a gate that can be **closed**, or narrowed,
   **at any moment** — not at the next deploy. The gate has to be able to
   answer *differently*: a probe should get **nothing** (a closed socket), a
   scanner should get **404** (a false front), a noisy client should get
   **429**, a bad actor should be **turned away by IP**.
2. **An embedded agent that can act.** With an AI model monitoring request
   traffic, the loop *detect → act* cannot be closed by a recompile. The agent
   must be able to add, tighten, relax or expire a rule — **temporarily** — and
   have every worker obey it on the next turn.

The alternative is a hard-coded blocklist welded into a handler: it cannot be
judged for consequences without reading the handler, and it cannot be changed
without a build.

## Goals

- **Every route is a gate.** A route declared in the router is allowed by
  default; **rules narrow it** (a guard is applied *to* a route). A path no
  route claims falls through to the router's own 404, unchanged.
- **Actions with different shapes.** Drop (no bytes), gate with a status,
  redirect, delay, rate-limit, and **observe** (count-only, enforce nothing) so
  a rule can be dry-run before it bites.
- **Targeted rules.** Peer IP (exact or CIDR), route (pattern or the router's
  own match), method, query parameter, route parameter, header value, principal
  (subject/scope, when Auth is in front), time window.
- **One gate, all surfaces.** The same link covers the HTTP API, a stateless
  MCP endpoint and the `/ws` upgrade — because `/ws` is an ordinary route.
- **Live configuration.** Rules live in a store (storage/SQLite) and are
  reloaded without a restart; a cluster worker sees a change on its next turn.
- **Temporary rules.** Every rule may carry an **expiry**, evaluated inline —
  an agent's block can lapse without anyone remembering to remove it.
- **Auditable.** Every decision is a value: a rule id, an action, a reason.
  Nothing is a silent failure.

## Non-Goals

- **Authentication and authorisation of identity** — that is [`Auth`](../Auth/FEATURE.md)
  and a policy library on top of it. The firewall may *read* the principal a
  previous link attached; it does not verify a token.
- **A WAF's signature engine** (SQLi/XSS payload rules) — a rule engine over
  request metadata, not a content scanner.
- **Bot fingerprinting / CAPTCHA / JS challenges** — needs a browser runtime.
- **Shipping a GeoIP or ASN database** — an IP reputation/geo lookup is a
  **pluggable provider** (in scope, decision 16); the library ships no data
  file and no dependency.

## User stories

- As an API author, I want to close a route **right now** (a 404 or a dropped
  socket) without rebuilding, so that an incident is a config change.
- As an operator, I want a **default gate** — every declared route is open, a
  path with no route is the router's 404 as today — so that adding a firewall
  changes nothing until a rule is added.
- As an MCP server, I want a hostile peer's **IP blocked across all routes**,
  with one rule and one reload.
- As a WebSocket author, I want the same gate to answer an upgrade with **401 or
  a socket close** before any 101 goes out.
- As an embedded agent, I want to add a **temporary** rate-limit or block after
  observing a pattern, have it **lapse by itself**, and have **every worker**
  enforce it on the next turn.
- As a service owner, I want a **kill switch** — a single rule that closes every
  surface except the health/public paths.

## Acceptance Criteria

### Functional Requirements

- [ ] A firewall **middleware link** guards every routed request, including
      `/ws`, with no second adapter.
- [ ] **Actions**: `drop` (connection closed, no bytes written), `gate`
      (a status — 404/403/429/451/503 — with an optional body),
      `redirect` (3xx + `Location`), `delay` (the answer is held for a bounded
      time), `rate-limit` (429 + `Retry-After`, **the same limit in every
      worker**), `rewrite` (a new `TRequest` passed on), `close-open` (closes a
      matching live connection), `observe` (count only).
- [ ] **Rule dimensions**, combinable with **AND, OR and NOT** (a rule holds
      when *any* of its groups holds; a group is all-of or any-of; any single
      condition can be negated): peer IP / CIDR, **host** (the `Host` header,
      port stripped, case-insensitive), method, route pattern, query
      parameter, route parameter, header name/value, principal subject/scope,
      time-of-day window, reputation.
- [ ] **A trusted-proxy list**: `X-Forwarded-For` is honoured **only** when
      the socket peer is on the configured list; otherwise the socket peer is
      the client address.
- [ ] **Default is open for declared routes**; an unmatched path is the
      router's 404 unchanged.
- [ ] **Live reload**: adding, changing or removing a rule in the store takes
      effect on the next turn, **in every worker**, with no restart.
- [ ] **Rate limiting is global**: the counter is one cache key in a dedicated
      single cache worker (`INCR` + `PEXPIRE` in its store), so N web workers
      enforce ONE limit, not N× it.
- [ ] **One cache worker, many tenants**: the firewall's counters (`fw:`) share
      that worker's keyspace with the auth/session validity grants (`auth:`) and
      the config cache (`cfg:`), kept apart by key prefix — a key written by one
      tenant is never servable by another. (There is no routing-whitelist tenant:
      the whitelist is the router's own match — decision 4.)
- [ ] **Per-rule expiry**: a rule with `ExpiresAtMs` stops matching when its
      deadline passes, with no writer involved.
- [ ] **Observe/shadow**: a rule can be loaded in observe mode — it counts and
      reports, enforces nothing.
- [ ] **Kill switch**: a single rule can close every path except an explicit
      allow list (the public paths), on every worker.
- [ ] **The routing cache is the whitelist**: declared routes are the allowed
      set; rules are guards applied to them.

### Non-Functional Requirements

- [ ] **No blocking read on the reactor thread** in the match path. The rule
      set is an in-memory structure; the store is read only when the rule
      version changes.
- [ ] **Reload is off-thread.** A rule-store read that can block is a
      `src/work` job; the swap into the in-memory rule set happens on the
      reactor thread.
- [ ] **A turn's cost when nothing changes is one atomic compare** (the
      version counter), not a store read.
- [ ] No table of rules is a global; one firewall instance per worker, owned by
      the app.
- [ ] `make test-leak` clean; no rule store handle, job or timer survives.
- [ ] `uses` rules: `src/http` (17) only; never `src/server`, `src/database`
      or `src/session` (the firewall is a `src/http` unit; the adapter is the
      only unit touching both).

## Success Metrics

### Quantitative

- Match cost for a request with 100 rules: **within the middleware budget** —
  no more than a few hundred nanoseconds per rule evaluated, and the common
  case (no rule matches) is a linear scan of a compact array.
- Rule reload latency: **one turn** (≤100 ms with the loop's wait timeout, or
  the next readiness event when the loop is busy).
- No allocation per request on the match path.

### Qualitative

- A rule is readable as data: scope → conditions → action → expiry.
- Consequences are testable without a server: rules over a `TRequest` value.
- One place to look when a request is unexpectedly refused: the rule id in the
  response header or the log line.

## Constraints

### Technical

- `{$mode delphi}`, FPC 3.3.1; `src/http` is index 17 and may use `support`,
  `net`, `container`, `log`, `cache`, `storage`.
- A **drop** from a middleware link is `Result := False` without writing a
  response (the dispatcher returns `False`, the protocol answers `paClose`,
  the core calls `CloseSlot`). A **gate** is a short-circuit that writes a
  status and returns `True` — returning `False` after writing a status is a
  close with unsent bytes.
- A **delay** parks the connection (`TResponse.Await`) and resumes through
  `TReactor.ResolveParked`; the firewall cannot call that directly
  (`src/http` cannot use `src/server`), so the delay is handed to an app-
  supplied scheduler callback.
- The **peer address** is not on the request (`TRequest` has no peer, the
  reactor discards `fpAccept`'s sockaddr). The app supplies it via a lookup
  callback keyed by `ACtx.Slot` (see SPEC decision 2).

### Business / Time

- None. Ordered behind `Auth` in the roadmap (same seam) but has no hard
  dependency on it.

## Dependencies

### Internal

- [`Auth`](../Auth/FEATURE.md) — the middleware seam and the `TPrincipal` a
  principal rule reads (an optional condition; the firewall does not verify).
- [`Storage`](../Storage/FEATURE.md) — the durable rule store.
- [`Cache`](../Cache/FEATURE.md) — **the rate-limit counter's home**: one
  dedicated cache worker (`CacheOwnerOf` returns 0 for a worker count of 1, so
  it owns the whole keyspace and its `INCR` is the global count). Its worker
  count is its own dial, independent of the web workers. **Shared**: the auth
  validity cache and the config cache live in the same keyspace, tenanted by
  key prefix (SPEC decision 21).
- A **non-blocking RESP client** — a *cluster-phase* dependency, not a v1 one:
  v1's rate counter is an in-process `TCacheStore` behind `IFirewallRateCounter`
  (SPEC decision 22), correct for the single cache worker. When the cache runs
  as its own process, the client (`Wirthy.Resp` is the codec; the socket is
  `TTcpConnect` + an `IOutboundCall`) replaces the implementation behind the
  same interface.
- `src/http` — `TMiddleware`, `TRequest`, `TResponse`, `TRouter`.
- `src/work` — the offload for a blocking rule-store read.

### External

- `BaseUnix`/`Sockets` — `fpGetPeerName` for the peer address; no new
  dependency.

## Risks

- **Risk:** a rule typo closes a working route. **Mitigation:** rules are
  validated on load (an unknown condition or action is refused with a reason,
  not ignored), every rule has an id in the answer and the log, and every rule
  can run in **observe** mode first.
- **Risk:** a drop looks like a network fault and is invisible in the logs.
  **Mitigation:** a drop is counted and logged with the rule id before the
  socket closes.
- **Risk:** a per-worker rate limit would enforce N× the limit across N
  workers. **Mitigation:** the counters live in ONE dedicated cache worker
  (decision 10): it owns the whole keyspace, so its `INCR` is the global count.
  An unreachable cache or a full store fails **open**.
- **Risk:** a delay parks a connection and starves the loop if unbounded.
  **Mitigation:** a delay is capped (`FirewallMaxDelayMs`) and counted; past
  the cap the request is gated instead.
- **Risk:** the firewall drifts into an authorisation policy. **Mitigation:**
  the non-goal is explicit: it gates a request, it does not model permissions.

## Out of Scope

- Authentication (that is `Auth`), authorisation policy (a separate battery).
- A content-signature WAF (payload scanning).
- CAPTCHA, bot fingerprinting, JS challenges.
- Shipping a geographic/ASN database — a pluggable reputation provider (or a
  sibling geo lookup) is a rule condition; the library ships no data file.

## Future Considerations

- **Leased token buckets**: one cache round trip per lease instead of one per
  request (a block of tokens held locally), so the common path avoids the
  outbound call. v1 counts per request.
- **A geographic/ASN lookup** — a pluggable provider beside `IFirewallReputation`.
- **A live rule editor** — the store is the authority; an admin route is a
  thin app on top, not part of this library.
- **Anomaly-driven rules** with an embedded model — a caller of this library,
  not part of it.
- **SNI-based gating** — the server-side SNI callback is not bound (decision 15);
  peer-IP blocking at the accept hook is.

## Notes

**ICE score:** Impact 8 (the only way to close an attack surface without a
recompile; an agent can act), Confidence 8 (the seam exists — `TMiddleware`,
`TRouter`, the `TCacheBudget` shared-memory shape, `IStorage` — and the
peer-address gap has a no-core-change answer), Ease 5 (a rule engine, a reload
path, and a delay scheduler; several moving parts).

**Why `src/http` and not a new ladder slot.** The gate is a middleware link
over `TRequest`; there is no HTTP-free form of it (a rule over "method" or
"route" is HTTP vocabulary). A separate `src/firewall` library would sit one
slot below `src/http`, force the adapter into a second unit, and shift every
ladder index above it in 30+ documents for no pay-off. The rule store already
lives in `storage`, and the shared-counter shape (`TCacheBudget`) in `cache`.
