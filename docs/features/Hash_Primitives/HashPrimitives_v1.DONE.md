# Implementation Plan: Hash Primitives v1 — DONE

**Related Specification:** `HashPrimitives_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

**Built.** One unit and one colocated test unit. `make check` green, **1239
tests** (was 1212; +27 across the hash suite and the PgProtocol suite landed
earlier in the same session), leak gate and all three isolation gates included.

## What was built

| Unit | What it is |
| --- | --- |
| `src/support/Wirthy.Hash.pas` | `TSha256Context`/`TSha1Context`/`TMd5Context` (all POD), `Sha256Init`/`Update`/`Final`/`Sha256Of`, the same for SHA-1 and MD5, `HmacSha256`, `Pbkdf2HmacSha256`, `HashHex`, `HashEqual`. `uses SysUtils` only. |
| `src/support/Wirthy.Hash.Test.pas` | 27 tests against the published vectors. No round trips: a hash is one-way, so every assertion is a hex constant from an independent implementation. |

### The decisions that shaped the code

- **A hash is written from the standard.** The context is a fixed state array, a
  64-byte block buffer, the count in it, and the total consumed — no heap, no
  managed field, so a context sits in a connection record and an array of
  contexts is legal (`fpc-gotchas.md` forbids managed records in flat arrays).
  The test `ContextsArePodsAndCanSitInAnArray` pins it with a `FillChar`.
- **`{$PUSH}{$Q-}{$R-}` around each transform, not around the unit.** SHA-256's
  32-bit additions and rotations are modular by definition, and `-Crtio` raises
  `ERangeError` on every one of them. The guard is the same pair
  `Wirthy.CacheStore` and `Wirthy.HttpRouter` use for FNV-1a; keeping it local
  to the compression function means an index bug elsewhere still traps.
- **`HmacSha256Finish` consumes its contexts, and says so.** PBKDF2 reuses one
  keyed setup per round by copying the base contexts — passing the base itself
  makes every later round continue from the previous round's state. That is a
  bug that produces a plausible-looking wrong digest; mutation 3 below is it.
- **MD5's length is little-endian.** The one place the MD5 and SHA padding
  routines differ — a copy-paste from the SHA code gets it wrong, and mutation
  5 is that paste.
- **SHA-1 and MD5 are marked compatibility-only** in the unit and in the SPEC.
  RFC 6455 names SHA-1 for the accept key, Postgres names MD5 for its legacy
  authentication; neither is acceptable for new signatures or password storage.
  `Pbkdf2HmacSha256` is the KDF, and its policy (salt, iterations, rehash) is
  `Auth`'s, not this unit's.

### Adoption

- `src/net/Wirthy.NetWebSocketAccept.pas` now `uses Wirthy.Hash` and calls
  `Sha1Of` — the tree's only hash is first-party.
- The dead `uses sha1;` in `src/http/Wirthy.HttpWebSocketUpgrade.pas` is gone
  (it imported the RTL unit and never called it).
- `grep -r "sha1" src --include=*.pas` now matches only the two comments that
  explain the choice.

### Mutation checks — all five failed, as they must

| Mutation | Result |
| --- | --- |
| padding split `BufLen > 56` → `> 55` | 3 failures (`Sha256PaddingBoundaries`, `Sha1PaddingBoundaries`, `Md5PaddingBoundaries`) |
| HMAC key `AKeyLen > BlockSize` → `> 1000000` (truncate instead of hash) | 1 error — the 131-byte key case |
| PBKDF2 reusing the base outer context per round | 3 failures (`Pbkdf2TwoIterations` and both 4096-iteration vectors) |
| SHA-256 message schedule `shr 3` → `shr 2` | 14 failures |
| MD5 length written big-endian | 2 failures (`Md5TheSevenRfc1321Values`, `Md5PaddingBoundaries`) |

## Implementation Tasks

### Phase 0 — the artifact chain

- [x] `FEATURE.md`, `SPEC.md`, `TODO.md`, this file
- [x] Add the row to `docs/features/FEATURES.md`

### Phase 1 — SHA-256

- [x] **Test**: FIPS 180-4 vectors — empty, `abc`, the 56-byte message,
      1,000,000 × `a`
- [x] **Test**: every padding boundary (55, 56, 63, 64, 65, 119, 120, 128)
- [x] **Implement**: `Sha256Init`/`Update`/`Final`/`Sha256Of`
- [x] **Test**: a message fed in 1, 7, 32, 63, 64, 65 and 70-byte chunks equals
      one-shot

### Phase 2 — SHA-1 and MD5 (compatibility only)

- [x] **Test**: FIPS 180-4 SHA-1 vectors, including 1,000,000 × `a`
- [x] **Implement**: `Sha1Init`/`Update`/`Final`/`Sha1Of`
- [x] **Test**: all seven RFC 1321 MD5 values
- [x] **Implement**: `Md5Init`/`Update`/`Final`/`Md5Of`
- [x] **Test**: chunking equals one-shot for both

### Phase 3 — HMAC and PBKDF2

- [x] **Test**: RFC 4231 cases 1–7, including the >64-byte key
- [x] **Implement**: `HmacSha256`
- [x] **Test**: RFC 8018 vectors — 1, 2, 4096 iterations, and a 40-byte output
- [x] **Implement**: `Pbkdf2HmacSha256`

### Phase 4 — helpers

- [x] **Test**: `HashHex` is lower-case and zero-padded
- [x] **Test**: `HashEqual` finds a difference in the first, middle and last byte
- [x] **Implement**: `HashHex`, `HashEqual`

### Phase 5 — adoption and gates

- [x] `src/net/Wirthy.NetWebSocketAccept.pas` uses our SHA-1, drops the RTL
      `sha1` import
- [x] Drop the dead `sha1` import in `src/http/Wirthy.HttpWebSocketUpgrade.pas`
- [x] `make check` green (tests, leak, isolation, architecture) at **1239**

## What this unblocks

`docs/features/Database_Wire_Protocols/` Phase 2 — the Postgres authentication
exchange. `SCRAM-SHA-256` is now an HMAC/PBKDF2 composition over this unit
rather than a missing dependency, and cleartext + MD5 auth need only the MD5
that is here.

## Still open

- **base64** has since moved to `src/support/Wirthy.Base64.pas` (see the
  `Support_Base64` row in `docs/features/FEATURES.md`), with
  `WsBase64Encode`/`WsBase64Decode` kept as thin aliases. **A correction:** the
  reason recorded here originally — "`src/database` (index 14) may not use
  `src/net` (index 2)" — was WRONG. `src/database` is index 13 and the gate
  refuses only an edge to a HIGHER index, so it may use `src/net` freely. The
  move was still right: a leaf shared by two protocols belongs on the leaf
  shelf. The justification was not.
- **Performance is unmeasured.** v1 is portable Pascal, byte-wise; no consumer
  has shown the cost matters yet. The SPEC states the ceiling and the upgrade
  path (precomputed HMAC pads in the PBKDF2 block loop).
- **SHA-512/384, BLAKE2, Argon2, bcrypt** are deliberately absent. Add one when
  a protocol names it.
