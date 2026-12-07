# TLS

## Overview

Optional TLS for both directions, built on vendored mbedTLS 3.6.7 LTS. Off by
default; enabled by configuration. Identical in shape to the rest of the
framework: no host OpenSSL, no runtime dependency, one binary.

## Decisions (settled)

| Decision | Value |
| --- | --- |
| Library | mbedTLS 3.6.7 LTS, pinned by SHA-256, fetched not committed |
| Linkage | static archives (`-Fl` + `-k`), the reference project's proven pattern |
| Default state | **OFF**. Enabled by configuration |
| Credentials | **either** a supplied CA cert **or** a generated self-signed cert |
| Memory cost | **accepted** (~32 KiB/connection, see below) |
| Handshake | a **reactor-driven state machine**, not a blocking call |

## Self-signed generation needs no OpenSSL

Verified in the vendored config: `MBEDTLS_X509_CREATE_C`,
`MBEDTLS_X509_CRT_WRITE_C` and `MBEDTLS_PEM_WRITE_C` are all compiled in, and
`mbedtls_x509write_crt_pem` / `mbedtls_pk_setup` are available.

So the self-signed path is entirely in-process: generate a key with
`mbedtls_pk`, build a certificate with `x509write`, serialise to PEM, load it as
`own_cert`. No external tool, no runtime dependency.

(The reference project's fetch script requires `openssl` only to verify the
downloaded tarball's checksum. That is a build-time tool; `sha256sum` serves.)

## The memory cost, stated plainly

mbedTLS defaults to **fixed** record buffers per connection:

```
MBEDTLS_SSL_IN_CONTENT_LEN   16384
MBEDTLS_SSL_OUT_CONTENT_LEN  16384
MBEDTLS_SSL_VARIABLE_BUFFER_LENGTH   (disabled in the default config)
```

~32 KiB per connection, so **10,000 TLS connections ≈ 320 MB**, against 23.5 MB
measured for plaintext at the same concurrency.

This is accepted. It is not unique to us: nginx with TLS also spends ~16 KiB per
connection on buffers. Two optional mitigations remain available and are *not*
required for correctness:

- enable `MBEDTLS_SSL_VARIABLE_BUFFER_LENGTH` so idle keep-alives cost little
- lower `MBEDTLS_SSL_IN_CONTENT_LEN` to 4096 — legal, since TLS fragments records

**Consequence for reporting:** the "10,000 connections / 240 B per connection"
headline is a **plaintext** number. TLS figures must be measured and reported
separately, never merged into it.

## What must NOT be copied from the reference project

Its shim is a *client-side blocking* wrapper:

- `MBEDTLS_SSL_IS_CLIENT` only; `mbedtls_ssl_conf_own_cert` appears **zero** times
- the handshake is a spin:

```c
while ((rc = mbedtls_ssl_handshake(&h->ssl)) != 0) {
  if (rc != MBEDTLS_ERR_SSL_WANT_READ && rc != MBEDTLS_ERR_SSL_WANT_WRITE) { ... }
}
```

No `select`, no `poll`, no yield. On *blocking* sockets that is fine. On our
**non-blocking** descriptors `WANT_READ` returns immediately and the loop becomes
a 100% CPU spin — the same bug class as the `EMFILE` spin already fixed here.

**What is worth keeping** from that shim:

- the bio callbacks mapping `EAGAIN`/`EWOULDBLOCK` to `WANT_READ`/`WANT_WRITE`
- the `WOULD_BLOCK` return convention for read/write
- the pinning, fetching and CA-embedding scaffolding verbatim

## The seam

```pascal
type
  TTlsStep = (tsWantRead, tsWantWrite, tsDone, tsFailed);

  TTlsRole = (trClient, trServer);

  { Credentials are either supplied or generated. }
  TTlsCredentials = record
    Role: TTlsRole;
    { Server: certificate + key. Client: optional client certificate. }
    CertPem: string;
    KeyPem: string;
    { Client: CA bundle. Server: optional client-cert verification. }
    CaPem: string;
    { When CertPem is empty on a server, generate a self-signed pair for Host
      and cache it for the process lifetime. }
    AutoSelfSigned: Boolean;
    Host: string;
  end;

  ITlsSession = interface
    { Begin the handshake. Poll Step until it stops returning want-*. }
    function Start(const ACredentials: TTlsCredentials): TTlsStep;
    { Advance the handshake. Called from the reactor when readiness arrives. }
    function Step: TTlsStep;
    function Read(ABuf: Pointer; ALen: Integer): Integer;
    function Write(ABuf: Pointer; ALen: Integer): Integer;
    procedure Close;
  end;
```

`Step` returning `tsWantRead`/`tsWantWrite` is the whole point: it lets the
reactor drive the handshake across readiness events without ever blocking, the
same way the offload pool parks a connection in `csWaiting`.

## Requirements

- [ ] TLS is off unless configured; a plaintext build behaves exactly as today.
- [ ] A server can be configured with a supplied cert+key, or none at all.
- [ ] With no cert supplied and `AutoSelfSigned` set, a self-signed pair is
      generated in-process and served.
- [ ] Client verification is **on by default**; there is no easy "disable" switch.
- [ ] The handshake never blocks the reactor: `Step` is the only entry point.
- [ ] A TLS connection idle past the normal timeout is reaped like any other.
- [ ] Memory is measured and reported separately from the plaintext figures.

## Out of scope for v1

- ALPN (needed only once HTTP/2 exists)
- Session resumption and tickets
- OCSP stapling
- Client certificates as an authorization mechanism (verification only)
- HTTP/3, QUIC

## Risks

- **The handshake state machine is the hard part**, not the library. Every
  `WANT_READ` that is mishandled becomes either a spin or a hang.
- **A silently disabled verifier** is the worst possible outcome for a TLS
  implementation. Verification defaults on and is not configurable off without
  an explicit, loud flag.
- **Buffer size interacts with the concurrency target**, as above.
