# Specification: WebSocket v1

**Related Feature:** `FEATURE.md`

## Scope

RFC 6455 — the opening handshake, framing, control frames (close/ping/pong), and
masking. Usable as a server (accepted from an HTTP upgrade) and as a client
(connecting to a WebSocket URL).

Out of scope: `permessage-deflate` (RFC 7692), subprotocol negotiation beyond
passing the header through, extensions, and any rooms/channels layer.

## Dependency check (verified before designing)

| Need | Available | Evidence |
| --- | --- | --- |
| SHA-1 for the `Sec-WebSocket-Accept` handshake | **yes** | `MBEDTLS_SHA1_C` defined; `mbedtls_sha1`/`_update`/`_finish` in `libmbedcrypto.a` |
| Base64 for the accept key and the client key | **yes** | `fcl-base/base64` (RTL; no new dependency) |
| A protocol seam with an upgrade handover | **yes** | `IConnectionProtocol` + `paUpgrade` + `TakeUpgrade` |
| HTTP request parsing for the upgrade | **yes** | `HttpParser`; `Upgrade` and `Connection` arrive as ordinary headers |
| TLS for `wss://` | **yes** | `NetTls` |

No new vendored dependency is required. That is the difference between this
feature and TLS: everything needed is already in the tree.

## Where the code lives

`src/net/` — **not** `src/http/`.

RFC 6455 is a framing protocol over a byte stream. It has no dependency on
`TRequest`/`TResponse` once the handshake is done. Putting it in `src/http` would
mean `src/net` could not offer it to a non-HTTP caller, and it would put a
framing protocol below `src/http` in the dependency order — which the one-way
rule forbids (`src/net` is index 2).

The one HTTP-shaped part — parsing `Upgrade: websocket` and producing the 101
response — is the *handshake*, and it belongs with the code that already owns
HTTP. So:

| File | Responsibility |
| --- | --- |
| `src/net/Wirthy.NetWebSocketFrame.pas` | Pure framing: encode/decode, no I/O, no sockets. Fully testable with byte arrays. |
| `src/net/Wirthy.NetWebSocket.pas` | `TWebSocketProtocol : IConnectionProtocol` — drives frames over the seam. |
| `src/http/Wirthy.HttpWebSocketUpgrade.pas` | Validates the upgrade request, computes `Sec-WebSocket-Accept`, builds the 101. |

Splitting the framing out is not tidiness: it is what lets the security-sensitive
part (masking, length parsing, control-frame rules) be fuzzed with no reactor, no
socket and no TLS — the same argument that made `HttpParser` standalone.

## Design decisions

### D1 — Handshake runs inside `THttpProtocol`, then upgrades

`THttpProtocol.TakeUpgrade` currently returns nil. It gains one condition: when
the response was a **101** and the request carried a valid
`Upgrade: websocket`, it returns a `TWebSocketProtocol`.

This keeps the reactor untouched. The reactor already swaps the handler on
`paUpgrade` and preserves fd, buffers and arena — verified by
`AnUpgradedConnectionIsServedByTheReplacement`.

**If `ServerHttpReactor` needs any change to support this, the seam is wrong and
that is the finding.** The feature's first acceptance criterion is that it needs
none.

### D2 — Frames are decoded into the protocol's own buffer, not handed out as slices

`OnData` receives a `TSlice` valid only for the call. A WebSocket frame may be
larger than the reactor's read buffer and may span many reads, so the protocol
must **own** its accumulation buffer. It asks the buffer pool for a slab sized by
a size class, not `SetLength` per frame.

`ponytail:` v1 accumulates a whole frame before delivering it. Streaming a
partial message to the application (`OnMessageChunk`) is the upgrade path for
large payloads, and the ceiling is that a peer may force a buffer as large as
the max message size — hence the limit in D4.

### D3 — Masking: server MUST reject unmasked client frames

RFC 6455 §5.1: a client MUST mask, a server MUST close on an unmasked frame.
This is not optional politeness — an unmasked server-bound frame is a protocol
violation, and accepting it is the kind of leniency that lets a proxy be abused.

The reverse is also enforced: a client receiving a **masked** server frame must
fail the connection. Implementing only one direction would pass a naive test and
be wrong.

### D4 — Hard limits, refused not truncated

| Limit | Value | Why |
| --- | --- | --- |
| Max message size | 16 MiB (configurable) | A single frame can claim 2^63-1 bytes. Allocating on the claim is a one-packet OOM. |
| Max frame header | 14 bytes | Deterministic; anything else is a parser bug. |
| Control frame payload | **125 bytes** | RFC 6455 §5.5. Control frames may not be fragmented or extended-length. Enforced, because a sender that sends a 126-byte ping is either broken or probing. |
| Fragmented message parts | 1024 | Bounds the reassembly overhead of 1-byte continuations. |

