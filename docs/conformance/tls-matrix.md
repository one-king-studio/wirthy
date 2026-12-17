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
| C4 | Credentials are parsed ONCE per process, shared by every connection | `TNetTlsTest.CredentialsAreParsedOnceNotPerConnection` — asserts a process-global parse counter is unchanged across 5 handshakes with identical material |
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
| V4 | Verification is ON by default; disabling it is explicit | `TNetTlsTest.VerificationIsOnByDefault` — asserts the default policy verifies AND that it reaches `VerifyPeer`, because a policy field nobody reads would pass a field-only check |

## The data path

| id | Requirement | test |
| --- | --- | --- |
| D1 | Application bytes survive the round trip in both directions | `TNetTlsTest.DataSurvivesTheRoundTrip` |
| D2 | A connection mid-handshake never answers HTTP in the clear: a plaintext request to a TLS port gets no HTTP bytes | `TTlsReactorTest.PlaintextOnATlsPortNeverGetsAnHttpResponse`, with `ATlsClientOnTheSameServerIsServed` as the positive control |
| D3 | A file served over TLS arrives **byte-identical** and its plaintext is **not readable on the socket** (the observable consequence of the body passing through the TLS session rather than bypassing it) | `TTlsReactorTest.AFileServedOverTlsArrivesIntactAndEncrypted`, `FileBodyIsNotReadableOnTheTlsSocket`; positive control `AFileServedInPlaintextIsVisibleOnTheWire` |
| D4 | A plaintext connection still flushes its response (the over-broad guard bug) | `THttpReactorTest.ServesTwoRequestsOnOneConnection` |
| D5 | A request pipelined straight after the handshake is served, rather than sitting in the session's buffer forever | `TTlsReactorTest.ARequestPipelinedAfterTheHandshakeIsServed` — **asserts the observable property only; it does NOT exercise the drain** (see below) |

## Known reactor-level gaps

**Closed this round: the cluster path.** `--workers N --tls-cert … --tls-key …`
used to start N PLAINTEXT servers: the wiring existed only in the single-process
path. Fixed by `src/server/Wirthy.ServerSettings.pas` — a `TReactorSettings` record with
one `ApplyTo`, consumed by both paths — and verified end to end (cluster on
`--workers 2`: HTTPS 200, plaintext refused) as well as by
`ClusterWorkerReceivesEverySetting`, which fails against the old shape. It was
only asserted end to end after the fact because the fix came first; that is
recorded rather than glossed.

**The socket-level suite now exists** (`tests/TestTlsReactor.pas`, 9 tests) and
all three data-path rows are written.

- **D3 was reworded and is genuinely verified.** The implementation claim
  ("`sendfile` is never used") became the observable consequence, and it is
  asserted at the right layer: `FileBodyIsNotReadableOnTheTlsSocket` reads the
  RAW socket rather than through the session (reading through the session
  necessarily shows plaintext, which would prove nothing). Mutation-verified:
  inverting the TLS file-fallback condition to use `sendfile` under TLS fails
  both D3 tests — the body arrives empty and the marker appears on the socket.
  The plaintext positive control proves the marker IS visible without TLS.
  **Since `Http_As_Protocol` there is no `sendfile` path at all** — a file is a
  bounded-buffer producer (`TFileBody`) for plaintext and TLS alike, so the
  premise is now "the body goes through the session", not "sendfile is avoided".
  The two tests assert exactly that and still pass.

- **D5 asserts the property but NOT the drain, and this is established by
  mutation, not assumed.** `ARequestPipelinedAfterTheHandshakeIsServed` passes
  with the `BytesAvailable` drain deleted entirely. The reason is structural: a
  real client's request arrives in a LATER TCP segment than its Finished flight,
  so the socket reports readable and ordinary dispatch handles it — the drain
  only matters when both land in ONE segment, which a client built on this shim
  cannot deterministically produce (it writes after `Step` reports `tsDone`, by
  which time the Finished has already been sent). The row is therefore recorded
  as property-tested, not drain-tested. Making it a real drain test needs a
  hand-crafted segment, and that is the honest remaining gap.

### What D2 does and does not prove

`PlaintextOnATlsPortNeverGetsAnHttpResponse` asserts the OBSERVABLE property: a
clear-text HTTP request to the TLS port yields no HTTP bytes. It does **not**
isolate the `ConnRecv` guard, and saying otherwise would be wrong — this was
established by mutation, not assumed:

Removing the `ConnRecv` guard alone → test still passes.
Removing it plus the `ConnSend` guard → still passes.
Removing those plus both `OnReadable`/`OnWritable` handshake gates → **still
passes**, and the mutated server was run directly to see why: it RESETS the
connection (`Connection reset by peer`, zero bytes) because mbedTLS rejects the
plaintext bytes during the handshake step.

So the load-bearing protection is the ORDERING — `DriveTls` runs before any read,
and the session fails on non-TLS input. The `ConnRecv`/`ConnSend` guards are
defence in depth: a second line that no end-to-end client can distinguish. That
is a legitimate design, but it means D2 cannot be mutation-verified as a guard
test. It is recorded this way so the row is not read as "the guard is tested"
when what is tested is the consequence.

The positive control is not decoration: without it, D2 would pass against a
server that serves nothing at all. It also caught a real flaw in the fixture —
the reactor had been created with a `nil` handler, which is harmless for the
deadline tests (the server is supposed to stay silent) and fatal here.

D2, D3 and D5 are asserted only by hand this session — each was a real bug found
by running the server. They belong in a socket-level suite that starts a TLS
reactor and drives it, which does not exist yet.

The absence is stated here rather than left implied, because "we tested TLS" and
"we tested the TLS shim" are different claims.
