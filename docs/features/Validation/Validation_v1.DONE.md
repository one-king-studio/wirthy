# Implementation Plan: Validation (contracts) v1 (DONE)

**Related Specification:** `Validation_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

**DONE — 63/63 boxes, `make check` green at 1550 tests.** Two units and their
tests: `src/validation/Wirthy.Contract.pas` (2,542 lines, `Wirthy.Contract.Test`
52 tests) and `src/validation/Wirthy.Contract.Frame.pas` (the dataframe bridge,
`Wirthy.Contract.Frame.Test` 5 tests), plus one live test in `tests/TestPgLive.pas`
(`AQueryResultIsCheckedAgainstAFrameContract`), and `src/validation` is now a
real library rather than a `.gitkeep`.

Build `src/validation/Wirthy.Contract.pas` — the runtime contract library —
test-first, one behaviour at a time. Pure over `Wirthy.Serializable`: no codec,
no socket, no reactor, no database. **The dataframe is not edited** (SPEC
decision 2): the bridge is a `TColumnKind` mapper and a `TRowPredicate` factory
that live in this library.

**Order is deliberate**: the node arena and the constructors first (nothing else
compiles without them), then the check, then the algebra, then the text form.
Each phase ends green on `make check`.

**Constraint to keep in mind while implementing:** **no callback on a contract**
(SPEC decision 13). If a behaviour seems to need one, it is a new
`TContractKind` + constructor — not a function pointer.

## Implementation Tasks

### Phase 0 — the artifact chain

- [x] `FEATURE.md`, `Validation_v1.SPEC.md`, this TODO
- [x] Add the `Validation` row to `docs/features/FEATURES.md` (`specced`)
- [x] Amend `docs/features/Data_Frame/DataFrame_v1.SPEC.md` **decision 23**
      (contracts are their own library; the frame leverages them)
- [x] Amend `ROADMAP.md` (Validation is the live item, not deferred)

### Phase 1 — the node arena and the scalar leaves

- [x] **Test**: a `TDataFrame`-shaped unit registered in `tests/WirthyTests.pas`
      (`Wirthy.Contract.Test`), the suite compiles and runs (0 tests)
- [x] **Test**: `Registry.Int64` matches `vkInt64` and refuses `vkBytes`; every
      scalar leaf does the same for its kind
- [x] **Implement**: `TContractKind`, `TContract` (kind + node), `TContractNode`
      (arena-owned, immutable), `TContractRegistry` with its node arena
- [x] **Implement**: `Any`, `Null`, `Never`, `Bool`, `Int64`, `Double`, `Text`,
      `Bytes`
- [x] **Test**: `ctText` accepts `vkBytes`/`vkSimpleString`/`vkVerbatim`/
      `vkSimpleError`/`vkBlobError`/`vkBignum` — the frame's `ckText` set
      (`KindOfValue`, `Wirthy.DataFrame.pas:443`) — and `ctBytes` accepts
      `vkBytes` only
- [x] **Test**: `Literal` and `Enum` compare by kind AND content
      (`vkInt64(1)` ≠ `vkDouble(1.0)`)

### Phase 2 — `Check`, the error list, the limits

- [x] **Test**: `Check` on a matching value answers True with no errors; on a
      mismatch answers False with one `TContractError` (path, contract, rule,
      detail)
- [x] **Implement**: `TContractError`, `TContractErrors`, `TContractLimits`
      (`MaxDepth` 64 default, `MaxErrors`, `MaxPatternInput` 4096 default)
- [x] **Implement**: `Check` — a `case C.Kind of` **exhaustive** (the compiler
      enforces it under `-Sew`), descending with the path
- [x] **Test**: a nested failure's path reads `a.b[2].c`
- [x] **Test**: `MaxDepth` on a deep value answers `ctDepth`, no stack overflow;
      `MaxErrors` caps the list
- [x] **Test**: `CheckToSerializable` → `JsonEncode` is the expected JSON text
      (assert the text)
- [x] **Implement**: `CheckToSerializable`

### Phase 3 — containers

- [x] **Test** / **Implement**: `ArrayOf` (per-item)
- [x] **Test** / **Implement**: `Tuple` (exact length, item i)
- [x] **Test** / **Implement**: `Record` (required present, extra key ignored, an
      optional field absent passes)
- [x] **Test** / **Implement**: `MapOf` (every pair; a non-string key refused)
- [x] **Implement**: `TContractField`
- [x] **Test**: `Record` with a duplicate field name raises `EContract` at build

### Phase 4 — the algebra

- [x] **Test** / **Implement**: `Union` — a value in any branch passes; a value
      in none reports **one error per branch**
- [x] **Test** / **Implement**: `Intersect`, `Complement`
- [x] **Test** / **Implement**: `Exclude`, `Extract` (sugar — build the
      composition; assert the resulting contract is the composition)
- [x] **Test** / **Implement**: `Discriminated(tag, branches)` — a branch
      selected by the tag field; a missing tag fails naming the tag
- [x] **Test**: `Union(A, A)` stays a two-branch union (no normaliser — SPEC
      decision 5)

### Phase 5 — refinements and recursion

- [x] **Test** / **Implement**: `Min`, `Max`, `MinLength`, `MaxLength`
- [x] **Test** / **Implement**: `Optional`, `Nullable`, `Default`
- [x] **Test** / **Implement**: `Define`, `Ref`, `Lookup`; a recursive type of
      depth 3 checks; an undefined `Ref` fails with `unknown contract '<name>'`
      (it is `ctNever`, not a crash)

### Phase 6 — formats (checks)

- [x] **Test** / **Implement**: `Format` + the seven names — `Json`, `Decimal`,
      `Uuid`, `Date`, `DateTime`, `Time`, `Email` — each accepting a good string
      and refusing a bad one
- [x] **Test**: an unknown format name fails with `unknown format '<name>'`
- [x] **Test**: `Json` with a sub-contract — the text parses AND the parsed
      value matches the sub-contract

### Phase 7 — regex (`Pattern`)

- [x] **Test**: FPC's `regexpr` is on the unit path and links in this project's
      build (a probe in the unit's test: `TRegExpr.Create` + `Exec`)
- [x] **Test** / **Implement**: `Pattern(contract, regex)` — a good text matches,
      a bad one fails with rule `pattern`, and the match is a **full** match
      (`^`/`$` implied)
- [x] **Test**: an invalid regex raises `EContract` at BUILD time, not on the
      check
- [x] **Test**: text longer than `MaxPatternInput` fails with rule `pattern`
      instead of running the pattern; a compiled pattern is cached on the node
      (assert the count of compiles, not a timing)

### Phase 8 — coercion

- [x] **Test** / **Implement**: `Coerce` — text `"42"` → `vkInt64(42)` for
      `Int64`; `"3.5"` → `vkDouble`; the postcondition: a successful `Coerce`
      passes `Check`
- [x] **Test**: a failed coercion leaves `AOut` untouched and reports
- [x] **Test** / **Implement**: `ctFormat(Json)` coerces to the parsed value the
      sub-contract describes (the one kind-changing coercion)
- [x] **Test** / **Implement**: `Record` coercion + `Default` for an absent
      field (and `Default` never fires on `Check`); `Array`/`Tuple`/`Map` recurse
- [x] **Test** / **Implement**: `Union` coercion tries branches in order, first
      that coerces wins; `Discriminated` picks by tag
- [x] **Test**: a refinement coerces the operand then checks it — a coercion
      that would violate the constraint fails; `Complement`/`Intersect` are pure
      gates

### Phase 9 — the contract as data (its TEXT form)

- [x] **Test** / **Implement**: `ContractToSerializable` — every kind round-trips
      through `ContractFromSerializable`; assert the JSON text
- [x] **Test**: a nested record-with-union-with-pattern round-trips
- [x] **Test**: a `Ref` stays a NAME and resolves once its target is `Define`d
- [x] **Test**: an unknown kind / a missing `of` / an invalid regex fails the
      parse with an error (not an exception)
- [x] **Test**: a document declaring the same contract twice is the same
      contract (`Define` re-bind); the parse is bounded by `TContractLimits`

### Phase 10 — the dataframe bridge (the frame is NOT edited)

- [x] **Test** / **Implement**: `ColumnKindOf` — a scalar contract maps to the
      frame's `TColumnKind`, an unsupported contract to `ckAny`
- [x] **Test** / **Implement**: `TFrameGate.Match` returns a `TRowPredicate` that
      `TDataFrame.Filter` consumes as-is. (NOT a bare `RowPredicateFor`: a
      `TRowPredicate` is `of object`, so it needs the gate object to point at.)
- [x] **Test** / **Implement**: `CheckRow` on a row (`vkMap`) — the shape of a
      result set; a column the row omits is a failure
- [x] **Test**: the whole bridge in one test against a LIVE query — a frame
      built from a query's rows, a `TFrameContract`, a row that conforms and a
      row that does not (`TPgLiveTest.AQueryResultIsCheckedAgainstAFrameContract`:
      the kinds agree, `CheckRow` passes a real row and refuses a wrong contract,
      and `TFrameGate.Match` through `TDataFrame.Filter` keeps one of two rows)

### Phase 11 — gate and close-out

- [x] **Mutation checks** (each MUST fail a named test) — all five run by hand
      and all five caught:
      `MaxLength` off by one -> `MinLengthAndMaxLengthBoundALength`;
      a `Union` reporting only one branch -> `UnionReportsOneErrorPerBranch` +
      `UnionOfAWithItselfStaysTwoBranches`;
      a path that drops the index -> `ArrayChecksEveryItem` +
      `ANestedFailurePathNamesTheFieldAndIndex`;
      a `Record` accepting a missing required field ->
      `RecordRequiresItsFieldsAndIgnoresExtraKeys` +
      `DefaultFiresOnlyOnCoerceNotOnCheck`;
      a `Pattern` matching a substring (the `^(?:...)$` anchors dropped) ->
      `PatternMatchesTheWholeText`
- [x] **Architecture**: `src/validation` uses `support` (index 1) only —
      `make check`'s architecture gate stays green (and `TestArchitecture` proves
      the edge is legal)
- [x] **Leak gate**: `make test-leak` green (no allocation on a passing check)
- [x] **Run**: `make check` (all gates)
- [x] **Docs**: mark the SPEC diverged where the implementation differed
      (`RecordC`, not `Record` — `record` is a reserved word)

## Dependencies & Ordering

### Must Complete Before Starting

- Phase 1 (the arena + the scalars) before everything — nothing compiles without
  `TContractRegistry`.
- Phase 2 (`Check` + the error list) before the containers (§ they recurse into
  it).

### Can Be Done in Parallel

- The formats (Phase 6) and the algebra (Phase 4) are independent once
  `Check` exists.
- Phase 9 (text form) after Phase 5 (`Ref`) — the wire form needs `Ref`.

### Critical Path

1. node arena + scalars → 2. `Check` + errors → 3. containers → 4. algebra →
5. refinements + recursion → 6. formats → 7. `Pattern` → 8. `Coerce` →
9. text form → 10. the frame bridge → 11. gate

## Files to Create/Modify

### New Files

```
src/validation/Wirthy.Contract.pas
src/validation/Wirthy.Contract.Test.pas
```

### Modified Files

```
tests/WirthyTests.pas     (add the colocated test unit to uses)
```

**NOT modified:** `src/support/Wirthy.DataFrame.pas` (decision 2 — the bridge
lives in validation), and no `TSerializable` change (decision 3 — formats are
not kinds).

## Success Criteria

- [x] All tasks above checked
- [x] Every acceptance criterion in `FEATURE.md` maps to a passing test
- [x] `make check` passes — tests, leak gate, the architecture gate
- [x] `TestArchitecture` green, and the `validation → support` edge is the only
      new one
- [x] No callbacks in a contract (decision 13); no new `TSerializableKind`
      (decision 3); the frame untouched (decision 2)

## Notes & Considerations

- **The exhaustive `case` is the tool**: `-Sew` makes an unhandled
  `TContractKind` a compile error, so `Check` and `Coerce` cannot silently miss a
  kind. Every new kind adds two arms — that is the cost of a new kind, and it is
  the reason decision 3/13 refuse new things so readily.
- **The `Pattern` ceiling is stated, not hidden**: TRegExpr has no step budget.
  `MaxPatternInput` is the only bound. If a profile ever shows a pattern on a hot
  path, the upgrade is a different engine — not a bigger cap.
- **`Coerce` is a second walk**, and the postcondition (`Coerce` → `Check`) is
  what makes it testable: every coercion test can assert both.
- **The `text form` is what makes "configurable as data" literal** — a contract
  from `config.toml`, from another process, or stored beside a table is the same
  value.
- **Not in v1**: coercion beyond formats (a decimal string to a number), a
  contract → SQL DDL, a contract → JSON Schema export, cross-field rules (a
  library-owned `TContractKind`, not a callback), a step budget for regex.

## Landing notes — the divergences from the SPEC, as built

Recorded because the SPEC is the contract and these are where the code (rightly)
left it:

1. **`RecordC`, not `Record`** — `record` is a reserved word in Pascal. The
   constructor is `RecordC`. (Also in the SPEC's Contracts block.)
2. **`TFrameGate` replaces the bare `RowPredicateFor`** — `TRowPredicate` is
   `function(...): Boolean of object`, a method pointer, so a function returning
   one would return a dangling `Self`. `TFrameGate.Create(FC, report)` /
   `Gate.Match` / `Gate.Free` is the object. `F.Filter(Gate.Match)` with **no
   change to `TDataFrame`** (decision 2).
3. **`TFrameContract` carries its `Registry`** — a compiled `Pattern` index is
   per-registry (`FPatterns`), so a check on a *fresh* registry indexed into an
   empty array (`ERangeError`, caught by the bridge test). `CheckRow` and the
   gate check on `AFrame.Registry`.
4. **`JsonOf(sub)` is a separate constructor** — the SPEC's `Json` format with a
   sub-contract is `JsonOf(ASub)` (the node has TWO children: the text operand
   and the sub-contract). `Format(Text, 'Json')` is the parse-only case.
5. **The bridge is its own unit** (`Wirthy.Contract.Frame.pas`) — the core
   passed decision 12's split threshold (2,542 lines).

Two FPC traps the build cost time on, worth carrying:

- **`{$POINTERMATH ON}`** is required to index a typed pointer (`Kids[I]`).
- **A class method named `Format` shadows `SysUtils.Format`** inside the class
  body — qualify every RDI call. And **a narrow `case K of ctA..ctD:` over the
  enum is a `-Sew` error** ("does not handle all possible cases") — use if/else.
- **A Pascal `{ }` comment does not nest** — a JSON shape inside one ended it.

The mutation checks (Phase 11) each failed a named test: `MaxLength` off by one;
a `Union` reporting one branch; a path dropping the array index; a `Record`
accepting a missing required field; a `Pattern` unanchored. All restored; only
the tests were kept.
