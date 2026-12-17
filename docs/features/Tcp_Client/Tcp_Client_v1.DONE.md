# Implementation Plan: TCP Client v1

**Related Specification:** `Tcp_Client_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

One unit, `src/net/Wirthy.NetTcpConnect.pas`, with a state machine that the caller
drives. Tasks are ordered so every step is testable without a network.

## Phase 1 — Foundation

- [x] Create `src/net/Wirthy.NetTcpConnect.pas` with `TConnectResult`,
      `TResolveResult`, `TTcpConnect`
- [x] Add `TestTcpConnect` to `tests/WirthyTests.pas`
- [x] `ResolveHost` via `netdb.ResolveName` + `StrToHostAddr` — the blocking primitive, exported so the
      offload pool above can call it (src/net may not use src/server)

## Phase 2 — The connect state machine (TDD)

- [x] Red/Green `ConnectToAListeningSocketSucceeds` — real listener, ephemeral port
- [x] Red/Green `ConnectToAClosedPortIsRefused` — and is NOT a timeout
- [x] Red/Green `AZeroPortIsRefused`
- [x] Red/Green `AnEmptyHostIsRefused`
- [x] Red/Green `TakeSocketTransfersOwnershipOnce`
- [x] Red/Green `CloseIsIdempotent`
- [x] Red/Green `AdvanceBeforeStartRaises`
- [x] Red/Green `ResolveLocalhostSucceeds`
- [x] Red/Green `ResolveANonexistentNameReportsNotFound`
- [x] Red/Green `ATimeoutIsReportedAsTimedOut` — unroutable address, short
      deadline, bounded so the test cannot hang the suite

## Phase 3 — Validation

- [x] `make test SUITE=TTcpConnectTest`
- [x] `make check` green
- [x] Update `FEATURES.md`; rename this file to `.DONE.md`

## Phase 4 — The request/response exchange

- [x] `THttpClient.Get` — connect, serialise, send, read, parse, close
- [x] Red/Green `GetsHealthFromOurOwnServer` — end-to-end against a real reactor
- [x] Red/Green `AGetCarriesTheHostHeader` — RFC 9112 requires it
- [x] Red/Green `AFourOhFourIsAnAnswerNotAnError` — the status is data
- [x] Red/Green `AnInvalidUrlIsRefusedBeforeConnecting`
- [x] Red/Green `AnUnreachablePortReportsAFailure` (named `…AFailure`, not
      `…Refused`: the client reports a transport failure, and the specific
      `ccRefused` distinction lives in the connect primitive's own suite)
- [x] Red/Green `ABodyLargerThanTheReadBufferIsFullyReceived`
- [x] Red/Green `CloseIsIdempotent` — added; a caller's finally may run twice

## Phase 5 — Dual-stack (added after review)

Added because `HttpUrl` already parsed IPv6 while the transport was IPv4-only,
so `http://[::1]:8080/p` produced a valid host and then failed at the resolver
with a message that read like a *name* problem.

- [x] `TResolvedAddr` — family-tagged, raw storage, POD
- [x] `ResolveAddr` via `getaddrinfo` (netdb's `ResolveAddress6` is broken here:
      verified -1 for `localhost`, which has an AAAA record)
- [x] `BeginConnect(TResolvedAddr)` overload — socket family from the address
- [x] IPv6 formatting via `getnameinfo`; FPC has no IPv6-to-string at all
- [x] Red/Green `ResolveAddrReturnsAFamily`
- [x] Red/Green `ResolveAddrHandlesAnIpv6Literal`
- [x] Red/Green `ConnectToAnIpv6ListenerSucceeds` — a real `::1` listener

## Results

**Two units, both green, `make check` passing.**

- `src/net/Wirthy.NetTcpConnect.pas` — non-blocking connect, dual-stack resolve
- `src/http/Wirthy.HttpClient.pas` — synchronous GET: connect, serialise, send, read,
  parse, close

| Claim | Evidence |
| --- | --- |
| Non-blocking connect completes | `ConnectToAListeningSocketSucceeds` (real listener) |
| Refusal ≠ timeout | `ConnectToAClosedPortIsRefused` |
| The client talks to our own server | `GetsHealthFromOurOwnServer` (real reactor) |
| A status is data, not an error | `AFourOhFourIsAnAnswerNotAnError` |
| Bodies over the read buffer arrive whole | `ABodyLargerThanTheReadBufferIsFullyReceived` (300 KiB) |
| IPv6 works end to end | `ConnectToAnIpv6ListenerSucceeds` (real `::1` listener) |

