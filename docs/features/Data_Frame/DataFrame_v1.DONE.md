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
      — **NOT DONE, and the box was ticked in error.** The seam is `TRowSource`
      (`NextBatch`/`AtEnd`) and its consumer is `TStreamFrame` (Phase 8), but the
      only implementer is the **`TBatchSource` test fixture**
      (`Wirthy.DataFrame.Test.pas`); `TDataFrame` does not implement `TRowSource`
      and no adapter does. A real source (a queue job stream, or a paged query)
      is the open item.

### Phase 7 — the gate, and the measurement

- [x] **Bench**: re-run `examples/transform_bench.pas`; the frame must be at most
      the `colmap` arm's memory and speed
- [x] **Test unit registered** in `tests/WirthyTests.pas`
- [x] **Gate**: `make check` (tests, leak, isolation, architecture)
- [x] **Docs**: update `docs/features/Data_Frame/` if the implemented split differs

### Phase 8 — the consolidation: one tabular type (decisions 17–22)

- [x] **Implement**: `Sort` (stable merge sort over row indices, nulls last in
      both directions) and `Distinct`, in place returning `Self` — commit
      `6389e58`.
- [x] **Test**: `Sort` and `Distinct` — **five tests** added after a review found
      `6389e58` had shipped them untested: `SortOrdersByValueAndPutsNullsLast`,
      `SortIsStableAndReturnsSelf`, `SortComparesAcrossKinds`,
      `DistinctKeepsTheFirstOfEachRun`, `SortAndDistinctOnAMissingColumnRaise`.
      Three mutations each failed one (nulls-first, an unstable merge, keeping the
      last of a run).
- [x] **Test** / **Implement**: `GroupBy` as a non-mutating iterator, `Group`
      returning a read-only frame view; the `FParent`/`FRowMap`/`RowAt` indirection
- [x] **Test** / **Implement**: `TStreamFrame = class(TDataFrame)` — LAZY, one
      batch at a time, `NextBatch`, ordering class OVERRIDDEN to raise
      `EBlockingOperator`; `TRowSource`/`EBlockingOperator` moved into this unit
- [x] **Test** / **Fix**: decision 22's shape rules — an unknown key ignored, an
      omitted column read as `vkNull`, a non-map row raising `EDataFrame`. The
      first-batch non-map case returned `True` with no columns and **did not
      raise**; fixed in `TStreamFrame.NextBatch` (the kind is checked before the
      column declaration) and covered by `AStreamFrameRaisesOnANonMapRow` and
      `AStreamFrameIgnoresAnUnknownKeyAndNullsAnOmittedColumn`
- [x] **Retire**: delete `src/support/Wirthy.Transform.pas` and its 19-test suite;
      mark `docs/features/Streaming_Transforms/` RETIRED and the index row
      `rejected`
- [x] **Test** / **Implement**: `TDbResult.Rows` / `TMyResult.Rows` ARE a
      `TDataFrame` (client-owned, rebuilt per Query, freed with the client);
      the live suites read the frame, not the `vkMap` walk
- [x] **Gate**: `make check` green at **1492 tests** (DataFrame suite 55)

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
- **The Postgres column list is exposed** (`TPgQuery.Columns`), and it is where
  the frame's column kinds come from: a producer that knows its types declares
  them.
