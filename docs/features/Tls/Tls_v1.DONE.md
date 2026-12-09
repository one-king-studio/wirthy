# Implementation Plan: TLS v1

**Related Specification:** `Tls_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

## Status: PARTIAL — plumbing complete, handshake UNVERIFIED

Read this before trusting anything else in the file: **no test proves a TLS
handshake completes.** The seam, the linking and the reactor state machine exist
and compile; nothing has driven them end to end.

## Delivered

- [x] `scripts/fetch-mbedtls.sh` — pins 3.6.7 by SHA-256, refuses a mismatch,
      builds three static archives into `deps/` (gitignored)
- [x] `docs/features/Tls/Tls_v1.SPEC.md` — with the VERIFIED linking method
- [x] `src/net/NetTls.pas` — `ITlsSession` (`Start`/`Step`/`Read`/`Write`/`Close`),
      step-driven handshake, bio callbacks mapping EAGAIN to WANT_*
- [x] Certificate and key parsing (`x509_crt_parse` + `pk_parse_key` +
      `conf_own_cert`), with lifetime ordered so the config outlives them
- [x] Client verification ON by default; server with no cert raises at `Start`
- [x] Reactor: `TlsState` on the connection record, session in a PARALLEL array
      (an interface field would make the record managed), `StartTls` on accept,
      `DriveTls` from both `OnReadable` and `OnWritable`, `CloseTls` in
      `ReleaseSlot`
- [x] Makefile: `-Fl` added only when `deps/` exists, so a checkout without
      `make tls-deps` still builds the plaintext server

## NOT done — and it is the substance of the feature

- [ ] **Self-signed certificate generation.** FEATURE says it is supported; it is
      not implemented. `Start` raises on a server with no cert rather than
      generating one. This is the largest remaining item.
- [ ] **The handshake deadline.** A stalled handshake holds an fd and ~32 KiB
      forever. `HeaderTimeoutMs` exists for HTTP; TLS needs its own.
- [ ] **TLS-aware read and write.** `OnReadable` still calls `fpRecv` directly
      and `OnWritable` still calls `fpSend`. Once `tlsReady` those must go through
      `session.Read`/`Write`. **Without this, a completed handshake still speaks
      plaintext on the wire** — the state machine is correct and the data path is
      not yet connected. This is the highest-priority gap.
- [ ] **Any test.** No handshake test, no round-trip test, no self-signed test.
      The "links and calls" check lives only in this session's scratch work.
- [ ] **Cluster propagation** of `TlsEnabled`/`TlsCredentials` — the same class of
      bug the router had: a per-reactor setting not carried across the fork.

## Verified (by hand, not by test)

- Fetch, checksum, build → three archives
- FPC links and CALLS mbedTLS: `MbedTlsVersionText` = "3.6.7",
  `MbedTlsVersionNumber` = 50726656
- Plaintext server: `/health` → 200 after all the TLS wiring

## Deviations from the SPEC

- **Linking is `{$linklib}`, not `-Fl` + `-k`.** The SPEC's original claim was
  wrong; `-k-lmbedtls` leaves undefined references because FPC passes `-k`
  libraries before the object file. Additionally `{$linklib c}` and
  `{$linklib gcc}` are required (`memcpy`, `__udivti3`). Recorded in
  `docs/guidelines/fpc-gotchas.md`.
- **Struct sizes are measured constants, not record definitions.** `sizeof()` on
  mbedTLS 3.6.7 x86-64: ssl_context 568, config 392, entropy 832, ctr_drbg 344,
  x509_crt 744, pk 16. Modelling a third-party struct is an invitation to touch
  a field and corrupt it.
- **The session lives in a parallel array, not in `TConnection`.** An interface
  field would make the record managed, which breaks the POD property the whole
  design rests on.
