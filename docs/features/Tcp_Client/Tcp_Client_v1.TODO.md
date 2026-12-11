# Implementation Plan: TCP Client v1

**Related Specification:** `Tcp_Client_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

One unit, `src/net/NetTcpConnect.pas`, with a state machine that the caller
drives. Tasks are ordered so every step is testable without a network.

## Phase 1 — Foundation

- [ ] Create `src/net/NetTcpConnect.pas` with `TConnectResult`,
      `TResolveResult`, `TTcpConnect`
- [ ] Add `TestTcpConnect` to `tests/WirthyTests.pas`
- [ ] `ResolveHost` via `getaddrinfo` — the blocking primitive, exported so the
      offload pool above can call it (src/net may not use src/server)

## Phase 2 — The connect state machine (TDD)

- [ ] Red/Green `ConnectToAListeningSocketSucceeds` — real listener, ephemeral port
- [ ] Red/Green `ConnectToAClosedPortIsRefused` — and is NOT a timeout
- [ ] Red/Green `AZeroPortIsRefused`
- [ ] Red/Green `AnEmptyHostIsRefused`
- [ ] Red/Green `TakeSocketTransfersOwnershipOnce`
- [ ] Red/Green `CloseIsIdempotent`
- [ ] Red/Green `AdvanceBeforeStartRaises`
- [ ] Red/Green `ResolveLocalhostSucceeds`
- [ ] Red/Green `ResolveANonexistentNameReportsNotFound`
- [ ] Red/Green `ATimeoutIsReportedAsTimedOut` — unroutable address, short
      deadline, bounded so the test cannot hang the suite

## Phase 3 — Validation

- [ ] `make test SUITE=TTcpConnectTest`
- [ ] `make check` green
- [ ] Update `FEATURES.md`; rename this file to `.DONE.md`

## Deviations

(record as they happen)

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
