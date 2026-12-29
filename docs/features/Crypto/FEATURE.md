# Feature: Crypto (the crypto library)

**Status:** implemented — `src/support/Wirthy.Crypto.pas` (12 tests). **See:** [Crypto_v1.SPEC.md](Crypto_v1.SPEC.md) — the design.

## Overview

One **crypto** library in `src/support` (index 1, leaf): random bytes, symmetric
AEAD, hashing/HMAC/HKDF, and the asymmetric primitives a JWT or a TLS-less
signature needs — over the **vendored mbedTLS 3.6.7** that is already in the
tree.

It exists because three features now need the same primitives and the tree has
none of them as a library:

| consumer | needs |
| --- | --- |
| **Session** (planned) | a CSPRNG for session ids |
| **JWT** (this batch) | HMAC-SHA-256, ECDSA, base64url, a constant-time compare |
| **OAuth 2.0 / MCP** (this batch) | token randomness, PKCE `S256` (SHA-256 + base64url), client-secret hashing |
| **Auth** (planned) | a password KDF (PBKDF2 is in `Wirthy.Hash`; this adds the sealed-secret shape) |

## Problem Statement

The primitives are scattered and incomplete:

- **`src/support/Wirthy.Hash.pas`** has SHA-256/SHA-1/MD5, HMAC-SHA-256 and
  PBKDF2 — but its own FEATURE says "**not** a CSPRNG", "**not** encryption".
  Its `Hash_Primitives` Non-Goals also defer Argon2/bcrypt.
- **`src/net/Wirthy.NetTlsCert.pas`** has a real CSPRNG (mbedTLS
  `ctr_drbg` + `entropy`) — but it lives in `src/net`, and **`src/session`
  (14) may not use `src/net` (2)**. The one-way rule forbids the edge.
- **`src/database/Wirthy.PgAuth.pas`** reads `/dev/urandom` and **falls back to
  clock+pid** — acceptable for a nonce, *not* for a session id or a token.
- **No AEAD, no HKDF, no ECDSA** as callable units anywhere.

So the library is the *consolidation*: put the primitives at the leaf where
every library can reach them, over the mbedTLS already vendored.

**Rung 2 of the Ponytail ladder:** does it already exist in the tree? Partly
(`Wirthy.Hash`, the mbedTLS TLS binding) — but not in a place `session`/`auth`/
`contract` may use. **Rung 5:** does an installed dependency solve it? Yes —
mbedTLS 3.6.7 is **already vendored** (`deps/mbedtls-3.6.7`, `libmbedcrypto.a`
built with `gcm.o`, `hkdf.o`, `ecdsa.o`, `chachapoly.o`). No new dependency.

## Goals

- **`RandomBytes` — fail-closed CSPRNG**, no weak fallback: `getrandom(2)`
  where available, else `/dev/urandom`, and **fail** if neither works.
- **AEAD** (AES-256-GCM via mbedTLS), **HKDF-SHA-256**, **HMAC-SHA-256** (one
  call, not the raw hash primitives), and a **constant-time compare**.
- **ECDSA P-256** (sign/verify) and **HMAC** for the two JWT algorithm families
  — no RSA in v1 (mbedTLS has it; add only when a consumer asks).
- **Base64url** (RFC 4648 §5, unpadded) — JWT/PKCE need it, and
  `Wirthy.Base64` is the *standard* alphabet, padding required.
- **One static link, no dynamic crypto**: `{$linklib mbedcrypto}` (not
  `libmbedtls`/`libmbedx509` unless a cert is needed), following the pattern
  `Wirthy.Sqlite` and `Wirthy.NetTls` already use.
- **The leaf rule**: `src/support` uses nothing of ours — mbedTLS is an external
  archive reached by `linklib`, not a wirthy unit.

## Non-Goals

- **No TLS** — that is `src/net`'s `Wirthy.NetTls` and stays there.
- **No X.509 / certificate parsing** — `Wirthy.NetTlsCert` owns it.
- **No new algorithm** — this is a binding to vendored mbedTLS, not a
  re-implementation. The tree's own custom hashes (`Wirthy.Hash`) stay for
  wire-compatibility protocols (SHA-1 accept keys, Postgres MD5).
- **No key management / KMS / rotations.**
- **No Argon2/bcrypt** (Hash_Primitives defers them; PBKDF2 stays the password
  KDF).
- **No RSA / RSA-PSS in v1** — ECDSA covers JWT; RSA is an add-when-asked.

## User stories

- As a `session` author, I want a CSPRNG I can call from index 14, so that ids
  are unpredictable and I do not depend on `src/net`.
- As a JWT implementation, I want HMAC-SHA-256 and ECDSA-P256 sign/verify,
  so that HS256/ES256 work without re-binding mbedTLS.
- As an OAuth 2.0 authorization server, I want PKCE `S256` (SHA-256 + base64url)
  and a constant-time secret compare, so that the flow is safe by default.

## Acceptance Criteria

### Functional

- [ ] `RandomBytes(buf, len)` — from the OS CSPRNG, **fail closed**; a test
      asserts the fallback does not exist.
- [ ] `HmacSha256(key, data)` and `ConstantTimeEqual(a, b)` — the compare reads
      every byte (no early exit).
- [ ] `HkdfSha256(ikm, salt, info, len)` — RFC 5869 vectors.
- [ ] `AeadSeal`/`AeadOpen` (AES-256-GCM) — a NIST vector; a tampered tag fails.
- [ ] `EcdsaSignP256`/`EcdsaVerifyP256` — a sign/verify round-trip and a
      tampered message failing.
- [ ] `Base64UrlEncode`/`Base64UrlDecode` — RFC 4648 §5 (unpadded, `-`/`_`).
- [ ] A nonce/IV is generated **inside** seal (never a caller-supplied reused
      nonce) and travels with the ciphertext.
- [ ] A corrupt input is a **value** (`False` + a reason), never an exception.

### Non-functional

- [ ] Static link only: `ldd` on the binary shows no `libcrypto`/`libssl`/`libmbedcrypto.so`.
- [ ] No allocation per seal/open beyond the caller's buffers.
- [ ] Linux and macOS.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- **A leaf**: `src/support` may use nothing of ours; this unit may use
  `Wirthy.Slice` (same library) and the mbedTLS archive.
- **The `linklib` order matters** (`Wirthy.NetTls.pas:389-400`): `mbedcrypto`,
  then `c` **after** it, then `gcc` last — mbedTLS's bignum needs `__udivti3`.

## Dependencies

### Internal

- `src/support` — where it lives (`Wirthy.Slice` for views).

### External

- **Vendored mbedTLS 3.6.7** (`deps/mbedtls-3.6.7/library/libmbedcrypto.a`).
- FPC's `ctypes`/`BaseUnix` for `getrandom`/`/dev/urandom`.

## Success criteria

- [ ] Every contract implemented; every named test passes; `make check` green.
- [ ] `Wirthy.NetTlsCert`'s CSPRNG and `PgNewNonce`'s urandom read can both move
      here (a follow-up, not v1's requirement).
