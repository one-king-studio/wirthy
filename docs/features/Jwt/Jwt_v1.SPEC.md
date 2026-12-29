# Component Specification: Jwt v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** implemented — `src/support/Wirthy.Jwt.pas` (12 tests).
**Unit:** `src/support/Wirthy.Jwt.pas` (index 1, a leaf; `uses: Wirthy.Crypto,
Wirthy.Json, Wirthy.Serializable`).

## Purpose

Generate and verify JSON Web Tokens (RFC 7519) — the stateless credential the
bearer guard checks and the OAuth server issues.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **`src/support`, index 1** | A JWT is a signed string of JSON — no HTTP, no storage. `auth` (15), `oauth` (a driver), `http` (17) can all reach a leaf |
| 2 | **HS256 and ES256 only** | The two the crypto library already supports (HMAC-SHA-256, ECDSA P-256). RS256 is the add-when-asked |
| 3 | **`Verify` takes the allowed algorithm as a PARAMETER — never the token's header** | The `alg: none` and algorithm-confusion attacks are exactly this. A token cannot choose how it is verified |
| 4 | **`alg: none` is refused, unconditionally** | No "unsigned token accepted" path exists in this library |
| 5 | **Verify checks claims, not just the signature** | A valid signature over an expired token is not an identity: `exp`, `nbf`, `iss`, `aud` are parameters, each optional, each checked when supplied |
| 6 | **`exp` is required unless explicitly waived** | A token that never expires is a credential that never stops working. `AllowNoExp` is a named opt-in, not a default |
| 7 | **base64url, unpadded** (RFC 7515 §2) | From `Wirthy.Crypto.Base64Url*`; standard base64 padding would be a wire error |
| 8 | **No decode-without-verify on the auth path** | A `DecodeUnverified` helper may exist for a test or a debugger, named so nobody reaches for it in a guard |
| 9 | **Constant-time signature compare** | `Wirthy.Crypto.ConstantTimeEqual` |
| 10 | **No JWE, no key management** | Sign only; the key is the caller's |

## Contracts

```pascal
unit Wirthy.Jwt;

type
  TJwtAlgo = (jaHS256, jaES256);

  { What Verify insists on. Each field optional: '' means "do not check". }
  TJwtCheck = record
    AllowedAlgos: set of TJwtAlgo;   { REQUIRED: never from the token }
    NowUnixSec: Int64;               { 0 = the caller supplies; a test pins it }
    ClockSkewSec: Integer;           { default 60 }
    RequireExp: Boolean;             { default True }
    Issuer: string;                  { '' = unchecked }
    Audience: string;                { '' = unchecked }
  end;

  TJwtKey = record
    Algo: TJwtAlgo;
    { HS256: the shared secret. ES256: the private key (sign) or public (verify). }
    Data: PByte;
    Len: PtrUInt;
  end;

  { Claims in, compact JWS out: header.payload.signature. }
  function JwtSign(const AClaims: TSerializable; const AKey: TJwtKey;
    out AToken: string; out AError: string): Boolean;

  { Verify signature THEN claims. On True AClaims is the verified claim map. }
  function JwtVerify(const AToken: string; const AKey: TJwtKey;
    const ACheck: TJwtCheck; out AClaims: TSerializable;
    out AError: string): Boolean;

  { For a test or a debugger ONLY - never on an auth path. }
  function JwtDecodeUnverified(const AToken: string;
    out AClaims: TSerializable): Boolean;
```

## Error handling

| Situation | Answer |
| --- | --- |
| Malformed token (not three segments) | `False`, `AError='malformed token'` |
| `alg` in the header not in `AllowedAlgos` | `False`, `AError='algorithm not allowed: <alg>'` |
| `alg: none` | `False`, `AError='unsigned token refused'` |
| Bad signature / wrong key | `False`, `AError='signature invalid'` |
| Expired (`exp` past + skew) | `False`, `AError='token expired'` |
| Not yet valid (`nbf`) | `False`, `AError='token not yet valid'` |
| Wrong `iss` / `aud` | `False`, with the field named |

Never an exception for untrusted input; the reason names the rule, never the key.

## Testing requirements

- [ ] `SignVerifyRoundTripsHS256` and `SignVerifyRoundTripsES256`.
- [ ] `AnUnsignedTokenIsRefused` — `alg: none` built by hand.
- [ ] `AnAlgorithmSwapIsRefused` — an HS256 token presented where ES256 is allowed.
- [ ] `ATamperedPayloadFails`, `ATruncatedSignatureFails`, `AWrongKeyFails`.
- [ ] `AnExpiredTokenIsRefused` and `ClockSkewIsAllowed` (a pinned `NowUnixSec`).
- [ ] `WrongIssuerFails`, `WrongAudienceFails`, `NotYetValidFails`.
- [ ] `RequireExpRefusesATokenWithoutExp` (and `AllowNoExp` accepts it).
- [ ] `Base64UrlIsUnpadded` — no `=` in the token.
- [ ] A published RFC 7515/7519 example vector verifies.

## Security considerations

- Decisions 3 and 4 are the whole of the algorithm-confusion answer: the token
  never picks its own verification.
- Decision 6: an exp-less token is an opt-in, not a default.
- Constant-time signature compare; the reason never echoes the key.
- A claim set is bounded (size, depth) — the JSON decode's own limits apply.

## Success criteria

- [ ] The two algorithms round-trip; every failure above is a test that can fail.
- [ ] `make check` green; `src/support` uses nothing outside the leaf.

## Future considerations

- RS256/PS256 when a consumer needs an asymmetric key it already publishes
  (a JWKS-serving OAuth server).
- JWKS fetching / key rotation — out of scope; the key is supplied.
