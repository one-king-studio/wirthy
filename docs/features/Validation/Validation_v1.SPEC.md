# Component Specification: Validation (contracts) v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** done — implemented in `src/validation/Wirthy.Contract.pas` and
`src/validation/Wirthy.Contract.Frame.pas`.
**Unit:** `src/validation/Wirthy.Contract.pas` (index 11), beside no other wirthy
library but `support`.

## Purpose

The **contract**: a runtime description of a `TSerializable` value's shape,
composable, named, and checkable. One object answers "what is this value?" and
"is this value acceptable?" — the runtime typing and the validation being the
same thing (FEATURE, decision 23).

A contract is **data**. Nothing is generated, nothing is a static type. The
library owns the contracts, their composition, the registry that names and
interns them, the check, and the structured failures.

## Settled decisions

| # | Decision | Value |
| --- | --- | --- |
| 1 | **A contract is a value, not a class hierarchy** | A contract is a record — a kind tag plus a reference into an **arena-owned node**. Every constructor answers a `TContract`, so a contract is copyable and compose without ownership questions. A node is immutable once built. |
| 2 | **The frame never knows about contracts** (operator, 2026-12-26 — option B) | `src/support` is index 1 and cannot use `src/validation` (index 11). So a `TDataFrame` column **does not** hold a contract. `src/validation` maps a contract to a `TColumnKind` + a `TRowPredicate` a frame consumes; a "frame contract" (`TFrameContract`) is validation's own type, not the frame's. Today's `TColumnKind` stays a storage/arithmetic label. |
| 3 | **Formats are not value kinds** (operator, 2026-12-26 — format only) | A new `TSerializableKind` is justified only when a codec needs round-trip fidelity or arithmetic needs semantics (`FEATURE`, *Goals*). JSON, decimal, date/time, uuid, email are **formats**: a `Text`/`Bytes` contract plus a check. `TSerializableKind` is unchanged. |
| 4 | **Failures are data** (operator, 2026-12-26 — yes) | A check answers `Boolean` and appends to a list of `TContractError` (path, contract, rule, detail) — no exception, and the list encodes to `vkArray` of `vkMap` for `JsonEncode`. |
| 5 | **The algebra is membership over values, not type-level reduction** | Every operator is defined by whether a value is in it. `Exclude(A,B)` = `A ∩ ¬B`; `Extract(A,B)` = `A ∩ B`; `Complement(A)` = values not in `A`. Nothing normalises a union or a record. (This is what makes TypeScript-grade operators expressible without a type theory.) |
| 6 | **The registry is the arena and the namespace** | `TContractRegistry` owns the node arena, interns by name, and is the owner of every composed contract: a check reads, a build writes. `Define(AName, AContract)` is how the same contract is built twice; `Ref(AName)` is how a recursive type exists. |
| 7 | **A pattern IS data — a regex** (amended 2026-12-27) | **Regex is supported**: FPC bundles `regexpr` (TRegExpr, Sorokin's Delphi-compatible engine, dual-licensed including LGPL+static-linking) and it is on the compiler's own unit path — verified: it compiles and runs under this project's flags. `Pattern(regex)` is a `Text`/`Bytes` refinement, so a shape stays **data**. It **replaces** the `Where` callback (see decision 13). A named `Format` is still a check the library writes (`Json`, `Decimal`, `Date`, `DateTime`, `Time`, `Uuid`, `Email`). **The ceiling:** TRegExpr is a backtracking engine with **no step budget**; a catastrophic pattern can be slow, so `Pattern` is bounded by `TContractLimits.MaxPatternInput` (default 4096) — text longer than that is a check error, not a hang. A compiled pattern is cached on the contract's node (compiled once, reused), and a bad pattern is a **build** error (`EContract`), not a value error. |
| 8 | **Bounded like `TJsonLimits`** | A check takes `TContractLimits` — `MaxDepth`, `MaxErrors`. Depth exceeded is an error, not a stack overflow; `MaxErrors` caps the failure list so a wide mismatch cannot grow without bound. |
| 9 | **Path is a value, built on the way down** | A path is an array of steps (field name / index) as text, `a.b[3].c`. It is built once per descent and only formatted on failure. |
| 10 | **Contracts COERCE as well as check** (amended 2026-12-27) | A contract has two directions: **check** (`Check`, no value change) and **coerce** (`Coerce`: a value in, a value out — the converted shape plus a report). A text that holds `"42"` and a `Int64` contract coerce to `vkInt64(42)`; a text that holds `{"a":1}` and a `Json`-format contract whose sub-contract says `<record a:int64>` coerce to the parsed record; a decimal string coerces to a validated decimal string normalised (leading `+` dropped, `.5` → `0.5`). **Coercion never invents a value**: it either produces a value matching the contract and reports success, or reports the failure and leaves the output untouched. A `Default` supplies a missing field on coercion (a record field absent → the default), never on a pure check. Formats therefore have BOTH directions: a `Formatter` parses and a `Validator` gates. A coercion that succeeds is guaranteed to pass `Check` (the coercion's postcondition). |
| 11 | **The dataframe gate is a boundary, not a read path** | Nothing is checked by `AddRow`, `Cell`, `Sum` or `Filter`. Checking is explicit: `Check`, or on an **insert** (the `TFrameContract` check before a frame's rows are built), or on an **extract** (the check after a value is read out). `ponytail` ceiling: a per-cell check on 12.8M cells would dwarf the 808M rows/s scan. |
| 12 | **A single library, two units if it grows** | `src/validation` is the slot (`architecture.md`: "rules, validator"). v1 is one unit — `Wirthy.Contract.pas`. Split when one file exceeds ~1,200 lines. |
| 13 | **`Where` is GONE; configuration stays data** | The operator, 2026-12-27: *"Ultimately validation should be configurable purely as data and the need to have a `Where` callback will make this antithetical."* So the `Where(fn)` operator and its `TContractTest` callback type are **removed**. A contract is expressible **without calling code**: `Pattern` (regex, decision 7) covers a shape, `Format` a named check, and coercion a conversion. If something truly cannot be expressed, it is a **new `TContractKind` + constructor** in the library, not a callback on the contract. (Rationale: a callback in a contract means a contract can only be **built in the program that wants it** — so it cannot be sent, persisted, compared, or produced from a config file. Data contracts are data.) |
| 14 | **A contract has a TEXT form** (2026-12-27 — "fully document and spec") | "Configurable purely as data" means a contract must be **writable and readable**: `ContractToSerializable` (a `vkMap`, so `JsonEncode` makes a document of it) and `ContractFromSerializable` (a `TSerializable` → a contract in a registry, `False` + errors on a bad document). Every kind round-trips. **A `Ref` is a NAME on the wire** (so a recursive type is expressible before its target exists); a **bad regex is a failure of the parse**; and **no code ever travels in the text** (the whole point of decision 13). Bounded by `TContractLimits`. No JSON parsing here — the caller decodes, because `src/validation` keeps its one dependency. |

**On decision 1, the ceiling and upgrade path, as the ladder requires:** a
record-plus-node is the cheapest thing that composes without ownership
bookkeeping; a class hierarchy would allocate a TObject per operator and make
every composition a question of `Free`. If a profile ever shows the check in a
hot path, the upgrade is a flattened node (one array of children instead of a
`array of TContract` in each node) — internal, invisible to a caller.

## Contracts

```pascal
unit Wirthy.Contract;
{ Runtime contracts over TSerializable. Pure: no codec, no socket, no database.
  One dependency: Wirthy.Serializable. }

type
  { The stable tag of what a contract is. Two contracts of the same kind with
    the same parameters are the same contract; two of different kinds are not. }
  TContractKind = (
    ctAny, ctNull, ctNever,
    ctBool, ctInt64, ctDouble, ctText, ctBytes,
    ctLiteral, ctEnum,
    ctArray, ctTuple, ctRecord, ctMap,
    ctUnion, ctIntersect, ctComplement, ctDiscriminated,
    ctRef,
    ctMin, ctMax, ctMinLength, ctMaxLength, ctFormat, ctPattern,
    ctOptional, ctNullable, ctDefault);

  { One step of a path, as text: a field name, or a bracketed index. }
  TContractPath = array of string;

  { ONE FAILURE. Answers the four things a caller can act on: WHERE (path), WHAT
    (the contract's name, or '-'), WHICH RULE, and the detail. }
  TContractError = record
    Path: TContractPath;
    Contract: string;     { the contract's name, or '' for an anonymous one }
    Rule: string;         { the operator: 'int64', 'min', 'union', 'format' }
    Detail: string;       { 'expected int64, got vkBytes' }
  end;

  { The list a check appends to. The caller owns it; the errors are copies of
    strings the caller owns too - nothing here is arena-managed, because an
    error list outlives the arena that produced the value. }
  TContractErrors = array of TContractError;

  { The bounds of a check (decision 8). }
  TContractLimits = record
    MaxDepth: Integer;    { nesting; DefaultContractLimits = 64 }
    MaxErrors: Integer;   { cap on collected failures; 0 = no cap }
    { The longest text a Pattern regex will be run against (decision 7). TRegExpr
      is a backtracking engine with no step budget; past this length a Pattern
      check FAILS (rule 'pattern') rather than risk a catastrophic match. 0 = the
      library default (4096). }
    MaxPatternInput: Integer;
  end;

  { A CONTRACT. Two words: what it is, and where its node is (nil for a
    parameterless kind). Copyable, comparable, and never owned by a caller. }
  TContract = record
    Kind: TContractKind;
    Node: PContractNode;   { arena-owned; nil for a leaf kind }
  end;

  { The registry: the arena, the namespace, and the interner (decision 6). }
  TContractRegistry = class
  public
    constructor Create;
    destructor Destroy; override;

    { ---- the scalar leaves ---- }
    function Any: TContract;
    function Null: TContract;
    function Never: TContract;
    function Bool: TContract;
    function Int64: TContract;
    function Double: TContract;
    function Text: TContract;
    function Bytes: TContract;

    { ---- literals and enumerations ---- }
    function Literal(const AValue: TSerializable): TContract;
    function Enum(const AValues: array of TSerializable): TContract;

    { ---- containers ---- }
    function ArrayOf(const AItem: TContract): TContract;
    function Tuple(const AItems: array of TContract): TContract;
    { RecordC, not Record: `record` is a reserved word in Pascal. }
    function RecordC(const AFields: array of TContractField): TContract;
    function MapOf(const AKey, AValue: TContract): TContract;

    { ---- the algebra (decision 5) ---- }
    function Union(const ABranches: array of TContract): TContract;
    function Intersect(const ABranches: array of TContract): TContract;
    function Complement(const AOf: TContract): TContract;
    { Exclude and Extract are SUGAR with no kind of their own: Exclude(A, B)
      builds Intersect(A, Complement(B)); Extract(A, B) builds Intersect(A, B).
      The contract returned is indistinguishable from the composition. }
    function Exclude(const ABase, AWithout: TContract): TContract;
    function Extract(const ABase, AFrom: TContract): TContract;
    function Discriminated(const ATag: string;
      const ABranches: array of TContract): TContract;

    { ---- refinements; they return the SAME kind, tightened ---- }
    function Min(const AC: TContract; AValue: Int64): TContract;
    function Max(const AC: TContract; AValue: Int64): TContract;
    function MinLength(const AC: TContract; AValue: Integer): TContract;
    function MaxLength(const AC: TContract; AValue: Integer): TContract;
    function Format(const AC: TContract; const AName: string): TContract;
    { A REGEX over text - pure data, no callback (decision 7, 13). The pattern
      is compiled once, on the contract's node, and reused. An invalid pattern is
      a BUILD error (EContract), not a value failure. The check is a FULL match
      (the library anchors ^...$ for you); input longer than
      TContractLimits.MaxPatternInput is a failure, not a hang. }
    function Pattern(const AC: TContract; const ARegex: string): TContract;
    function Optional(const AC: TContract): TContract;
    function Nullable(const AC: TContract): TContract;
    function Default(const AC: TContract; const AValue: TSerializable): TContract;

    { ---- names, and recursion ---- }
    { Declare a named contract. Returns the contract, now carrying AName in its
      errors. A duplicate name replaces (a re-declare is a re-bind, not an error). }
    function Define(const AName: string; const AC: TContract): TContract;
    { A reference to a named contract - the only way a contract names itself. }
    function Ref(const AName: string): TContract;
    { The registry's answer for a name, or ctNever for an undefined one. }
    function Lookup(const AName: string): TContract;

    { ---- the check ---- }
    { True when AValue matches. Every failure is appended to AErrors - never
      raises, never stops at the first. }
    function Check(const AC: TContract; const AValue: TSerializable;
      const ALimits: TContractLimits; out AErrors: TContractErrors): Boolean;
    { The same, into a caller's arena as an encodable JSON-able list. }
    function CheckToSerializable(const AC: TContract; const AValue: TSerializable;
      AArena: PArena; const ALimits: TContractLimits): TSerializable;

    { ---- the COERCE (decision 10) ---- }
    { A value in, a value out: convert AValue to the shape AC describes, and
      report. Returns True when the coercion produced a value that matches AC -
      the postcondition: a successful Coerce always passes Check. On failure,
      AErrors says why and AOut is AValue unchanged (never a half-built value).
      ADefault supplies a missing record field; it never fires on Check. }
    function Coerce(const AC: TContract; const AValue: TSerializable;
      AArena: PArena; const ALimits: TContractLimits;
      out AOut: TSerializable; out AErrors: TContractErrors): Boolean;
  end;
```

### The field

```pascal
  { One field of a Record: a name and a contract. Optionality is carried by
    Optional(contract) on the contract itself, so there is one place to say it. }
  TContractField = record
    Name: string;
    Contract: TContract;
  end;
```

**There is no callback on a contract** (decision 13 — `Where` was removed on
2026-12-27). A contract must be **data**: it can be compared, sent, persisted,
built from a config file, and composed in a different process from the one that
defined it. An escape hatch in the library is therefore a new
`TContractKind` + constructor, never a function pointer in the contract.

### A contract as data — its TEXT form (decision 14)

If a contract is data, it must be **writable and readable**: a contract you
cannot write down is not configurable. So a contract has a text form —
`TSerializable` (and therefore **JSON**, through the codec that already exists)
— and the two functions that cross that boundary:

```pascal
  { A contract -> a TSerializable (a vkMap) in AArena. The value is the contract:
    its kind, its parameters, its children. Encode it with JsonEncode and it is
    a document; store it or send it. }
  function ContractToSerializable(const AC: TContract;
    AArena: PArena): TSerializable;

  { A TSerializable (a vkMap, or a JSON string already decoded) -> a contract in
    this registry. Returns False with an error list when the value is not a
    contract - an unknown kind, a missing parameter, a bad regex. }
  function ContractFromSerializable(const ASerializable: TSerializable;
    const ALimits: TContractLimits; out AContract: TContract;
    out AErrors: TContractErrors): Boolean;
```

**The shape** is a `vkMap` in the same style as the errors: a `kind` name, the
kind's own keys, and the children nested. Every kind round-trips.

```json
{ "kind": "record",
  "fields": [
    { "name": "id",    "contract": { "kind": "int64" } },
    { "name": "email", "contract": { "kind": "pattern", "of": { "kind": "text" },
                                     "regex": "^[^@]+@[^@]+$" } },
    { "name": "age",   "contract": { "kind": "nullable",
                                     "of": { "kind": "min", "of": { "kind": "int64" },
                                             "value": 0 } } }
  ] }
```

| Kind | Keys |
| --- | --- |
| any leaf (`any`, `null`, `never`, `bool`, `int64`, `double`, `text`, `bytes`) | `kind` |
| `literal` / `enum` | `kind`, `value` / `values` (a `vkArray`) |
| `array` | `kind`, `of` |
| `tuple` | `kind`, `items` |
| `record` | `kind`, `fields` — an array of `{name, contract}` |
| `map` | `kind`, `keys`, `values` |
| `union` / `intersect` | `kind`, `branches` |
| `complement` | `kind`, `of` |
| `discriminated` | `kind`, `tag`, `branches` |
| `ref` | `kind`, `name` |
| `min`/`max`/`minlength`/`maxlength` | `kind`, `of`, `value` |
| `format` | `kind`, `of`, `name` |
| `pattern` | `kind`, `of`, `regex` |
| `optional`/`nullable`/`default` | `kind`, `of` (+ `value` for `default`) |

**Three rules, and the reasons:**

1. **A `Ref` is a NAME, not a pointer.** `ContractFromSerializable` turns
   `{ "kind": "ref", "name": "node" }` into `Ref('node')` — which is what makes a
   recursive type expressible on the wire: a JSON document naming a contract that
   does not exist yet is legal, and resolves when the caller `Define`s it (the
   same rule as `ctRef` in memory).
2. **A bad regex is a build error, not a value error** — so
   `ContractFromSerializable` fails on `{ "kind": "pattern", "regex": "[" }` with
   the compile error, exactly as `Pattern` raises `EContract` in memory.
3. **No coercion functions in the text.** A coercion is the library's own per
   format (decision 10), so the text form never carries code — that is the whole
   point of decision 13.

**The parse is bounded** — `TContractLimits` applies (a deeply nested contract
document is not a stack overflow), and the text is a `TSerializable` the caller
already has, so **no JSON parsing happens here**: `JsonDecode` is the caller's,
which keeps `src/validation` free of a codec dependency beyond the existing one.

**This is what "configurable purely as data" means** (the operator, 2026-12-27):
a contract read out of a `config.toml`, a contract posted from another process,
a contract stored beside a table — all the same value through
`ContractFromSerializable`.

### The dataframe bridge (decision 2)

**In its own unit**: `src/validation/Wirthy.Contract.Frame.pas` — the contract
core passed decision 12's split threshold (2,542 lines).

```pascal
  { A FRAME CONTRACT: validation's own type, never a field of a TDataFrame.
    It is the shape of a result set - one contract per named column - and it
    answers the two things a frame needs: a kind for storage, a predicate for a
    gate.

    IT CARRIES THE REGISTRY its contracts were built in: a compiled Pattern
    lives in that registry's own list, so a check must run on the SAME one. }
  TFrameContract = record
    Registry: TContractRegistry;
    Columns: array of TFrameColumn;
  end;

  TFrameColumn = record
    Name: string;
    Contract: TContract;
  end;

  { Build a frame contract from parallel arrays - what a producer fills in. }
  function FrameContractOf(AReg: TContractRegistry; const ANames: array of string;
    const AContracts: array of TContract): TFrameContract;
  function FrameColumnContract(const AFrame: TFrameContract;
    const AName: string): TContract;

  { The storage label a frame's column would have. The contract does NOT own
    the resulting TColumnKind; it maps to it (decision 2). Walks through a
    refinement to its operand; an aggregate is ckAny. }
  function ColumnKindOf(const AC: TContract): TColumnKind;

  { THE GATE: a frame contract turned into the frame's own TRowPredicate.
    It is an OBJECT, not a bare function: TRowPredicate is `of object`, so a
    function returning one would return a dangling Self. }
  type
    TRowContractReport = procedure(const AError: TContractError) of object;
  TFrameGate = class
    constructor Create(const AFrame: TFrameContract; const AReport: TRowContractReport);
    function Match(const ARow: TRowView): Boolean;   { the TRowPredicate }
  end;

  { A check of a whole value against a frame contract: an insert (before rows
    are built) or an extract (after a value is read out). A column the row
    omits is a failure. }
  function CheckRow(const AFrame: TFrameContract; const ARow: TSerializable;
    const ALimits: TContractLimits; out AErrors: TContractErrors): Boolean;
```

**Two implementations corrections to this section, made while building it:**

1. **`RowPredicateFor(...): TRowPredicate` cannot be a bare function** —
   `TRowPredicate` is `function(const ARow: TRowView): Boolean of object`, a
   method pointer: it needs an object to point at. `TFrameGate` is that object
   (`Gate := TFrameGate.Create(FC, report); F.Filter(Gate.Match); Gate.Free;`).
2. **`TFrameContract` carries its `Registry`** — a compiled `Pattern` index is
   per-registry (`FPatterns`), so a check on a fresh registry indexed into an
   empty array (`ERangeError`). `CheckRow` and the gate check on
   `AFrame.Registry`.

### What the operators mean (decision 5)

| Operator | Membership |
| --- | --- |
| `ctAny` | every value |
| `ctNull` | `vkNull` only |
| `ctNever` | no value — the empty contract; a failed `Ref` is `ctNever` |
| `ctBool`, `ctInt64`, `ctDouble` | that `TSerializableKind` only |
| `ctText` | a string-shaped kind: `vkBytes`, `vkSimpleString`, `vkVerbatim`, `vkSimpleError`, `vkBlobError`, `vkBignum` — the SAME set the frame calls `ckText` (`KindOfValue`, `Wirthy.DataFrame.pas:443`) |
| `ctBytes` | the byte payload only: `vkBytes` (a blob, not text) — no validation of the bytes |
| `ctLiteral` | a value equal to the literal (kind AND content) |
| `ctEnum` | a value equal to one of the enum's members |
| `ctArray` | `vkArray` whose items each match the item contract |
| `ctTuple` | `vkArray` of exactly N items, item i matching its contract |
| `ctRecord` | `vkMap` with string keys; every required field present and matching; a key the record does not name is IGNORED (allows extra keys — "absent is null" is the frame's rule, not the record's) |
| `ctMap` | `vkMap` whose every pair matches key/value contracts (the open record) |
| `ctUnion` | in at least one branch; errors are **per branch** (below) |
| `ctIntersect` | in every branch |
| `ctComplement` | not in its operand |
| `ctDiscriminated` | one branch selected by a `vkMap`'s tag field |
| `ctRef` | the value is in the named contract (recursion, and the only way to name a type) |
| `ctMin`/`ctMax` | the operand AND, for numbers, within the range |
| `ctMinLength`/`ctMaxLength` | the operand AND the string/array/aggregate length within the range |
| `ctFormat` | the operand AND the named format holds (below) |
| `ctPattern` | the operand AND the text matches the contract's regex (a **full** match; over `MaxPatternInput` it fails with rule `pattern`) |
| `ctOptional` | a **record-field** modifier: the field may be absent. On a standalone value it is a no-op |
| `ctNullable` | the operand, or `vkNull` |
| `ctDefault` | the operand; `Check` requires the value present, `Coerce` supplies the default when the field is ABSENT (decision 10) |

### Formats (decision 3)

A format is a **named check over text**, not a kind — and it has **both
directions** since decision 10: a **check** (is this text valid?) and a
**coerce** (turn this text into the value the contract describes). v1's list:

| Format | Checks | Coerces (decision 10) |
| --- | --- | --- |
| `Json` | the text parses as JSON (`Wirthy.Json.JsonDecode`) and, if the contract carries a sub-contract, the parsed value matches it | the text, parsed to the value the sub-contract describes (the contract's sub-contract is the shape) |
| `Decimal` | an optional sign, digits, an optional fraction, an optional exponent — and it parses | normalised text: leading `+` dropped, `.5` → `0.5`, `5.` → `5` (no number: the frame sorts text bytewise, so `"10" < "9"` — the ceiling is in FEATURE *Future Considerations*) |
| `Uuid` | 8-4-4-4-12 hex, the version/variant nibbles well formed | lower-cased, hyphens normalised |
| `Date` | `YYYY-MM-DD`, a real calendar date | normalised `YYYY-MM-DD` |
| `DateTime` | `YYYY-MM-DDTHH:MM:SS` with an optional fractional part and an optional offset/Z | normalised to UTC (or kept with its offset — settled in the TODO) |
| `Time` | `HH:MM:SS` with an optional fraction | normalised `HH:MM:SS` |
| `Email` | the RFC 5322 *addr-spec* shape: one `@`, a non-empty local part and domain, no whitespace | trimmed; a domain lower-cased |

A format the library does not know is a **failure of the contract**, not a
silent pass: `ctFormat` with an unknown name answers `False` with the detail
`unknown format '<name>'`.

**Coercion is data too.** The coercion for every format is written by the
library (a `case` on the format name) — there is no caller-supplied parse
function, because that would be a callback in a contract (decision 13).

### What coercion means, per operator (decision 10)

`Coerce(C, V, ...)` is a second walk of the same tree. Its contract is a single
guarantee: **if `Coerce` returns `True`, `Check(C, AOut)` returns `True`** — a
successful coercion is a value that matches by construction.

| Operator | Coercion |
| --- | --- |
| `ctInt64` / `ctDouble` | a text holding a number (`"42"`, `"3.5"`) parses to `vkInt64`/`vkDouble`; a numeric kind converts across (int↔double) when exact; otherwise fail |
| `ctBool` | a text `"true"`/`"false"` (and `"1"`/`"0"`) to `vkBool`; a `vkInt64` 0/1 to `vkBool` |
| `ctText` | any scalar to its text form; `vkBytes` stays bytes |
| `ctFormat(Decimal)` | normalises the decimal text (decision 10, formats table) |
| `ctFormat(Json)` | parses the text to the value the sub-contract describes — the one place a coercion **changes the kind** |
| `ctRecord` | coerces each present field; a field with `ctDefault` and ABSENT takes the default; a missing required field is a failure |
| `ctArray` / `ctTuple` | coerces each item; `ctTuple` also enforces the length |
| `ctMap` | coerces every value (and the keys, per the key contract) |
| `ctUnion` / `ctDiscriminated` | tries each branch in order; the FIRST branch that coerces wins; if none does, the per-branch errors are reported. `Discriminated` picks by the tag first |
| `ctRef` | coerces to the named contract |
| a refinement (`ctMin`, `ctPattern`, …) | coerces the operand, then CHECKS the refinement — a coercion that would break the constraint fails instead |
| `ctNullable` | `vkNull` passes as `vkNull`; otherwise coerces the operand |
| `ctOptional` | identical to the operand; optionality is a record-field property |
| `ctLiteral` / `ctEnum` | coerces then requires equality; never changes a value to match |

**Not a coercion:** `ctComplement` and `ctIntersect` do not convert — they are
pure gates (an intersection has no single value to produce). A `Complement` in a
`Coerce` is a check only.

### A union's failure (decision 5, risk *error quality*)

`Union(a, b)` fails only when every branch fails, and then reports **one error
per branch**, each with the branch's own path. The caller sees:

```
path=[items[3].kind] contract=Pet rule=union  detail="no branch matched"
path=[items[3].kind] contract=Pet rule=union/ctLiteral detail="expected 'cat'"
path=[items[3].kind] contract=Pet rule=union/ctLiteral detail="expected 'dog'"
```

A `Discriminated` union selects the branch by the tag and checks only that
branch — a failure names the tag and the branch.

## Architecture

### Prior Art & Reuse

- **`TSerializable` + `TArena` + `ValueNext`** (`src/support`) — the value, its
  lifetime, and the walk. Everything checks a value; nothing invents one.
- **`Wirthy.Json.JsonDecode`** — the `Json` format's parser, and
  `TJsonValue.IsRepresentable` is already the "what JSON can hold" predicate.
- **`TJsonLimits`** — the shape of a bounded checker (decision 8 is its mirror).
- **`TColumnKind`** — the frame's label; `ColumnKindOf` maps to it.
- **`TRowPredicate`** — the frame's existing seam; `TFrameGate.Match` IS one,
  so **the frame is not edited at all** (decision 2).

The genuinely new code is: the node arena, the constructors, the check, the
error list. There is no code to vendor — a TypeBox port would bring a TypeScript
type engine, which is the thing the operator explicitly does not want.

### What is NOT built (and why)

- **Code generation** (protobuf's half) — the operator's call: no static
  records, the shapes are runtime.
- **A caller-supplied callback** — `Where` is gone (decision 13). A pattern is a
  regex, a named check is a format, and a conversion is a coercion; anything
  else is a new `TContractKind` in the library.
- **A type-level normaliser** — `Union(A, A)` stays a two-branch union; it is a
  correct contract that happens to be redundant (decision 5). Costing nothing to
  be redundant is the point.

**Built, having started as "NOT built":** regex (decision 7 — FPC bundles
`regexpr`) and coercion (decision 10). Both are data: a pattern is a string, a
coercion is the library's own function per format.

### Component Boundaries

- **Owns:** the node arena, the registry, the constructors, the check, the
  error list.
- **Needs:** `Wirthy.Serializable` (the value), `Wirthy.Json` (one format),
  `Wirthy.DataFrame` **only** for the `TColumnKind`/`TRowPredicate` types in the
  bridge — and because `src/validation` is above `src/support`, that edge is
  legal (index 1 < index 11).
- **Side effects:** none beyond its own arena.

### Data Flow

1. **Build** — `Registry.Int64`, `Registry.Record([...])`, `Registry.Union([...])`
   → nodes in the registry's arena. A `Define` names a contract; a `Ref` points
   at it.
2. **Check** — `Check(C, V, Limits, Errors)` walks the value down the contract:
   a `case C.Kind of` **exhaustive** (decision 9 of *Constraints* in `FEATURE`),
   descriptor A→B and the node's children. Every leaf comparison is a `Kind`
   test and, where it applies, a value comparison.
3. **Fail** — a failing leaf appends a `TContractError` with the path built on
   the way down.
4. **Encode** — `CheckToSerializable` writes the errors into a `PArena` as
   `vkArray` of `vkMap` (`path`, `contract`, `rule`, `detail`) for `JsonEncode`.
5. **Bridge** — `ColumnKindOf(C)` maps a contract to the frame's storage label;
   `TFrameGate.Match` is a `TRowPredicate` that checks one row and reports
   failures.
6. **Coerce** — `Coerce(C, V, Arena, Limits, out AOut, out AErrors)` is a
   SECOND walk of the same tree that builds a value matching the contract
   (decision 10). It writes into the caller's arena; on any failure it reports
   and leaves `AOut` as it was — never a half-built value.

### Integration Patterns

- **Synchronous, no threads, no reactor.** A check is a function over a value.
- **Ownership:** the registry owns every node; a `TContract` is two words the
  caller may copy and keep — **the registry must outlive every contract it
  handed out**. That is the one lifetime rule.
- **The error list:** a caller-owned array of records with owned strings (not
  arena-managed) — a failure outlives the arena that produced the value.

## Validation Rules

### Input

- A contract built from a registry is valid by construction (the constructors
  own their children).
- `Check` with a `ctRef` to an undefined name fails with
  `unknown contract '<name>'` — it is **not** a crash (an unset `Ref` resolves to
  `ctNever`, and `ctNever` always fails).
- A `ctDiscriminated` with a tag field the value does not carry fails naming the
  tag.

### Output Guarantees

- **A check never raises** for a mismatched value; it answers `False` and fills
  the error list.
- The error list is `MaxErrors`-bounded when set; a depth beyond `MaxDepth`
  produces one `ctDepth` error and stops descending.
- `CheckToSerializable`'s result is always a `vkArray` (possibly empty).
- **A successful `Coerce` always passes `Check`** (the coercion's postcondition,
  decision 10). A failed `Coerce` reports and leaves `AOut` untouched — never a
  half-built value.

## Error Handling

**Validation errors are data** (decision 4) — `TContractError`, not an exception.
The one exception the library raises is a **build** mistake (a `Record` with
duplicate field names, a `Tuple` with zero items) — a `EContract` — in the same
spirit as `EDataFrame` on a bad column name: a programming error, not a value
error.

## Testing Requirements

### Unit Tests

- [ ] **Every scalar**: matches its kind, refuses each other kind.
- [ ] **`ctText`/`ctBytes`**: the string-shaped kinds; `vkVerbatim` is text.
- [ ] **`Literal`/`Enum`** by kind AND content; `vkInt64(1)` ≠ `vkDouble(1.0)`.
- [ ] **`Array`/`Tuple`**: length and per-item; a tuple of N refuses N+1.
- [ ] **`Record`**: a required field missing fails with the field's path; an
      extra key is ignored; an optional field absent passes.
- [ ] **`Map`**: every pair checked; a non-string key refused.
- [ ] **The algebra**: `Union`/`Intersect`/`Exclude`/`Extract`/`Complement`/
      `DiscriminatedUnion` — each with a value inside and outside; a union
      reports ONE error per branch.
- [ ] **Recursion**: `Define`/`Ref` — a tree of depth 3 checked; a cycle in a
      value (impossible in `TSerializable`) is not a hazard.
- [ ] **Refinements**: `Min`/`Max`, `MinLength`/`MaxLength`, `Pattern`,
      `Nullable`, `Optional`, `Default`.
- [ ] **`Pattern`** (decision 7): a good text matches, a bad one fails with rule
      `pattern`; the match is a FULL match (`^`/`$` implied); an invalid regex is
      a **build** error (`EContract`), raised when the contract is built, not on
      the check; text over `MaxPatternInput` fails with rule `pattern` instead
      of running the pattern.
- [ ] **Formats**: each of the seven accepts a good string and refuses a bad one;
      an unknown format name fails with `unknown format`.
- [ ] **Coercion** (decision 10): `Coerce` on a text `"42"` to `Int64` yields
      `vkInt64(42)` and passes `Check`; a failed coercion leaves the output
      unchanged and reports; a `Default` fills an absent record field on
      `Coerce` and never on `Check`; a decimal string is normalised; a `Json`
      string coerces to the parsed value the sub-contract describes.
- [ ] **The three limits**: `MaxDepth` (a deep value answers an error, no stack
      overflow); `MaxErrors` caps the list; `MaxPatternInput` bounds a pattern.
- [ ] **Errors**: path, contract, rule, detail all filled; a nested path reads
      `a.b[2].c`.
- [ ] **`CheckToSerializable`** → `JsonEncode` is the expected JSON text (assert
      the text, not a count).
- [ ] **No allocation on a passing check** (a leak-gate run of a passing check
      allocates nothing it cannot free).
- [ ] **Mutation**: a `MaxLength` off by one fails a test; a `Union` reporting
      only one branch fails a test; a path that drops the index fails a test.
- [ ] **The text form** (decision 14): every kind round-trips through
      `ContractToSerializable` → `ContractFromSerializable` (assert the JSON
      text, not a count); a nested record-with-union-with-pattern round-trips; a
      `Ref` stays a NAME and resolves once its target is `Define`d; a document
      with an unknown kind, a missing `of`, or an invalid regex fails with an
      error (not an exception); a contract from a config document built twice is
      the same contract.

### Integration Tests

- [ ] **`ColumnKindOf`** maps a scalar contract to the frame's kind and an
      unsupported contract to `ckAny`.
- [ ] **`TFrameGate.Match`** feeds a `TDataFrame.Filter`: a matching row
      survives, a failing row is dropped and reported.
- [ ] **The database result**: a frame from the live Postgres cluster checked
      against a `TFrameContract` — a conforming result passes, a deliberately
      wrong contract fails with a path naming the column.
- [ ] **The JSON format end to end**: a JSON string contract whose parsed value
      must match a record contract — a good document passes, a wrong shape fails
      with the parsed path.

## Performance Targets

**Measured — `make contract-bench`, release, 200k iterations, best of 5**
(`docs/research/benchmarks.md` § Contracts), after the two fixes of 2026-12-28:
SCALAR **67 ns**, COERCE **124 ns**, PATTERN **266 ns**, UNION **564 ns**,
GATE **1,671 ns**, RECORD **1,035 ns**, DEPTH **1,214 ns**, FAIL **1,282 ns**,
TEXTFORM **10,098 ns**, ARRAY (100 int64) **6,210 ns**; **0 bytes** left
allocated across 200k passing checks.

- **A passing check allocates nothing.** No temporary text, no error record.
  *(Measured as 0 B of net heap growth — `GetHeapStatus.TotalAllocated` is net
  growth, so this is weaker evidence than it reads: it shows nothing STAYED
  allocated. The honest measure is `-gh` per call; not done.)*
- **Depth-3 record with 10 scalar fields: under 1 µs** — **MET** after the fix
  (DEPTH **1,214 ns**; a 10-field RECORD alone is **1,035 ns**). It first
  measured 3.4 µs because the record arm called `MapField` per FIELD — a walk
  of the whole `vkMap` each time, O(fields × pairs). Now one pass over the map
  plus a field-name scan, and a `QWord` bitset for the seen fields (≤64 fields;
  a dynamic array past that), so no allocation either.
- **No path strings built on success** — **MET** after the fix: a step is
  pushed onto the registry's stack (name bytes, or an index), popped after the
  nested check, and the path TEXT is formatted only inside `Fail`. The array
  arm went from 220 ns an item to **62 ns**.
- **The gate is a boundary** (decision 11): checked on ingest/extract, never in a
  `Cell`/`Sum` read — 12.8M cells would dwarf the 808M rows/s scan.

## Security Considerations

- **A contract is a trust-boundary gate, not a sanitiser.** A passing contract
  means "this value has this shape"; it does not mean the value is safe to
  interpolate into SQL or HTML.
- **Bounded by construction**: `MaxDepth` and `MaxErrors` stop a hostile nested
  payload from growing a check (a 10,000-deep JSON value is a known attack on a
  recursive validator).
- **A regex is a backtracker with no step budget** (decision 7): `MaxPatternInput`
  caps the text a pattern runs against, so a catastrophic pattern fails on length
  rather than hanging. A pattern is still caller-supplied data — a bad pattern is
  a **build** error (`EContract`), never a value error, and a pathological one is
  bounded by the input cap, not by a timeout (the library has no clock).
- **No caller-supplied code runs during a check** (decision 13 — `Where` is
  gone): every rule is the library's own, so a check cannot be made unbounded by
  a contract.

## Success Criteria

### Functional

- [ ] Every contract constructor and operator implemented
- [ ] `Check` answers `Boolean` + `TContractErrors`, never raises for a value
- [ ] `CheckToSerializable` encodes
- [ ] `make check` green, including the leak and architecture gates

### Quality

- [ ] `TestArchitecture` stays green: `src/validation` uses only libraries above
      it (and the `TDataFrame` edge is `validation → support`, legal)
- [ ] No memory leaks under `make test-leak`
- [ ] The dataframe is **not modified** (decision 2 — the bridge uses its
      existing `TRowPredicate` and `TColumnKind`)

## Future Considerations

- **Coercion beyond formats** — a numeric coercion (a decimal string to a
  number) and a date string to a timestamp; v1 coerces the formats only.
- **A generated JSON Schema export**, so a contract can be published.
- **A contract → SQL DDL / migration** (driver concern), and a decimal-aware
  frame comparator (today `CmpCells` is bytewise).
- **Cross-field rules** — a new `TContractKind` the library owns (decision 13:
  no callbacks), e.g. `FieldCompare('end', 'gt', 'start')` over a `Record`.
- **A step budget for regex** — TRegExpr has none; `MaxPatternInput` is the
  bound v1 has (decision 7).
