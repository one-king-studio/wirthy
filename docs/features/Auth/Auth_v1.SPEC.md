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
| 4 | **Stateless: the token carries the identity** | `Jwt.Verify` (signature + claims) with no store lookup on the request path. The API, MCP and WebSocket verify the same token with the same key |
| 5 | **The principal is per request** | `docs/guidelines/service-scopes.md`: identity is established per *request* from a token, never per connection (a proxy can multiplex users over one keep-alive) |
| 6 | **For a WebSocket the principal is captured at the upgrade** | After the 101 there is no HTTP request; the guard runs on the upgrade request and the principal is handed to the WebSocket handler |
| 7 | **401 = no/bad token; 403 = valid token, insufficient scope** | The two are different answers and a client acts differently on each |
| 8 | **`WWW-Authenticate: Bearer` on every 401, with `resource_metadata` when an MCP resource is configured** | RFC 9728 §5.1: an MCP client discovers the authorization server from this header. Without it an MCP client cannot start the flow |
| 9 | **401/403 must exist in `ReasonPhrase`** | The status line is `Status + ' ' + ReasonPhrase(Status)` and today falls back to `'Unknown'` — a 401 would go out as `401 Unknown`. Fixed first (the TODO's task 1) |
| 10 | **A guard is an interface** (`IAuthGuard`) | A bearer guard is v1; a session-cookie guard or a basic guard is the same seam — and a test double is trivial |
| 11 | **Constant-time compare for tokens/signatures** | From `Wirthy.Crypto.ConstantTimeEqual`; no early exit |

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
  and the middleware adapter that attaches the principal and answers 401/403.
- **Needs:** `support` (auth), `Wirthy.Jwt` (the bearer guard's verifier),
  `Wirthy.Crypto` (constant-time compare). The adapter needs `Wirthy.HttpMiddleware`.
- **Never:** a store lookup on the request path (stateless).

## Error handling

| Situation | Answer |
| --- | --- |
| No `Authorization` header and the path is not public | **401** + `WWW-Authenticate: Bearer` |
| A malformed / invalid / expired token | **401** + `WWW-Authenticate: Bearer` (the reason names it, never a secret) |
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

## Success criteria

- [ ] One guard, three surfaces; a 401 is a real 401 with a phrase.
- [ ] Stateless verification, no store lookup.
- [ ] `make check` green.
