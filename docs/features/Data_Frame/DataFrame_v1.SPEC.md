# Component Specification: Data Frame v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** specced — no code.

## Purpose

One type that owns a set of rows, stored **column-major**, with a **row as a
view** over the columns — plus the common map/reduce transforms as methods and
one call to a JSON-encodable value. Pure over `TSerializable` and `TArena`.

## Settled decisions

| # | Decision | Value |
| --- | --- | --- |
| 1 | Storage | **Column-major**: each column is its own contiguous array, indexed by row ordinal. Measured 0.31× the memory of a row map (`transform_bench`). |
| 2 | Row | **A view, never stored.** `Row(i)` gathers `(col0[i], col1[i], …)` on demand — O(1) per field. |
| 3 | v1 cell representation | **Boxed `TSerializable`** (`colmap`) in v1; typed dense arrays (`coltyped`) are a measured follow-up behind the same API. |
| 4 | Runtime typing | **A kind per column** — `ckAny`, `ckInt64`, `ckDouble`, `ckText`, `ckBool`. Set by a producer (OID / field type) or inferred on the first value. A label, not a type system. |
| 5 | Ownership | **The frame copies.** `AddRow` deep-copies into the frame's own arena, so a driver's arena can be reset. Requires `ValueCopy`. |
| 6 | Transforms | **Methods returning a NEW frame** (eager). `Filter`, `Select`, `Drop`, `Rename`, `Derive`, `Cast`, `FillNull`, `Limit`. |
| 7 | Authoring surface | **Callbacks over a row view.** No expression DSL. |
| 8 | Accumulators | **`Count`, `Sum`, `Min`, `Max`, `Mean`, `Any`, `All`** — each answers a `TSerializable` scalar. |
| 9 | Encoding | **`ToSerializable(AArena): TSerializable`** → a `vkArray` of `vkMap`s → `JsonEncode` with no new codec. |
| 10 | Blocking operators | **Out of scope for v1**: `Sort`, `GroupBy`, `Distinct`. Now affordable (the set is materialised) but need collation and null-ordering decisions. |
| 11 | Placement | **`src/support`** (index 1) beside `TSerializable` — the value model it is built on. `database` (13) may produce it. |
| 12 | Not `Transcode` | Different concern: `Transcode` is the lexical codec pass (5.40×, no graph); this reads values. |
| 13 | No schema, no index | A column kind is a label; there is no schema object, no index, no planner. |

## Contracts

```pascal
unit Wirthy.DataFrame;
{ A columnar, owning row set with the common transforms. Pure over
  TSerializable and TArena - no codec, no socket, no database. }

type
  { The runtime type of a column. ckAny means "not declared"; a producer with a
    field type (a Postgres type OID, a MySQL field type) sets the exact one. }
  TColumnKind = (ckAny, ckInt64, ckDouble, ckText, ckBool);

  { A ROW AS A VIEW. Gathered from the columns on demand - never stored as a
    map. Cheap to copy: two words. The frame must outlive the view. }
  TRowView = record
    Frame: TDataFrame;
    Index: Integer;
    function Value(const AName: string): TSerializable;
    function ValueAt(AOrdinal: Integer): TSerializable;
    function Has(const AName: string): Boolean;
  end;

  { A PREDICATE over one row; True = keep. }
  TRowPredicate = function(const ARow: TRowView): Boolean of object;

  { A DERIVED VALUE from one row. }
  TRowFn = function(const ARow: TRowView): TSerializable of object;

  TDataFrame = class
  public
    constructor Create;
    destructor Destroy; override;

    { ---- building ---- }
    { Declare a column. Producers that know their field types (the database
      drivers) declare them first; ckAny is for a source that does not. }
    procedure AddColumn(const AName: string; AKind: TColumnKind = ckAny);
    { Append a row. Copies every value into the frame's own arena, so the
      producer's arena can be reset immediately afterwards. }
    procedure AddRow(const AValues: array of TSerializable);
    procedure Clear;

    { ---- shape ---- }
    function RowCount: Integer;
    function ColumnCount: Integer;
    function ColumnName(AOrdinal: Integer): string;
    function ColumnKind(AOrdinal: Integer): TColumnKind;
    { Column ordinal by name, or -1 when absent. A linear scan: a frame has few
      columns, and a map key lookup does not exist in the value model. }
    function ColIndex(const AName: string): Integer;

    { ---- reading ---- }
    { O(1) per field: the cell comes straight from its column array. }
    function Cell(ACol, ARow: Integer): TSerializable;
    function Row(AIndex: Integer): TRowView;

    { ---- the transforms: each returns a NEW frame, eagerly ---- }
    function Filter(const APred: TRowPredicate): TDataFrame;
    function Select(const ACols: array of string): TDataFrame;
    function Drop(const ACols: array of string): TDataFrame;
    function Rename(const AFrom, ATo: string): TDataFrame;
    function Derive(const AName: string; const AFn: TRowFn;
      AKind: TColumnKind = ckAny): TDataFrame;
    function Cast(const ACol: string; ATo: TColumnKind): TDataFrame;
    function FillNull(const ACol: string; const AFill: TSerializable): TDataFrame;
    function Limit(AMax: Integer): TDataFrame;

    { ---- the accumulators: one TSerializable scalar each ---- }
    function Count: Int64;
    function Sum(const ACol: string): TSerializable;
    function Min(const ACol: string): TSerializable;
    function Max(const ACol: string): TSerializable;
    function Mean(const ACol: string): TSerializable;
    function Any(const APred: TRowPredicate): Boolean;
    function All(const APred: TRowPredicate): Boolean;

    { ---- encoding ---- }
    { A vkArray of vkMap rows in AArena - the argument JsonEncode takes. The
      caller owns AArena; the frame's own storage is not disturbed. }
    function ToSerializable(AArena: PArena): TSerializable;
  end;
```

