# Feature: Data Frame (a columnar in-memory row set)

**Status:** done — `TDataFrame` and `TStreamFrame` in `src/support/Wirthy.DataFrame.pas` (55 tests), both database clients return a frame as their `Rows`, `examples/dataframe_bench.pas`. See `DataFrame_v1.DONE.md`.
**Supersedes the non-goal in** `docs/features/Streaming_Transforms/FEATURE.md`
("No dataframe"), decided 2026-12-25. That feature was built and then **retired**:
its streaming path is now `TStreamFrame`, the lazy `TDataFrame` subclass over a
`TRowSource` (decisions 21–22), and `src/support/Wirthy.Transform.pas` is gone.

## Overview

**One type that OWNS a set of rows**, independent of any driver, stored
**column-major** with a **row as a view** over the columns. Both database
clients (`Wirthy.PgQuery`, `Wirthy.MyQuery`) produce it, the transforms are
methods on it, and `ToSerializable` turns it into a `vkArray` of `vkMap`s for
`JsonEncode` with no new codec.

The layout is not a guess. `examples/transform_bench.pas` measured three layouts
over the same 5-column rows at 200,000 rows (re-measured 2026-12-26):

| layout | bytes/row | build ns | sum ns | filter ns | random row ns |
| --- | --- | --- | --- | --- | --- |
| `rowmap` (what the drivers build today) | 472.0 | 615.0 | 45.9 | 32.9 | 242.6 |
| `colmap` (column-major, boxed cells) | 144.0 | 112.6 | 3.8 | 1.2 | 6.0 |
| `coltyped` (column-major, typed arrays) | 64.6 | 28.6 | 3.7 | 1.4 | 3.5 |

- column storage is **0.31× / 0.14× the memory** of the row map
- a column operation is **~13× cheaper**
- a random-row read is **~40× cheaper** (the row map has to walk a chunk chain)
- building is **5–22× cheaper** — the row map copies every column *name* into
  the arena once per row

## Problem Statement

Two databases produce two near-duplicate result objects:

| | `TPgQuery` | `TMyQueryResult` |
| --- | --- | --- |
| rows | `FRows: array of TSerializable` | `FRows: array of TSerializable` |
| arena | `FArena: TArena` | `FArena: TArena` |
| columns | `FColumns: TPgColumns` — **not exposed** (now `property Columns`, shipped) | `property Columns: TMyColumns` |

Neither can be handed to a transform pipeline. There is no way to filter,
project, derive or aggregate a query result except by writing a loop per call
site, and the shape cannot be encoded as one JSON document without building the
`vkArray` by hand.

And a row map is the **wrong storage for the operations that matter**: a row is a
`vkMap` of 10 items in a chunk chain with the column names copied per row, so a
column scan pays a chain walk and a key search per row, and `ValueAt` on the
chain is O(n) by design.

**Rung 1 of the Ponytail ladder, asked honestly:** does this need to be built,
or does the loop a caller would write already do it? The loop is easy for one
filter; it is not easy for composition, for arena lifetime, for a column index,
or for carrying a **kind per column** — and the row set is what both drivers
would otherwise each have to grow into.

## Goals

- **One owning row-set type** both drivers produce, so a query result has a
  uniform shape regardless of engine.
- **Column storage with a row view**, so a column operation is a linear walk of
  contiguous memory and a random row is O(1) per field.
- **A kind per column** — the runtime typing that avoids defining a statically
  typed record per row shape. **Decision 23: the kind is not a label — the
  contract is the type, and validation is the runtime typing.** The contract
  library is its own (`docs/features/Validation/`); the frame *leverages* it —
  a column may carry a contract as **metadata**, checked only when asked.
- **The map/reduce subset as methods**: filter, select, drop, rename, derive,
  cast, fill-null, limit, and the O(1) accumulators.
- **JSON in one call** — `ToSerializable` then `JsonEncode`.
- **No new codec work, no new dependency** — pure over `TSerializable`/`TArena`.

## Non-Goals

- **No schema object, no index, no query planner.** The schema-like thing — a
  contract (a typed rule set) — lives in `src/validation`, its own library
  (`docs/features/Validation/`); a frame column may carry one as **metadata** and
  nothing is checked until asked. There is no planner and no index.
- **No expression DSL** — stages and transforms take callbacks.
- **No join.**
- **Not `Transcode`** — that is the lexical codec pass; this reads values.
- **No separate streaming library.** Streaming is a **subclass** of the frame
  (decision 21): `TStreamFrame` is a `TDataFrame` over a `TRowSource`, so the
  streaming path is the same type — no `Wirthy.Transform`, no second pipeline
  object.

## User Stories

- As an application developer, I want a query result I can filter and project
  in one chain, so that I do not write a loop per endpoint.
- As an application developer, I want `JsonEncode(df.ToSerializable)` to produce
  an array of objects, so that an API can return rows with no glue code.
- As an operator, I want column names stored once, not once per row, so that a
  wide result set is memory I can afford.
- As a test author, I want every transform to be a method over a frame with no
  dependency beyond the value model, so that it is a unit test with no socket and
  no database.

## Acceptance Criteria

### Functional Requirements

