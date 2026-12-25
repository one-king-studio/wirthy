# Feature: Streaming Transforms (a piped row pipeline)

**Status:** RETIRED (2026-12-25) — superseded by `docs/features/Data_Frame/` decision 21: the stream frame (`TStreamFrame`, a lazy `TDataFrame` subclass over a `TRowSource`) owns the stages and the accumulators, and its `EBlockingOperator` replaces this feature's refusal list. `src/support/Wirthy.Transform.pas` was built and then deleted in its favour. This chain is kept as the record of the design work.

## Overview

**A piped row-transform pipeline over `TSerializable`**: a bounded set of the
common map/reduce operations, applied to a stream of rows in constant memory,
without ever loading the whole data set.

A **row is a map** (column → value) and a **row set is an array of rows** — the
shape the database work already produces (`TQueryResult.Rows`) and the shape the
value model already expresses. A pipeline is a chain of stages; each takes a row
and emits zero or more rows. Memory is the source's buffer plus each stage's
fixed state — not the table.

It is deliberately **not** pandas: a subset of the most common transformations,
chosen to be called efficiently inside a map/reduce function.

## Problem Statement

There is no way to transform tabular data in this framework except by hand. A
caller that wants "drop the empty rows, keep two columns, add a derived one, sum
a third" writes a loop and re-implements the arithmetic each time. The obvious
external answer — load it all into an in-memory dataframe — is exactly what the
runtime exists to avoid: unbounded memory, one copy per stage, and a graph that
cannot be piped.

Meanwhile the pieces to do it properly are all here and unused together:

- **`TSerializable`** — a row as a map is already expressible, arena-owned and
  POD.
- **`ValueNext`** — an O(1) row iterator over the chunk-chain aggregate.
- **The pull-producer shape** (`TBodyState`: `bsMore` / `bsDone` in
  `src/http`) — the pattern for "give me the next chunk".
- **The database wire protocols** (in progress) produce `TQueryResult.Rows` in
  exactly this shape, and stream them a message at a time.

**Rung 1 of the Ponytail ladder, asked honestly:** does this need to be built, or
does the loop a caller would write already do it? The loop is easy for a filter
and a sum; it is **not** easy to get right when the stages compose, when a stage
retains rows (the arena-lifetime trap), or when the source streams in batches.
The reusable part is the **stage contract and the retention rule**, not the
arithmetic. And a validation stage — the deferred `Validation` slot — is a
filter, so this is where it lands.

**Rungs 2–6:** the value model and its iterator exist; nothing in the RTL does
this; no `deps/` library is wanted (a dataframe library would bring the
whole-data-in-memory model this feature exists to avoid).

## Goals

- **Constant memory for the streaming class of operators** — a 1M-row source
  keeps flat RSS.
- **A composable stage contract**: a stage is cheap, stateful per pipeline, and
  takes one row in and 0..n rows out.
- **The map/reduce subset, done well** — project, rename, derive, cast, filter,
  and the O(1) accumulators (count, sum, min, max, mean, any/all).
- **An explicit rule for the operators that cannot stream** (sort, group-by,
  distinct, join) — bounded or refused, never a silent OOM.
- **Play well with the value model's arena**: a value's lifetime is measured in
  batches, and no stage may retain a row without copying it into its own arena.
- **No expression language, no ORM.** Stages take callbacks; that is the whole
  authoring surface.

## Non-Goals

- **Not pandas.** A subset, named explicitly.
- ~~**No dataframe** — no schema object, no column store, no indexing, no
  in-memory table the caller mutates.~~ **SUPERSEDED 2026-12-25** by
  `docs/features/Data_Frame/`. The database work changed the premise: a query
  result is already materialised, so the question became "what layout is the
  set?" — and `examples/transform_bench.pas` answered it (columnar is 0.31× the
  memory, ~13× faster on a column scan, ~40× on a random row). A `TDataFrame`
  is the owning set now, and can be handed to this pipeline as a `TRowSource`;
  the streaming stages remain the right path for a source too large to
  materialise.
- **No expression/DSL parser.** A stage takes a callable.
- **No join engine, no SQL planner, no group-by hash table** in v1.
- **Not a codec.** The `transcode` research (`docs/research/transcoding.md`)
  measured a *lexical pass* — validate and copy spans without a graph. This is
  the opposite: it builds values, and reads them. They share nothing, and the
  names must not collide.

## User Stories

- As an application developer, I want to filter and project a million-row result
  to a 3-column summary with flat memory, so that I do not load it all into RAM.
- As an application developer, I want to derive a column from two others, so that
  I do not write a bespoke loop per endpoint.
- As an operator, I want a stage that cannot stream to refuse (or spill), so that
  memory does not quietly grow with the table.
- As a test author, I want a stage to be a pure function over one row, so that
  every operator is a unit test with no socket and no arena of a live server.
- As an application using Postgres, I want the pipeline to consume
  `TQueryResult.Rows` directly, so that a query result can flow into a response
  with no intermediate copy.

## Acceptance Criteria

### Functional Requirements

