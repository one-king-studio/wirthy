# Specification: Service Container v1

**Related Feature:** `FEATURE.md`
**Related Implementation:** `src/container/Wirthy.ContainerRegistry.pas`,
`src/http/Wirthy.HttpContext.pas`, `src/server` (offload scope)

## 1. Scope

Definitions, lifetimes, scopes, disposal, and the guards. Not middleware, not the
kernel's pipeline, not auto-wiring.

## 2. The Four Lifetimes

| Kind | Built | Disposed | Shared by |
| --- | --- | --- | --- |
| `slConstant` | by the caller, before registration | container, at `Shutdown` | everyone |
| `slSingleton` | by the container, **eagerly at `Boot`** | container, at `Shutdown` | everyone |
| `slScoped` | on first resolve **within a scope** | that scope, at `Dispose` | everything in that scope |
| `slFactory` | on every resolve | **the caller** | nobody |

`slScoped`, not `slRequestScoped`: the container may not know HTTP exists, so it
cannot name a request. "One instance per scope" is the real semantic; that
`src/http` creates one scope per request is a wiring decision made above it.

### 2.1 Why singletons are eager

Eager construction at `Boot` is not convenience; it is what makes `Resolve`
lock-free. After `Boot` the definition table is **read-only**, so no thread can
observe a half-built definition, and `Resolve` needs no mutex. The cost is that a
singleton cannot depend on per-request state — which the cross-scope rule
enforces anyway.

## 3. Services and Ownership

### 3.1 The base class

```pascal
TService = class
protected
  { Runs once, immediately after construction, before the service is handed to
    anyone. A dependency needed at construction time is resolved by the factory
    and passed in; Boot is for work that needs no injection. }
  procedure Boot; virtual;
  { Runs once, during Dispose, BEFORE the service is freed. */}
  procedure Shutdown; virtual;
public
  { The id this service was registered under. Set by the container. }
  property ServiceId: string read FServiceId;
end;
```

### 3.2 The single ownership rule

> **The container owns every instance it holds, and frees it exactly once.**

This holds for `slConstant` too. Handing an instance to the container transfers
ownership; the caller must not free it. One rule, no double-free, no "was this
mine?" at shutdown.

`slFactory` results are the exception and the only one: the container does not
hold them, so the caller owns and frees them.

### 3.3 Services are held as plain references, not interfaces

A service may well *be* an interface (it is a natural way to express a contract),
but the container stores the concrete `TService` and frees it explicitly. Holding
an `IInterface` would make the container's "I own this" claim depend on FPC's
reference-count timing rather than on an explicit call, and a rule that is true
by accident is not a rule.

## 4. The Scope

```pascal
TServiceScope = class
public
  function Resolve(const AId: string): TService;
  { Idempotent. Disposes in reverse creation order. }
  procedure Dispose;
  property Disposed: Boolean read FDisposed;
end;
```

- `EnterScope` on the container returns a child scope whose parent is the
  container's global scope.
- Scopes nest: resolving through a child falls back to an ancestor, and a
  service created in response to a child's resolve is **owned by that child**.
- `Dispose` is idempotent so every close path can call it without checking —
  the same discipline `TLifecycle.Finish` already follows.

## 5. The Cross-Scope Rule (the one that prevents leaks)

> **A longer-lived scope may not depend on a shorter-lived one.**

At resolve time the container knows the scope a service is being built in, and
the scope each already-built service belongs to. If building in scope `S` would
capture a service whose scope is a **descendant** of `S`, raise
`EServiceScopeViolation` naming both services and both scopes.

Concretely, the case that matters: a `slSingleton` (global scope) whose factory
resolves an `slScoped` service. Allowed without the check, that request-scoped
object is retained forever — the leak class the feature exists to prevent.

A `slScoped` service may depend on a `slSingleton` freely (shorter may use
longer). A `slScoped` service in scope A may **not** capture a `slScoped` service
from a descendant scope; it may capture one from the same scope.

## 6. Resolution, IDS and Cycles

- Registration and lookup are **by string id** (`'user.repo'`). Ids are explicit
  and greppable, and a call site shows what it depends on.
- Resolving an unregistered id raises `EServiceNotRegistered` — never `nil`.
- A cycle is detected by a per-resolve visited set and raises `EServiceCycle`
  naming the chain, rather than overflowing the stack.
- Registering an id twice raises `EServiceDuplicate`.
- Registering after `Boot` raises `EServiceBooted` (see §9).

