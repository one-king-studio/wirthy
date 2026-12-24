# Feature: Hash Primitives (`src/support`)

**Status:** building — `FEATURE.md`, `HashPrimitives_v1.SPEC.md`, `HashPrimitives_v1.TODO.md`.

## Overview

A first-party hashing library in `src/support`: **SHA-256, SHA-1, MD5,
HMAC-SHA-256 and PBKDF2-HMAC-SHA-256**, plus hex formatting and a
constant-time comparison. One unit, no external dependency, no assembly.

It is the primitive the database wire protocols wait on and the one `Auth`
will want for password storage. The operator's position, stated plainly:
**outside of encryption itself, hashes are ours to implement** — a hash is a
specified function with published test vectors, not a place to bind a library.

## Problem Statement

The tree has no hash implementation of its own, and the hashes it needs are
not available from the RTL.

- **The FPC RTL `hash` package has no SHA-256.** It ships `sha1`, `md5`,
  `hmac`, `ntlm`, `crc` and `fnvhash`. Postgres's modern authentication
  (`SCRAM-SHA-256`, the default in Postgres 10+) needs SHA-256, HMAC-SHA-256
  and PBKDF2 — none of them present.
- **The one hash that *is* used is an RTL import.** `src/net/Wirthy.NetWebSocketAccept.pas`
  `uses sha1` for the WebSocket accept key (`base64(SHA1(key + GUID))`). It
  works, but it makes the tree's only cryptographic hash somebody else's
  code, with somebody else's API, in a library the one-way rule keeps below
  everything else.
- **The dependency is real, not hypothetical.** `docs/features/Database_Wire_Protocols/`
  is `building`: Phase 1 (the framing) has landed; Phase 2 is the
  authentication exchange. `SCRAM-SHA-256` is the modern path and
  `md5` is the legacy one. Both need a hash. `src/support` is where it belongs
  because a hash is a leaf that several protocols share, not because of the
  one-way rule: `src/database` is index 13 and MAY use `src/net` (index 2) —
  the gate refuses only an edge to a higher index. *(An earlier draft of this
  section claimed the rule forbade it; that was wrong and is corrected here.)*
- **mbedTLS is not an answer.** It has SHA-256, but it lives in `deps/`, is
  gitignored and optional (`make tls-deps`), and is linked only when a
  checkout fetched it. A database driver that cannot compile without mbedTLS
  breaks the "one binary, no installer" promise for every consumer of
  `src/database`.

**Rung 1, asked honestly:** does this need to be built? Yes — and it is also
the cheapest rung of the whole ladder, because a hash is a **specified
algorithm with authoritative test vectors**, not an interface to a changing
world.

**Rungs 2–6:** the RTL has `md5` and `sha1` but no SHA-256, no PBKDF2, and
its hashes are not the API this project wants (no constant-time compare, no
hex helper, `TSHA1Digest` fixed to one type). rung 3 is half-answered and the
half that is missing is the half that matters.

**A hash is not encryption.** No key management, no cipher, no TLS, no
randomness: those stay with mbedTLS (`src/net/Wirthy.NetTls*.pas`). This
feature is the one-way primitive only.

## Goals

- **SHA-256**, incrementally (Init/Update/Final) and in one shot.
- **SHA-1 and MD5**, for wire compatibility only — the WebSocket accept key,
  Postgres's legacy MD5 authentication.
- **HMAC-SHA-256** (RFC 2104) and **PBKDF2-HMAC-SHA-256** (RFC 8018 §5.2), so
  SCRAM-SHA-256 is expressible.
- **Constant-time digest comparison**, so a verifier cannot be turned into an
  oracle.
- **Verified against published vectors** — FIPS 180-4, RFC 1321, RFC 4231,
  RFC 8018 — including the padding boundaries (55/56/63/64/65 bytes), which is
  where a hand-written parser goes wrong.
- **POD contexts**, so a context is a stack local or inside a connection record
  with no heap allocation and no ownership question.

## Non-Goals

- **Not** encryption, TLS, key exchange, or randomness. mbedTLS owns those.
- **Not** a general crypto library: no SHA-512 family, no BLAKE2, no Argon2,
  no bcrypt, no ChaCha. Add one when something needs it.
