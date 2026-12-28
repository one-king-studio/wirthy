# Feature: Validation (contracts — the runtime schema)

**Status:** done — `src/validation/Wirthy.Contract.pas` + `Wirthy.Contract.Frame.pas`
(57 tests), the live-query bridge test in `tests/TestPgLive.pas`, `make check`
green at 1550. See `Validation_v1.DONE.md`.
**See:** `docs/features/Validation/Validation_v1.SPEC.md` — the design.

## Overview

A **contract** is the runtime schema of a `TSerializable` value. It says what
shape a value must have, and it can check it. A contract is **data, not code**:
you build one at runtime, compose it with others, name it, and check any value
against it. There is no code generation and no static type — the systems this
framework talks to (a database column, a JSON payload, a message) do not have a
schema you could have compiled against.

**This is the validation library, and validation IS the runtime typing**
(decision 23 in `docs/features/Data_Frame/DataFrame_v1.SPEC.md`, the operator's
ruling of 2026-12-24): the contract is the only place where "what kind of value
is this?" and "is this value acceptable?" are answered — the same object answers
both.

It **is not a feature of the dataframe.** The dataframe *leverages* it: a
dataframe column can carry a contract as **metadata**, and nothing is checked
until someone asks. In the other direction the dependency is one-way —
`src/validation` uses `src/support`; the frame never knows a contract exists
(SPEC decision 2).

The influence is **protobuf's schema**, without its code generation: a protobuf
`.proto` is a contract that *generates* typed code; this one is a contract that
*describes and checks*. A statically generated interface would be wrong here,
because the shapes we work with are discovered at run time — a query result's
columns, a JSON body's keys.

## Problem Statement

There is no place in the tree to say "this value must be an integer between 1
and 100" or "this text is a decimal", and no place to say "this is the shape of
a row".

1. **The value model has no schemas.** `TSerializable` is a variant record —
   null/bool/int64/double/bytes/array/set/map/push — with **no notion of what a
   value is for**. A `TSerializable` value is whatever it is.
2. **A column kind is a storage label, not a check.** `TDataFrame` has
   `TColumnKind` (`ckAny`, `ckInt64`, `ckDouble`, `ckText`, `ckBool`) — but
   `AddRow` takes whatever it is given; a wrong kind is discovered by a reader
   failing later, or never. There is no way to say "a non-null string of at
   least 8 characters".
3. **Every boundary hand-writes its checks.** An application validating a
   request body or a database row writes `if ... then` per endpoint — which is
   the one thing `docs/guidelines/ponytail.md` calls out as not to be
   hand-rolled ("input validation at trust boundaries").
4. **The database result has no description.** A query returns rows as
   `TSerializable` maps. Nothing can say "this result is (id: int64, name:text)"
   or gate a result that does not conform.

**Rung 1 of the Ponytail ladder, asked honestly:** does this exist already? No —
there is no validator, no schema of any kind, no `src/validation` unit (the
directory holds only a `.gitkeep`). Does it need building? Yes: the framework
ships no package manager, so the application has nowhere else to get one, and
its value is the integration with *this* value model.

**Rungs 2–6:** the pieces all exist. `TSerializable` and `TArena` are the value
and its lifetime; `ValueNext` walks an aggregate; `TJsonLimits` is the shape a
bounded checker takes; `Wirthy.Json.JsonDecode` is how a JSON string is turned
into a value for the JSON format. Nothing is vendored and nothing new is
invented except the contract algebra itself.

## Goals

- **A contract is a runtime value** — built with fluent composition, named, and
  checkable against any `TSerializable`.
- **One thing, two uses** (decision 23): the contract *is* the type and the
  validation. A value's kind is what its contract says.
- **Composable algebra** — union, intersection, exclusion, extraction,
  complement, discriminated union, tuples, records with optional properties,
  maps, arrays, literals, enums, recursion (a registry of named contracts).
- **Structured failures** — a failed check answers data, not an exception: a
  path, the contract, the rule, a detail — encodable with the existing codecs so
  a 400 response is free.
- **Formats are not new value kinds** — decimal, JSON, date/time, uuid, email
  are *formats* (a string plus a check), not additions to `TSerializable` (SPEC
  decision 4). A new kind is only justified when a codec needs round-trip
  fidelity or arithmetic needs semantics.
- **The dataframe can carry contracts as metadata** and check them only when
  asked — on explicit validation, on inserting, on extracting.
- **Only dependency: `TSerializable`** (and the `support` library that holds it).

