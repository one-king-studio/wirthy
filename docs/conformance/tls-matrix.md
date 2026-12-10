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
| C3 | A server given HALF a TLS configuration refuses to start rather than serving something it cannot encrypt | `TSettingsTest.HalfATlsConfigurationIsRefused` (config) + `ClusterWorkerRefusesHalfATlsConfiguration` (worker); the app exits 2 with one line, verified by hand |
| C4 | Credentials are parsed ONCE per process, shared by every connection | `untested` (measured at -3.2 KB/conn, not asserted) |
| C5 | **A forked worker receives EVERY setting the single-process reactor does** — the wiring is one record applied by one procedure, so a setting cannot be dropped for the cluster path | `TSettingsTest.ClusterWorkerReceivesEverySetting` |

## The handshake

| id | Requirement | test |
| --- | --- | --- |
| H1 | A server and client session complete a handshake over real sockets | `TNetTlsTest.HandshakeCompletesOverSocketpair` |
| H2 | The handshake YIELDS: the step count is bounded, proving it does not spin on a non-blocking fd | `TNetTlsTest.HandshakeYieldsRatherThanSpins` |
| H3 | `tsWantRead`/`tsWantWrite` re-arm interest instead of blocking | `TNetTlsTest.HandshakeYieldsRatherThanSpins` |
| H4 | **A handshake that makes no progress is abandoned on a per-connection deadline** — not the idle timeout (which `DriveTls` refreshes on every want-read) and not `HeaderTimeoutMs` (whose clock starts after the handshake) | `TTlsReactorTest.AbandonsAHandshakeThatMakesNoProgress` |
| H5 | The deadline is per CONNECTION, not per byte: a peer trickling an incomplete handshake is still dropped | `TTlsReactorTest.ATrickledHandshakeIsStillAbandoned` |
| H6 | The deadline is TLS-scoped: a silent PLAINTEXT connection is not reaped by it (a client may be thinking) | `TTlsReactorTest.APlaintextConnectionIsNotSubjectToTheHandshakeDeadline` |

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

**Closed this round: the cluster path.** `--workers N --tls-cert … --tls-key …`
used to start N PLAINTEXT servers: the wiring existed only in the single-process
path. Fixed by `src/server/ServerSettings.pas` — a `TReactorSettings` record with
one `ApplyTo`, consumed by both paths — and verified end to end (cluster on
`--workers 2`: HTTPS 200, plaintext refused) as well as by
`ClusterWorkerReceivesEverySetting`, which fails against the old shape. It was
only asserted end to end after the fact because the fix came first; that is
recorded rather than glossed.

**The socket-level suite now exists** for the handshake rows: `tests/TestTlsReactor.pas`
starts a real TLS reactor on an ephemeral port and drives it with dumb blocking
sockets. Rows D2, D3 and D5 still belong in it and are not yet written — the
suite's fixture is in place, which is the part that was missing.

Two of those three need rewording before they can be honest tests:

- **D3** ("`sendfile` is never used") is an implementation claim. From outside,
  the observable consequence is "the file's bytes arrive correct and encrypted,
  and a plaintext peer sees nothing usable". Asserting the consequence is a real
  test; grepping the source is not.
- **D5** (buffered application data drained after the handshake) needs the
  client's final handshake flight and its first application bytes in one segment,
  which a stock client will not produce. Either drive a client session by hand or
  label the row verified-by-hand-at-commit. It must not be quietly counted.

D2, D3 and D5 are asserted only by hand this session — each was a real bug found
by running the server. They belong in a socket-level suite that starts a TLS
reactor and drives it, which does not exist yet.

The absence is stated here rather than left implied, because "we tested TLS" and
"we tested the TLS shim" are different claims.
