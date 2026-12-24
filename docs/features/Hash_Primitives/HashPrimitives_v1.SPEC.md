# Component Specification: Hash Primitives v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** building — contracts below; the implementer decides the bodies.
**Unit:** `src/support/Wirthy.Hash.pas` (index 1, a leaf: `uses SysUtils` only).

## Purpose

`Wirthy.Hash` is the one-way hashing primitive for the framework: SHA-256,
SHA-1, MD5, HMAC-SHA-256 and PBKDF2-HMAC-SHA-256, over byte buffers, with a
constant-time compare and a hex formatter.

It owns **exactly one thing**: mapping bytes to bytes. It has no policy (no
iteration count, no salt length), no storage, no randomness, and no cipher.

## Settled decisions

| # | Decision | Value |
| --- | --- | --- |
| 1 | Algorithms | **SHA-256, SHA-1, MD5, HMAC-SHA-256, PBKDF2-HMAC-SHA-256.** SHA-512 family, BLAKE2, Argon2, bcrypt are out of scope; add one when something needs it. |
| 2 | Implementation | **First-party portable Pascal.** No RTL `hash` unit, no `deps/`, no assembly, no SIMD. A hash is a specified function; the operator's position is that hashes are ours to implement. |
| 3 | Shape | **Incremental `Init`/`Update`/`Final` over a POD context** plus a one-shot `XxxOf`. Do not put an owned string or a dynamic array in a context. |
| 4 | Contexts | **POD (no managed fields)**, so a context is a stack local or a field of a connection record, `FillChar`-safe, and an array of contexts is legal (`fpc-gotchas.md` forbids managed records in flat arrays). |
| 5 | Digests | **Plain `array[0..N-1] of Byte`** — fixed size per algorithm, so a caller sizes a buffer without a heap allocation. |
| 6 | Wrapping arithmetic | **Guarded by `{$PUSH}{$Q-}{$R-}`** around the compression blocks. SHA-256's 32-bit rotations and additions are DEFINED to wrap, and `-Crtio` (the build's overflow/range checks) raises `ERangeError` on every one of them — the same pattern `Wirthy.CacheStore` and `Wirthy.HttpRouter` use for FNV-1a. |
| 7 | Inputs | **`const` open-array/pointer plus length**, in bytes. A caller may pass a `TSlice` field, a string's bytes, or a buffer — the unit does not know about `TSlice`, so it stays leaf and usable by `src/async`'s siblings. |
| 8 | Weakening algorithms | **SHA-1 and MD5 are for wire compatibility only** (the WebSocket accept key, Postgres's legacy MD5 auth). Each is marked as such in the unit, not silently exported as an equal peer. |
| 9 | Compare | **`HashEqual` compares in constant time** — no early exit, because a verifier that returns early is an oracle. |
| 10 | Hex | **`HashHex` emits lower-case, zero-padded**, `2 * Length(digest)` bytes. A digest has a canonical text form; tests assert against published hex strings. |
| 11 | PBKDF2 | **HMAC-SHA-256 only** in v1 (RFC 8018 §5.2, §5.2.2 is the block loop). The KDF's policy — salt length, iteration count, rehash-on-login — is **not here**; it is `Auth`'s. |
| 12 | Errors | **None are raised.** Every parameter is a length under the caller's control; a zero-length input, a zero-length key and a zero-length salt are all legal and are specified cases. |

**On decision 12, the ceiling and the upgrade path:** the one place a caller
could hang is `Pbkdf2HmacSha256`'s iteration count, which is caller-chosen and
deliberately a cost parameter. There is no upper bound here: an application
picking 10^9 iterations has chosen that. The `ponytail:` ceiling is that v1 is
not optimised — a PBKDF2 with 4096 iterations is a correctness test, not a
benchmark, and the upgrade path if a KDF ever shows in a profile is the
existing block loop, made cheaper (precomputed HMAC pads), with the API
unchanged.

## Contracts

```pascal
unit Wirthy.Hash;
{ One-way hashing: SHA-256, SHA-1, MD5, HMAC-SHA-256, PBKDF2-HMAC-SHA-256.
  Portable Pascal, no dependency beyond SysUtils. }

type
  TSha256Digest = array[0..31] of Byte;
  TSha1Digest   = array[0..19] of Byte;
  TMd5Digest    = array[0..15] of Byte;

  { POD: no managed fields. }
  TSha256Context = record State: array[0..7] of LongWord; ... end;
  TSha1Context   = record ... end;
  TMd5Context    = record ... end;

{ ---- SHA-256 (FIPS 180-4) ---- }
procedure Sha256Init(out ACtx: TSha256Context);
procedure Sha256Update(var ACtx: TSha256Context; AData: PByte; ALen: PtrUInt);
procedure Sha256Final(var ACtx: TSha256Context; out ADigest: TSha256Digest);
function  Sha256Of(AData: PByte; ALen: PtrUInt): TSha256Digest;

{ ---- SHA-1 (FIPS 180-4) — compatibility only ---- }
procedure Sha1Init(out ACtx: TSha1Context);
procedure Sha1Update(var ACtx: TSha1Context; AData: PByte; ALen: PtrUInt);
procedure Sha1Final(var ACtx: TSha1Context; out ADigest: TSha1Digest);
function  Sha1Of(AData: PByte; ALen: PtrUInt): TSha1Digest;

{ ---- MD5 (RFC 1321) — compatibility only ---- }
procedure Md5Init(out ACtx: TMd5Context);
procedure Md5Update(var ACtx: TMd5Context; AData: PByte; ALen: PtrUInt);
procedure Md5Final(var ACtx: TMd5Context; out ADigest: TMd5Digest);
function  Md5Of(AData: PByte; ALen: PtrUInt): TMd5Digest;

{ ---- HMAC-SHA-256 (RFC 2104) ---- }
function HmacSha256(AKey: PByte; AKeyLen: PtrUInt;
  AData: PByte; ALen: PtrUInt): TSha256Digest;

{ ---- PBKDF2-HMAC-SHA-256 (RFC 8018 §5.2) ---- }
procedure Pbkdf2HmacSha256(APassword: PByte; APasswordLen: PtrUInt;
  ASalt: PByte; ASaltLen: PtrUInt; AIterations: Integer;
  AOut: PByte; AOutLen: PtrUInt);

{ ---- helpers ---- }
function HashHex(ADigest: PByte; ALen: PtrUInt): string;
function HashEqual(ADigestA, ADigestB: PByte; ALen: PtrUInt): Boolean;
```

### Data Contracts

- **A digest is an array of bytes, not a string.** A test formats it with
  `HashHex` and compares against the published vector.
- **`AOut` in PBKDF2 is caller-owned and exactly `AOutLen` bytes.** The
  function fills it; it never allocates.

## Testing requirements

Every vector is from a published document, and every boundary is asserted:

- **FIPS 180-4 (SHA-256)**: empty, `abc`, the 56-byte two-block message, the
  1,000,000 × `a` message, and **every padding boundary** — 55, 56, 63, 64,
  65, 119, 120, 128 bytes. The 55/56 pair is where a hand-written padding
  routine is wrong in one direction or the other (does the length fit after
  the 0x80, or must a second block be added?).
- **FIPS 180-4 (SHA-1)**: the same set. The 1,000,000 × `a` message is the one
  that catches a length counter that wraps at the wrong width.
- **RFC 1321 (MD5)**: all seven published test values.
- **RFC 4231 (HMAC-SHA-256)**: cases 1–7. Case 6 has a key of 131 bytes — over
  the 64-byte block size — so the key must be hashed first; case 7 does both.
- **RFC 8018 (PBKDF2)**: `password`/`salt` at 1, 2 and 4096 iterations, and the
  `passwordPASSWORDpassword` vector with a **40-byte** output (more than one
  32-byte block, so the block loop is exercised).
- **Chunking**: feeding a message in 1-byte, 7-byte, 63-byte and 64-byte
  chunks equals the one-shot call, for all three hashes. This is the
  incremental contract; a hash that is only correct in one call is not
  incremental.
- **Constant time**: `HashEqual` must be asserted to return True for equal
  digests and False for one that differs in the first, middle and last byte.
- **A key longer than the block** must change the result when its tail
  changes (proving it is hashed, not truncated).

## Performance and security

- **Not optimised in v1.** Portable Pascal, byte-wise; the measurements this
  repo demands belong to a program that shows the cost matters, and no
  consumer has yet.
- **Security boundary, stated once:** SHA-1 and MD5 are here because
  protocols name them; neither is acceptable for a new signature or password.
  `Pbkdf2HmacSha256` is the KDF. The unit's comments repeat this beside each
  weakening algorithm.