## Non-Goals

- **No code generation and no statically typed records.** The operator was
  explicit: interfaces are not generated, because the shapes are runtime.
- **No new `TSerializable` kinds for formats.** JSON, decimal, datetime, uuid
  are contracts over strings, not kinds.
- **No caller-supplied callbacks in a contract.** A `Where(fn)` was proposed and
  **removed** (2026-12-27): validation must be configurable **purely as data**, so
  a shape is a regex (`Pattern`) or a named format, not a function. A new
  capability is a new contract constructor in the library.
- **No query planner, no index, no SQL DDL/migrations.** A contract describes a
  value; it does not decide how to compute one.
- **No expression DSL and no parsing of rule strings.** Contracts are composed
  programmatically.
- **No RTTI.** `ROADMAP.md` measured it: ~443 KB and it cannot enumerate record
  fields in FPC 3.3.1 at all.
- **Not a request parser, not a form builder, not a template engine.**

## User Stories

- As an application developer, I want to describe a request body as a contract,
  so that a bad request is refused at the boundary with a message naming the
  field.
- As an application developer, I want to describe the shape of a database result
  column by column, so that a result that does not conform is caught rather than
  read wrongly.
- As an application developer, I want to say "a decimal" and "a JSON document"
  and "a uuid" without inventing a new value type, so that they behave everywhere
  a string behaves.
- As an application developer, I want to compose contracts — optional fields,
  unions, a discriminated union on a type tag — so that a one-of shape is
  expressible.
- As a data-pipeline author, I want a dataframe column to carry a contract as
  metadata, with nothing checked until I ask for it.
- As a test author, I want a contract check to be a unit test over a value, no
  socket and no database.

## Acceptance Criteria

### Functional Requirements

- [ ] **Scalars**: `Any`, `Null`, `Never`, `Bool`, `Int64`, `Double`, `Text`,
      `Bytes`, `Literal`, `Enum`.
- [ ] **Containers**: `Array` of a contract; `Tuple` of fixed contracts;
      `Record` of named fields (each required or optional); `Map` of a key
      contract and a value contract.
- [ ] **The algebra**: `Union`, `Intersect`, `Exclude`, `Extract`, `Complement`
      (`Not`), `DiscriminatedUnion` (a union keyed by a tag field), and
      **recursion** through a registry of named contracts (`Define`/`Ref`).
- [ ] **Refinements**: numeric `Min`/`Max`, `MinLength`/`MaxLength`,
      `Format` (a named format), `Pattern` (a **regex**), `Optional`, `Nullable`.
- [ ] **Formats** are named checks over `Text`/`Bytes` — `Json`, `Decimal`,
      `Date`, `DateTime`, `Time`, `Uuid`, `Email` — and a JSON contract that
      describes the *parsed* value is expressible (a JSON string plus a contract
      for what it parses to).
- [ ] **Coercion**: a contract converts as well as checks — a text `"42"` to
      `Int64`, a JSON text to the value it describes, a decimal normalised — and
      a successful coercion is guaranteed to pass `Check`.
- [ ] **A check answers data**: `Boolean` for "matches", and a list of
      `TContractError` (path, contract, rule, detail) for what failed; the list
      encodes to a `vkArray` of `vkMap`s for `JsonEncode`.
- [ ] **A contract has a text form** — `ContractToSerializable` / `ContractFromSerializable`
      round-trip every kind, so a contract can be written to JSON, stored, or read
      from a config file. A `Ref` travels as a **name** (recursion is expressible
      on the wire); a bad regex fails the parse; **no code travels in the text**.
- [ ] **A registry** owns the contracts, interns them by name, and is the arena
      a composed contract lives in.
- [ ] **A dataframe column can carry a contract as metadata**, and checking
      happens ONLY when asked — an explicit check, an insert (ingest), or an
      extract (read out). Nothing is checked by `AddRow` implicitly.
- [ ] **A failure names where** — path (`items[3].price`), contract name, rule,
      detail — and checking does not stop at the first failure.

### Non-Functional Requirements

- [ ] **Only dependency: `TSerializable`** (`src/validation` uses `src/support`).
- [ ] **Value-testable**: every operator is a unit test over a value; no socket,
      no reactor, no database.
- [ ] **No allocation on a passing check**; an error allocates only its strings,
      and only on failure.
- [ ] **Bounded** — depth and error-count limits, as `TJsonLimits` does.
- [ ] `make check` green, including the leak and architecture gates.

## Constraints

