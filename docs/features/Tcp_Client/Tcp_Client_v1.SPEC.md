# Component Specification: TCP Connect

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

Open a TCP connection without blocking the reactor thread, with a bounded
timeout and a failure reason a caller can act on.

## Requirements

### Functional

- [ ] `Start` resolves the host (off-thread), opens a socket and begins a
      non-blocking connect. Returns one of: `ccConnected` (rare, immediate),
      `ccInProgress` (normal), `ccFailed`.
- [ ] `Advance` is called when the multiplexer reports the socket writable,
      completing the connect or reporting the reason.
- [ ] A deadline bounds the whole operation. Past it, `ccTimedOut`.
- [ ] Errors are distinguished: refused, timed-out, unreachable, name-not-found.
- [ ] `Close` releases the descriptor and is idempotent.

### Non-Functional

- No blocking call on the caller's thread except `fpConnect` on a non-blocking
  socket, which returns immediately.
- No leak on any path.

## Contracts

```pascal
type
  { Why a connect ended. Distinguishable because the REMEDIATION differs: a
    refused connection means the server is down; a timeout means it is
    unreachable or the network is dropping SYNs. Collapsing them into "failed"
    makes the caller guess. }
  TConnectResult = (ccInProgress, ccConnected, ccRefused, ccTimedOut,
    ccUnreachable, ccNameNotFound, ccFailed);

  TResolveResult = (rrOk, rrNotFound, rrFailed);

  { Blocking name resolution. Called ONLY on the offload pool - getaddrinfo has
    no timeout and blocks for as long as the resolver takes, which on a broken
    network is tens of seconds. }
  TResolveProc = function(const AHost: AnsiString; out AAddr: TInetSockAddr):
    TResolveResult;

  TTcpConnect = class
  public
    { Begins a connect. AHost is copied; APort 0 means the caller must resolve
      the default first (a connect primitive should not know about URLs). }
    function Start(const AHost: AnsiString; APort: Word;
      ATimeoutMs: Integer): TConnectResult;
    { Complete after the socket reports writable. }
    function Advance: TConnectResult;
    { Has the deadline passed? The caller calls this from its own loop. }
    function CheckTimeout: TConnectResult;
    { Take ownership of the descriptor. Nil afterwards. }
    function TakeSocket: Integer;
    property Result_: TConnectResult;   { last result, read-only }
    procedure Close;
  end;

{ Blocking resolution, exported so the offload pool can call it and so a test
  can exercise it directly. Correctly uses getaddrinfo, so /etc/hosts and IPv6
  work without a hand-written resolver. }
function ResolveHost(const AHost: AnsiString; APort: Word;
  out AAddr: TInetSockAddr): TResolveResult;
```

### Why the caller drives the timeout

The reactor already has a loop with a `Wait` timeout. A connect object that
spawned its own timer thread would add a thread per connection. `CheckTimeout`
keeps the deadline where the loop already is.

## Architecture

### Prior Art & Reuse

- **`TIoMultiplexer`** — reused for readiness. `Watch(fd, [BW_IOWrite], tag)` then
  `Wait`, exactly as the server does for a response flush.
- **`SetNonBlocking`** — exists in `NetMultiplexer`.
- **`DefaultPortFor`** (`HttpUrl`) — the caller resolves the scheme default; this
  unit deliberately does not know about URLs.
- **`TWorkPool`** — exists in `src/server`, above `src/net`. The client therefore
  cannot use it directly: `src/net` may only use `src/support`. **The resolution
  procedure is exported** (`ResolveHost`) so the layer above supplies the pool.
  That is a real constraint of the one-way rule, not an oversight.

**The gap:** the connect state machine itself.

### Data Flow

1. `Start`: socket, non-blocking, `fpConnect`.
2. `EINPROGRESS` → `ccInProgress`. Anything else → mapped result.
3. Caller watches the fd for write; on readable-or-writable calls `Advance`.
4. `Advance` reads `SO_ERROR` — the ONLY correct way to learn a non-blocking
   connect's outcome. `connect` returning 0 proves nothing.
5. Caller checks `CheckTimeout` each turn; past the deadline, `ccTimedOut`.

## Validation Rules

- `APort` must be 1..65535; 0 is refused (the caller resolves it).
- `AHost` must be non-empty.
- `Advance` before `Start` is a programming error and raises.
- `TakeSocket` transfers ownership; a second call returns -1.

## Error Handling

`SO_ERROR` maps to the result: `ECONNREFUSED` → `ccRefused`, `ETIMEDOUT` →
`ccTimedOut`, `ENETUNREACH`/`EHOSTUNREACH` → `ccUnreachable`, everything else →
`ccFailed`.

## Testing Requirements

### Unit (`tests/TestTcpConnect.pas`)

- [ ] `ConnectToAListeningSocketSucceeds` — a real listener on an ephemeral port.
- [ ] `ConnectToAClosedPortIsRefused` — distinguishable from a timeout.
- [ ] `AZeroPortIsRefused` / `AnEmptyHostIsRefused`
- [ ] `CloseIsIdempotent`
- [ ] `TakeSocketTransfersOwnershipOnce`
- [ ] `ResolveLocalhostSucceeds`
- [ ] `ResolveANonexistentNameReportsNotFound`
- [ ] `ATimeoutIsReportedAsTimedOut` — an unroutable address with a short
      deadline, bounded so the test cannot hang.

## Success Criteria

- [ ] All contracts implemented, all tests green, `make check` passes.
- [ ] No blocking call on the caller's thread.

## Future Considerations

- Pooling, happy-eyeballs (parallel IPv6/IPv4), TLS-in-client.
