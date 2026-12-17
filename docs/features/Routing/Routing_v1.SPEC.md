# Specification: Routing v1

**Related Feature:** `FEATURE.md`
**Related Implementation:** `src/http/Wirthy.HttpRouter.pas`

## 1. Scope

The route table, its match semantics, path parameters, and sub-router mounting.
Not middleware execution, not controller resolution, not URL generation.

## 2. Types

### 2.1 The action

```pascal
TRouteAction = function(const ARequest: TRequest;
  var AResponse: TResponse): Boolean of object;
```

Structurally identical to the reactor's `TResponseHandler`, but **declared here**
because `src/server` sits above `src/http` and this library may not use it. An
app assigns `RouteAction` to `TResponseHandler` with no conversion.

### 2.2 Parameters

```pascal
MaxRouteParams = 8;

TRouteParam = record
  Name: string;    { route-side, e.g. 'id' - from the PATTERN }
  Value: TSlice;   { a slice INTO the request path - no copy }
end;

TRouteParams = record
  Count: Integer;
  Items: array[0..MaxRouteParams - 1] of TRouteParam;
end;
```

`Value` points into the buffer the request was parsed from and is valid only for
that request. Exceeding `MaxRouteParams` is a match failure, not a truncation.

### 2.3 The match result

```pascal
TRouteMatch = record
  PathMatched: Boolean;        { a pattern matched }
  Action: TRouteAction;        { nil when only the path matched }
  Allowed: set of THttpMethod; { for 405; empty unless PathMatched }
  Params: TRouteParams;
end;
```

`PathMatched and not Assigned(Action)` is the 405 case. This distinction is the
reason `Match` returns a record rather than a bare action: a 404 and a 405 are
different answers and the caller must be able to tell them apart without a second
lookup.

## 3. Pattern Grammar

| Form | Meaning |
| --- | --- |
| `literal` | exact segment |
| `:name` | exactly one segment, bound to `name` |
| `*name` | the remainder, including separators; bound to `name` |
| `''` (empty between slashes) | ignored; leading and trailing slashes normalised |

Precedence at any node, in order: **static child, then parameter child, then
wildcard.** `/users/new` therefore beats `/users/:id` for `/users/new`, and
`:id` never captures a literal that exists as a static sibling.

No backtracking. A pattern set requiring it (see FEATURE Risks) is out of scope;
`Add` raises on an exact duplicate `(method, pattern)` rather than replacing.

## 4. The Trie

```pascal
TRouteNode = record
  StaticNames: array of string;   { sorted; binary search }
  StaticKids:  array of Integer;
  ParamKid: Integer;   { -1 }
  ParamName: string;
  WildKid: Integer;    { -1 }
  WildName: string;
  Actions: array[THttpMethod] of TRouteAction;
  HasAction: set of THttpMethod;
end;
```

Nodes live in one flat array; a child is an index, so there is no pointer chasing
across allocations and no per-node object to free. Children are kept **sorted by
name** so lookup is a binary search: O(log siblings) per segment, and O(segments)
overall for a table whose nodes have a bounded number of children.

`Add` walks (creating nodes) and stores the action at the terminal.

## 5. Matching

```
segments := split(request.Path, '/')      { slices, no copy }
node := root
for each segment S:
    if subtree(node, S) has a static child named S:
        node := that child
    else if node.ParamKid >= 0:
        bind node.ParamName := S ; node := node.ParamKid
    else if node.WildKid >= 0:
        bind node.WildName := remainder ; node := node.WildKid ; break
    else:
        return no match
```

At the terminal node:

- method has an action → `PathMatched := True`, `Action := it`
- method has no action → `PathMatched := True`, `Action := nil`,
  `Allowed := node.HasAction`

Trailing-slash: `/users/` and `/users` are the same route. A request path is
split with empty segments discarded, so the two cannot diverge.

## 6. Mounting

```pascal
procedure Mount(const APrefix: string; ARouter: TRouter);
```

**Flattened at registration, never nested at dispatch.** The child keeps an
append-only log of `(method, pattern, action)` as routes are added; `Mount`
replays that log through `Add`, prefixing each pattern.

Consequences, stated because they are the point:

- Dispatch cost is identical whether a route came from a mount or was added
  directly — there is no extra call per nesting level.
- A child may be mounted **once**. Mounting the same router twice is allowed
  (different prefixes) because the log is replayed, not consumed.
- A route added to the child **after** mounting is not visible to the parent.
  Mount is a boot-time operation; document, do not defend.

## 7. Error Handling

| Condition | Behaviour |
| --- | --- |
| Duplicate `(method, pattern)` | raises — a silent overwrite is how two modules fight |
| Pattern not starting with `/` | raises |
| More than `MaxRouteParams` bound | match fails (no partial binding) |
| `Mount` with a prefix not starting with `/` | raises |
| Empty pattern | raises; the root is not a route |

## 8. Tests (normative — no socket, no thread)

| Test | Asserts |
| --- | --- |
| `MatchesAStaticRoute` | one route, one hit |
| `MissesAnUnknownPath` | `PathMatched = False` |
| `BindsAPathParameter` | `:id` binds and the slice equals the segment |
| `StaticBeatsParameter` | `/users/new` wins over `/users/:id` |
| `BindsAWildcardRemainder` | `*rest` captures `a/b/c` including separators |
| `DistinguishesWrongMethodFromUnknownPath` | 405 vs 404; `Allowed` is filled |
| `MountedRoutesAreFlattened` | child routes answer under the prefix |
| `MountAppliesThePrefixOnce` | `/api` + `/users` ⇒ `/api/users`, not `/api/api/users` |
| `DuplicateRouteRaises` | two adds of the same pair raise |
| `MatchCostIsIndependentOfRouteCount` | 1,000 irrelevant routes do not change the result |
| `TrailingSlashIsTheSameRoute` | `/users/` matches `/users` |
| `ParametersAreSlicesNotCopies` | the bound slice points into the request path |

## 9. Rejected Designs

- **Nested routers dispatched at runtime.** Costs a virtual call per level, per
  request, to support a hierarchy fixed at boot. Express and Laravel both flatten
  groups; so does this.
- **`TDictionary` per node for static children.** Honest O(1) lookup, but a hash
  per segment for typically ≤8 siblings loses to a sorted-array binary search on
  cache, and brings the `D[key] := value` absent-key trap with it. Revisit above
  ~32 siblings per node.
- **Params stored in `TRequest`.** That record is POD with no managed field; it
  is the wire type. Params belong to the per-request record.
- **A regex per route.** Compilation cost at boot and a dependency for a feature
  `:name` already covers.