- **The one-way rule.** `src/validation` is index 11 and may use `support`
  (index 1) and the libraries above it; `src/database` (13) and `src/http` (17)
  may use it; it may never use them. **The frame cannot use it** — so the
  contract is never a field of a `TDataFrame`.
- **No map lookup in the value model.** A record field is matched by walking a
  `vkMap`'s pairs with `ValueNext`; a column by its ordinal.
- **The arena rule.** `TSerializable` does not remember its arena — an error
  string lives in a caller-supplied arena.
- **`-Sew` is on** — every `case` over a `TSerializableKind` is exhaustive.

## Dependencies

### Internal

- `src/support/Wirthy.Serializable.pas` — `TSerializable`, `TArena`,
  `ValueNext`, `ValueIsAggregate`.
- `src/support/Wirthy.Json.pas` — for the JSON format (a string must parse).
- `src/support/Wirthy.DataFrame.pas` — **the consumer, not a dependency of the
  contract model**: the sheet maps a contract to a `TColumnKind` and a
  `TRowPredicate`.
- `docs/features/Data_Frame/DataFrame_v1.SPEC.md` **decision 23** — the ruling.

### External

- None.

## Risks

- **Risk: the algebra outruns the checker** (TypeScript-grade conditional and
  mapped types). Mitigation: SPEC § *What the operators mean* defines every
  operator as membership over a value, not as type-level reduction — `Exclude`
  is `A ∩ ¬B`, `Extract` is `A ∩ B`. No type normalisation is computed.
- **Risk: error quality collapses in a union** ("nothing matched"). Mitigation:
  a union reports per-branch failures — the SPEC carries the shape of a union
  error.
- **Risk: the frame gets a schema it should not own.** Mitigation: option B —
  `TFrameContract` lives in `src/validation`, the frame is untouched, and the
  one-way gate keeps it that way.
- **Risk: the check lands on a hot read path.** Mitigation: metadata until
  asked; the gate is a boundary (ingest, extract, explicit check), never a
  `Cell`/`Sum` read.
- **Risk: scope creep into a form builder / request parser.** Mitigation: the
  non-goals are named.

## Out of Scope

Code generation, statically typed records, a query planner, an index, SQL DDL
or migrations, an expression DSL, rule-string parsing, request parsing, and i18n
of messages. **Regex and coercion are IN scope** (2026-12-27): a pattern is a
string and a coercion is the library's own per-format function, both data.
**Callbacks are OUT** — a contract carries no function pointer.

## Future Considerations

- **Coercion beyond formats** — a decimal string to a number, a date to a
  timestamp; v1 coerces the formats only.
- **A contract → SQL DDL or a migration** — a contract describes a value; the
  database row that stores it is a separate driver concern.
- **A contract → JSON Schema export**, so a contract can be published.
- **Contract-typed frame columns** — a frame column's comparator that knows a
  decimal (today `CmpCells` compares text bytewise, so a decimal column sorts
  `"10"` before `"9"`; that is the ceiling until an arithmetic consumer exists).
- **Cross-field rules as a contract kind** (decision 13 means it must be a
  library-owned constructor, not a callback), e.g. `FieldCompare('end', 'gt', 'start')`.
- **A step budget for regex** — TRegExpr has none; `MaxPatternInput` is the
  bound v1 has.

## Notes

**The ruling this feature acts on.** The operator, 2026-12-24:

> My thoughts on static typing is to leverage **Validation as a sort of runtime
> typing** to avoid having to define a statically typed record that needs
> conversion.

Recorded 2026-12-26 as decision 23 in the DataFrame SPEC, amending its decision
4 (a kind is not "just a label") and 13 (the rule set is the schema-like
object). **The operator's 2026-12-26 framing is broader than that decision
recorded**: contracts are a library of their own, the dataframe only a consumer.
That is this document's premise.

**The four decisions taken 2026-12-26** (operator, in answer to four questions):
1. **Option B** — the frame never knows about contracts; validation maps a
   contract to a `TColumnKind` and a `TRowPredicate`.
2. **Format only** — JSON, decimal, datetime, uuid are formats, not new
   `TSerializable` kinds.
3. **Aim for all of the algebra** — unions, intersections, exclusions,
   extraction, complements, discriminators, tuples, recursion.
4. **Yes** — failures are `TSerializable`-shaped and encodable.

**ICE:** Impact 8, Confidence 7, Ease 5 — the model is the value model it checks
and every piece it composes already exists; the work is the algebra and the
error quality.