**And the one new primitive in `Wirthy.Serializable`** (decision 5 — a frame
that owns values cannot copy them without it):

```pascal
{ A DEEP COPY of AValue into AArena. A scalar copies by value; a statistical
  string copies its bytes; an aggregate copies its chunk chain and then each
  item recursively. The source must already be valid for its own arena. }
function ValueCopy(AArena: PArena; const AValue: TSerializable): TSerializable;
```

## The layout, and why it is this one

`examples/transform_bench.pas`, 5 columns × 200,000 rows, same data in all three:

| layout | bytes/row | build ns | sum ns | filter ns | random row ns |
| --- | --- | --- | --- | --- | --- |
| `rowmap` — `array of vkMap` (today) | 472.0 | 614.2 | 48.1 | 32.1 | 246.1 |
| `colmap` — column-major, boxed | 144.0 | 113.1 | 3.8 | 1.2 | 6.1 |
| `coltyped` — column-major, typed | 64.6 | 27.4 | 3.7 | 1.4 | 3.7 |

- **Columns win on every axis measured**: memory (0.31×), a column scan (~13×),
  a random row (~40×), and build (5×) — the last because the row map copies every
  column *name* into the arena once per row.
- **v1 is `colmap`**: no new value types, `vkNull` is a valid cell, and a cast is
  a cell rewrite. `coltyped` is the measured follow-up — 2.2× the memory and
  2.8× the build — and decision 3 keeps it behind the same API so nothing
  outside the unit changes.

**The row view is the other half.** A row map costs a chunk-chain walk per read;
a view over columns is a subscript per field. `ValueAt` on a chunk chain is O(n)
by design — that is why the random-row arm is 40× apart.

### At scale: 64 columns × 1,000,000 rows

`examples/dataframe_bench.pas` prices the CHOSEN layout (boxed columns) on the
shape a reporting query returns — 64 columns, a million rows, 64M cells:

```
BUILD     741,077 rows/s      47,428,926 cells/s  (1.349 s)
        memory 1856.5 B/row    29.0 B/cell   arena=250000 KiB  RSS +1,812,996 KiB

SCAN     539,089,370 rows/s   (sum one int column)
MEAN     260,591,548 rows/s   (mean one double column)
FILTER   551,967,765 rows/s   (keep where col0 > 50000)
DERIVE   130,374,408 rows/s   (new column from two others)
SELECT     8,946,627 rows/s   (project 8 of 64 columns)
ROW        2,296,280 rows/s   (read ALL 64 columns of a row)

select frame: RSS +210,996 KiB  (216.1 B/row for 8 columns)
```

**What the numbers say:**

- **29 bytes a cell, 1.86 KB a row** at 64 columns — the boxed cell is 24 bytes
  plus the arena padding, and that is the honest cost of the v1 layout.
- **A column scan is half a BILLION rows a second** — 5.4e8 rows/s is ~1.9 ns
  a row, because the cells are contiguous and the kind check is the only branch.
- **A random row over 64 columns is 2.3M rows/s** — 0.44 µs to gather 64 cells,
  ~7 ns a field. That is the "row is a view" cost: one subscript per column.
- **SELECT is ~100× slower than a scan** (8.9M vs 540M rows/s) — it copies 8
  columns into a fresh frame, and the copy is the cost. A `vmov`-style memcpy of
  the contiguous column arrays would close most of that, which is the argument for
  a typed dense column rather than a copy per cell.
- **Building is the slowest operation** (1.3 s for 64M cells) — it allocates the
  text cells into the arena one at a time. That is the `ValueCopy` cost the frame
  will pay on every `AddRow` from a driver.

**v1 is `colmap`**: no new value types, `vkNull` is a valid cell, and a cast is
a cell rewrite. `coltyped` is the measured follow-up — 2.2× the memory and
2.8× the build — and decision 3 keeps it behind the same API so nothing
outside the unit changes.

## The retention rule

