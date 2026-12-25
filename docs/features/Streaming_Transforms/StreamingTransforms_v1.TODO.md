# Implementation Plan: Streaming Transforms v1 (RETIRED)

**Related Specification:** `StreamingTransforms_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

> **RETIRED (2026-12-25).** This plan was built as `src/support/Wirthy.Transform.pas`
> and then deleted: the stream frame (`TStreamFrame`, the lazy `TDataFrame`
> subclass over a `TRowSource`, in `src/support/Wirthy.DataFrame.pas`) owns the
> streaming path. See `docs/features/Data_Frame/` decision 21. The checkboxes
> below are kept as the record of what the design covered.

## Overview

A piped row pipeline over `TSerializable`. Pure over the value model, no socket,
no reactor: every operator is a unit test over rows.

## Implementation Tasks

### Phase 0 — the artifact chain

- [x] `FEATURE.md`, `SPEC.md`, this file
- [x] Add the row to `docs/features/FEATURES.md`

### Phase 1 — the types and the source (no operators)

- [ ] **Test**: a row is a map; a single-pass key lookup finds a column
- [ ] **Implement**: `Wirthy.Transform` — `TRow`, `TRowSource`, `TStage`,
      `TPipeline`, and the field-by-key helper (SPLIT decision 9: one pass over
      the row's pairs, no map lookup exists)
- [ ] **Test**: a pipeline over an in-memory `TSerializable` array source
      returns every row unchanged with no stages
- [ ] **Implement**: the pull loop and the per-batch arena reset

### Phase 2 — the streaming stages

- [ ] **Test** / **Implement**: `Filter` (keep or drop)
- [ ] **Test** / **Implement**: `Select` (project), `Drop`, `Rename`
- [ ] **Test** / **Implement**: `Derive` (a closure over the row)
- [ ] **Test** / **Implement**: `Cast`, `FillNull`, `Limit`
- [ ] **Test**: a 3-stage chain over 1,000 rows equals the stages applied by hand

### Phase 3 — the accumulators

- [ ] **Test** / **Implement**: `Count`, `Sum`, `Min`, `Max`, `Mean`
- [ ] **Test** / **Implement**: `Any`, `All` (predicate over a row)
- [ ] **Test**: every accumulator answers a `TSerializable` scalar (int64/double)

### Phase 4 — the refusal, and the retention rule

- [ ] **Test**: `Sort`/`GroupBy`/`Distinct`/`Join` raise `EBlockingOperator`,
      not an OOM
- [ ] **Test**: the retention rule — a stage that copies survives an arena
      reset between batches (this is the rule for a future retaining stage)
- [ ] **Implement**: the names placeholder that raises the error

### Phase 5 — the probe, and the gate

- [ ] **Bench**: `examples/transform_bench.pas` — rows/s through a 3-stage
      pipeline, and a flat RSS profile over a source much larger than memory
- [ ] **Gate**: `make check` (tests, leak, isolation, architecture)
- [ ] **Test unit registered** in `tests/WirthyTests.pas`

## Dependencies & Ordering

### Must Complete Before Starting

- Phase 1 before 2 (the stage contract).

### Critical path

1. types → 2. streaming stages → 3. accumulators → 4. refusal → 5. probe.

## Files to Create/Modify

```
src/support/Wirthy.Transform.pas
src/support/Wirthy.Transform.Test.pas
examples/transform_bench.pas
tests/WirthyTests.pas   (add the colocated test unit)
```

## Success Criteria

- [ ] Every map-class operator and every accumulator works over rows
- [ ] Constant memory over a source larger than the data
- [ ] A blocking operator is refused by name
- [ ] `make check` green