- [ ] **One owning type**, `TDataFrame`, with `RowCount`, `ColumnCount`,
      `ColumnName(i)`, `ColumnKind(i)`, `Row(i)` (a view), `Clear`.
- [ ] **Columnar storage**: each column is its own contiguous array, indexed by
      row ordinal.
- [ ] **The row view**: `Row(i)` yields the row's values in column order, gathered
      on demand — a row is never stored as a map.
- [ ] **A kind per column**: `ckAny`, `ckInt64`, `ckDouble`, `ckText`, `ckBool` —
      set from a driver's OID / field type, or inferred on first append.
- [ ] **Transforms MUTATE IN PLACE and return `Self`** (decision 6):
      `Filter`, `Select`, `Drop`, `Rename`, `Derive`, `Cast`, `FillNull`,
      `Limit`. `Clone` is the only copy (decision 14).
- [ ] **The ordering class is on the frame** (decisions 17–18): `Sort` (stable,
      nulls last), `Distinct`, `GroupBy` as a non-mutating iterator returning a
      read-only frame view.
- [ ] **A lazy stream frame** (decisions 21–22): `TStreamFrame = class(TDataFrame)`
      over a `TRowSource` — one batch at a time, ordering class refused with
      `EBlockingOperator`.
- [ ] **Accumulators** answer one `TSerializable` scalar: `Count`, `Sum`, `Min`,
      `Max`, `Mean`, `Any`, `All`.
- [ ] **`ToSerializable`** yields a `vkArray` of `vkMap`s for `JsonEncode`.
- [ ] **Both clients return one**: `TDbResult.Rows` and `TMyResult.Rows` ARE a
      `TDataFrame` (decision 20), built from the query rows by `ToDataFrame`;
      the Postgres column list is reachable (`TPgQuery.Columns`).
- [ ] **A `ValueCopy`** in `Wirthy.Serializable` — the frame owns its values;
      landed (decision 5).

### Non-Functional Requirements

- [ ] **Memory: at most the `colmap` bench arm** (0.31× today's row map), and the
      layout hidden behind the API so `coltyped` can replace it with no change.
- [ ] **A column scan is a linear walk**; a random row is O(1) per field.
- [ ] **Pure over `TSerializable`/`TArena`** — `src/support` (or a library above
      it). No `http`, no `net`, no database.
- [ ] **Value-testable**: every transform is a unit test over frames, no socket.
- [ ] `make check` green, including the leak and architecture gates.
- [ ] **Measured**: the layout is `transform_bench`'s claim, re-run after the
      frame exists.

## Constraints

- **The arena rule.** `TSerializable` does not remember its arena; a frame that
  owns values must copy them (hence `ValueCopy`).
- **The row-set is materialised.** A query result is already fully collected in
  `FRows` — a frame does not make memory constant, it makes the *operations* cheap.
- **No map key lookup exists** — a row view is positional (column ordinal), which
  is what the column index gives for free.
- **The arena must not relocate** — fixed 2026-12-25 (`a4dc9b0`): growth adds a
  block. A frame's arena is growable safely now.

## Dependencies

### Internal

- `src/support` — `TSerializable`, `ValueNext`, `TArena`, `ValueCopy`.
- `src/database` — the producers (`Wirthy.PgQuery`, `Wirthy.MyQuery`), and the
  clients whose `Rows` is the frame (decision 20).
- `docs/features/Streaming_Transforms/` — RETIRED; its design is the record for
  `TStreamFrame`, the successor of its stages.

### External

- None.

## Risks

- **Risk: the "pandas subset" creeps into a dataframe with a schema and an index.**
  Mitigation: the non-goals are explicit; a column *kind* is a label, not a type
  system, and there is no index or planner.
- **Risk: the boxed v1 layout is 2.2× the memory of the typed one.** Mitigation:
  the API hides the layout, and `transform_bench` is the number to beat.
- **Risk: a transform copies rows and doubles transient memory.** Resolved by the
  mutable design (decision 6) — `Filter` moves the surviving cell records and
  `Select`/`Drop` move whole column arrays by pointer. A selection vector
  remains the named follow-up for a chain of filters.

## Out of Scope

Join, parallel transforms, NDJSON, an expression language, a column store
format, a schema object, an index. **Sort / GroupBy / Distinct were out of scope
for v1 and shipped later** (decisions 17–18) — they are part of the frame now.
A **real `TRowSource`** (a queue stream, a paged query) is still open: the only
implementer today is the `TBatchSource` test fixture.

## Future Considerations

- **Typed dense columns** (`array of Int64`, validity bitmap) behind the same API.
- **A selection vector** so a chain of filters is O(rows) total.
- **A real `TRowSource`** over a queue job stream or a paged query, so
  `TStreamFrame` is exercised beyond the fixture.
- **Dictionary-encoded text columns** for low-cardinality fields.

## Notes

**Why this supersedes `Streaming_Transforms`' "No dataframe".** That non-goal was
written 2026-12-24 against a *streaming* pipeline, where a materialised table was
the enemy. The database work changed the premise: a query result is already
materialised, so the question flipped from "avoid the set" to "what layout is
the set?". `transform_bench` answers it, and the answer is columns.

**ICE:** Impact 8, Confidence 8, Ease 6 — the layout is measured, the API is
plain, and the one missing primitive (`ValueCopy`) is small.
