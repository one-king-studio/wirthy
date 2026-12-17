# Specification: TLS v1

**Related Feature:** `FEATURE.md`
**Related Implementation:** `src/net/Wirthy.NetTls.pas` (the shim), `src/server/Wirthy.ServerHttpReactor.pas` (the state machine)

## 1. Scope

The `ITlsSession` seam and its mbedTLS backend, plus the reactor integration that
drives the handshake without blocking. Not: certificate management UI, OCSP,
session resumption, or client-side TLS beyond what the seam requires.

**Linking is settled by experiment, not by the FEATURE's guess — see §2.**

## 2. Vendoring and Linking (VERIFIED, corrects the FEATURE)

| Item | Verified value |
| --- | --- |
| Source | `mbedtls-3.6.7.tar.bz2` from GitHub releases |
| Size | 5,473,689 bytes |
| SHA-256 | `a7e8bcbec0e6f761b4af24f25677626b35f762f68eef79c08677a363212d11f6` |
| Build | `make -j4 lib` → `libmbedtls.a`, `libmbedx509.a`, `libmbedcrypto.a` |

**The FEATURE's "`-Fl` + `-k`" does not work.** `-k-lmbedtls` produces
`undefined reference` even though `nm` finds the symbol in the archive: FPC passes
`-k` libraries *before* the object file, so the member is never pulled.

**What works is `{$linklib}` in the unit that imports mbedTLS:**

```pascal
uses ctypes;
{$linklib mbedtls}
{$linklib mbedx509}
{$linklib mbedcrypto}
```

Order is mbedtls → x509 → crypto, because each depends on the next.

`mbedtls_version_*` lives in **mbedcrypto**, not mbedtls — a trap worth naming.

Verified end to end: calling `mbedtls_version_get_number` returns `50726656`,
which decodes to **3.6.7.0**.

**A link check must CALL the function.** A program that only declares an external
links cleanly and contains zero mbedTLS symbols, because the linker drops it. That
false positive was observed here.

## 3. The Seam

```pascal
type
  TTlsStep = (tsWantRead, tsWantWrite, tsDone, tsFailed);
  TTlsRole = (trClient, trServer);

  TTlsCredentials = record
    Role: TTlsRole;
    CertPem: string;     { server: cert; client: optional }
    KeyPem: string;
    CaPem: string;       { client: bundle; server: optional client verification }
    AutoSelfSigned: Boolean;
    Host: string;
  end;

  ITlsSession = interface
    function Start(const ACredentials: TTlsCredentials): TTlsStep;
    function Step: TTlsStep;
    function Read(ABuf: Pointer; ALen: Integer; out AWritten: Integer): TTlsStep;
    function Write(ABuf: Pointer; ALen: Integer; out AWritten: Integer): TTlsStep;
    function LastError: string;
    procedure Close;
  end;
```

`Read`/`Write` return a step rather than a byte count because they can block:
`tsWantRead`/`tsWantWrite` mean "retry when the socket is ready", and the write
may be partial. A byte count alone cannot express that.

## 4. The Non-Blocking Contract (the bug the FEATURE warns about)

**The handshake is driven, never looped.** The reference shim does:

```c
while ((rc = mbedtls_ssl_handshake(...)) != 0) { if (rc != WANT_READ ...) }
```

On a non-blocking descriptor `WANT_READ` returns immediately, so that loop is a
100% CPU spin — the same class as the EMFILE spin already fixed in this reactor.

Instead:

```
Step:
  rc := mbedtls_ssl_handshake(ctx)
  rc = 0                    -> tsDone
  rc = WANT_READ            -> tsWantRead   (reactor re-arms with IORead)
  rc = WANT_WRITE           -> tsWantWrite  (reactor re-arms with IOWrite)
  anything else             -> tsFailed
```

`Step` is called **once per readiness event**, never in a loop.

## 5. Bio Callbacks

The one part worth keeping from the reference shim:

```c
send:  mbedtls_ssl_send   -> write(fd);  EAGAIN -> MBEDTLS_ERR_SSL_WANT_WRITE
recv:  mbedtls_ssl_recv   -> read(fd);   EAGAIN -> MBEDTLS_ERR_SSL_WANT_READ
```

**errno must be captured inside the callback.** The `accept4`/`sendfile64` lesson
from this project: a direct libc call leaves `fpgeterrno` blind, because libc's
errno is a different variable. The bio wrappers capture it themselves.

## 6. Reactor Integration

The connection record gains a TLS state:

```pascal
TTlsState = (tsPlain, tsHandshaking, tsReady, tsFailed);
```

| Point | Action |
| --- | --- |
| Accept, port configured for TLS | create session, `Start`, state `tsHandshaking` |
| `OnReadable` / `OnWritable` while `tsHandshaking` | one `Step`; on `tsDone` → `tsReady`; on want-* re-arm interest |
| `tsReady` | all reads/writes go through `session.Read`/`Write` |
| Any close path | `session.Close` before closing the fd |

`tsPlain` is the default and costs one branch: an unconfigured server must not
allocate a session, the same rule the container and observer follow.

## 7. Credentials

- **Server with a supplied cert/key**: load from PEM, `mbedtls_ssl_conf_own_cert`.
- **Server with `AutoSelfSigned`**: generate EC key + self-signed cert in-process
  via `mbedtls_pk_setup` / `mbedtls_x509write_crt_pem`, cache for the process
  lifetime. No OpenSSL at build or run time — verified available in the config.
- **Client with a CA bundle**: `mbedtls_ssl_conf_ca_chain`; verification **on by
  default**. A client that does not verify is the bug, not the default.

## 8. Error Handling

| Condition | Behaviour |
| --- | --- |
| `Start` fails (bad PEM, no key) | raise at boot; a TLS server with no credentials must not start |
| `Step` returns `tsFailed` | close the connection, count it, no response |
| `Read`/`Write` after failure | `tsFailed`, never a silent zero |
| Handshake exceeds a deadline | close; a stalled handshake holds an fd and 32 KiB |

A handshake deadline is required for the same reason the header timeout exists.

## 9. Memory

Per connection, accepted and documented in the FEATURE: ~32 KiB of mbedTLS record
buffers, so 10,000 TLS connections ≈ 320 MB against 27.6 MB plaintext. **TLS
figures are reported separately, never merged into the plaintext headline.**

## 10. Tests (normative)

| Test | Asserts |
| --- | --- |
| `LinksAndCallsMbedtls` | a real call returns the expected version — catches the drop-it false positive |
| `SelfSignedCertIsGenerated` | PEM parses, is loadable as own_cert |
| `HandshakeCompletesOverLoopback` | client and server sessions reach `tsDone` |
| `HandshakeYieldsRatherThanSpins` | `Step` returns want-* without consuming CPU; asserted by a step count, not wall clock |
| `ReadWriteRoundTrip` | bytes survive TLS in both directions |
| `PlaintextServerAllocatesNoSession` | `tsPlain` path creates nothing |

## 11. Rejected Designs

- **`-Fl` + `-k` linking** as the FEATURE proposed: does not link. Verified.
- **A blocking handshake** in a thread per connection: defeats the reactor and
  costs a thread stack per connection.
- **Kernel TLS (`kTLS`)**: not portable, and not available for FPC.
- **Skipping verification on the client**: turns TLS into obfuscation. On by
  default, explicitly disabled only in a test.
