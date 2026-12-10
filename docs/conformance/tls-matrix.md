# TLS integration matrix

**Not a TLS conformance matrix.** mbedTLS implements RFC 8446 and carries its own
suite; re-testing its crypto here would be re-testing someone else's code, badly.
What we can be wrong about is our *use* of it — and that is where the bugs were.

Every row is a requirement on **our** code. `Test` is a fpcunit method in
`tests/TestNetTls.pas` unless stated.

## Linking and availability

| id | Requirement | test |
| --- | --- | --- |
| L1 | The mbedTLS static archives link and the symbols RESOLVE — a declared-but-uncalled external links cleanly with zero symbols, so the test must CALL | `TNetTlsTest.LinksAndCallsMbedtls` |
| L2 | The version is the pinned 3.6.7 | `TNetTlsTest.LinksAndCallsMbedtls` |

## Credentials

| id | Requirement | test |
| --- | --- | --- |
| C1 | A PEM certificate and key parse | `TNetTlsTest.CertificatePemParses` |
| C2 | A non-PEM certificate is refused, not silently accepted | `TNetTlsTest.GarbagePemIsRejected` |
| C3 | A server with no certificate refuses to start rather than accepting connections that cannot work | `untested` (Start raises; not asserted) |
| C4 | Credentials are parsed ONCE per process, shared by every connection | `untested` (measured at -3.2 KB/conn, not asserted) |

## The handshake

| id | Requirement | test |
| --- | --- | --- |
| H1 | A server and client session complete a handshake over real sockets | `TNetTlsTest.HandshakeCompletesOverSocketpair` |
| H2 | The handshake YIELDS: the step count is bounded, proving it does not spin on a non-blocking fd | `TNetTlsTest.HandshakeYieldsRatherThanSpins` |
| H3 | `tsWantRead`/`tsWantWrite` re-arm interest instead of blocking | `TNetTlsTest.HandshakeYieldsRatherThanSpins` |

## Verification (RFC 8446 §4.4.2.4, §4.4.2.2 — as *used*, not as implemented)

| id | Requirement | test |
| --- | --- | --- |
| V1 | A verifying client with no CA chain refuses, rather than failing every connection with a misleading error | `TNetTlsTest.VerifyingClientWithoutCaRaises` |
| V2 | A verifying client checks the certificate belongs to the host it asked for (`set_hostname`). **Was missing: any validly-signed certificate passed.** | `TNetTlsTest.HandshakeCompletesOverSocketpair` |
| V3 | Modern verification matches subjectAltName, not the legacy CN | `TNetTlsTest.HandshakeCompletesOverSocketpair` |
| V4 | Verification is ON by default; disabling it is explicit | `untested` |

## The data path

| id | Requirement | test |
| --- | --- | --- |
| D1 | Application bytes survive the round trip in both directions | `TNetTlsTest.DataSurvivesTheRoundTrip` |
| D2 | A connection mid-handshake refuses raw reads rather than leaking plaintext | `untested` (reactor-level) |
| D3 | `sendfile` is never used on a TLS connection — kernel-to-kernel bytes cannot be encrypted | `untested` (reactor-level) |
| D4 | A plaintext connection still flushes its response (the over-broad guard bug) | `THttpReactorTest.ServesTwoRequestsOnOneConnection` |
| D5 | After the handshake, buffered application data is drained rather than waiting for an epoll event that will not fire | `untested` (reactor-level) |

## Known reactor-level gaps

D2, D3 and D5 are asserted only by hand this session — each was a real bug found
by running the server. They belong in a socket-level suite that starts a TLS
reactor and drives it, which does not exist yet.

The absence is stated here rather than left implied, because "we tested TLS" and
"we tested the TLS shim" are different claims.
