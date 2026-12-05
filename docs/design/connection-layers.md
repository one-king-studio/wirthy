# Connection layers: transport, connection, protocol, application

**Status:** design note. Answers: *can the server be generalized down to a TCP
connection layer, so WebSockets — and anything else — are plugins?*
**Yes.** This document is the stack that makes it true, and the seam that keeps
HTTP from owning the socket.

## The mistake to avoid

The tempting shape is "an HTTP server that also does WebSockets": the accept loop
knows about `TRequest`, the connection buffer is an HTTP buffer, and the upgrade
path is a special case bolted into the request loop. That shape ossifies fast —
every new protocol (SSE, gRPC, raw TCP) becomes another branch in the same loop.

The correct shape is the opposite: **the reactor knows nothing about HTTP.**

## The stack

```
  application     routing · middleware · controllers · views
        │         (thinks in TRequest / TResponse)
  ──────────────────────────────────────────────────────────
  protocol        HTTP/1.1          WebSocket        (future: SSE, raw)
                  HttpProtocol      WsProtocol
        │         (thinks in bytes, and in one connection's lifetime)
  ──────────────────────────────────────────────────────────
  connection      read buffer · write buffer · lifecycle · timers
                  (thinks in fds and readiness)
  ──────────────────────────────────────────────────────────
  transport       epoll (Linux) · poll (macOS) · kqueue (later)
                  IIoMultiplexer
  ──────────────────────────────────────────────────────────
```

Each layer has exactly one job:

| Layer | Owns | Must not know about |
| --- | --- | --- |
| transport | readiness of fds | connections, bytes, protocols |
| connection | one fd's buffers and state | what the bytes mean |
| protocol | interpreting bytes | fds, readiness, threads |
| application | business logic | bytes, fds |

**This is the same one-way rule as the libraries**, applied vertically. A
protocol handler receives a buffer and returns an action; it never calls `recv`.

## The seam

The protocol layer is the interesting one, because it is where HTTP and
WebSocket genuinely differ — and where they are genuinely the same.

```pascal
type
  { What a protocol wants the reactor to do next. The reactor is a dumb
    executor of these; it makes no protocol decisions. }
  TProtocolAction = (
    { Need more bytes. Leave the connection open and wait. }
    paContinue,
    { Bytes are ready to write; keep the connection open afterwards. }
    paRespond,
    { Finished: flush output, then close. }
    paClose,
    { Output is ready AND this connection now speaks a different protocol.
      The reactor swaps the handler and keeps the fd. This is the upgrade. }
    paUpgrade);

  { One protocol implementation, one connection. Owned by the connection; freed
    when the connection closes or upgrades away. }
  IConnectionProtocol = interface
    { Consume newly available bytes. The handler may append output. }
    function OnData(const AIncoming: TSlice): TProtocolAction;
    { The reactor asks: is there pending output to flush to the socket? }
    function TakeOutput: TSlice;
    { The reactor calls this when the peer half-closed or the write completed. }
    procedure OnClosed;
    { The handler that takes over after paUpgrade, or nil. Ownership transfers
      to the connection. }
    function TakeUpgrade: IConnectionProtocol;
    { True when this protocol is request/response (HTTP) rather than
      long-lived (WebSocket), so the reactor can apply idle timeouts correctly. }
    function IsLongLived: Boolean;
  end;
```

Four things this buys, which the HTTP-only shape cannot:

1. **WebSocket upgrade is not a special case.** HTTP parses the upgrade request,
   writes the `101`, returns `paUpgrade` plus a `WsProtocol`. The reactor swaps
   the handler and keeps the same fd, buffer and arena.
2. **The reactor never grows a protocol branch.** SSE, gRPC and raw TCP are new
   `IConnectionProtocol` implementations, not new `if` statements.
3. **Each protocol is testable with no socket.** Feed bytes, assert the action
   and the output bytes. This is why `HttpParser` was specced as pure.
4. **Timeouts are per-protocol.** HTTP wants a short idle timeout; a WebSocket
   wants a long one, plus ping/pong keepalive. `IsLongLived` lets the reactor
   apply the right policy without knowing why.

## Why the HTTP parser stays pure

`HttpParser.ParseRequest(buf, limits, headerStore, ...)` takes a buffer and
returns a record. It does not know a socket exists. That was already the right
call, and this layer diagram is the reason:

- `HttpParser` and `HttpTypes` depend only on `src/support` (slices, arena).
- `HttpProtocol` — the thin adapter implementing `IConnectionProtocol` — depends
  on `src/http` **and** `src/net`.

