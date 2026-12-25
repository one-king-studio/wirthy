# Implementation Plan: Data Frame v1 (DONE)

**Related Specification:** `DataFrame_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

A columnar, owning row set with the common transforms over `TSerializable`.
Pure over the value model, no socket, no reactor, no database. Every operator is
a unit test over frames.

**Layout is already measured** — `examples/transform_bench.pas` (200,000 rows × 5
columns): columnar is 0.31× the rowmap's memory, a column scan ~13× faster, a
random row ~40× faster. v1 ships the boxed layout (`colmap`).

## Implementation Tasks

### Phase 0 — the artifact chain

- [x] `FEATURE.md`, `DataFrame_v1.SPEC.md`, this file
- [x] Add the `Data_Frame` row to `docs/features/FEATURES.md`
- [x] Mark the `Streaming_Transforms` non-goal ("No dataframe") superseded

### Phase 1 — `ValueCopy`, the missing primitive

- [x] **Test**: a scalar copies by value; a string copies its bytes; a nested
      aggregate copies its chunk chain and every item; the copy survives the
      source arena being reset
- [x] **Implement**: `ValueCopy` in `src/support/Wirthy.Serializable.pas`

### Phase 2 — the frame's shape (no transforms)

- [x] **Test**: `AddColumn` / `AddRow` / `RowCount` / `ColumnCount` /
      `ColumnName` / `ColumnKind`; `ColIndex` finds a column and is -1 when absent
- [x] **Implement**: `Wirthy.DataFrame` — `TDataFrame`, `TColumnKind`, the
      column arrays and the per-column kind
- [x] **Test**: `Cell(col, row)` and `Row(i)` agree; a row view reads by name and
      by ordinal
- [x] **Implement**: `TRowView`, `Cell`, `Row`
- [x] **Test**: `AddRow` COPIES — reset the producer's arena, then read the frame
- [x] **Implement**: the ownership rule (copy through `ValueCopy`)

### Phase 3 — the transforms

- [x] **Test** / **Implement**: `Filter` (keeps and drops; the source is intact)
- [x] **Test** / **Implement**: `Select` (project), `Drop`, `Rename`
- [x] **Test** / **Implement**: `Derive` (a callback over the row view)
- [x] **Test** / **Implement**: `Cast`, `FillNull`, `Limit`
- [x] **Test**: a 3-stage chain equals the stages applied by hand
- [x] **Test**: a missing column, a rename collision, a bad cast raise a named error

### Phase 4 — the accumulators

- [x] **Test** / **Implement**: `Count`, `Sum`, `Min`, `Max`, `Mean`
- [x] **Test** / **Implement**: `Any`, `All` (a predicate over a row view)
- [x] **Test**: each answers a `TSerializable` scalar **and the right kind**
- [x] **Test**: `Sum` on a text column raises a named error

### Phase 5 — encoding, and the bridge to JSON

- [x] **Test**: `ToSerializable` → `JsonEncode` produces the expected JSON text
      (assert the TEXT, not a row count)
- [x] **Implement**: `ToSerializable` (a `vkArray` of `vkMap`s in the caller's arena)

### Phase 6 — the producers

- [x] **Test**: a `TDataFrame` built from a `TPgQuery`'s rows matches the query's rows
- [x] **Implement**: `TPgQuery` exposes a frame (and its `Columns`)
- [x] **Test** / **Implement**: the MySQL twin (`TMyQueryResult` → `TDataFrame`)
- [ ] **Test**: a `TDataFrame` as a `TRowSource` for `Streaming_Transforms`

### Phase 7 — the gate, and the measurement

- [x] **Bench**: re-run `examples/transform_bench.pas`; the frame must be at most
      the `colmap` arm's memory and speed
- [x] **Test unit registered** in `tests/WirthyTests.pas`
- [x] **Gate**: `make check` (tests, leak, isolation, architecture)
- [x] **Docs**: update `docs/features/Data_Frame/` if the implemented split differs

## Dependencies & Ordering

### Must Complete Before Starting

- Phase 1 (`ValueCopy`) before Phase 2 — a frame that owns copies needs it.
- Phase 2 (the shape) before Phase 3 (the transforms).

### Critical path

1. `ValueCopy` → 2. the frame's shape → 3. the transforms → 4. accumulators →
5. encoding → 6. the producers → 7. gate and measurement.

## Files to Create/Modify

### New Files

```
src/support/Wirthy.DataFrame.pas
src/support/Wirthy.DataFrame.Test.pas
```

### Modified Files

```
src/support/Wirthy.Serializable.pas    (ValueCopy)
src/support/Wirthy.Serializable.Test.pas
src/database/Wirthy.PgQuery.pas        (expose a frame)
src/database/Wirthy.MyQuery.pas        (a frame)
tests/WirthyTests.pas                  (register the colocated test unit)
docs/features/Streaming_Transforms/    (retire the "No dataframe" non-goal)
```

## Success Criteria

- [x] Every transform and every accumulator works over frames
- [x] `ToSerializable` → `JsonEncode` produces an array of objects
- [x] Both drivers produce a frame
- [x] The frame is at most the `colmap` bench arm's memory and speed
- [x] `make check` green

## Notes & Considerations

- **The layout is settled; do not re-open it without numbers.** v1 is boxed
  columns (`colmap`); typed dense columns are a follow-up behind the same API.
- **`ValueCopy` is the only genuinely new primitive** — everything else composes
  from `TSerializable`, `TArena`, and the codecs.
- **A postgres column list is not exposed today.** Awarding it to `TDataFrame`
  is part of the point: a producer that knows its types declares the kinds.
