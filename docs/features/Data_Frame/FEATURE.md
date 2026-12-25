# Feature: Data Frame (a columnar in-memory row set)

**Status:** done — `TDataFrame` in `src/support/Wirthy.DataFrame.pas` (41 tests), both database producers, `examples/dataframe_bench.pas`. See `DataFrame_v1.DONE.md`.
**Supersedes the non-goal in** `docs/features/Streaming_Transforms/FEATURE.md`
("No dataframe"), decided 2026-12-25. That feature's streaming stages stay valid
as a later path for sources too big to materialise; this one is what a database
result flows into.

## Overview

**One type that OWNS a set of rows**, independent of any driver, stored
**column-major** with a **row as a view** over the columns. Both database
clients (`Wirthy.PgQuery`, `Wirthy.MyQuery`) produce it, the transforms are
methods on it, and `ToSerializable` turns it into a `vkArray` of `vkMap`s for
`JsonEncode` with no new codec.

The layout is not a guess. `examples/transform_bench.pas` measured three layouts
over the same 5-column rows at 200,000 rows:

| layout | bytes/row | build ns | sum ns | filter ns | random row ns |
| --- | --- | --- | --- | --- | --- |
| `rowmap` (what the drivers build today) | 472.0 | 614.2 | 48.1 | 32.1 | 246.1 |
| `colmap` (column-major, boxed cells) | 144.0 | 113.1 | 3.8 | 1.2 | 6.1 |
| `coltyped` (column-major, typed arrays) | 64.6 | 27.4 | 3.7 | 1.4 | 3.7 |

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
| columns | `FColumns: TPgColumns` — **not exposed** | `property Columns: TMyColumns` |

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
  typed record per row shape.
- **The map/reduce subset as methods**: filter, select, drop, rename, derive,
  cast, fill-null, limit, and the O(1) accumulators.
- **JSON in one call** — `ToSerializable` then `JsonEncode`.
- **No new codec work, no new dependency** — pure over `TSerializable`/`TArena`.

## Non-Goals

- **No schema object, no index, no query planner.** A column *kind* is a label,
  not a type system.
- **No expression DSL** — stages and transforms take callbacks.
- **No join.**
- **Not `Transcode`** — that is the lexical codec pass; this reads values.
- **Not a streaming source.** `Streaming_Transforms` is the path for a source
  too large to materialise; a `TDataFrame` can be *handed to* it as a `TRowSource`.

## User Stories

- As an application developer, I want a query result I can filter and project
  in one chain, so that I do not write a loop per endpoint.
- As an application developer, I want `JsonEncode(df.ToSerializable)` to produce
  an array of objects, so that an API can return rows with no glue code.
- As an operator, I want column names stored once, not once per row, so that a
  wide result set is memory I can afford.
- As a test author, I want every transform to be a pure function over a frame, so
  that it is a unit test with no socket and no database.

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
- [ ] **Transforms return a new frame** (eager, columnar): `Filter`, `Select`,
      `Drop`, `Rename`, `Derive`, `Cast`, `FillNull`, `Limit`.
- [ ] **Accumulators** answer one `TSerializable` scalar: `Count`, `Sum`, `Min`,
      `Max`, `Mean`, `Any`, `All`.
- [ ] **`ToSerializable`** yields a `vkArray` of `vkMap`s for `JsonEncode`.
- [ ] **Both drivers produce one**: `TPgQuery` and `TMyQueryResult` expose a frame
      (and the Postgres column list becomes reachable).
- [ ] **A `ValueCopy`** in `Wirthy.Serializable` — the frame owns its values, and
      there is no deep copy today.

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

- `src/support` — `TSerializable`, `ValueNext`, `TArena`, `ValueCopy` (new).
- `src/database` — the first producers (`Wirthy.PgQuery`, `Wirthy.MyQuery`).
- `docs/features/Streaming_Transforms/` — the streaming stages, which a frame can
  feed as a `TRowSource`.

### External

- None.

## Risks

- **Risk: the "pandas subset" creeps into a dataframe with a schema and an index.**
  Mitigation: the non-goals are explicit; a column *kind* is a label, not a type
  system, and there is no index or planner.
- **Risk: the boxed v1 layout is 2.2× the memory of the typed one.** Mitigation:
  the API hides the layout, and `transform_bench` is the number to beat.
- **Risk: a transform copies rows and doubles transient memory.** Mitigation: a
  stage appends into the destination frame sequentially; a selection vector is
  the named follow-up if a profile says the copy matters.

## Out of Scope

Sort / GroupBy / Distinct (now affordable because the set is materialised, but
they need collation and null-ordering decisions — a separate step), join,
parallel transforms, NDJSON, an expression language, a column store format.

## Future Considerations

- **Typed dense columns** (`array of Int64`, validity bitmap) behind the same API.
- **A selection vector** so a chain of filters is O(rows) total.
- **Sort / GroupBy / Distinct** — the frame makes them affordable.
- **A frame as a `TRowSource`** for the streaming pipeline.
- **Dictionary-encoded text columns** for low-cardinality fields.

## Notes

**Why this supersedes `Streaming_Transforms`' "No dataframe".** That non-goal was
written 2026-12-24 against a *streaming* pipeline, where a materialised table was
the enemy. The database work changed the premise: a query result is already
materialised, so the question flipped from "avoid the set" to "what layout is
the set?". `transform_bench` answers it, and the answer is columns.

**ICE:** Impact 8, Confidence 8, Ease 6 — the layout is measured, the API is
plain, and the one missing primitive (`ValueCopy`) is small.
