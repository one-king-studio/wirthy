# Implementation Plan: TLS v1

**Related Specification:** `Tls_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

## Status: WORKING — superseded by the notes below

**This header was true when written and is now stale.** A TLS handshake does
complete, end to end, and it is tested. Corrected here rather than rewritten so
the original caution stays visible: at the time, nothing had driven it.

Verified against the release binary: HTTPS `/health` returns **200** and a
plaintext request to the same port is **refused** (curl status 000). 21 tests
across `tests/TestNetTls.pas` (shim: linking, credential parsing, a real
handshake over a socketpair, data round trip) and `tests/TestTlsReactor.pas`
(handshake deadline, stall, trickle, plaintext rejection, D3 encryption on the
wire, protocol upgrade).

**What is still genuinely open** — nothing measured, now that TLS at 10,000
connections has been tested (see "Measured at 10k" below). **Self-signed generation is now done**; see
the section below.

## Self-signed generation (in process, no openssl)

`src/net/Wirthy.NetTlsCert.pas`. `TlsEnabled` with an empty `CertPem` mints a 2048-bit
certificate at boot from `Listen`, once — a 2048-bit keygen costs ~450 ms, so per
connection would add half a second to every first request and lazy-on-first-accept
would stall the reactor thread. Before this the server raised per connection and
accepted-then-closed: a configuration that looked enabled and served nothing.

It is **ephemeral** (new key every start, so nothing can pin it across restarts)
and **unauthenticated by anybody** (it stops passive eavesdropping and nothing
else); both facts are printed to stderr rather than left for the operator to
discover. Supplying `--tls-cert`/`--tls-key` always wins.

Five things the vendored source taught, each after a wrong guess:

| Symptom | Cause |
| --- | --- |
| Invalid ASN.1 version | `MBEDTLS_X509_CRT_VERSION_3` is **2**, not 3 — it indexes the encoding (`x509_crt.h:137`) |
| SAN rejected `-8320` | the setter takes `mbedtls_x509_san_list*`, not a string; `IP:` entries want **raw address bytes**, not dotted text (`x509write.c:41`), so `inet_pton` fills them |
| Access violation inside the PEM write | `mbedtls_x509write_crt_pem` takes **five** parameters; the trailing `f_rng`/`p_rng` pair, if omitted from a cdecl declaration, is read from registers and **called as a function pointer** — the same trap `NetTls` records for `pk_parse_key` |
| Access violation with no recognisable frame | PSA crypto needs `psa_crypto_init()`; `MBEDTLS_PSA_CRYPTO_C` is on in this build and mbedTLS does not self-initialise |
| "PEM came back empty" on a full buffer | the PEM text starts at **`buf[0]`**, not at the end — the DER goes at the end (`x509write_crt.c:678`) and is then the *source* for the PEM write |
| handshake `unexpected message` (`-0x7700`) from curl AND our client | `TTlsRole = (trClient, trServer)`, so `Default(TTlsCredentials).Role` is **`trClient`**: a reactor given credentials at their zero value ran a CLIENT session on an accepted socket and answered a ClientHello with one of its own. `ServerSettings` sets `trServer`, so only direct construction broke. The reactor now forces `trServer` when TLS is on — it is a server by definition |

Struct sizes and field offsets are measured (`x509write_cert` 112, `pk_context`
16, `san_list` 88 with type/len/p/next at 0/16/24/80), never guessed — the same
rule the TLS shim follows.

## Measured at 10k connections (no longer projected)

Method: `build/bench/tlsload.py` — asyncio + OpenSSL, sharing no code with the
server, because an in-tree client measures our own bugs alongside our own server.
`ab` cannot speak TLS, which is why this had never been measured.

| requested | ramp | established | handshake wall | failures | peak RSS |
| --- | --- | --- | --- | --- | --- |
| 1,000 | none | 1,000 | 3.2 s | 0 | 388 MB |
| 2,000 | none | 2,000 | 6.4 s | 0 | 392 MB |
| 4,000 | none | 3,560 | 11.5 s | 440 | 395 MB |
| 10,000 | none | 3,054 | 12.0 s | 6,946 | 421 MB |
| 10,000 | 40 s | **10,000** | 40.7 s | **0** | 458 MB |

**10,000 concurrent TLS connections on one thread, 0 failures, 45.3 KB/conn** over
a 4,920 KB idle baseline — inside the 44–51 KB estimate.

**The ceiling is handshake CPU, not capacity.** RSA-2048 signing serialised on one
thread yields ~310 handshakes/s (3.2 ms each). An unthrottled burst therefore cannot
complete inside the 10 s `HandshakeTimeoutMs` and the reaper closes the backlog —
which is the reaper working correctly, not a fault: it cannot distinguish "slow"
from "many". No `TLS STEP FAILED` was logged and the server stayed responsive, so
this is neither a crash nor an mbedTLS rejection.

So the claim needs its wording kept honest: holding 10k TLS connections per thread
is real, but a one-thread TLS server ADMITS ~310 new connections/s. Levers, in
order of payoff: ECDSA certificates (P-256 signing is far cheaper than RSA-2048),
session resumption, then more threads.

**Reachable from the binary.** `--tls-self-signed` (or `tls.self-signed` in the
config store) turns TLS on with a generated pair. `TReactorSettings` gained
`TlsGenerate` and `EnsureCertificate`; the app calls it **in the parent, before
the fork**, because a 2048-bit generation is ~450 ms and yields different material
every run — generating per worker would give each one a DIFFERENT certificate for
the same service, so a client that pinned one would fail intermittently. Verified:
`--workers 2` returns identical SHA1 fingerprints across requests.

`--tls-cert`/`--tls-key` still win when supplied; generation only fills a gap.
Note this correction: an earlier note in this session claimed the app never wired
TLS at all. **That was wrong** — TLS lives in `ServerSettings.ApplyTo`, which both
the single-process and cluster paths call. The real gap was narrower: no way to
enable TLS *without* supplying a certificate.

**Verified by hand with real curl** against a reactor started with TLS on and no
certificate:

```
$ curl -sk https://127.0.0.1:$PORT/health        -> 200, "generated"
$ curl -skv ...                                  -> TLSv1.3, subject CN=localhost, issuer CN=localhost
$ openssl x509 -text | grep -A2 "Alternative"    -> IP Address:127.0.0.1, IP Address:::1, DNS:localhost
$ curl -s http://127.0.0.1:$PORT/health          -> 000  (TLS-only, as intended)
```

The first end-to-end attempt failed with `-0x7700` from both curl and our own
client — which is what exposed the role bug above. The socketpair test had passed
all along, because it constructed the credentials explicitly and never exercised
the reactor's default path. **Listening is not serving.**

**The tests that matter** (`TestNetTlsCert`, 11): a real server+client handshake
over a socketpair using the generated pair, a *verifying* client pinning it as its
own CA, `openssl x509 -text` confirming X.509 v3 and the SANs, a 512-bit request
raised to 2048, and a reactor booting with TLS on and no certificate. A generator
that returns two non-empty strings would pass the obvious test and still produce
material that parses nowhere.

**CLIENT TLS IS NOW WIRED** (this item is closed). `src/net/Wirthy.NetTlsClient.pas` is
the client half the shim deliberately did not have: trust-store discovery, client
credentials with verification on, and a deadline-bounded blocking handshake drive
for a worker thread with no reactor. `THttpClient` and `THttpExchange` both use
it; the exchange grew `hsTlsHandshake` between connect and send.

Two process-global bugs in `NetTls.pas` were found by the new suite and fixed at
the root — both were latent and unreachable by the previous tests:

1. `EnsureRng` / `EnsureServerCreds` mutated **global** mbedTLS contexts behind a
   plain boolean, with no lock. Two threads reaching TLS at once re-initialised
   the same memory concurrently; the symptom was `malloc(): unaligned tcache chunk
   detected` and an abort. Now a double-checked `GInitLock`.
2. The server credential cache was keyed on a boolean, so the **first** parsed
   certificate won for the whole process and a second TLS server silently served
   the wrong certificate. Now keyed on the PEM content, freeing the old chain
   first.

**Verified by hand against the real web** (too slow and non-hermetic for the
suite, but the only way to exercise the REAL trust store rather than a fixture):

| URL | Result |
| --- | --- |
| `https://example.com/` | **200**, 577 bytes — default settings, system CA bundle searched |
| `https://self-signed.badssl.com/` | refused (`-9984`) |
| `https://expired.badssl.com/` | refused (`-9984`) |
| `https://wrong.host.badssl.com/` | refused (`-9984`) |