- [ ] A **row** is a `TSerializable` map of column name → value.
- [ ] A **source** yields rows in batches (the `bsMore` / `bsDone` shape), with
      an arena that is reset per batch.
- [ ] **Map-class stages**, O(1) per row, all present:
      `Filter`, `Select` (project), `Rename`, `Drop`, `Derive`, `Cast`,
      `FillNull`, `Limit`.
- [ ] **Reduce-class accumulators**, O(1) state: `Count`, `Sum`, `Min`, `Max`,
      `Mean`, `Any`, `All`.
- [ ] **Blocking-class operators** (sort, group-by, distinct, join) are
      **explicitly refused** in v1 with a clear error — never an unbounded
      accumulator. (Whether a bounded or a spilling form arrives later is a
      separate decision, named in the SPEC.)
- [ ] Stages **compose** — a pipeline is an array of stages; a row flows through
      all of them, and a stage may emit 0..n rows (a filter emits 0 or 1).
- [ ] A pipeline is **pull-driven** by the consumer (the same production model
      as a streamed HTTP body).
- [ ] A stage that **retains** rows across batches (none in v1; the rule is
      stated for when one arrives) must copy into its own arena.

### Non-Functional Requirements

- [ ] **Constant memory** for the map/reduce subset: a flat RSS profile over a
      source much larger than RAM would allow as a table.
- [ ] **No heap allocation in the steady state** beyond the arena, and the arena
      is reset per batch, not per row (a per-row reset would invalidate what a
      stage still holds).
- [ ] Pure over `TSerializable`; `src/support` (or a new library above it) — no
      dependency on `src/http`, `src/net` or a database.
- [ ] Byte-/value-testable: every operator is a unit test over rows, no socket.
- [ ] `make check` green, including the leak gate and the architecture gate.
- [ ] **A measured probe**: row throughput and a flat memory profile before the
      API is committed (the `codec_bench` / `transcode_bench` pattern).

## Constraints

- **The arena rule.** A value is valid until its arena is reset, and
  `TSerializable` does not remember its arena. A stage that emits and forgets is
  fine; a stage that keeps a row must copy it.
- **Rows are chunk chains** — sequential iteration is O(1) (`ValueNext`), random
  access by index is O(n) (`ValueAt`), and there is **no map key lookup** today.
  Field access by name needs either a per-row single pass over the key/value
  pairs or a **column-index table taken once from the schema** (the Postgres
  `RowDescription` gives it for free; for JSON the first row gives it).
- **No streaming JSON.** `JsonDecode` is whole-document, capped at 8 MiB. A
  file-of-rows source therefore needs **NDJSON** (new) or a streamed aggregate —
  and the database wire protocol is the natural streaming source.

## Dependencies

### Internal

- `src/support` — `TSerializable`, `ValueNext`, `TArena`.
- `src/database` (in progress) — the first streaming source; `TQueryResult.Rows`
  is the row-set shape.
- Nothing else. No `src/http`, no `src/net`.

### External

- None.

## Risks

- **Risk: the "pandas subset" scope creeps into a dataframe.** Mitigation: the
  non-goals list is explicit; a **schema object and a column store are the line**
  — the pipeline never builds one.
- **Risk: a stage silently retains a row and the arena is reset under it.**
  Mitigation: the retention rule is in the SPEC and tested with an arena reset
  between batches; v1 has no retaining stage, so the test is the **rule**, not a
  workaround.
- **Risk: string-valued and double-valued sources dominate the cost.** Mitigation:
  measure first; the operators are trivial, the access is the cost.

## Out of Scope

- Sorting, grouping, distinct, joining in any bounded/spilling form (recorded as
  a decision to take later).
- Parallel stages (`src/work` exists for that, but a parallel pipeline is a
  different design).
- NDJSON decoding — a separate concern (a codec, not a transform).
- Anything that materialises the whole table.

## Future Considerations

- **Bounded or spilling** sort / group-by / distinct, once a real consumer needs
  them and the bound can be stated.
- **NDJSON**, so a file of rows is a first-class source.
- **A validation stage** — the deferred `Validation` slot is a filter over rows;
  this is where it would live.
- **A parallel pipeline** over `src/work`, if the profile says the transform is
  the cost.
- **Column-index table** taken from a schema, when a source supplies one.

## Notes

**The name, and what it is not.** This is a *transform pipeline*, not
`transcode`: the transcode research measured a **lexical pass** (validate and
copy spans of the same format without a graph — 5.40× the decode→encode path).
This feature is the other direction: it **reads** values and derives new ones.
They must not share a name — `Transcode` is taken by the codec-level pass.

**Where it sits.** Pure over `TSerializable`, so it belongs beside the value
model (`src/support`, index 1, "leaf helpers, uses nothing of ours") or a new
library just above it. The deferred `Validation` slot is the same shape — pure
over the serializer — and a validation rule is a filter stage, so the two are
adjacent; that is recorded as a future consideration rather than merged into
this feature.

**Not doing pandas is the point.** A DataFrame's value is *random access plus a
materialised table*; that is exactly the unbounded memory the runtime exists to
avoid. The common transformations that do **not** need materialisation are the
ones this feature takes.
