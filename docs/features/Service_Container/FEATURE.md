# Service Container

## Overview

A registry of service definitions with four lifetimes — **constant**,
**singleton**, **scoped**, **factory** — and a disposal discipline that makes the
common leak impossible by construction rather than by review.

The container knows nothing about HTTP. It supplies generic *lifetime regions*
(a global scope, and nested scopes); `src/http` decides that one of those regions
happens to last exactly one request, and `src/server` decides that offloaded work
gets its own.

## Problem Statement

The framework currently has no way to share an object between handlers. Every
handler in the demo app constructs what it needs or reaches for a global, and the
one genuinely shared thing — the reactor — is passed around as a method
reference host.

Four specific gaps, each of which the scope model closes:

1. **No shared state with a defined lifetime.** Config, a connection pool, a
   template cache: all obvious singletons, all currently hand-rolled.
2. **No per-request state with a defined end.** This is the one that bites. The
   request lifecycle declares a `SetTerminal` hook for "release per-request
   resources" and **nothing in the server calls it** — because there are no
   per-request services to release. The hook exists for want of this feature.
3. **No test isolation.** A singleton reached through a global persists across
   tests in a suite; the only isolation today is process-per-suite.
4. **No rule against the leak that actually happens.** A long-lived object
   holding a short-lived one is *the* container leak, and no amount of careful
   review catches it reliably.

Ponytail first rung: does this need to exist? For a demo app with a reactor, no.
For "a framework others extend without being able to break it", yes — and the
roadmap puts it first in Tier 1 for that reason.

## Goals

- Four lifetimes, each with one sentence of semantics and no overlap.
- **The container owns everything it holds.** One ownership rule, stated once.
- Disposal is deterministic, ordered, and idempotent.
- **A longer-lived scope may not depend on a shorter-lived one** — enforced at
  resolve time, not documented and hoped for.
- Resolving an unregistered id raises a typed error; it never returns `nil`.
- Hot path is lock-free: no mutex on `Resolve` after boot.
- Testable with no server, no socket, no threads.

## User Stories

- As an app author, I want to declare my repository as a singleton once, so that
  handlers do not each construct their own.
- As a framework author, I want a request-scoped service disposed at request end,
  so that per-request memory has an owner that is not "whoever closes the socket".
- As a test author, I want to enter a scope and exit it, so that a suite can
  share a container without sharing state.
- As a framework author, I want a singleton that captures a request-scoped
  service to fail loudly at resolve time, so that the leak cannot ship.
- As a third-party module author, I want the four lifetimes explained with a
  worked example each, so that choosing between them is not guesswork.

## Acceptance Criteria

### Functional

- [ ] `slConstant` — an instance registered as-is; the container takes ownership.
- [ ] `slSingleton` — built once, eagerly at `Boot`, shared by every scope.
- [ ] `slScoped` — built once **per scope**, disposed when that scope disposes.
- [ ] `slFactory` — built on every resolve; the **caller** owns the result.
- [ ] Scopes nest; `EnterScope` returns a child whose parent is the container.
- [ ] Disposal runs in **reverse creation order**, and is idempotent.
- [ ] Resolving an unregistered id raises `EServiceNotRegistered`.
- [ ] Registering a duplicate id raises.
- [ ] A circular dependency raises `EServiceCycle` rather than overflowing.
- [ ] **A global-scope build that resolves a scoped service raises
      `EServiceScopeViolation`.**
- [ ] Registering after `Boot` raises.

### Non-Functional

- [ ] `Resolve` takes no lock on the hot path.
- [ ] No leak under `make test-leak`.
- [ ] No socket, no thread, no HTTP in the container's own tests.
- [ ] Owns no global mutable state; two containers in one process are independent.

## Success Metrics

### Quantitative

- `Resolve` of a registered singleton is a table lookup plus a type check; the
  benchmark target is **< 100 ns**, measured with a tight loop the way
  `examples/routebench.pas` measures routing.

### Qualitative

- A reader can pick the right lifetime for a new service in under a minute from
  the four examples in `docs/guidelines/service-scopes.md`.
- The failure message for a scope violation names both services and both scopes.

## Constraints

- FPC 3.3.1, `{$mode delphi}`, `-Sew` (no unhandled `case` branch, results
  initialised first).
- Lives in `src/container` (index 3), which may use `async`, `support`, `net` and
  **nothing above**. So: no `TRequest`, no `TResponse`, no `HttpLifecycle`.
- Single-threaded by contract after boot; see the Risks entry.

## Dependencies

- Internal: `src/support` only.
- External: none beyond the RTL.

## Risks

- **Interface-lifetime confusion.** FPC releases an interface-typed field when
  the owning record/object goes out of scope, so a container holding interfaces
  can appear to free services "by itself". Mitigation: services are held as
  plain class references (see SPEC §3) and freed by the container explicitly;
  the ownership rule is then true rather than incidental.
- **A scope outliving its creator.** A scope held by a long-lived object keeps
  every scoped service alive. Mitigation: the cross-scope rule catches the
  service-level version; the scope-level version is the caller's, and the
  destructor disposes defensively.
- **Thread safety after boot.** The design is lock-free because the definition
  table is read-only post-`Boot` and per-scope state is single-threaded. A future
  feature that resolves from two threads against one container breaks that
  silently. Mitigation: stated in SPEC §9 as a contract, and the offload scope
  decision (each work item gets its own) keeps it true today.
- **Convention cannot prevent `Free`.** A service may technically call `Free` on
  itself. Pascal makes `Free` public on `TObject`. Mitigation: `TService.Shutdown`
  is the documented hook, and the container's `Dispose` asserts a service is
  still alive before freeing it. Stated plainly rather than promised away.

## Out of Scope

- Compile-time or RTTI-driven auto-wiring by type. Registration is explicit; it
  is also the only version that can be reasoned about at a call site.
- Property/attribute injection.
- Resolving by interface type rather than by id (see SPEC §3 for why).
- Sharing a request scope with offloaded work — deliberately excluded; offloaded
  work gets its own scope (decision #21).
- A CLI/DIAGNOSTIC view of the registry.

## Future Considerations

- A `TServiceProvider` aggregate so a module registers its own services in one
  call, mirroring `TRouter.Mount`.
- Interface-keyed resolution if the id-based version proves verbose in practice.
- A debug census mode that reports live services per scope.
