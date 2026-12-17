# Feature: Http_Protocol

**Status:** done (see `Http_Protocol_v1.DONE.md`)

## What it is

HTTP/1.1 implemented as an `IConnectionProtocol` — a protocol that lives *on* the
connection seam rather than being the shape the reactor was built around.

## Why it exists

The reactor began life as an HTTP server: the accept loop, the read path and the
buffer policy all assumed HTTP. That is fine until a second protocol arrives, at
which point every one of those assumptions becomes a branch. The seam is the
alternative: the reactor owns sockets and scheduling, a protocol owns bytes, and
`TakeUpgrade` is how one protocol hands a live connection to another.

The order matters and was deliberate. Drawing the seam in the abstract, before a
second implementation existed, would have produced the wrong interface — the
`HttpProtocol.pas` header records exactly this:

> `IConnectionProtocol` was drawn wrong and it is better to find that here

So HTTP was migrated onto the seam while it was still the only protocol. The
apparent wastefulness is the point: the seam is validated by the migration of a
real, already-working protocol, not by a hypothetical second one.

## What "done" means here

- `THttpProtocol` implements `IConnectionProtocol` over the existing parser.
- `TakeUpgrade` exists and returns nil for HTTP (HTTP never upgrades in this
  adapter), which is what makes the handover a seam rather than an HTTP special
  case.
- The reactor accepts a `ProtocolFactory`; with none assigned the built-in path
  is used, so no existing application changed.
- A **test protocol** drives the seam end to end in the reactor tests.

## What it deliberately does not do

- No WebSocket upgrade negotiation. `TakeUpgrade` is the hook; RFC 6455 is the
  WebSocket feature's job.
- No HTTP/2, ALPN or h2c. `Http_Protocol` is HTTP/1.1 only, and says so.

## Related

- `docs/features/WebSocket/` — the next protocol on this seam, and the reason it
  exists.
- `src/net/Wirthy.NetProtocol.pas` — the seam definition itself.
