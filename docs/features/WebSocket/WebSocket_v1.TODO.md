# Implementation Plan: WebSocket v1

**Related Specification:** `WebSocket_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

TDD order. Framing first because it is pure, fuzzable and security-sensitive;
the handshake second; the seam integration last, and it is the acceptance test.

## Phase 1: Framing (`src/net/NetWebSocketFrame.pas`) — no I/O, no sockets

- [x] `TWsOpcode` (`woContinuation`, `woText`, `woBinary`, `woClose`, `woPing`,
      `woPong`) and `TWsFrameHeader` (fin, opcode, masked, payload len)
- [x] Test: encode/decode round trip for each opcode
- [x] `DecodeHeader`: parse the 2-byte base header plus 16-bit and 64-bit
      extended lengths
- [x] Test: lengths 125, 126, 127, 65535, 65536 cross the boundaries correctly
- [x] Test: a 64-bit length with the high bit set is rejected (RFC 6455 §5.2
      requires it to be 0)
- [x] `EncodeFrame(AOpcode, APayload, AMask, AFin)` producing masked and unmasked
      output
- [x] Test: masking round-trips through unmask
- [x] **Test: an unmasked CLIENT frame is rejected** (server side)
- [x] **Test: a masked SERVER frame is rejected** (client side)
- [x] Test: non-zero RSV bits are rejected — no extension was negotiated
- [x] Test: control frame with payload > 125 is rejected
- [x] Test: fragmented control frame (FIN=0 on ping/close/pong) is rejected
- [ ] Test: continuation frame with no started message is rejected
- [ ] Test: a new data frame while a fragmented message is open is rejected
- [x] Test: truncated header and truncated payload return "need more", never a
      partial frame
- [x] Test: a length claim beyond the max message size is refused BEFORE any
      allocation
- [x] Fuzz: random bytes never crash, only close

## Phase 2: Message assembly (`TWsMessage`) — reassembly over frames

- [x] Accumulate fragments; deliver a message only on FIN
- [x] Test: a control frame **between** fragments is handled and does not
      corrupt the message (SPEC D5, the interleave case)
- [x] Test: fragment cap (1024 parts) closes rather than growing unbounded
- [x] Test: text/binary distinction preserved across fragments; a continuation
      cannot change the opcode

## Phase 3: Protocol on the seam (`src/net/NetWebSocket.pas`)

- [x] `TWebSocketProtocol : IConnectionProtocol` — `OnData` decodes, `TakeOutput`
      returns queued frames, `IsLongLived = True`
- [x] Test: a text message in produces a message out over a socketpair
- [x] Test: ping in produces pong out
- [x] Test: close in begins the close handshake, echo the close frame once
- [x] Test: `IsLongLived` is true (SPEC D6 — the first real use of that method)
- [ ] Ping/pong keepalive: ping after idle, close if no pong in time (SPEC D7)
- [ ] Test: an idle-but-live connection is not reaped by the HTTP idle policy

## Phase 4: Handshake (`src/http/HttpWebSocketUpgrade.pas`)

- [x] `ValidateUpgrade(const AReq): (ok, reject reason)` — checks
      `Upgrade: websocket`, `Connection: Upgrade`, `Sec-WebSocket-Version: 13`,
      and a base64 16-byte `Sec-WebSocket-Key`
- [x] `AcceptKey(const AClientKey): string` — SHA-1 of key + GUID, base64
- [x] **Test: the RFC 6455 §1.3 vector** —
      `dGhlIHNhbXBsZSBub25jZQ==` → `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`
- [x] `BuildSwitchingProtocols` — the 101 with `Upgrade`, `Connection`, and
      `Sec-WebSocket-Accept`
- [x] Test: a missing key, wrong version, or missing `Upgrade` header is refused
      with a 4xx and is NOT upgraded

## Phase 5: Seam integration — the acceptance test

- [x] `THttpProtocol.TakeUpgrade` returns a `TWebSocketProtocol` when, and only
      when, the response was a 101 upgrade
- [x] Test: `HttpNeverUpgrades` still passes for an ordinary request
- [x] **Test: a real HTTP server with a WebSocket route upgrades a live
      connection and exchanges a message**
- [x] **`ServerHttpReactor` is UNCHANGED.** If it is not, record why and revisit
      the seam before calling this done — that is SPEC acceptance criterion 5.

## Phase 6: Client

- [ ] `TWebSocketClient` — opening handshake over `THttpClient`, then the same
      framing with `MaskOutgoing = True`
- [ ] Test: client connects to our own server, echoes a message, closes
- [ ] Test: the client rejects a 101 whose `Sec-WebSocket-Accept` is wrong

## Phase 7: Verification

- [ ] `make check` green
- [ ] Leak check — framing buffers and the message arena
- [ ] `FEATURES.md`: `specced` → `done`; rename this file `WebSocket_v1.DONE.md`
- [ ] Record the measured per-frame overhead (encode + decode + memcpy) so a
      later claim about frame cost is a number, not a guess
