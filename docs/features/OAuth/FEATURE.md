# Feature: OAuth (an OAuth 2.0 authorization server)

**Status:** specced — no code. **See:** [OAuth_v1.SPEC.md](OAuth_v1.SPEC.md) — the design.

## Overview

An **OAuth 2.0/2.1 authorization server** good enough to back a **stateless MCP**
server out of the box — the server the MCP spec's discovery points a client at,
and the one that issues the access tokens [`Auth`](../Auth/FEATURE.md) verifies.

MCP's authorization spec is explicit about what a server must provide, and this
feature is that list:

| MCP requires | OAuth delivers |
| --- | --- |
| an authorization server, discovered via **RFC 8414** metadata | `/.well-known/oauth-authorization-server` |
| the resource server publishes **RFC 9728** protected-resource metadata | `/.well-known/oauth-protected-resource` |
| **RFC 7591 dynamic client registration** (MUST/SHOULD) | `POST /register` |
| **OAuth 2.1 authorization code + PKCE** | `/authorize`, `/token` |
| **RFC 8707 resource indicators** (`resource` param, audience binding) | `resource` checked on authorize + token; the JWT's `aud` |
| short-lived access tokens, rotating refresh tokens | JWT access + opaque refresh |

## Problem Statement

There is no OAuth, no JWT, no auth in the tree. Three consumers need one
authorization server rather than three bespoke logins: the HTTP API, **MCP**
(stateless, OAuth 2.1 resource server), and **WebSocket** (same token at
upgrade).

The MCP spec's summary of the client flow (quoted from
`modelcontextprotocol/specification`, `basic/authorization.mdx`, 2025-06-18):

> MCP servers **MUST** implement OAuth 2.0 Protected Resource Metadata
> (RFC 9728) … use the `WWW-Authenticate` header when returning a 401 to
> indicate the location of the resource server metadata URL … clients **MUST**
> follow the OAuth 2.0 Authorization Server Metadata (RFC 8414) specification
> … clients **MUST** implement Resource Indicators for OAuth 2.0 (RFC 8707).

So the server side is a known, bounded list.

## Goals

- **Authorization code + PKCE (S256)** — the OAuth 2.1 grant (implicit and
  password are gone in 2.1).
- **The three metadata/discovery endpoints** (8414, 9728) and **dynamic client
  registration** (7591).
- **Resource indicators (8707)** — the `resource` parameter accepted on
  authorize and token, and asserted as the JWT's `aud`, so an **MCP server can
  reject a token meant for another resource**.
- **Issues JWTs** from [`Jwt`](../Jwt/FEATURE.md) (ES256), so verification is
  stateless — no token table on the resource path.
- **Refresh tokens** — opaque, rotated, stored (a hashed value), with an
  `invalid_grant` on reuse.
- **Tokens are short-lived**; `expires_in` in the token response.

## Non-Goals

- **OIDC** (id_token, userinfo, discovery at `/.well-known/openid-configuration`).
- **The client side** (a client that *gets* a token) — a separate concern.
- **Implicit, password, client-credentials-only flows** — 2.1 dropped the first
  two; a client-credentials grant is a possible add.
- **A full IdP** — this authenticates through the app's own user provider
  (login handled by the application, not by this library).

## Status

FEATURE and SPEC written; no code. It is the **authorization server** that the
MCP discovery points at, and it depends on [`Jwt`](../Jwt/FEATURE.md) and
[`Crypto`](../Crypto/FEATURE.md). The **resource server** side — accepting the
token a client presents — is [`Auth`](../Auth/FEATURE.md).

## Success criteria

- [ ] A client can: discover (8414) → register (7591) → PKCE authorize →
      token → call **MCP** with the bearer token → the token's `aud` is the
      MCP resource.
- [ ] A token minted for resource A is **refused** at resource B (8707).
- [ ] A refresh token reuse is `invalid_grant`.
- [ ] `make check` green.