The frame **owns** its values: `AddRow` copies each into the frame's arena via
`ValueCopy`, and a transform copies the survivors into the destination frame's
arena. A caller may therefore reset its own arena straight after `AddRow`, and
may free a transformed-away frame.

The arena must not relocate under a live pointer — `TArena` grew that way until
2026-12-25 (`a4dc9b0`, blocks are chained now), which is what makes a frame that
holds `TSerializable` cells in its arena safe.

## The transforms

**A CALLER MUST FREE EACH STAGE — THERE IS NO FLUENT CHAIN.** Every transform
returns a NEW `TDataFrame`, so `F.Filter(p).Derive(...).Select(...)` (or
reassigning one variable) leaks every intermediate frame. The leak gate caught
exactly that in the first version of the chain test. Held and freed one at a
time (`S1 := F.Filter(p); S2 := S1.Derive(...); ... finally S2.Free; S1.Free`),
a chain is correct. A fluent authoring form would need an owned-chain helper
(a builder that frees the intermediates) — named here, not in v1.

Each is a **new frame**; the source is untouched. This is what makes
`df.Filter(p).Select([...])` readable and a frame safe to keep.

- **`Filter`** — keeps the rows the predicate accepts. Copies each kept row's
  cells into the new frame.
- **`Select` / `Drop`** — projection by name; the columns keep their kinds.
- **`Rename`** — renames one column; a collision is refused.
- **`Derive`** — appends a column computed by a callback from the row view.
- **`Cast`** — re-types one column (`ckText` ↔ `ckInt64` ↔ `ckDouble` ↔ `ckBool`);
  a value that cannot convert becomes `vkNull` and the row count is preserved.
- **`FillNull`** — replaces `vkNull` cells in one column with a value.
- **`Limit`** — the first N rows.

**Named errors** (not silent): a column that does not exist, a rename collision,
a cast of a column kind, a `Sum` on a non-numeric column.

## The accumulators

`Count` is the row count. `Sum`, `Min`, `Max`, `Mean` scan one column; `Sum` and
`Mean` are numeric (`ckInt64`/`ckDouble`), `Min`/`Max` compare within the column's
kind. `Any`/`All` short-circuit on a row predicate. **All answer a
`TSerializable` scalar** — `vkInt64` for `Count`, `vkDouble` for `Mean`, and the
column's own kind for `Sum`/`Min`/`Max` — so a result encodes with the same codecs.

## Producers

- **`Wirthy.PgQuery`** and **`Wirthy.MyQuery`** hand their rows to a `TDataFrame`
  instead of (or as well as) keeping `FRows`. The Postgres column list becomes
  reachable — `TPgColumns` exists and is not exposed today.
- **`TDataFrame.ToSerializable`** is the bridge to `JsonEncode`:
  `JsonEncode(TJsonValue(DF.ToSerializable(@Arena)), …)`.
- A **`TDataFrame` can be a `TRowSource`** for the streaming pipeline
  (`Streaming_Transforms`) — the whole set is one batch.

## Testing requirements

- **The shape**: `AddColumn` / `AddRow` / `RowCount` / `ColumnName` /
  `ColIndex`; a row view reads by name and by ordinal.
- **Column-major access**: `Cell(col, row)` and `Row(i)` agree; a column scan
  visits rows in order.
- **Every transform**: a filter keeps and drops, a select projects, a derive
  reads two columns and emits a third, a cast re-types, a fill-null replaces,
  a limit stops — each **returns a new frame and leaves the source intact**.
- **Composition**: a 3-stage chain equals the stages applied by hand.
- **Accumulators**: each answers the right value *and the right kind*.
- **Encoding**: `ToSerializable` → `JsonEncode` produces the expected JSON text
  (assert the text, not a row count).
- **Ownership**: `AddRow` copies — reset the producer's arena, then read the
  frame.
- **Errors**: a missing column, a rename collision, a `Sum` on a text column.
- **`ValueCopy`**: copies a scalar, a string, and a nested aggregate; the copy
  survives the source arena being reset.
- **Measurement** (not a unit test): `examples/transform_bench.pas` already
  proves the layout claim; re-run when typed columns land.

## Prior art (Ponytail, rung by rung)

- **Rung 1 — build it?** Two drivers produce near-identical result objects and
  neither can be transformed. The reusable part is the layout, the ownership rule
  and the column kinds; a per-endpoint loop is not.
- **Rung 2 — reuse:** `TSerializable` (the cell), `TArena` (the arena),
  `ValueNext`/`ValueAt` (traversal), `TQueryResult`-shaped rows, `JsonEncode`
  (the encoder), the `bsMore`/`bsDone` source shape for streaming.
- **Rung 3–6:** none. A dataframe library of `deps/` is rejected — it brings the
  whole-table-with-index model this feature is careful about.

## Out of scope for v1

Sort, group-by, distinct, join, a schema object, an index, an expression
language, typed dense columns, a selection vector, dictionary encoding, and
NDJSON.