A limit breach **closes the connection with the right code**, never truncates:
a truncated message is a silent data-integrity bug, and this framework has
already been bitten by preferring "reported as unframed rather than truncated".

### D5 — Control frames are handled inline and may interleave

RFC 6455 §5.4 permits a control frame between fragments of a data message. The
state machine therefore has to accept `ping`/`close` **mid-reassembly**. Pong is
queued immediately; close begins the closing handshake. Getting this wrong
manifests only under fragmentation, which is why `TestNetWebSocketFrame` drives
a data message fragmented around a ping.

### D6 — `IsLongLived` is true, and that changes the idle policy

A WebSocket connection is idle by design between messages. `IsLongLived = True`
tells the reactor not to apply the HTTP request/response idle timeout to it, or
every quiet socket would be reaped mid-conversation. **This is the first real use
of that method** — it existed for exactly this case.

The connection is not immortal, though: a configurable idle timeout still
applies, reset by traffic *or* by a successful pong.

### D7 — Ping/pong is the keepalive, and the library sends them

An idle WebSocket through a NAT dies silently. The protocol sends a ping after a
configurable idle interval and closes if no pong arrives within a second
interval. Without this, "the connection dropped after a while" is the support
ticket you get forever.

### D8 — Client side reuses the same framing, with roles swapped

`TWebSocketClient` performs the opening handshake over `THttpClient` (sending
`Upgrade`, checking for 101 and the accept key), then hands the socket to the
same framing code with `MaskOutgoing = True`. One framing implementation, two
roles — the same rule `THttpClient`/`THttpExchange` follow.

## Framing summary (RFC 6455 §5.2)

```
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-------+-+-------------+-------------------------------+
|F|R|R|R| opcode|M| Payload len |    Extended payload length    |
|I|S|S|S|  (4)  |A|     (7)     |             (16/64)           |
|N|V|V|V|       |S|             |                               |
| |1|2|3|       |K|             |                               |
```

Opcodes: `0x0` continuation, `0x1` text, `0x2` binary, `0x8` close, `0x9` ping,
`0xA` pong. Reserved bits (`RSV1-3`) must be **zero** in v1 — a non-zero RSV
means an extension that was not negotiated, and the connection must fail.

## Test plan

`TestNetWebSocketFrame` — pure, byte arrays, no sockets:

- encode/decode round-trip for each opcode
- payload lengths that cross the boundaries: 125, 126, 127, 65535, 65536
- fragmented data messages, including a control frame **between** fragments
- **unmasked client frame is rejected**; **masked server frame is rejected**
- RSV bits set → fail
- control frame with payload > 125 → fail
- a length claim far beyond max message size is refused *before* allocating
- truncated header, truncated payload, continuation with no start → all fail cleanly
- fuzz: random bytes never crash, only close

`TestNetWebSocket` — over a socketpair, no reactor:

- server and client complete the opening handshake
- text and binary message round trip
- ping gets a pong; close handshake completes from both directions

`TestHttpWebSocketUpgrade`:

- a valid upgrade produces 101 with the correct `Sec-WebSocket-Accept`
  (RFC 6455 §1.3 test vector: `dGhlIHNhbXBsZSBub25jZQ==` → `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`)
- a request without the key, or with a bad version, is refused with a 4xx, **not**
  upgraded

`TestHttpReactor` (the architectural claim):

- an HTTP server with a WebSocket route upgrades a real connection and exchanges
  a message — **with no change to `ServerHttpReactor`**

## Acceptance criteria

1. `make check` green.
2. The RFC 6455 §1.3 accept-key vector passes — it is the one piece of the
   handshake that is pure computation and therefore has one right answer.
3. Both masking directions are enforced, each with a test that fails if the check
   is removed.
4. A real browser or `curl`-equivalent client can connect and echo a message.
5. **`ServerHttpReactor` is unchanged.** If it is not, the reason is recorded and
   the seam is revisited before the feature is called done.

## Risks

| Risk | Mitigation |
| --- | --- |
| Seam turns out to need reactor changes | That is acceptance criterion 5 — find out early, cheaply, with the framing tests already passing |
| Frame-size allocation DoS | D4: refuse before allocating, never on the peer's claimed length |
| Masking direction implemented one way only | D3 + a test per direction |
| Fragmentation + control interleave missed | D5 + an explicit test for it |
| Idle reaping kills live sockets | D6 + a test that a long-idle upgraded connection survives |
