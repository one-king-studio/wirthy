# Implementation Plan: TCP Client v1

**Related Specification:** `Tcp_Client_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

One unit, `src/net/NetTcpConnect.pas`, with a state machine that the caller
drives. Tasks are ordered so every step is testable without a network.

## Phase 1 — Foundation

- [x] Create `src/net/NetTcpConnect.pas` with `TConnectResult`,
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
- [ ] Update `FEATURES.md`; rename this file to `.DONE.md` (blocked on Phase 4)

## Phase 4 — The request/response exchange

- [ ] `THttpClient.Get` — connect, serialise, send, read, parse, close
- [ ] Red/Green `GetsHealthFromOurOwnServer` — end-to-end against a real reactor
- [ ] Red/Green `AGetCarriesTheHostHeader` — RFC 9112 requires it
- [ ] Red/Green `AFourOhFourIsAnAnswerNotAnError` — the status is data
- [ ] Red/Green `AnInvalidUrlIsRefusedBeforeConnecting`
- [ ] Red/Green `AnUnreachablePortReportsRefused`
- [ ] Red/Green `ABodyLargerThanTheReadBufferIsFullyReceived`

## Deviations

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
