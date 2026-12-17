# Feature: WebSocket

**Status:** planned — `SPEC.md` written, no code.

## What it is

RFC 6455 WebSocket, as **a second protocol on the `IConnectionProtocol` seam** —
RFC 6455 framing, masking, ping/pong, and the `Upgrade` handshake, usable from
both a server and a client.

## Why it exists

Two reasons, and the second is the important one.

1. It is a feature applications want: real-time push without polling.
2. **It is the test of the architectural claim.** `Http_Protocol` migrated HTTP
   onto a protocol seam, but HTTP was still the only protocol on it. A seam
   with one implementation is a guess. WebSocket is the first genuinely
   different protocol — long-lived, bidirectional, framed, not request/response
   — and it exercises `paUpgrade`, `IsLongLived` and the ownership handover for
   real rather than through a fixture.

`src/net/Wirthy.NetProtocol.pas` already states the intent:

> This is the upgrade, and it is why WebSocket needs no special case in the loop.

If that sentence is true, WebSocket should need **no change to
`ServerHttpReactor`**. If it turns out to need one, the seam was drawn wrong and
this feature's job is to say so early.

## What it is not

- Not HTTP/2, not SSE, not gRPC. Those are separate protocols on the same seam.
- Not a message broker. No rooms, channels, presence or pub/sub. Those are
  application concerns layered on top of a connection.
- No `permessage-deflate` (RFC 7692) in v1. Compression is a later extension and
  the negotiation is a trap for a first version.
- No browser client. The client half is for a Pascal process talking to a
  WebSocket server.

## Depends on

- `Net_Core` / `Http_Protocol` — the seam and its `paUpgrade` handover (done).
- `Http_Message` — the `Upgrade` request is parsed by the existing HTTP parser
  (done).
- `Support_Slice` — zero-copy byte views (done).
- For `wss://`: `Tls` (done) — and note the ordering constraint in the SPEC:
  TLS must be established *before* the HTTP upgrade, because the upgrade
  response travels inside the TLS session.

## Related

- `docs/features/Http_Protocol/Http_Protocol_v1.DONE.md` — the seam this proves.
- RFC 6455 — the framing and handshake.
