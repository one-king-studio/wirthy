# Component Specification: OAuth v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** specced — no code.
**Unit:** `src/oauth/Wirthy.OAuth.pas` (a proposed library **above `http`** —
an authorization server is an HTTP application: it needs routes, a token
endpoint and discovery documents). `uses: support, json, jwt, crypto, storage,
http`.

## Purpose

An OAuth 2.1 authorization server adequate for a **stateless MCP** server: the
discovery documents, dynamic client registration, the PKCE authorization code
grant, resource indicators and JWT access tokens.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **A library above `http`** | It is an HTTP application: it serves endpoints and discovery documents. `src/oauth` sits between `http` and `server` in `WIRTHY_LIBS` |
| 2 | **OAuth 2.1: authorization code + PKCE (S256) only** | 2.1 dropped implicit and password. PKCE is mandatory for public clients (MCP clients are public: they run on a laptop) |
| 3 | **The three discovery documents** | `/.well-known/oauth-authorization-server` (RFC 8414) and `/.well-known/oauth-protected-resource` (RFC 9728) — MCP clients **must** find them — plus the `WWW-Authenticate` `resource_metadata` pointer the resource server (Auth) sends on a 401 |
| 4 | **Dynamic client registration (RFC 7591)** | MCP: clients must obtain a client id without a human. A `POST /register` returning `client_id` (and a `client_secret` for a confidential client) |
| 5 | **Resource indicators (RFC 8707)** | The `resource` parameter is accepted on `/authorize` and `/token` and **becomes the JWT's `aud`** — so an MCP server validates the token was issued *for it* (the spec's "MUST validate the token was issued specifically for them") |
| 6 | **Access tokens are JWTs** (ES256) from `Wirthy.Jwt` | Stateless verification at the resource server: no token table on the request path. The alternative (an opaque token + introspection) is a store lookup per request |
| 7 | **Refresh tokens are opaque and rotated** | Not a JWT (it must be revocable). Stored as a hash (`Wirthy.Hash.HashHex`), one-time: a reuse is `invalid_grant` (OAuth 2.1 §4.3.1) |
| 8 | **The login is the application's** | This server authenticates through an `IUserProvider` the app supplies (as `Auth` does); it does not own a login page contract beyond that |
| 9 | **Auth code is single-use and short-lived** | 60 s, bound to the `code_challenge`, the client and the redirect URI |
| 10 | **All endpoints HTTPS-only in production**, redirect URIs `https` or `localhost` | OAuth 2.1 §1.5; MCP repeats it |
| 11 | **No OIDC, no client side, no implicit/password** | Named non-goals; a client-credentials grant can be added |

## Contracts

```pascal
unit Wirthy.OAuth;

type
  TOAuthConfig = record
    Issuer: string;               { the canonical issuer URI, in every metadata doc }
    ResourceUri: string;          { the protected resource's canonical URI (8707) }
    AuthorizationEndpoint: string;
    TokenEndpoint: string;
    RegistrationEndpoint: string;
    AccessTokenTtlSec: Integer;   { short-lived: default 900 }
    RefreshTokenTtlSec: Integer;  { default 30 days }
    SigningKey: TJwtKey;          { ES256 }
  end;

  { WHAT the app supplies: the user check. }
  IUserProvider = interface
    function Authenticate(const ALogin, APassword: string; out ASubject: string): Boolean;
  end;

  TOAuthServer = class
  public
    constructor Create(const AConfig: TOAuthConfig; const AUsers: IUserProvider;
      const AStore: IStorage);
    { The routes: authorize (GET/POST), token (POST), register (POST), and the
      two discovery documents. Registered into the app's router. }
    procedure RegisterRoutes(const ARouter: TRouter);
    { The RFC 9728/8414 documents as JSON, for a route or a test. }
    function AuthorizationServerMetadata: TSerializable;
    function ProtectedResourceMetadata: TSerializable;
  end;
```

## The grant, end to end

1. `POST /register` → a `client_id` (RFC 7591).
2. `GET /authorize?response_type=code&client_id=…&redirect_uri=…&code_challenge=…
   &code_challenge_method=S256&resource=https://mcp.example.com` → the app's
   login → a `code`.
3. `POST /token` with `grant_type=authorization_code&code=…&code_verifier=…
   &resource=…` → the PKCE check (`S256(verifier) = challenge`) → an ES256 JWT
   (`aud = resource`, `sub`, `scope`, `exp`) + a refresh token.
4. The client calls the **MCP** endpoint with `Authorization: Bearer <jwt>` —
   [`Auth`](../Auth/FEATURE.md) verifies it, the `aud` must be this resource.

## Testing requirements

- [ ] The two metadata documents are valid RFC 8414/9728 JSON with the issuer
      and endpoints.
- [ ] `POST /register` returns a `client_id`; a bad redirect URI is refused.
- [ ] PKCE: a correct verifier succeeds; a wrong one is `invalid_grant`; a
      `plain` challenge is refused (S256 only).
- [ ] A code is single-use; a replay is `invalid_grant`.
- [ ] The issued JWT's `aud` equals the `resource` presented (8707).
- [ ] A refresh token is rotated: the old one is refused on reuse.
- [ ] An expired access token is refused by the Auth guard (401).
- [ ] An MCP-shaped end-to-end: register → authorize → token → call with bearer.

## Security considerations

- PKCE S256 is mandatory for public clients.
- The auth code is single-use, 60 s, bound to client + redirect + challenge.
- Access tokens short-lived (900 s default), refresh tokens rotated on use.
- Every endpoint HTTPS-only in production; `redirect_uri` `https` or `localhost`.
- `WWW-Authenticate` on 401 names the `resource_metadata` URL (RFC 9728 §5.1).

## Success criteria

- [ ] The MCP authorization flow completes against this server, and the token's
      audience is bound to the resource.
- [ ] `make check` green.