## 7. Wiring (normative) — lives ABOVE the container

The container supplies lifetimes; the layers above decide what a lifetime *means*.

| Scope | Created | Disposed | Owner |
| --- | --- | --- | --- |
| global | app start | app shutdown | `src/server` / the app |
| **request** | `rsReceived` | `rsCompleted` | `src/http`, via `TLifecycle.SetTerminal` |
| **offload** | per work item, when the worker starts | when the worker finishes | `src/server` (`ServerWorkPool`) |

- The request scope's disposal is attached with `SetTerminal` — **this is the
  first real caller that hook has ever had**, and it closes a loose end open
  since the lifecycle feature.
- The offload scope's parent is **global, not the request**. Nothing
  request-scoped crosses a thread, so `TWorkOutcome` stays
  `(Slot, Status, Body)` and the work pool needs no reference to the container's
  request state.
- Because of this, a `slScoped` service resolved inside offloaded work is a
  **different instance** from the one the request holds, even for the same id.
  That is intended and must be documented for app authors.

## 8. The Handler Seam

```pascal
TRequestContext = record        { src/http; POD }
  Scope: TServiceScope;         { may be nil - apps that use no DI are unaffected }
  Params: TRouteParams;         { fixes TRouteAction discarding matched params }
end;

TContextHandler = function(const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext): Boolean of object;
```

Added **alongside** `TResponseHandler`, the same additive way `ResponseHandler`
was added alongside `Handler`, so no existing handler breaks. When
`ContextHandler` is assigned it takes precedence over `ResponseHandler`.

No ambient/thread-local "current scope". Rationale is recorded on the board
(decision #20): the offload path cannot see it, FPC does not finalise a managed
interface `threadvar` on thread exit, and the forget-to-clear shape is the exact
bug class the reactor already paid for four times.

## 9. Threading Contract

- Registering and `Boot` happen on one thread, before serving.
- After `Boot` the definition table is read-only. `Resolve` takes **no lock**.
- A scope's instances belong to the thread that created the scope. Scopes are not
  shared across threads. This is what the offload-per-work-item decision
  preserves.
- Violating this is a contract breach, not a defended-against condition; the
  container does not add locking to paper over it.

## 10. Error Types

| Type | Raised when |
| --- | --- |
| `EServiceNotRegistered` | resolving an unknown id |
| `EServiceDuplicate` | registering an id twice |
| `EServiceCycle` | a dependency cycle during resolve |
| `EServiceScopeViolation` | longer-lived capturing shorter-lived |
| `EServiceBooted` | registering after `Boot` |

## 11. Tests (normative — no socket, no thread, no HTTP)

| Test | Asserts |
| --- | --- |
| `SingletonIsBuiltOnce` | two resolves, one construction |
| `ConstantIsReturnedAsRegistered` | identity preserved |
| `ScopedIsBuiltOncePerScope` | same id, two scopes, two instances |
| `FactoryIsBuiltOnEveryResolve` | two resolves, two instances |
| `ScopedIsDisposedWhenItsScopeIs` | `Shutdown` runs |
| `DisposalIsReverseCreationOrder` | dependents die first |
| `DisposeIsIdempotent` | twice is harmless |
| `NestedScopeFallsBackToParent` | child resolves a parent singleton |
| `UnregisteredIdRaises` | typed error, not `nil` |
| `DuplicateRegistrationRaises` | |
| `CycleRaises` | chain named, no stack overflow |
| `SingletonCapturingScopedRaises` | the leak, caught |
| `ScopedMayCaptureSingleton` | the allowed direction still works |
| `RegisterAfterBootRaises` | |
| `TwoContainersAreIndependent` | no global state |
| `BootIsCalledOncePerService` | |
| `ResolveIsUnder100ns` | tight-loop measurement |

## 12. Rejected Designs

- **Ambient/thread-local current scope.** See §8.
- **Interface-keyed resolution.** Ids are greppable and show dependencies at the
  call site; type keys hide them and invite accidental deduplication of two
  services with the same type.
- **Lazy singletons.** Would need a lock on the hot path, or tolerate a race.
  Eager boot costs startup time and buys a lock-free resolve.
- **Auto-wiring by RTTI.** Undebuggable when it goes wrong, and the failure is
  always a construction that "should" have worked.
- **Sharing the request scope with offloaded work.** Decision #21: the worker is
  a different thread and a different lifetime. Its own scope keeps the boundary
  clean and the container out of the work pool.
