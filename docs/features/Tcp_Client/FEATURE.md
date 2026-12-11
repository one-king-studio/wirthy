# TCP Client

## Overview

The client half of the connection layer: connect to a host with a bounded
timeout, never block the reactor thread, and hand back a connected descriptor
ready for a protocol.

## Why not the RTL client

The same reason the project does not use `fphttpserver`, and it is worth stating
plainly because it is the whole justification for this unit:

**`fphttpserver` launches a new PROCESS per connection.** That is a threading
model, not a reactor: 10,000 concurrent connections would mean 10,000 processes,
which is not a memory or scheduling story anyone can win. So the server was
written from scratch on epoll.

**`TFPHTTPClient` BLOCKS the calling thread.** Verified: `Get`/`Post` run a
synchronous connect, request and read with no way to yield. In a reactor that
means one slow upstream stops every other connection on that thread — the exact
failure the server's offload pool exists to avoid — and a client that cannot be
cancelled is a client that hangs a UI.

Both are the same architectural mismatch in opposite directions: a convenience
layer built around one-connection-one-context cannot be driven by an event loop.
The RTL's parts are usable (`Sockets`, `netdb`, `SslBase`); the convenience
layers are not. This is also why `opensslsockets` is rejected on the server side
(`docs/design/design-gap-analysis.md`, G-36/G-38) — same shape, different layer.

## Problem Statement

The framework can accept connections and speak HTTP both ways, but it cannot
**make** a connection. Verified in source: there is no `TcpClient`, and
`src/net` holds only the multiplexer, the buffer pool, the async bridge and the
TLS shim.

That gap blocks three things the roadmap already assumes:

- `Http_Protocol`'s client half has a codec (`SerializeRequest`/`ParseResponse`)
  and no transport.
- `WebSocket` as a usable client.
- Anything that calls an upstream service — which is most real applications.

The hazard is not "connect is hard". It is that a naive connect BLOCKS the
reactor thread, and a blocking DNS lookup blocks it for as long as the resolver
takes. The server already has an offload pool for exactly this reason; the
hazard is building the client without using it.

## Goals

- A non-blocking connect driven by the same `TIoMultiplexer` the server uses, so
  there is one readiness mechanism rather than two.
- A bounded connect timeout. A SYN to a black-holed address hangs for minutes
  otherwise, holding a descriptor.
- DNS resolution off the reactor thread, because `getaddrinfo` is blocking and
  has no timeout at all.
- A per-scheme default port from `HttpUrl`, so the client and the URL parser
  cannot disagree.

## Acceptance Criteria

### Functional

- [ ] `Connect` is non-blocking: it either completes immediately or reports
      "in progress" and is driven by the multiplexer.
- [ ] A connect timeout closes the descriptor and reports a distinguishable
      `csTimedOut` rather than a generic failure.
- [ ] DNS resolution happens on the offload pool, never on the caller's thread.
- [ ] The port defaults from the scheme via `DefaultPortFor` when 0.
- [ ] A refused connection is reported as `csRefused`, distinguishable from a
      timeout - the remediation differs.
- [ ] `Close` is idempotent and safe on a never-connected socket.

### Non-Functional

- [ ] No leaks on any path, including a timeout with a socket in flight.
- [ ] `make check` green; Linux and macOS.
- [ ] No new dependency.

## Out of Scope

- Connection pooling (a separate concern; the connect primitive comes first).
- Redirects, retries, cookies.
- Async resolver. `getaddrinfo` on the offload pool is the honest answer: a
  hand-written resolver is a much larger correctness risk than a thread.
- TLS-in-client wiring; the seam exists, this unit connects.

## Notes

**ICE: Impact 8, Confidence 8, Ease 5.** The non-blocking connect state machine
is the intricate part; everything else is plumbing around it.
