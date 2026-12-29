# Feature: Jwt (JSON Web Tokens — generate and verify)

**Status:** implemented — `src/support/Wirthy.Jwt.pas` (12 tests). **See:** [Jwt_v1.SPEC.md](Jwt_v1.SPEC.md) — the design.

## Overview

**Generate and verify** JSON Web Tokens (RFC 7519) — the stateless credential a
bearer guard checks and an OAuth authorization server issues. It is the
mechanism that makes [`Auth`](../Auth/FEATURE.md) stateless and lets the API,
MCP and WebSocket surfaces verify the same token with the same key.

## Problem Statement

A stateless auth layer needs a token that carries identity and survives a
round-trip through a client that cannot be trusted:

- **Signed** — a client must not be able to alter a claim (an `alg` swap, a
  stripped signature, a forged `sub` are the classic attacks).
- **Self-describing** — `sub`, `scope`, `aud`, `exp`, `iss` travel inside it, so
  the server needs no lookup.
- **Verified** — signature, then claims (`exp`, `nbf`, `aud`, `iss`).

There is no JWT code in the tree. The primitives exist (HMAC via
`Wirthy.Crypto`/`Wirthy.Hash`, ECDSA + base64url via `Wirthy.Crypto`, JSON via
`Wirthy.Json`/`TSerializable`) — this is the framing and the verification
discipline on top.

## Goals

- **HS256** (HMAC-SHA-256) and **ES256** (ECDSA P-256) — the two algorithms the
  crypto library already supports.
- **Verify is deny-by-default**: the allowed algorithm is a **parameter**, never
  read from the token's own header — the `alg: none` / algorithm-confusion bugs
  are what that prevents.
- **Claims are checked, not just the signature**: `exp` (with a small clock
  skew), `nbf`, `iss`, `aud` — each a parameter, each optional.
- **base64url, unpadded** (RFC 7515 §2) — from `Wirthy.Crypto`.
- **A token this library did not sign is not a token** — no "decode without
  verify" on the auth path (it may exist for a test or a debug helper, named so).
- **No encryption (JWE), no key management.**

## Non-Goals

- **JWE** (encrypted tokens) — sign only.
- **Key management** (rotation, JWKS hosting) — a key is supplied by the caller.
- **Refresh tokens / sessions** — OAuth's job; a JWT is the access token.
- **The full RFC 7520 test set** — a representative subset plus the algorithm
  and claim tests.

## Dependencies

- [`Crypto`](../Crypto/FEATURE.md) — HMAC-SHA-256, ECDSA P-256, base64url,
  constant-time compare.
- `src/support/Wirthy.Json` / `TSerializable` — the claim map.

## Acceptance Criteria

### Functional

- [ ] `Sign(algo, key, claims)` → a compact JWS (`header.payload.signature`).
- [ ] `Verify(token, allowedAlgo, key, check)` → the claim map, or `False` +
      a reason.
- [ ] **`alg` is never trusted from the header** — `Verify` takes the allowed
      algorithm as a parameter, and a token whose header names another algorithm
      is refused.
- [ ] `alg: none` is refused, unconditionally.
- [ ] `exp` is required unless explicitly waived; `nbf`, `iss`, `aud` are
      checked when the caller supplies them.
- [ ] A tampered payload, a truncated signature and a wrong key each fail.
- [ ] A clock-skew allowance (a small default) is a parameter.
- [ ] base64url in and out, unpadded.

### Non-functional

- [ ] Constant-time signature compare.
- [ ] No allocation beyond the claim map and the token string.
- [ ] Linux and macOS.

## Success criteria

- [ ] A token signs and verifies with HS256 and ES256; every failure mode above
      is a test that can fail.
- [ ] `make check` green.

## Status of the chain

FEATURE and SPEC written; no code. It is a dependency of [`Auth`](../Auth/FEATURE.md)
(the bearer guard) and of [`OAuth`](../OAuth/FEATURE.md) (the token it issues).
