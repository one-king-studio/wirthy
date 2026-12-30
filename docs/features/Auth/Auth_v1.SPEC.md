# Component Specification: Auth v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** specced — no code.
**Unit:** `src/auth/Wirthy.Auth.pas` (index 15, `uses: support`) + the HTTP
adapter in `src/http/Wirthy.HttpAuth.pas` (index 17, where `auth` is legal).

## Purpose

One authentication layer for every surface: the HTTP API, a stateless **MCP**
endpoint, and the **WebSocket** upgrade. One bearer guard, one principal, one
401 path.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **`src/auth` is HTTP-agnostic; the middleware adapter is in `src/http`** | The one-way rule: auth (15) is below http (17), so auth cannot know `TRequest`. The adapter is the only unit that touches both |
| 2 | **One global middleware link guards every routed request** | `THttpDispatcher.BuildChain` wraps the terminal in the chain and a link short-circuits by not calling `ANext`. `/ws` is an ordinary route (`FRouter.Get('/ws', ActWs)`) that answers 101 — so the upgrade is gated by the same link, with no second adapter |
| 3 | **Closed by default** | A route is public only when explicitly marked; a forgotten route is closed, not open |
| 4 | **Stateless verification is the DEFAULT; revocation is opt-in** | `Jwt.Verify` (signature + claims), no store lookup on the request path. A guard that must enforce revocation is a *decorator* over the same seam (decisions 12–17) — an app that does not want the lookup does not pay for it |
| 5 | **The principal is per request** | `docs/guidelines/service-scopes.md`: identity is established per *request* from a token, never per connection (a proxy can multiplex users over one keep-alive) |
| 6 | **For a WebSocket the principal is captured at the upgrade** | After the 101 there is no HTTP request; the guard runs on the upgrade request and the principal is handed to the WebSocket handler |
| 7 | **401 = no/bad token; 403 = valid token, insufficient scope** | The two are different answers and a client acts differently on each |
| 8 | **`WWW-Authenticate: Bearer` on every 401, with `resource_metadata` when an MCP resource is configured** | RFC 9728 §5.1: an MCP client discovers the authorization server from this header. Without it an MCP client cannot start the flow |
| 9 | **401/403 must exist in `ReasonPhrase`** | The status line is `Status + ' ' + ReasonPhrase(Status)` and today falls back to `'Unknown'` — a 401 would go out as `401 Unknown`. Fixed first (the TODO's task 1) |
| 10 | **A guard is an interface** (`IAuthGuard`) | A bearer guard is v1; a session-cookie guard or a basic guard is the same seam — and a test double is trivial |
| 11 | **Constant-time compare for tokens/signatures** | From `Wirthy.Crypto.ConstantTimeEqual`; no early exit |
| 12 | **The validity store is the authority; the cache is only the fast path** | A JWT self-validates its *signature and expiry* but cannot be revoked cheaply — there is nothing to consult. The validity layer answers that: **issue** writes the store first then the cache; **validate** reads the cache first and the store on a miss; **revoke** deletes both. A cache miss is a STORE READ, never a "valid" verdict — eviction and 401 must never be the same event |
| 13 | **An allow-list, not a deny-list** | The cache holds "this credential is live". A deny-list (a set of revoked tokens) fails **open** when an entry is evicted or lost — a revoked token silently becoming valid again is the one failure direction a revocation layer must not have |
| 14 | **The cache key is a SHA-256 digest of the token; the entry's TTL never exceeds the credential's own deadline** | The digest so the cache never holds a credential in plaintext — a cache is dumped, logged and evicted by code that is not the guard. The TTL so a cached verdict cannot outlive the token's `exp` and keep a dead credential alive |
| 15 | **Revocation is a decorator guard over the same `IAuthGuard` seam** | `TRevocableGuard.Create(AInner, AValidity)` calls the inner verifier (signature + claims), then consults the validity layer. Stateless bearer stays the default and pays nothing; revocation is a per-app choice, and a test double is trivial |
| 16 | **Verification runs ONCE per request; the principal's claims are trusted for the rest of it** | The middleware verifies and attaches the principal; no handler re-validates and nothing re-reads the store for the same principal. For a WebSocket this is the upgrade request (decision 6) — so revocation cannot reach a socket that is already open |
| 17 | **A store that can BLOCK the reactor cannot be read from the synchronous guard** | `Authenticate` answers a Boolean, so a SQLite/disk/remote store has no seam here until a parked guard exists. v1's validity store is in-process (a cache-resident truth, or a `TCacheDisk` behind the cache); the park seam is named and deferred |

## Contracts

```pascal
{ ---- src/auth/Wirthy.Auth.pas (index 15, HTTP-agnostic) ---- }
unit Wirthy.Auth;

type
  { WHO the request is. Subject + scopes + the claims that carried them. }
  TPrincipal = record
    Subject: string;              { the token's `sub` }
    Scopes: TStringArray;         { the token's `scope`, split }
    Authenticated: Boolean;
    Claims: TSerializable;        { the verified claim map, for a handler to read }
  end;

  { A credential, however it arrived - the adapter builds one. }
  TCredential = record
    Scheme: string;               { 'Bearer', 'Basic', '' }
    Value: string;                { the token bytes }
  end;

  { THE GUARD SEAM. A bearer guard is v1; a session/basic guard is the same
    interface. }
  IAuthGuard = interface
    { Verify ACred and answer a principal. False = no identity; AError says why
      (and is the reason for the 401 - never a secret). }
    function Authenticate(const ACred: TCredential;
      out APrincipal: TPrincipal; out AError: string): Boolean;
  end;

  { One guard over a set of public paths: the decision "is this path open". }
  TAuthPolicy = class
  public
    { A path is open only when explicitly allowed; default is closed. }
    procedure AllowPublic(const APathPrefix: string);
    function IsPublic(const APath: string): Boolean;
  end;

  { Parse an Authorization header into a credential. False when malformed
    (which is not the same as absent - absent is Scheme = ''). }
  function ParseAuthorization(const AHeader: string;
    out ACred: TCredential): Boolean;

  { THE CACHE KEY for a credential. SHA-256 of the token, so the store never
    holds a credential in plaintext (decision 14): a cache is dumped, logged
    and evicted by code that is not the guard. }
  function CredentialDigest(const AToken: string): TSha256Digest;

  { ---- the validity layer: what makes a self-validating token revocable ---- }

  { ONE live credential. Absolute MONOTONIC milliseconds, the TCacheStore
    convention - NOT the JWT's Unix-epoch `exp`; converting between the two is
    the guard's job (decision 14's second half is "the TTL never exceeds exp"). }
  TValidityGrant = record
    ExpiresAtMs: Int64;           { 0 = no deadline (exp was absent) }
    Subject: string;
  end;

  { THE REVOCATION SEAM: an ALLOW-LIST of live credentials (decision 13).
    Issue writes a grant; Revoke removes it; IsLive is the question the guard
    asks. There is deliberately no "list what is revoked" method. }
  IAuthValidity = interface
    { True only when the grant is present AND its deadline has not passed. }
    function IsLive(const ADigest: TSha256Digest): Boolean;
    { The credential was ISSUED. Writes the store first, then the cache. }
    procedure Issue(const ADigest: TSha256Digest; const AGrant: TValidityGrant);
    { The credential is no longer acceptable: logout, a rotated refresh token,
      a disabled user. Removes it from store and cache both. }
    procedure Revoke(const ADigest: TSha256Digest);
  end;

  { An allow-list held in a TCacheStore (src/cache is index 9, below auth).
    The entries carry their own deadline, so an expired grant is reclaimed by
    the store rather than leaking. }
  TCacheValidity = class(TInterfacedObject, IAuthValidity)
  public
    constructor Create(const AStore: TCacheStore; AClock: TCacheClockMs = nil);
  end;

  { THE DECORATOR (decision 15): verify the token, then require it to be live.
    The order matters - a garbled token fails on the signature and never costs
    a store read, so an unauthenticated caller cannot drive cache lookups. }
  TRevocableGuard = class(TInterfacedObject, IAuthGuard)
  public
    constructor Create(const AInner: IAuthGuard;
      const AValidity: IAuthValidity);
  end;
```

```pascal
{ ---- src/http/Wirthy.HttpAuth.pas (index 17, the adapter) ---- }
unit Wirthy.HttpAuth;

type
  TAuthMiddleware = class
  public
    constructor Create(const AGuard: IAuthGuard; const APolicy: TAuthPolicy;
      const ARealm: string; const AResourceMetadata: string);
    { THE MIDDLEWARE. Returns the chain link - assign it to the app's
      middleware chain; it guards every route including /ws. }
    function AsMiddleware: TMiddleware;
    { Read the principal a previous link attached. }
    function PrincipalOf(const ARequest: TRequest): TPrincipal;
  end;
```

**How a principal is attached with `const ACtx`.** The middleware signature
takes `const ACtx: TRequestContext` (`Wirthy.HttpMiddleware.pas:48`), so a link
cannot write into the context. The adapter therefore carries the principal in a
**per-request keyed store owned by the middleware object** (keyed by the
connection slot, cleared when the request completes) — or, when an app uses DI,
in the request's `slScoped` service (`TRequestContext.Resolve`). The SPEC picks
the slot-keyed store for v1 because it needs no container, and names the DI
route as the alternative. Either way, a handler reads it through `PrincipalOf`.

## Architecture

- **Owns:** the principal, the credential, `IAuthGuard`, the public-path policy,
  the validity layer (`IAuthValidity` / `TCacheValidity` / `TRevocableGuard`),
  and the middleware adapter that attaches the principal and answers 401/403.
- **Needs:** `support` (auth), `Wirthy.Jwt` (the bearer guard's verifier),
  `Wirthy.Crypto` (constant-time compare), `Wirthy.Hash` (`Sha256Of` for the
  digest), `Wirthy.Cache` (index 9, below auth — the validity store). The
  adapter needs `Wirthy.HttpMiddleware`.
- **Never:** a store lookup on the request path *by default* (decision 4) — an
  app that opts into revocation pays one in-process cache read (decision 17),
  never a blocking one.

## How the validity layer and the cache fit together

`src/cache` (9) is the only store below `auth` (15) that is safe to read on the
reactor thread — `TCacheStore` is reactor-thread-only by construction and its
CLOCK IS INJECTED, so a test can expire a grant without sleeping.

**The store may be the one shared cache worker.** Firewall decision 21 makes a
single dedicated cache worker the shared home for the small hot things every
web worker must agree on — firewall rate counters (`fw:`), the routing
whitelist (`rt:`), **these validity grants (`auth:`)**, and the config cache
(`cfg:`). Tenancy is by key prefix, and `AuthValidityKeyPrefix = 'auth:'` is
the one this layer owns. Two consequences that are already true here: a shared
budget means a noisy tenant can evict a grant (the `allkeys-lru` waterfall
reaches every prefix), and this layer already fails **closed** on a miss — an
eviction is a 401, never a reopened door (decision 13).

```
issue:   Issue(digest, grant)  ->  store (truth), then cache
validate: IsLive(digest)       ->  cache hit  -> verdict
                                   cache miss -> STORE READ (never "valid")
revoke:  Revoke(digest)        ->  store, then cache
```

An allow-list, not a deny-list (decision 13): the cache holds *live*
credentials, so a lost entry is a store read and never a reopened door. An
eviction and a 401 must never be the same event.

`TRevocableGuard` verifies first, then asks `IsLive` — so a garbled token costs
no lookup, and an unauthenticated caller cannot drive cache traffic.

**The v1 ceiling, stated rather than hidden.** `TCacheValidity` holds the
allow-list in ONE `TCacheStore`, which is EVICTABLE by design (Cache SPEC
decision 16). So in v1 an eviction reads as "not live" — a 401. That is the
fail-closed direction (a spurious 401 is a client that re-authenticates; the
opposite is a revoked token working), and it is the price of shipping the
layer before a durable store exists. The upgrade path is the same interface
over an `IStorage`-backed authority: the cache stays the fast path, the store
becomes durable, and nothing above the interface changes. What the grant is
encoded as in the cache (a small `Subject` + deadline, a few dozen bytes) is
the implementation's choice — it is internal to `TCacheValidity`.

## Error handling

| Situation | Answer |
| --- | --- |
| No `Authorization` header and the path is not public | **401** + `WWW-Authenticate: Bearer` |
| A malformed / invalid / expired token | **401** + `WWW-Authenticate: Bearer` (the reason names it, never a secret) |
| A valid token that has been revoked (or was never issued) | **401**, same shape — a revoked credential is not an identity. The reason says `revoked`/`unknown`, never the token |
| Valid token, missing scope | **403** Forbidden |
| A public path | the guard is not consulted |
| A missing 401/403 phrase | **fixed in `ReasonPhrase`** before the first 401 is sent (decision 9) |

## Testing requirements

- [ ] `ReasonPhrase(401) = 'Unauthorized'` and `403 = 'Forbidden'` — the fix
      first (a failing test before the table change).
- [ ] `ParseAuthorization` — `Bearer <t>`, `Basic <b>`, absent, malformed.
- [ ] A bearer guard: a valid token → a principal; an expired one → 401; a
      garbled one → 401.
- [ ] `IsPublic` — a default path is closed; an allowed prefix is open.
- [ ] The middleware: a guarded route without a token → 401 with
      `WWW-Authenticate`; with a token → the handler runs and sees a principal.
- [ ] **The same guard on `/ws`**: no token → 401 and no 101; with a token → 101
      and the WS handler reads the principal.
- [ ] A valid token without a scope → 403 (not 401).
- [ ] A 401's reason never contains the token or a key.
- [ ] `CredentialDigest` — the same token digests identically, a different one
      does not, and the digest is 32 bytes of SHA-256.
- [ ] `TCacheValidity` — `Issue` then `IsLive` is True; `Revoke` then `IsLive`
      is False; an unknown digest is False (allow-list, not deny-list); a grant
      whose deadline passed is False with the injected clock advanced, no sleep.
- [ ] **A cache miss is a store read, never a verdict** — a grant in the store
      that is missing from the cache still validates, and a grant that is in
      the cache but revoked in the store does not (decision 12).
- [ ] `TRevocableGuard` — a signed, unrevoked token → a principal; the same
      token after `Revoke` → 401 whose reason names revocation; a garbled token
      → 401 from the signature check with no lookup (decision 15's order).
- [ ] The principal's claims are trusted after verification — a handler does
      not re-validate, and the store is read once per request, not twice
      (decision 16).
- [ ] The entry's TTL never exceeds the token's `exp` — a grant issued with a
      short `exp` is not live after it (decision 14).

## Success criteria

- [ ] One guard, three surfaces; a 401 is a real 401 with a phrase.
- [ ] Stateless verification by default; revocation opt-in through a decorator
      over the same seam, at the cost of one in-process cache read per request.
- [ ] An allow-list validity store: a lost cache entry is a store read, never
      a reopened door (decision 13).
- [ ] `make check` green.