The last three are the point: a client that accepted everything would also return
200 on the first row. Verification is on by default and it demonstrably bites.

## Trust policy: three modes, one record

`TTlsClientPolicy` (`src/net/Wirthy.NetTlsClient.pas`) is shared by both HTTP clients and
is deliberately free of HTTP, because the next consumer is a database or broker
client rather than a web request.

| Mode | Proves | Constructor |
| --- | --- | --- |
| chain + name | The peer is who the trust store says, and the certificate names the host dialled | `DefaultTlsClientPolicy` |
| chain only | The certificate chains to something trusted; the NAME is not asserted | `ChainOnlyTlsClientPolicy(caPem)` |
| neither | Nothing. Obfuscation, for a fixture only | `InsecureTlsClientPolicy` |

**A self-signed peer belongs in the first two, not the third.** Pin it (`CaPem` or
`CaPath`) and keep the chain check; that is what makes it authentication rather
than encryption theatre. `ChainOnlyTlsClientPolicy` covers the remaining real gap
— an internal certificate issued without a SAN for the address you dial.

`VerifyHost` without `VerifyChain` is **refused**, before a socket is opened:
matching a name against a certificate nobody established was trustworthy asserts
nothing, and accepting it would let a caller believe they were still verifying.

**What mbedTLS forced** (read from the vendored source, not guessed):
`get_hostname_for_verification` (`ssl_tls.c:9897`) returns
`MBEDTLS_ERR_SSL_CERTIFICATE_VERIFICATION_WITHOUT_HOSTNAME` when `set_hostname`
was never called under `VERIFY_REQUIRED`. Chain-only verification is therefore
`set_hostname(ssl, NULL)`, which sets the `ssl_hostname_skip_cn_verification`
marker (`:2792`) — **not** an omitted call. The consequence is that `NULL` sends
no SNI either: right for one internal certificate on a private address, wrong for
name-based virtual hosting. Keeping both needs `mbedtls_ssl_conf_verify` with a
mask filtering only `MBEDTLS_X509_BADCERT_CN_MISMATCH`; not built, since no caller
has needed it.