- **Not** a password-storage policy. PBKDF2 is the primitive; an iteration
  count and a salt policy are `Auth`'s business.
- **Not** SIMD or assembly optimisation. Portable Pascal first; a measurement
  would have to ask for more.

## User Stories

- As the Postgres driver, I want `HMAC-SHA-256` and `PBKDF2-HMAC-SHA-256`, so
  that `SCRAM-SHA-256` is a protocol exercise and not a crypto one.
- As a reader of this repo, I want the WebSocket accept key computed by our own
  SHA-1, so that the tree's only hash is one we can read in full.
- As a database-backed `Auth`, I want a slow KDF with a published test vector,
  so that stored passwords are verifiable by an independent implementation.
- As a test author, I want the digests as plain byte arrays and a hex helper,
  so that a vector check is one `AssertEquals` against a published constant.

## Acceptance Criteria

### Functional

- [ ] `Sha256Init/Update/Final`, `Sha256Of` — FIPS 180-4. Empty, `abc`, the
      56-byte two-block message, 1,000,000 × `a`, and every padding boundary
      (55, 56, 63, 64, 65, 119, 120, 128).
- [ ] `Sha1Init/Update/Final`, `Sha1Of` — FIPS 180-4, same vector set,
      including the 1,000,000 × `a` monster and the 56-byte message.
- [ ] `Md5Init/Update/Final`, `Md5Of` — RFC 1321's seven test values.
- [ ] `HmacSha256` — RFC 4231 test cases 1–7, **including the >64-byte key**
      case (the key must be hashed first) and the >64-byte data case.
- [ ] `Pbkdf2HmacSha256` — RFC 8018's vectors: 1 iteration, 2, 4096, and a
      40-byte derived key (more than one output block).
- [ ] `HashHex` formats a digest, lower-case, zero-padded.
- [ ] `HashEqual` compares two digests **without** an early exit.
- [ ] Feeding a message in arbitrary chunks equals hashing it in one call, for
      every algorithm.

### Non-Functional

- [ ] **No RTL `hash` dependency and no `deps/` dependency.** The unit `uses`
      only `SysUtils`.
- [ ] **POD contexts**: an array of contexts is legal (`fpc-gotchas.md` forbids
      managed records in flat arrays), and the types are `FillChar`-safe.
- [ ] `make check` green, including the leak gate and the architecture gate.
- [ ] **`-Sew` clean**: every arithmetic block that is *defined* to wrap is
      guarded with `{$PUSH}{$Q-}{$R-}` (the `CacheStore`/`HttpRouter` pattern),
      and nothing else raises under `-Cr`.

## Dependencies

- `src/support` only. No `deps/`, no RTL `hash` unit, no mbedTLS.

## Out of Scope

SHA-512/384, BLAKE2, Argon2, bcrypt/scrypt, base64 (see *Future
Considerations*), a cipher, a CSPRNG.

## Future Considerations

- **base64** belongs in `src/support` too: it is in `src/net`
  (`Wirthy.NetWebSocketAccept`) today and two protocols now share it. Moving it
  down is a separate step, and `WsBase64Encode`/`WsBase64Decode` would become
  thin aliases so no caller changes. *(It has since moved; see
  `docs/features/FEATURES.md` `Support_Base64`.)*
- **SHA-512** if a protocol names it; the same shape, one more unit or one more
  fold.
- **Password hashing policy** (salt length, iteration count, rehash-on-login)
  is `Auth`'s, over `Pbkdf2HmacSha256`.

## Notes

**SHA-1 and MD5 are here for COMPATIBILITY, not for security.** RFC 6455 names
SHA-1 for the WebSocket accept key (a correlation check, not a signature) and
Postgres names MD5 for its legacy `AuthenticationMD5Password`. New password
storage must use `Pbkdf2HmacSha256`; the unit's comments say so beside each
weakening algorithm, because a reader finding MD5 in a TLS-era codebase deserves
to know why it is present.

**ICE:** Impact 8 (unblocks the Postgres driver and `Auth`), Confidence 10
(published vectors, no ambiguity), Ease 9 (a specified function, ~600 lines).