### Bugs found by running it

1. **`ResolveName` returns 1/-1, not 0** — and rejects a dotted-quad literal.
   Both verified against the binding after the tests disagreed with my comment.
2. **Byte order**: `StrToHostAddr` returns HOST order; `sin_addr` wants NETWORK
   order. Assigning raw sent `0x7F000001`, which the kernel reads as
   `1.0.0.127` — every literal connect *timed out* rather than failing. The
   named path hid it, so `localhost` worked while `127.0.0.1` hung.
3. **Reading a non-blocking socket without waiting** — bare `recv` returned
   EAGAIN, so every request failed with "errno 11" against a server that was
   answering perfectly.
4. **`ResolveAddress6` is broken** on this FPC build — returns -1 for a name
   that has an AAAA record; `getaddrinfo` is used instead.

## Phase 6 — Async exchange and an example (added)

- [x] `src/http/Wirthy.HttpExchange.pas` — `THttpExchange`, the request as STEPS
- [x] Red/Green `StepDoesNotBlockUntilDone` — the property that distinguishes it
- [x] Red/Green `ADrivenExchangeCompletes`
- [x] Red/Green `AnInvalidUrlFailsImmediately`
- [x] Red/Green `TheSocketAndInterestAreExposed`
- [x] Red/Green `CloseIsIdempotent` / `ATerminalStateStaysTerminal`
- [x] `examples/http_client.pas` — both APIs in one file, verified by hand

### Bugs found in the async exchange

1. **`StepConnecting` never called `Advance`** — it only checked the deadline.
   The exchange span in `hsConnecting` for the whole five-second test budget and
   never reached `hsSending`. `CheckTimeout` reports a deadline; it does not
   complete a connect.
2. **Every request carried a NUL inside `User-Agent`.** I hand-counted a slice
   length as 21 for a 20-character literal, so the slice swallowed the
   terminator and our own server correctly answered 400. Lengths are now derived
   from `Length()` at every call site.

### Deliberately NOT done

Chunked response decode, redirects, connection reuse, TLS, happy-eyeballs,
and the async (reactor-driven) client. Each is stated in the unit headers. A
client that silently mishandles chunked framing is worse than one that refuses
it.

## Deviations

- **The exchange is SYNCHRONOUS.** It blocks the calling thread, which is unsafe
  on the reactor. Documented in the unit header as a calling convention; the
  non-blocking connect primitive exists so an async client is a follow-on rather
  than a rewrite.
- **DNS offload is not wired.** `ResolveHost`/`ResolveAddr` are exported as the
  blocking primitives precisely so the layer above can put them on the pool;
  `src/net` may not use `src/server`'s `TWorkPool`.
- **No connection pool.** The SPEC listed it as out of scope; connect comes
  first.
- **The SERVER is still IPv4-only.** The client is dual-stack, so our own client
  cannot reach our own server over IPv6. Verified: 200 on `127.0.0.1`, refused
  on `::1`. Tracked as the next change.

- **`netdb.ResolveName` returns 1 on success, -1 on failure — NOT 0**, and it
  rejects a dotted-quad literal. Both were verified against the binding after the
  tests caught the wrong assumptions; literals now go through `StrToHostAddr`
  first. Recorded because the doc comment I wrote originally claimed the
  opposite and would have shipped it.

## Notes & Considerations

- **The one-way rule bites here.** `src/net` is index 2 and may not use
  `src/server`'s `TWorkPool`, so DNS offload cannot live in this unit. `ResolveHost`
  is exported as the blocking primitive; the layer above supplies the pool. If
  that turns out to be the wrong split, it will be visible as a caller doing
  awkward plumbing — worth noting rather than working around.
- **`SO_ERROR` is the only correct completion check.** `connect` returning 0 on a
  non-blocking socket proves nothing; returning -1 with `EINPROGRESS` means
  "maybe". A test that only asserts "connect returned 0" would pass on code that
  never actually connected.