## Delivered

- [x] `scripts/fetch-mbedtls.sh` — pins 3.6.7 by SHA-256, refuses a mismatch,
      builds three static archives into `deps/` (gitignored)
- [x] `docs/features/Tls/Tls_v1.SPEC.md` — with the VERIFIED linking method
- [x] `src/net/Wirthy.NetTls.pas` — `ITlsSession` (`Start`/`Step`/`Read`/`Write`/`Close`),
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
- [x] **TLS-aware read and write.** `ConnRecv`/`ConnSend` are now the only places
      a connection's bytes move; all six raw call sites rewired. `tsPlain` takes
      the direct path (one comparison), `tsReady` goes through the session, and a
      mid-handshake call refuses rather than reading raw bytes. A would-block from
      the session is reported as `-1` with `EAGAIN`, so every existing caller
      branch — the flush loop, the stream pull, the 431 path — works unchanged.
- [x] **`sendfile` under TLS.** `sendfile(2)` moves bytes kernel-to-kernel, so
      they can never be encrypted; using it on a TLS connection would put the
      file's PLAINTEXT on the wire after a valid handshake. It now falls back to
      read + `ConnSend` through a 16 KiB bounce buffer when `TlsState <> tlsPlain`.
      Zero-copy and end-to-end encryption are mutually exclusive — that copy is
      the price. **SUPERSEDED by `Http_As_Protocol`:** there is no `sendfile` path
      and no `FTlsFileBuf` any more — a file is a bounded-buffer producer
      (`HttpFileBody.TFileBody`) that works identically under TLS and plaintext,
      and the TLS branch of the file path is gone with `ConnSend`'s TLS code.
- [x] **Client mode refuses instead of failing oddly.** `CaPem` is accepted but
      never passed to `conf_ca_chain`, so `VERIFY_REQUIRED` would validate the
      server against an EMPTY chain and every connection would fail — looking like
      a bad certificate rather than a missing feature. `trClient` now raises
      "client mode is not implemented" up front. Server-side TLS only.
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
