# Routing

## Overview

A compiled route table that answers one question — *which action serves this
request?* — in **O(segments)**, independent of how many routes exist. Sub-routers
compose by being **flattened at boot**, not nested at dispatch.

## Problem Statement

The demo app dispatches with a chain of string comparisons:

```pascal
if SliceEq(ARequest.Path, '/health') then ...
else if SliceEq(ARequest.Path, '/big') then ...
else if SliceEq(ARequest.Path, '/stream') then ...
```

Every request pays for every route, in source order, forever. Two consequences
beyond speed:

1. **No shape for a real app.** There is nowhere to declare "GET /users/:id →
   show". Path parameters, method dispatch and 405 handling are each re-invented
   per handler, badly.
2. **`rsMatched` cannot be published.** `TRequestStage` declares a stage for "a
   route was selected" and nothing can reach it, because nothing selects a route.

Ponytail first rung: does this need to exist? The chain of `if`s works for six
routes. It does not work when a feature module wants to contribute routes without
editing the entrypoint, and it cannot express a parameter. That is the gap.

## Goals

- Declare a route by method + pattern + action.
- Match in O(segments × siblings), not O(routes).
- Path parameters as **slices into the parse buffer** — no allocation on the
  match path.
- Distinguish "no such path" (404) from "path exists, wrong method" (405) with
  the allowed set.
- Compose sub-routers so a module ships its own routes, flattened at boot.
- Testable with no socket and no thread: build a router, call `Match`.

## User Stories

- As an app author, I want `Get('/users/:id', Show)` so I stop writing string
  comparisons.
- As a feature module, I want to hand the app a router that gets mounted under a
  prefix, so my routes live with my code and the entrypoint does not grow.
- As a test author, I want to match a request with no server, so routing tests
  are fast and cannot flake on a port.
- As an observer, I want `rsMatched` to fire when a route is selected, so I can
  measure match latency separately from handler latency.

## Acceptance Criteria

### Functional

- [ ] `Add(method, pattern, action)` registers a route; `Get`/`Post`/`Put`/
      `Delete`/`Patch`/`Head` are shorthands.
- [ ] Static segments match exactly; `:name` matches one segment and binds it;
      `*name` matches the remainder and binds it.
- [ ] Static beats parameter at the same node (`/users/new` wins over `/users/:id`).
- [ ] Method dispatch at the terminal; a path-only match returns the allowed
      method set instead of a bare miss.
- [ ] `Mount(prefix, router)` flattens the child's routes under the prefix.
- [ ] Params are filled as slices; nothing on the match path allocates.

### Non-Functional

- [ ] Lives in `src/http` (below `src/server`), so it cannot depend on the
      reactor.
- [ ] No leak under `make test-leak`.
- [ ] `-Sew` clean: no unhandled enum in a `case`, results initialised first.

## Success Metrics

### Quantitative

- Matching cost is independent of the number of routes; a 1,000-route table must
  not cost more per match than a 10-route one for the same path depth.
- Zero allocations per match (asserted through the arena, not measured by eye).

### Qualitative

- A new route is one line, and a module's routes are one `Mount` call.

## Constraints

- FPC 3.3.1, `{$mode delphi}`, `-Sew`.
- `src/http`, which may use `support` and `container` only.
- **Cannot use `TResponseHandler`**: that type is declared in `src/server`, above
  this library. The router declares its own `TRouteAction` with the same
  signature; the reactor's handler can call it without a conversion, because the
  types are structurally identical.

## Dependencies

- Internal: `src/support` (slices), `src/http` (`HttpTypes`, `HttpResponse`).
- External: none beyond the RTL.

## Risks

- **Ambiguity without backtracking.** Greedy static-then-param cannot resolve
  `/a/:x/c` against `/a/b/:y` for path `/a/b/c`. Mitigation: precedence is
  documented and the ambiguous case raises at registration if it is detected;
  full backtracking is out of scope.
- **A mount that fights the parent.** Two modules mounting the same prefix with
  the same pattern would silently overwrite. Mitigation: duplicate registration
  raises rather than replacing.
- **Params outliving the buffer.** A param slice points into the parse buffer,
  which is valid for the request only. Documented; the params record must not be
  stored beyond dispatch.

## Out of Scope

- Middleware execution. Routing *binds* middleware to a route entry; running it
  is `Server_Kernel`.
- Controller class resolution through `Service_Container` (also `planned`). v1
  binds method references.
- Route caching to disk, named routes, URL generation.
- Sub-domain / host matching.
- Regex constraints beyond `:name` and `*name`.

## Future Considerations

- Typed constraints (`:id\d+`) compiled into the node.
- Route introspection for a `/routes` diagnostic endpoint.
- Publishing `rsMatched` from `Match` once the caller passes a lifecycle.
