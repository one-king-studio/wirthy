# Feature: Auth (one authentication layer for API, MCP and WebSocket)

**Status:** specced — no code. **See:** [Auth_v1.SPEC.md](Auth_v1.SPEC.md) — the design.

## Overview

**One authentication layer** for every surface an application exposes — the HTTP
API, a **stateless MCP** endpoint, and a **WebSocket** upgrade — so the same
bearer token is verified once, by one code path, and the same principal is
attached however the request arrived.

**Stateless by default.** Identity travels in a signed token
([`Jwt`](../Jwt/FEATURE.md)), not in a server-side session: no store to look up
on the request path, so the API, MCP and WebSocket surfaces all verify the same
`Authorization: Bearer <token>` with the same key and the same claims check.

## Problem Statement

No authentication exists in the tree: no principal type, no bearer parsing, no
401 path. Three surfaces are about to need the *same* answer:

| surface | how a credential arrives |
| --- | --- |
| HTTP API | `Authorization: Bearer <token>` on every request |
| **MCP** (Streamable HTTP, stateless) | the same header — the MCP authorization spec makes the server an OAuth 2.1 resource server |
| **WebSocket** | the same header **on the upgrade request** — after the 101 there is no HTTP request to authenticate |

The trap is doing it three times. A guard on the API, a check inside the MCP
handler, and a third check in the WebSocket upgrade drift, and the WebSocket
path — being the one with no middleware — is the one that gets missed.

## The seam that makes it one layer (grounded in the code)

- **The middleware chain gates every routed request** —
  `THttpDispatcher.BuildChain` wraps the terminal (`FDispatch`) in the ordered
  chain (`Wirthy.HttpMiddleware.pas`), and a link **short-circuits** by not
  calling `ANext`. `/ws` is an ordinary route (`FRouter.Get('/ws', ActWs)`) that
  returns **101**, and the reactor swaps in the WebSocket protocol only after
  the handler answers. So **one global guard covers the API, MCP and the
  WebSocket upgrade** — the upgrade is just a request that must pass first.
- **`src/auth` sits below `src/http`** (15 vs 17, the one-way rule): auth is an
  HTTP-agnostic library — a principal, a token verifier, a guard interface — and
  the *middleware adapter* lives in `src/http`, where it may use auth. The
  WebSocket upgrade uses the same middleware, so no second adapter.
- **A principal is per request** — `docs/guidelines/service-scopes.md` says
  identity is established per *request* from a cookie or token, never
  per-connection (a proxy can multiplex users over one keep-alive connection).
  So the principal lives in the request scope (or the request context), and for
  a WebSocket it is captured **at the upgrade** and carried on the connection.

## Goals

- **One guard, three surfaces**: the API, MCP and the WebSocket upgrade pass
  through the same middleware link.
- **Stateless by default**: a bearer token is verified from the token itself
  (signature + claims), no session lookup. A session store, if an app wants
  one, is a guard behind the same interface.
- **Revocable when asked**: a JWT verifies its own signature and expiry, so it
  cannot be revoked cheaply. An opt-in decorator guard checks a **validity
  allow-list** (cache-first, store on a miss) so a revocation is enforced in one
  in-process read per request, and a verified principal's claims can be trusted
  for the rest of the request.
- **A principal** (`TPrincipal`: subject, scopes, claims) attached to the
  request for the handler to read.
- **A 401 that is correct**: `WWW-Authenticate: Bearer …` with a `resource_metadata`
  pointer for MCP (RFC 9728), and **`401 Unauthorized` / `403 Forbidden` as real
  status phrases** — see the finding below.
- **Constant-time** token/signature checks (from `Wirthy.Crypto`).
- **The WebSocket principal** captured at the upgrade and readable by the
  WebSocket handler.

## Non-Goals

- Authorization policies (a separate roadmap row, built *on* Auth).
- OAuth provider *endpoints* — that is [`OAuth`](../OAuth/FEATURE.md); auth
  verifies the tokens OAuth (or JWT) issues.
- Password storage policy beyond calling the KDF (PBKDF2 in `Wirthy.Hash`).
- 2FA, remember-me, rate limiting.
- **Pushing a revocation into an already-open WebSocket.** The guard runs on
  the upgrade request; after the 101 there is no request to re-check. Revocation
  reaches a live socket only if the app consults its own check per message or
  on a timer tick.

## The finding this design depends on

`ReasonPhrase` (`src/http/Wirthy.HttpTypes.pas:237`) has **no 401 and no 403** —
the status table covers 200, 400, 404, 405, 413, 431, 500–505 and falls back to
`'Unknown'`. Since the status line is written as
`'HTTP/1.1 ' + Status + ' ' + ReasonPhrase(Status)` (`HttpRespond.pas:234`), a
401 today would serialise as **`HTTP/1.1 401 Unknown`**. An auth layer that
answers 401 needs the 401 and 403 phrases first — a one-table fix, and the
first task of the TODO. (201/202/204/301/302/304/429 are worth adding at the
same time.)

## User stories

- As an API author, I want every route to require a valid bearer token unless
  marked public, so that a forgotten route is closed by default.
- As an MCP server, I want the MCP endpoint to be an OAuth 2.1 resource server:
  a 401 with `WWW-Authenticate` telling the client where the authorization
  server is, and the same token verification as the API.
- As a WebSocket author, I want the upgrade request to be authenticated by the
  same guard, so a refused client is answered 401 before any handshake.

## Acceptance Criteria

### Functional

- [ ] `TPrincipal` (subject, scopes, claims) is attached per request.
- [ ] A bearer guard: `Authorization: Bearer <token>` → verify → principal, or
 401 with `WWW-Authenticate`.
- [ ] The same middleware instance guards the API, MCP and the `/ws` upgrade.
- [ ] **Public routes** are opt-in (a route marked public, or a guard that skips
  a path) — **default is closed**.
- [ ] A 401 carries `WWW-Authenticate: Bearer` (and, when configured, the
  `resource_metadata` URL for MCP).
- [ ] The WebSocket principal is captured at the upgrade and readable by the WS
  handler.
- [ ] An invalid/expired/absent token is 401; a valid token lacking a scope is
  **403**.
- [ ] `ReasonPhrase` has 401/403 (and the common codes) — a status line reads
  `401 Unauthorized`.
- [ ] A revoked token is 401 (never 200), and a cache eviction is a store read,
  never a verdict (an allow-list, not a deny-list).
- [ ] Verification happens once per request; the principal's claims are trusted
  afterwards without re-validating.

### Non-functional

- [ ] Stateless verification by default: no store lookup on the request path.
- [ ] Revocation, when enabled, costs one in-process cache read per request — no
  blocking read on the reactor thread.
- [ ] Constant-time signature/token compare.
- [ ] `src/auth` uses only `support`, `cache` (the validity store) and
  `session` if a session guard is added; the HTTP adapter lives in `src/http`.

## Dependencies

### Internal

- [`Crypto`](../Crypto/FEATURE.md) — CSPRNG, HMAC/ECDSA, constant-time compare.
- [`Jwt`](../Jwt/FEATURE.md) — token generate/verify (the stateless mechanism).
- [`OAuth`](../OAuth/FEATURE.md) — the authorization server MCP discovery points at.

### External

- None (all over the vendored mbedTLS).

## Success criteria

- [ ] One guard covers API + MCP + WebSocket; a 401 is a real 401 phrase.
- [ ] A stateless token verifies with no server-side lookup.
- [ ] `make check` green.
