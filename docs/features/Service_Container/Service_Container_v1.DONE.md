# Implementation Plan: Service Container v1 (DONE)

**Related Specification:** `Service_Container_v1.SPEC.md`
**Related Feature:** `FEATURE.md`

## Delivered

`src/container/Wirthy.ContainerRegistry.pas` — four lifetimes over generic scope
regions, 19 tests, no socket and no thread.

- [x] `TService` base with `Boot`/`Shutdown`
- [x] `slConstant`, `slSingleton`, `slScoped`, `slFactory`
- [x] Eager singleton construction at `Boot`, sealing the table (lock-free resolve)
- [x] `TServiceScope` with nesting, reverse-order idempotent disposal
- [x] `EServiceScopeViolation` for the singleton-captures-scoped leak
- [x] Cycle detection, typed errors for every failure mode
- [x] `docs/guidelines/service-scopes.md` — a worked example per lifetime

## Still to do (Phase 8: wiring above the container)

Deliberately NOT in this change; the container is complete and independently
tested, and the wiring touches the reactor.

- [ ] `src/http/Wirthy.HttpContext.pas` — `TRequestContext`, `TContextHandler`
- [ ] `ServerHttpReactor` — `ContextHandler` alongside `ResponseHandler`
- [ ] Request scope created at `rsReceived`, disposed via `TLifecycle.SetTerminal`
- [ ] `ServerWorkPool` — an offload scope per work item, parented to global
- [ ] Demo route proving a scoped service is disposed per request

## Deviations from the specification

- **`IServiceContext.ScopeKind` was dropped.** It was declared, never
  implemented (so the unit did not compile), and on inspection had no consumer: a
  factory receives the scope and resolves through it, and has no use for "what
  kind of scope am I". Deletion over addition.

- **The cross-scope rule was simplified.** The spec described comparing ancestor
  and descendant scopes generally. That general form was over-engineered for the
  case that actually arises, and my first implementation of it was *backwards* —
  it raised when a child scope found an ancestor's instance, which is the normal
  fallback path. The rule that is both correct and testable: **a scoped service
  may not be built in the global scope**, because global outlives everything and
  the instance would be retained for the life of the process. That catches the
  singleton-captures-scoped case, which is the leak the feature exists for.

- **The `CycleRaises` test resolves from a child scope.** Resolving a scoped
  service from global correctly trips the scope guard first, so the original test
  was asserting the wrong rule. The code was right; the test was wrong.

- **Ownership on a REJECTED registration stays with the caller.** If
  `RegisterConstant` raises (duplicate, or after `Boot`), the container did not
  take the instance, so the caller must still free it. This is the honest
  contract — a container cannot have taken something it rejected — but it is a
  rule app authors need told, and it is where two of my tests initially leaked.

## Measured

- 352 tests total, 19 new; `make check` green (tests + leak + isolation).
- The scope guard was verified to FAIL when bypassed: with it disabled,
  `ScopeViolationIsCaught` reports "a singleton capturing a scoped service
  raises". A regression test never seen to fail is an assertion about nothing.