So the valuable, security-sensitive part has no dependency on the server, and can
be fuzzed with a byte array. The adapter is ~200 lines of glue and is tested
separately.

## What each protocol needs

| | HTTP/1.1 | WebSocket |
| --- | --- | --- |
| Framing | request-line + headers + body | RFC 6455 frames (FIN/opcode/length/mask) |
| Client→server masking | n/a | **mandatory** — unmask every frame |
| Direction | request/response | fully bidirectional |
| Lifetime | short, per request | long, hours |
| Keepalive | TCP keepalive; `Connection` header | ping/pong control frames |
| Fragmentation | n/a (`Content-Length` or chunked) | frames may be fragmented; reassemble |
| Handshake | n/a | HTTP `Upgrade` + SHA-1 + Base64 accept key |

The masking requirement is worth naming: **the server must XOR-unmask every
client frame** (RFC 6455 §5.3). It is cheap per frame but it is in the hot path,
so it is a real cost that belongs in the benchmark — a WebSocket echo server is
not "free" compared to HTTP.

The handshake needs SHA-1 and Base64. FPC ships `SHA1String`/`SHA1Buffer` in the
`hash` package (`diaginc/sha1`) and `EncodeStringBase64`/`DecodeStringBase64` in
`fcl-base`'s `base64` — both verified present in the installed tree, so this is
RTL, not third-party. Both allocate strings, which is acceptable, because the
handshake happens **once per connection**, not per message. That distinction
(handshake-time vs hot-path) is the thing to preserve when implementing it.

## What this changes in the roadmap

`Io_Reactor` was already the TCP layer; this note fixes its *contract* so that
HTTP is a tenant rather than the landlord. Concretely:

1. **`Io_Reactor` is renamed in scope** to own the transport + connection layers
   and the `IConnectionProtocol` seam. It does not link `src/http`.
2. **`Http_Foundation` stays as specced** — the parser and types are pure and
   need no change. One addition: an `HttpProtocol` adapter implementing
   `IConnectionProtocol`, which is a small follow-on task in that feature.
3. **`WebSocket` becomes a planned feature**, not a rewrite: it needs the frame
   codec, the handshake, and a `WsProtocol` implementation. It requires no
   change to the reactor, which is the point.
4. **The library order gains a `src/net`** between `src/async` and the
   application-level libraries, holding the multiplexer, the connection and the
   protocol seam. `src/http` may use it; it may use nothing above it.

```
    src/async      vendored Async Core
    src/support    leaf helpers (slices, arena, version)
    src/net        IIoMultiplexer · TConnection · IConnectionProtocol
    src/container  DI                       ← may use net
    src/config
    src/events
    src/log
    ...
    src/view
    src/http       HttpTypes/HttpParser (pure) · HttpProtocol (uses net)
    src/websocket  WsProtocol (uses net, http for the handshake)
    src/server     the kernel: boots, accepts, runs the reactor
```

`src/net` sits just above `src/support` because a connection needs an arena and
a slice, and nothing else. Programs above it may use it; it may use nothing above
it.

**Open question, deliberately not decided yet:** where `src/net` belongs in the
one-way order relative to `src/container`. A connection needs a way to obtain a
protocol handler, but whether that is a hand-built function pointer (keeping
`net` leaf-most and dependency-free) or container-resolved (coupling `net`
upward) is a decision for the `Io_Reactor` spec, not for this note. The
conservative default — and the one that keeps `net` reusable outside a full app —
is a hand-built function pointer or a direct factory call at boot.

## Testing strategy for the seam

- **A scripted protocol double.** An `IConnectionProtocol` that returns a
  predetermined action sequence, so the reactor's dispatch, upgrade-swap and
  timeout logic are tested with no sockets.
- **A `TPairSocket`** (two connected fds, e.g. `socketpair`) so a protocol can be
  driven end-to-end with real bytes but no network, no ports and no flakiness.
- **Per-protocol conformance suites**, so `HttpProtocol` and `WsProtocol` are
  each tested against the same seam contract: continue → respond → close, and
  upgrade swaps the handler without losing buffered bytes.

## The one risk to name

**Buffered bytes at upgrade.** When HTTP returns `paUpgrade`, the client may
already have sent WebSocket frames that arrived in the same TCP segment. The
connection buffer must be handed to the new protocol, not discarded. If the
upgrade path creates a fresh buffer, the first frames are silently lost — a bug
that appears only under load or with a pipelining client. The seam therefore
passes the connection's *remaining* bytes to the upgrade handler; the reactor
owns the buffer, not the protocol.
