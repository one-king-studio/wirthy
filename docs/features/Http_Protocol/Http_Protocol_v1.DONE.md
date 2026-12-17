# Implementation: Http_Protocol v1

**Related Feature:** `FEATURE.md`

## Status: DONE

Verified against the code, not against a checklist. The `Http_Foundation` TODO
document that would normally have tracked this was never maintained (60 boxes
unchecked, 0 checked) and is superseded.

## Delivered

- **`src/net/Wirthy.NetProtocol.pas`** — the seam. `IConnectionProtocol` with
  `OnData`/`OnWritable`/`Deadline`-style entry points, a `TProtocolAction`
  distinguishing "keep going", "done" and **`paUpgrade`**, and the ownership rule
  that an upgrade hands the replacement to the reactor explicitly. `paUpgrade`
  is why WebSocket needs no special case in the accept loop.
- **`src/http/Wirthy.HttpProtocol.pas`** — `THttpProtocol`, HTTP/1.1 as an
  `IConnectionProtocol` over the existing zero-copy parser. `TakeUpgrade`
  returns nil: HTTP does not upgrade in this adapter, and saying so explicitly is
  what keeps the seam honest.
- **`TReactor.ProtocolFactory`** — a per-connection protocol factory. Nil means
  the built-in HTTP path, so an application that never sets it is unaffected
  (one `Assigned` test per connection).
- **`FProtocols`** — a parallel array, matching the reason `FTlsSessions` is one:
  an interface field inside `TConnection` would make the record managed and break
  every bulk copy and `memset`.

## Verification

`tests/TestHttpProtocol.pas` — **16 tests**, registered in `WirthyTests`.

Reactor-level, which is where the seam actually has to hold:

| Test | What it proves |
| --- | --- |
| `AnUpgradedConnectionIsServedByTheReplacement` | a `paUpgrade` result really is driven by the new protocol |
| `UpgradeHandsOverOwnershipOfTheReplacement` | the handover transfers a live socket, not a copy |
| `NoUpgradeReturnsNil` | the no-upgrade path is explicit |
| `WithoutAProtocolFactoryHttpStillWorks` | the default path is untouched |
| `HttpNeverUpgrades` | `TakeUpgrade` returning nil is asserted, not assumed |

`TestNetProtocol.pas` drives a **non-HTTP protocol** (a fixture that is neither
HTTP nor WebSocket) through the same seam — the strongest available statement
that the abstraction is real and not HTTP wearing an interface.

## Notes

- The seam was drawn by migrating HTTP onto it while HTTP was still the only
  protocol. `HttpProtocol.pas` records that the first attempt at
  `IConnectionProtocol` "was drawn wrong", which is exactly why the migration was
  worth doing before a second protocol existed.
- No WebSocket framing, masking, ping/pong or close lives here. `TakeUpgrade` is
  the hook; the RFC 6455 work belongs to the `WebSocket` feature.
