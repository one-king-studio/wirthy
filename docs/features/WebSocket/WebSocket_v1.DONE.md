# Implementation: WebSocket v1

**Related Specification:** `WebSocket_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

## Status: DONE

626 tests, 0 failures. Leak gate clean. `make check` green.

## Delivered

| File | What |
| --- | --- |
| `src/net/Wirthy.NetWebSocketFrame.pas` | RFC 6455 framing: header encode/decode, masking, every protocol rule a hostile peer can break. No I/O. |
| `src/net/Wirthy.NetWebSocketMessage.pas` | Fragment reassembly, limits, control-frame interleave. |
| `src/net/Wirthy.NetWebSocketAccept.pas` | base64 + `Sec-WebSocket-Accept`. At index 2 because the CLIENT verifies it too. |
| `src/net/Wirthy.NetWebSocket.pas` | `TWebSocketProtocol : IConnectionProtocol` — the seam. |
| `src/net/Wirthy.NetWebSocketClient.pas` | Blocking client: connect, upgrade, frames. |
| `src/http/Wirthy.HttpWebSocketUpgrade.pas` | The opening handshake: validate `Upgrade`, build the 101. |

**`ServerHttpReactor` is unchanged** — verified with `git diff`, not memory. That
was the architectural claim and the reason the feature was worth building.

## The RFC's own vector passes

`dGhlIHNhbXBsZSBub25jZQ==` → `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`, both as a unit test
and over a real socket through the reactor.

## Bugs found, and what found them

| Bug | How it surfaced |
| --- | --- |
| **Pre-existing, unrelated to WebSocket**: `THttpProtocol` parsed the request into `FHeaders` and gave the SAME array to `FResponse.Init`, so `SetHeader` corrupted request headers | The acceptance test. The identical check passed in a unit test because that test set no response header first. |
| `paRespond` after a 101 instead of `paUpgrade` | Acceptance test: the peer's first frames went to the HTTP parser. |
| `TakeOutput` returned a slice into **freed memory** (assigned `FOut := ''` after taking it) | **The leak gate**, as 7 failures with nonsensical values — a valid frame decoding as a protocol error. A release build silently survived. |
| `paRespond` decided by `Length(FOut) > 0`, true forever after a take | Same fix; the pending flag answers both questions. |
| `Receive` treated a poll **timeout** as "connection closed" | Client test: a quiet WebSocket is the normal state. |
| A **pong never arrives as a message** — control frames are answered inline | Client test blocked forever after a ping. |
| `FProto` (a class) released with `:= nil` | Leak gate: 4 unfreed blocks. |
| A test arena `Init`'d but never `Done` | Leak gate: 64 KiB. |
| One-way rule: `src/net` reaching up to `src/http` for the accept key | `TestArchitecture`, with the exact edge named. The rule pointed at the right boundary. |

Two of these were found only by the leak gate, and one of those was a
use-after-free that a normal build survived — the strongest argument yet for that
gate not being optional.

## RFC 6455 compliance

Four gaps closed by auditing the RFC against the code, none caught by the 68 tests
that existed before them — those check the protocol **works**, and compliance is
about what it **refuses**.

| RFC | Requirement | Now |
| --- | --- | --- |
| 8.1 | A TEXT message must be valid UTF-8; else close **1007** | `WsIsValidUtf8`, strict: overlong encodings, surrogate halves, > U+10FFFF and truncation all rejected |
| 5.5.1 | A close payload is empty, or code + reason — so 1 byte is a protocol error | Refused with 1002 |
| 7.4 | 1004/1005/1006 must never appear on the wire | `WsCloseCodeIsValid`; 3000–4999 accepted as private |
| 4.1 | Echo a subprotocol only if the client offered it | `WsChooseSubprotocol`, server preference |

UTF-8 is validated **after reassembly, not per frame** — a multi-byte character can
straddle a fragment boundary, so a per-frame check would reject a legal message.
That is `AMultiByteCharAcrossFragmentsIsAccepted`.

`TestNetWebSocketCompliance` — **17 tests** for the above.

### The outstanding validation, stated plainly

**Autobahn's `wstest` is the reference suite for RFC 6455 and it has NOT been run.**
This environment has no Docker, no `pip`, and `wstest` is Python 2. The 17 cases
above are reimplemented from the RFC text, which is weaker than measuring against
the authority: Autobahn has ~500 cases including a byte-exact framing fuzz I have
not replicated.

So the honest claim is **"the RFC requirements I identified are implemented and
tested"**, not "Autobahn-clean". Running the real suite remains the outstanding
item, and it needs a machine with Docker or Python 2.

## Deliberately not done

- **`permessage-deflate` (RFC 7692).** It breaks the plain-concatenation
  assumption in reassembly, so it is a design change, not a flag. The unit says
  where it would attach.
- **Subprotocol negotiation** beyond passing the header through.
- **A non-blocking client.** `TWebSocketClient` blocks; the framing is shared, so a
  reactor-driven client is a scheduling change rather than a protocol one.

## Known gap, stated rather than hidden

`THttpProtocol.TakeUpgrade` creates the `TWebSocketProtocol` with **no way for an
application to attach `OnMessage`**. The acceptance and client tests therefore use
ping/pong, which the protocol answers itself. A real server needs that wiring —
the likely shape is a factory on `THttpProtocol` or a handler passed to its
constructor. Both tests document the workaround so it cannot be mistaken for the
finished API.

A second, smaller one: bytes that arrive in the SAME read as the upgrade request
are dropped when the old protocol is freed, because the seam has no "hand your
unread bytes over" method. Real clients wait for the 101, so it is not hit in
practice. The fix belongs on `IConnectionProtocol`.

## Per-frame cost

`scripts/ws_frame_cost.pas`, release build:
decode is header-only and flat at **10–45 ns**; encode is memcpy-bound and rises
with payload size. Both are far below the syscall cost of writing the frame.
