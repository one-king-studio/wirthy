# Component Specification: Streaming Transforms v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** RETIRED — see FEATURE.md. The design below lives on as `TStreamFrame` in `Wirthy.DataFrame`.

## Purpose

A **piped row pipeline** over `TSerializable`: a bounded set of map/reduce
operators applied to a stream of rows in constant memory. Not pandas, not a
dataframe, not a codec.

## Settled decisions

| # | Decision | Value |
| --- | --- | --- |
| 1 | Row shape | **A `TSerializable` map**: column name (`vkBytes`) → value. A row set is a `vkArray` of rows. |
| 2 | Source | **A pull batch source**: `NextBatch(out ARows): Boolean` in the `bsMore`/`bsDone` shape, one arena reset per batch. |
| 3 | Stage | **One row in, 0..n rows out.** A stage is an object with per-pipeline state, so it may accumulate. |
| 4 | Pipeline | **A chain of stages, pull-driven** by the consumer. A row flows through all of them. |
| 5 | Streaming class | **`Filter`, `Select`, `Rename`, `Drop`, `Derive`, `Cast`, `FillNull`, `Limit`** — O(1) state, O(1) work per row. |
| 6 | Accumulators | **`Count`, `Sum`, `Min`, `Max`, `Mean`, `Any`, `All`** — O(1) state, one scalar per accumulator. |
| 7 | Blocking class | **REFUSED in v1**: `Sort`, `GroupBy`, `Distinct`, `Join`, `Cross` — with a named error, never an unbounded accumulator. |
| 8 | Authoring surface | **Callbacks, never an expression language.** A stage takes a closure over one row. |
| 9 | Field access | **By key, one pass over the row's pairs** — no map lookup exists; a column-index table from a schema is a v2 optimisation. |
| 10 | Dependency | **`TSerializable`, `ValueNext`, `TArena` only** — `src/support`, or a new library above it. No `http`, no `net`, no codec. |
| 11 | Not `Transcode` | The transcode research (`docs/research/transcoding.md`) measured a *lexical* pass with **no graph** — 5.40×. This feature **reads values**. Different concern, different name. |

## Contracts

```pascal
unit Wirthy.Transform;

type
  { A ROW: a vkMap aggregate of (name, value) pairs. Name is vkBytes. }
  TRow = TSerializable;

  { THE SOURCE: the bsMore/bsDone shape the HTTP body path already has. }
  TRowSource = interface
    { True when a batch was produced. ARows is a vkArray of rows, allocated
      from the source's arena, which is RESET on the next call - so a stage
      that keeps a row must copy it (decision 12). }
    function NextBatch(out ARows: TSerializable): Boolean;
    function AtEnd: Boolean;
  end;

  { THE STAGE: one row in, zero or more rows out into AOut (a fresh vkArray in
    the pipeline's own arena, which is reset per batch). }
  TStage = class
  public
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); virtual; abstract;
  end;

  TDeriveFn = function(const ARow: TRow): TSerializable of object;
  TPredicate = function(const ARow: TRow): Boolean of object;

  { THE PIPELINE: stages applied in order, pull-driven by the consumer. }
  TPipeline = class
  public
    constructor Create(const ASource: TRowSource);
    procedure Add(const AStage: TStage);
    { Pull the next surviving row. False when the source is exhausted. }
    function Next(out ARow: TRow): Boolean;
    property Count: Int64 read FCount;
  end;
```

**The three function families** (the whole authoring surface):

```pascal
function Filter(const APred: TPredicate): TStage;              { keep or drop }
function Select(const ACols: array of string): TStage;         { project }
function Rename(const AFrom, ATo: string): TStage;
function Drop(const ACols: array of string): TStage;
function Derive(const AName: string; const AFn: TDeriveFn): TStage;
function Cast(const ACol: string; ATo: TSerializableKind): TStage;
function FillNull(const ACol: string; const AFill: TSerializable): TStage;
function Limit(const AMax: Int64): TStage;

{ O(1) state; a fold over the surviving rows. }
function Count: TAccumulator;
function Sum(const ACol: string): TAccumulator;
function Min(const ACol: string): TAccumulator;
function Max(const ACol: string): TAccumulator;
function Mean(const ACol: string): TAccumulator;
function Any(const APred: TPredicate): TAccumulator;
function All(const APred: TPredicate): TAccumulator;
```

**Every accumulator answers a `TSerializable` scalar** (an int64 or a double),
so a pipeline's result can be encoded with the same codecs and sent as a reply
with no conversion.

## The retention rule (decision 12), stated once

A value is valid until its arena is reset; `TSerializable` does not remember its
arena. **A stage that keeps a row across batches must copy it into its own
arena.** In v1 no stage retains a row — the streaming and accumulator stages
hold values, not rows. The rule is in the contract so that the first retaining
stage (a bounded sort, a group-by) is written correctly, and so a test can
assert it with an arena reset between batches.

## The blocking class, and why refusing is the v1 answer

`Sort`, `GroupBy`, `Distinct` and `Join` need either the whole set in memory (the
dataframe the feature exists to avoid) or a spill file (a large lift). v1
**answers a named error** — `EBlockingOperator` — so a caller cannot build a
pipeline that silently grows without limit. The decision to add a bounded or
spilling form is deferred and recorded in the FEATURE's future considerations.

## Testing requirements

- **Every operator** as a unit test over rows: a filter keeps and drops, a select
  projects, a derive reads two columns and emits a third, a cast re-types, a
  fill-null replaces a missing value, a limit stops.
- **Composition**: a 3-stage chain over a 1,000-row source gives the same result
  as the stages applied by hand.
- **The retention rule**: a stage that copies survives an arena reset between
  batches; a stage that does not is a documented bug, not a silent one.
- **Constant memory**: a flat RSS profile over a source much larger than the
  data would fit (a bench, `examples/`, the `transcode_bench` pattern).
- **The blocking refusal**: a sort stage raises the named error, not an OOM.
- No socket, no reactor, no codec in any of the above.

## Prior art (Ponytail, rung by rung)

- **Rung 1 — build it?** The composition and the retention rule are the reusable
  part; a per-endpoint loop is not. The validation slot is a filter — this is
  where it lands.
- **Rung 2 — reuse:** `TSerializable` (rows), `ValueNext` (the O(1) iterator),
  `TArena` (the lifetime), the `bsMore`/`bsDone` batch shape (the source), the
  Postgres `TQueryResult.Rows` (the first streamed source).
- **Rung 3–6 — RTL/platform/deps:** none. A dataframe library is rejected: it
  brings the whole-table model this feature exists to avoid.

## Out of scope for v1

Parallel stages, NDJSON decoding, a column store, a schema object, an expression
language, and any blocking operator.
