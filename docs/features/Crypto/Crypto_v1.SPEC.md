# Component Specification: Crypto v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** implemented — `src/support/Wirthy.Crypto.pas` (12 tests).
**Unit:** `src/support/Wirthy.Crypto.pas` (index 1, a leaf).

## Purpose

The primitives a session id, a JWT or an OAuth flow needs, at the leaf where
`session` (14), `auth` (15) and `http` (17) can all reach them, over the
**vendored mbedTLS 3.6.7** already in the tree.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **A binding to vendored mbedTLS, not a re-implementation** | `deps/mbedtls-3.6.7/library/libmbedcrypto.a` already exists (`gcm.o`, `hkdf.o`, `ecdsa.o`, `chachapoly.o`) — no new dependency, and no hand-written crypto |
| 2 | **`src/support`, index 1 — a leaf** | `src/session` (14) may not use `src/net` (2), where the only CSPRNG currently lives (`NetTlsCert`). Support is the only shelf every library can reach |
| 3 | **The CSPRNG is fail-closed** | `getrandom(2)` → `/dev/urandom` → **fail**. `PgNewNonce`'s clock+pid fallback is fine for a nonce and useless for a session id: a silently weak RNG is worse than an error |
| 4 | **Link only `mbedcrypto`** (unless X.509 is needed) | `{$linklib mbedcrypto}` + `c` **after** it + `gcc` last — the order `NetTls` and `Sqlite` already prove (`__udivti3` from mbedTLS's bignum) |
| 5 | **Seal generates the nonce; the caller never supplies one** | A caller-supplied nonce is the reused-nonce bug, and it is not a bug a caller can be trusted not to write. The IV travels with the ciphertext |
| 6 | **Constant-time compare is exported, and is the only compare** | A verifier that returns at the first differing byte is an oracle. `HashEqual` already does this for digests; HMAC/tag compares use this |
| 7 | **Base64url lives here, not in `Wirthy.Base64`** | That unit is RFC 4648 §4 (standard alphabet, padded) and both Postgres SCRAM and WebSocket depend on it. JWT/PKCE need §5 (unpadded, `-`/`_`) — a second function, not a flag on the first |
| 8 | **ECDSA P-256 (ES256) + HMAC (HS256); no RSA in v1** | ECDSA is the JWT modern default and mbedTLS has it. RSA is the add-when-asked (`NetTlsCert` owns the RSA it needs for self-signed certs) |
| 9 | **A corrupt input is a value** (`False` + a reason), never an exception | The `TDbClient.Open(out AError)` idiom; crypto input is untrusted by definition |
| 10 | **No TLS, no X.509, no key management** | `NetTls`/`NetTlsCert` own TLS and certificates; this is the primitive layer only |

## Contracts

```pascal
unit Wirthy.Crypto;

type
  TCryptoKey = record
    Data: PByte;
    Len: PtrUInt;
  end;

{ ---- randomness (decision 3) ---- }
{ Fill ABuf from the OS CSPRNG. False ONLY when no source is available - it
  never falls back to a weak generator. }
function RandomBytes(ABuf: PByte; ALen: PtrUInt; out AError: string): Boolean;
{ A fresh opaque token, base64url of RandomBytes(ANBytes). For session ids,
  bearer tokens, PKCE state. }
function RandomToken(ANBytes: Integer): string;

{ ---- hashing ---- }
function HmacSha256(const AKey, AData: TCryptoKey): TBytes;
{ RFC 5869. AOut is caller-owned and exactly ALen bytes. }
function HkdfSha256(const AIkm, ASalt, AInfo: TCryptoKey; ALen: PtrUInt;
  AOut: PByte): Boolean;
{ No early exit: reads every byte. }
function ConstantTimeEqual(const A, B: PByte; ALen: PtrUInt): Boolean;

{ ---- AEAD: AES-256-GCM (decision 5) ---- }
{ ANonce is an OUTPUT: generated inside, 12 bytes. }
function AeadSeal(const AKey: TCryptoKey; const APlain, AAad: TCryptoKey;
  ACipher: PByte; ACap: PtrUInt; ANonce: PByte;
  out ACipherLen: PtrUInt; out AError: string): Boolean;
function AeadOpen(const AKey: TCryptoKey; const ANonce, ACipher,
  AAad: TCryptoKey; APlain: PByte; ACap: PtrUInt;
  out APlainLen: PtrUInt; out AError: string): Boolean;

{ ---- ECDSA P-256 (decision 8) ---- }
function EcdsaSignP256(const APrivKey: TCryptoKey; const AMessage: TCryptoKey;
  ASignature: PByte; ACap: PtrUInt; out ASigLen: PtrUInt;
  out AError: string): Boolean;
function EcdsaVerifyP256(const APubKey, AMessage, ASignature: TCryptoKey;
  out AError: string): Boolean;

{ ---- base64url (decision 7) ---- }
function Base64UrlEncode(ABytes: PByte; ALen: PtrUInt): string;
function Base64UrlDecode(const AText: string; out ABytes: TBytes): Boolean;
```

**A note on the nonce (decision 5).** `ANonce` is an **output** of `Seal` and an
**input** to `Open`: the caller stores `(nonce, ciphertext)` together. A seal
that took the nonce from the caller would put the reused-nonce failure in the
caller's hands.

## Architecture

- **Owns:** the CSPRNG, AEAD, HKDF/HMAC, ECDSA P-256, base64url, constant-time
  compare.
- **Needs:** the vendored `libmbedcrypto.a` (`{$linklib mbedcrypto}`, then `c`,
  then `gcc`). Nothing of ours but `Wirthy.Slice` (same library).
- **Side effects:** none beyond the caller's buffers — no file, no socket, no
  global state, no thread.

## Error handling

| Situation | Answer |
| --- | --- |
| No entropy source | `False`, `AError` names it — **never** a weak fallback |
| Tampered AEAD tag | `False`, `AError='tag mismatch'` |
| Bad signature | `False`, `AError='signature invalid'` |
| Buffer too small | `False` — the caller grows it |
| Bad base64url | `False`; no partial result is claimed as success |

`ECryptoError` exists for a **programming** error only (a nil key with a
non-zero length).

## Testing requirements

Colocated `src/support/Wirthy.Crypto.Test.pas`.

- [ ] `RandomBytesFillsAndDiffers` — two calls differ; a zero source is refused.
- [ ] `RandomTokenIsBase64Url` — decodes back, the expected length.
- [ ] `HmacSha256MatchesRfc4231` — the published vector.
- [ ] `HkdfSha256MatchesRfc5869` — Test Case 1.
- [ ] `ConstantTimeEqualReadsEveryByte` — differs in first/middle/last.
- [ ] `AeadSealOpenRoundTrips` and `AeadOpenFailsOnATamperedTag` — a NIST AES-GCM
      vector.
- [ ] `TwoSealsOfTheSameInputDiffer` — the nonce is generated, not fixed.
- [ ] `EcdsaSignVerifyRoundTrips` and `EcdsaVerifyFailsOnATamperedMessage`.
- [ ] `Base64UrlRoundTrips` — and `-`/`_` are accepted, `+`/`/` are not.
- [ ] `TheBinaryHasNoDynamicCrypto` — `ldd` shows no `.so`.

## Security considerations

- **Fail closed** on entropy (decision 3) — the one place a silent fallback
  would be catastrophic.
- **Nonce generated inside seal** (decision 5) — the reused-nonce failure is
  not the caller's to make.
- **Constant-time compare** for tags, MACs and signatures (decision 6).
- Fixed sizes: 32-byte keys, 12-byte GCM nonce, 16-byte tag — no
  parameter-tuning that a caller can weaken.

## Success criteria

- [ ] Every contract implemented; every named test passes; `make check` green.
- [ ] `src/support` uses nothing of ours (the leaf rule; the architecture gate).
- [ ] `NetTlsCert`'s CSPRNG and `PgNewNonce` can migrate here (follow-up).

## Future considerations

- RSA/PS256 for RS256 JWT — add when a consumer needs it.
- Ed25519, Argon2/`bcrypt` — the `Hash_Primitives` deferred list.
- Streaming AEAD (chunked) for a large encrypted blob.
