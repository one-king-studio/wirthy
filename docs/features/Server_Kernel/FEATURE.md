# Server Kernel

## Overview

The composition root and lifecycle owner. It boots from configuration, assembles
one request pipeline out of the pieces that already exist (router, container,
lifecycle observer, handlers), runs the reactor, and shuts down without dropping
requests that are already being served.

## Problem Statement

Every piece of a request path exists and is measured, but nothing *owns* the
assembly. Two consequences, both verified in source rather than assumed:

**1. There is no middleware.** `HttpRouter.pas` binds nothing, and
`docs/features/Routing/FEATURE.md` says middleware execution is explicitly out of
scope for routing. `HttpLifecycle.pas` describes middleware in comments, but no
type, no chain and no call site exist. So a real application cannot express
"authenticate, then log, then handle" — it can only write one handler that does
all three.

**2. Shutdown drops in-flight requests.** `TReactor.Stop` sets `FRunning :=
False` and nothing else. `TReactor.Destroy` then closes every descriptor in the
connection table:

```
for I := 0 to ConnectionCount - 1 do
  if FConns[I].State <> csFree then
  begin
    ... FPool.Release(...);
    fpClose(FConns[I].Fd);
  end;
```

A response half-written when SIGTERM arrives is truncated mid-body. The client
sees a short read with no `Connection: close` and no error, which is
indistinguishable from a network fault. For a deploy that is worse than a
refused connection, because it silently corrupts successful-looking responses.

Who feels it: anyone deploying the binary, and every Tier 2 feature that needs to
run logic before or after a handler.

## Goals

- One middleware chain, ordered, able to short-circuit before the handler runs.
- Graceful shutdown: stop accepting, finish what is in flight, bounded by a
  deadline, and tell clients the connection is closing.
- A single boot path: configuration → container → router → reactor, with no
  setting applied twice.
- No new per-request allocation on the default (no middleware) path.

## Acceptance Criteria

### Functional

- [ ] Middleware run in registration order, outermost first, and each may
      short-circuit: return without invoking the next link.
- [ ] A middleware that does not call the next link still produces a response.
- [ ] Middleware can observe and modify the response after the handler.
- [ ] Per-route middleware and global middleware compose; global runs first.
- [ ] An exception in a middleware or handler produces a 500, not a dead
      connection, and does not kill the reactor thread.
- [ ] `Stop` stops accepting immediately, and new connections are refused.
- [ ] Connections idle between requests are closed at once with
      `Connection: close` on any response already being built.
- [ ] Requests in flight are completed, up to a shutdown deadline.
- [ ] A request still running at the deadline is closed rather than left hanging.
- [ ] Shutdown is idempotent: a second SIGTERM does not corrupt state.

### Non-Functional

- [ ] Zero measurable cost when no middleware is registered (within noise).
- [ ] No leaks on any shutdown path, including a forced one.
- [ ] `make check` green; Linux and macOS.

## Out of Scope

- A routing DSL or route caching (Routing is done).
- Async middleware / promises. Middleware is synchronous and runs inline.
- Response compression, CORS, CSRF as *bundled* middleware — the chain makes them
  possible; shipping a library of them is a later feature.
- Hot reload of routes or middleware.
- Multi-threaded reactors.

## Notes

**ICE: Impact 9, Confidence 8, Ease 6.** Last Tier 1 item. Its per-request cost
must be measured *before* it is added, so the cost is attributable.
