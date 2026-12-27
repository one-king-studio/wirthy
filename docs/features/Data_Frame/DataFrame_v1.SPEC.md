# Component Specification: Data Frame v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** done — implemented in `src/support/Wirthy.DataFrame.pas`.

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
| 4 | Runtime typing | **A kind per column** — `ckAny`, `ckInt64`, `ckDouble`, `ckText`, `ckBool`. Set by a producer (OID / field type) or inferred on the first value. **AMENDED by decision 23 (2026-12-26): the kind is NOT "just a label" — it is the runtime typing, and the runtime typing is Validation.** This row originally ended "a label, not a type system", which reversed the operator's 2026-12-24 decision. |
| 5 | Ownership | **The frame copies.** `AddRow` deep-copies into the frame's own arena, so a driver's arena can be reset. Requires `ValueCopy`. |
| 6 | Transforms | **MUTATE IN PLACE and return `Self`** (eager), so a chain is one object, one free and no copying. `Filter`, `Select`, `Drop`, `Rename`, `Derive`, `Cast`, `FillNull`, `Limit`. **`Clone` is the only copy** — for branching, or parallel work. |
| 7 | Authoring surface | **Callbacks over a row view.** No expression DSL. |
| 8 | Accumulators | **`Count`, `Sum`, `Min`, `Max`, `Mean`, `Any`, `All`** — each answers a `TSerializable` scalar. |
| 9 | Encoding | **`ToSerializable(AArena): TSerializable`** → a `vkArray` of `vkMap`s → `JsonEncode` with no new codec. |
| 10 | Blocking operators | **Out of scope for v1, then SHIPPED** (decisions 17–18): `Sort`, `GroupBy`, `Distinct` are on the frame; the materialised set is what makes them affordable. A stream frame refuses them by name (`EBlockingOperator`). |
| 11 | Placement | **`src/support`** (index 1) beside `TSerializable` — the value model it is built on. `database` (13) may produce it. |
| 12 | Not `Transcode` | Different concern: `Transcode` is the lexical codec pass (5.40×, no graph); this reads values. |
| 13 | No schema, no index | **AMENDED by decision 23:** there is no schema *object*, no index, no planner — but the **rule set on a column IS the schema-like object**, and it is what the runtime typing is. This row originally said "a column kind is a label"; it is not, it is the type the rules give. |
| 14 | Immutability | **Mutable by default, `Clone` to branch.** A frame is a value you own; a transform changes it. Parallel work clones first, then operates on two separate frames. |
| 15 | Reclaim | **Dead slots always, arena garbage amortised.** A mutator drops the dead cell slots for free; the arena is compacted when waste exceeds about half. `Compact` is public for a caller who knows. |
| 16 | The shape invariant | **`Length(FCells[c]) = FRows` for every column `c`, always.** `AddColumn` after rows pads the new column with `vkNull`; `SetCell` fills it; a mutator validates BEFORE it changes anything. |
| 17 | The ordering class lives on the frame | **`Sort` and `Distinct` are in place** (a stable merge sort over row indices; distinct = sort then keep the first of each run, no hash table). `CmpCells` decides from the VALUES: numbers numerically across int64/double, text bytewise, bool false-before-true, **nulls last in both directions**. |
| 18 | `GroupBy` is an ITERATOR and does NOT mutate | `GroupBy(col)` returns an iterator over **contiguous index runs** (one index array, the frame untouched). `Next`, then `Current` = `(Key, Start, Count)`. **`Group` returns a READ-ONLY `TDataFrame` view** over the parent's columns plus that index run — so *all tabular things are frames*, and `Group.GroupBy(...)` nests (index maps compose; depth is arbitrary at 4 bytes a row per level). A view's mutators raise; `Clone` it to transform. |
| 19 | A view is a row map | `TDataFrame` gains `FParent` + `FRowMap: array of Integer` (nil on a root = identity). **All READS route through one accessor** (`RowAt`), so a view reads the parent's cells without copying. The prerequisite for `GroupBy` and for a stream frame's window. |
| 20 | The clients' `Rows` IS a `TDataFrame` | `TDbResult.Rows` / `TMyResult.Rows` become the frame itself (built from the query rows by the existing `ToDataFrame`); callers stop calling `ToDataFrame`. **The client OWNS it** — rebuilt on the next `Query`, freed on destroy (borrowed, as today's pointer is). |
| 21 | Streaming is a SUBCLASS, and it is **LAZY** | `TStreamFrame = class(TDataFrame)` fed from a `TRowSource`, **overriding the ordering class to refuse** (`Sort`, `Distinct`, `GroupBy` raise `EBlockingOperator` — the refusal list `Wirthy.Transform` owned). **LAZY: it pulls a batch, runs the stages, hands rows back — constant memory, never materialised** (decided 2026-12-25). `Wirthy.Transform` is RETIRED in its favour: the stream frame owns the stages and the accumulators, and its `EBlockingOperator` replaces Transform's refusal list. |
| 22 | What a LAZY frame's reads mean | A `TStreamFrame` is a frame **of the current batch**, never of the set. `NextBatch` pulls one batch, clears the previous rows (columns and kinds survive) and loads it, so **`RowCount`, `Cell`, `Row`, the accumulators and `ToSerializable` all describe the batch in hand** — there is no total row count up front and none is claimed. The columns come from the **first row's keys** (a source declares no schema); on a later batch a key the columns do not know is ignored and a column the row omits reads `vkNull`, which is the same "absent is null" rule `TRowView.Value` uses. A row that is not a `vkMap` raises `EDataFrame`. The inherited transforms act on the current batch in place; the ordering class (`Sort`, `Distinct`, `GroupBy`) is OVERRIDDEN to raise `EBlockingOperator`. |
| 23 | **Validation and runtime typing are ONE THING** — and it is **its own library, not a feature of this one** (the operator's ruling, recorded 2026-12-26; amended same day) | **Operator, 2026-12-24:** "My thoughts on static typing is to leverage **Validation as a sort of runtime typing** to avoid having to define a statically typed record that needs conversion." **Operator, 2026-12-26:** it "is not a feature of the dataframe but it's own (which the dataframe can leverage). It's only dependency would be TSerializable. It main purpose is to be a contract (schema) that defines and guarantees the shape of the serializable data." So: a **contract is the type** and checking a value against it **is** the runtime typing — one mechanism, two uses — but the **library lives in `src/validation`, depends only on `TSerializable`, and the frame only *leverages* it**: a dataframe column may carry a contract as **metadata**, and nothing is checked until asked (explicit check, insert, or extract). The one-way rule means the frame can never depend on the contract (`support` is index 1, `validation` is 11); validation maps a contract to a `TColumnKind` + a `TRowPredicate` instead — `Validation_v1.SPEC.md` decision 2. The consequence for the two rows above: **decision 4 is amended** (the kind is the runtime typing, not a label) and **decision 13 is amended** (a column's rule set is the schema-like object; there is still no planner, no index). See `docs/features/Validation/` (FEATURE + SPEC). |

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
    { Declare a column. AFTER the first AddRow it PADS the existing rows with
      vkNull so the shape invariant holds (decision 16) - which is what lets
      Derive append a column to a populated frame. }
    procedure AddColumn(const AName: string; AKind: TColumnKind = ckAny);
    { Append a row. Copies every value into the frame's own arena, so the
      producer's arena can be reset immediately afterwards. }
    procedure AddRow(const AValues: array of TSerializable);
    { Replace one cell. Copies into the frame's own arena. }
    procedure SetCell(ACol, ARow: Integer; const AValue: TSerializable);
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

    { ---- the transforms: MUTATE THIS FRAME IN PLACE and return Self ---- }
    { One object, one free, no copying - a chain is `F.Filter(p).Select([...])`
      and you free only the frame you started with. VALIDATE BEFORE MUTATING:
      a bad column name raises with the frame untouched. }
    function Filter(const APred: TRowPredicate): TDataFrame;
    function Select(const ACols: array of string): TDataFrame;
    function Drop(const ACols: array of string): TDataFrame;
    function Rename(const AFrom, ATo: string): TDataFrame;
    function Derive(const AName: string; const AFn: TRowFn;
      AKind: TColumnKind = ckAny): TDataFrame;
    function Cast(const ACol: string; ATo: TColumnKind): TDataFrame;
    function FillNull(const ACol: string; const AFill: TSerializable): TDataFrame;
    function Limit(AMax: Integer): TDataFrame;

    { ---- the ORDERING class (decisions 17-18): the whole set in hand, which
      is what a materialised frame has. A stream frame refuses them. ---- }
    { Sort by one column, in place: STABLE, nulls last, kind-aware. }
    function Sort(const ACol: string; ADescending: Boolean = False): TDataFrame; virtual;
    { Distinct by one column, in place: the FIRST of each run is kept. }
    function Distinct(const ACol: string): TDataFrame; virtual;
    { The GROUPBY ITERATOR (decision 18): does NOT mutate. Caller frees it. }
    function GroupBy(const ACol: string): TGroupBy; virtual;

    { ---- branching: the ONLY copy of a frame ---- }
    { A deep, independent copy - the one frame a caller frees besides the
      original. For parallel work: clone, then mutate each separately. }
    function Clone: TDataFrame;
    { A read-only VIEW over this frame's rows AMap (decision 19). Shares the
      parent's columns and has no arena; mutators raise EDataFrame. }
    function ViewOf(const AMap: array of Integer): TDataFrame;
    { Rebuild the arena in place, reclaiming the string payloads of dropped
      cells. Mutators call it when waste exceeds about half; a caller who knows
      better may call it directly. }
    procedure Compact;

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

`examples/transform_bench.pas`, 5 columns × 200,000 rows, same data in all three
(re-measured 2026-12-26 — within noise of the original; the record is
`docs/research/benchmarks.md` § *The data frame*):

| layout | bytes/row | build ns | sum ns | filter ns | random row ns |
| --- | --- | --- | --- | --- | --- |
| `rowmap` — `array of vkMap` (today) | 472.0 | 615.0 | 45.9 | 32.9 | 242.6 |
| `colmap` — column-major, boxed | 144.0 | 112.6 | 3.8 | 1.2 | 6.0 |
| `coltyped` — column-major, typed | 64.6 | 28.6 | 3.7 | 1.4 | 3.5 |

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

`examples/dataframe_bench.pas` drives the **real `TDataFrame`** on the shape a
reporting query returns — 64 columns, a million rows, 64M cells. Re-measured
2026-12-26 (after the mutable rewrite and the `RowAt` inline, `5dfe9a3`); the
full record is `docs/research/benchmarks.md` § *The data frame*:

```
BUILD     313,510 rows/s      20,064,656 cells/s
        memory 1796.1 B/row    28.1 B/cell   RSS +1,753,996 KiB

SCAN      588,141,192 rows/s   (F.Sum on one int64 column)
MEAN      264,164,501 rows/s   (F.Mean on one double column)
ROW           888,772 rows/s   (16 int columns of a random row)
CLONE         310,025 rows/s   (F.Clone — the only deep copy)
FILTER      4,039,517 rows/s   in place
SELECT      7,517,421 rows/s   in place
DERIVE      8,978,354 rows/s   in place
```

At 200,000 × 64 (12.8M cells) the same arms read BUILD 260,401, 1805.5 B/row,
SCAN 808,430,311, MEAN 274,480,580, ROW 923,153, CLONE 278,546, FILTER 4,539,958,
SELECT 7,650,929, DERIVE 9,127,344 — memory is flat in row count.

**What the numbers say:**

- **28 bytes a cell, 1.8 KB a row** at 64 columns — the boxed cell is 24 bytes
  plus arena slack, and that is the honest cost of the v1 layout.
- **A column scan is ~0.6–0.8 BILLION rows a second** — ~1.7 ns a row, because
  the cells are contiguous and the kind check is the only branch. (It read 334M
  until `5dfe9a3`: decision 19 routes every read through `RowAt`, which was not
  `inline`, so the scan paid a call per row.)
- **Why the mutable design:** FILTER/SELECT/DERIVE run at **4–9M rows/s against
  CLONE's 310k — 13–29× cheaper** — because they move the 24-byte cell records
  and the column arrays by pointer, where a copy-per-stage transform paid `Clone`.
- **A random row costs ~1 µs** for 16 columns (one subscript per field). That is
  the "row is a view" cost.
- **Building is the slowest pass** — it allocates the text cells into the arena
  one at a time. That is the `ValueCopy` cost the frame pays on every `AddRow`
  from a driver.

**v1 is `colmap`**: no new value types, `vkNull` is a valid cell, and a cast is
a cell rewrite. `coltyped` is the measured follow-up — 2.2× the memory and
2.8× the build — and decision 3 keeps it behind the same API so nothing
outside the unit changes.

## The retention rule

The frame **owns** its values: `AddRow` copies each into the frame's arena via
`ValueCopy`, so a caller may reset its own arena straight after `AddRow`. A
transform mutates in place and copies NOTHING — the surviving cells keep their
arena bytes. `Clone` and `Compact` are the only two operations that deep-copy.

The arena must not relocate under a live pointer — `TArena` grew that way until
2026-12-25 (`a4dc9b0`, blocks are chained now), which is what makes a frame that
holds `TSerializable` cells in its arena safe. `Compact` rebuilds the arena in
place, which is the one moment an existing cell pointer is replaced.

## The transforms — MUTABLE, IN PLACE, RETURNING `Self`

**A CHAIN IS ONE OBJECT.** `F.Filter(p).Derive(...).Select([...])` mutates `F`
at each step and returns `Self`, so there are no intermediate frames to leak and
one `Free` at the end. (It used to return a new frame per stage; the leak gate
caught a fluent chain orphaning every intermediate, and the copy was also the
cost — `dataframe_bench` measured SELECT at 8.9M rows/s against a 539M rows/s
scan, ~100×, because it copied each cell.)

**`Clone` IS THE ONLY COPY.** Branching (`ByCountry := F.Clone; F.Filter(uk);
ByCountry.Filter(2025)`), or parallel work: clone first, then mutate each
separately.

- **`Filter`** — keeps the rows the predicate accepts, compacting the column
  arrays in place. No cell is copied; the surviving cells keep their arena bytes.
- **`Select` / `Drop`** — projection by name; the columns keep their kinds.
- **`Rename`** — renames one column; a collision is refused.
- **`Derive`** — appends a column (`AddColumn` pads the existing rows with
  `vkNull`) then fills it from a callback over the row view.
- **`Cast`** — re-types one column (`ckText` ↔ `ckInt64` ↔ `ckDouble` ↔ `ckBool`);
  a value that cannot convert becomes `vkNull` and the row count is preserved.
- **`FillNull`** — replaces `vkNull` cells in one column with a value.
- **`Limit`** — truncates to the first N rows.

**VALIDATE BEFORE MUTATING.** A bad column name, a rename collision or a bad
cast raises with the frame untouched — a failed transform must not leave a
half-transformed frame.

**Named errors** (not silent): a column that does not exist, a rename collision,
a cast of a column kind, a `Sum` on a non-numeric column.

### Reclaim: dead slots always, arena garbage amortised (decision 15)

A cell is a 24-byte record in `FCells[c]`; the bytes it points at live in the
frame's own arena. Dropping a row reclaims its SLOT for free (`Filter`/`Limit`
move the records), but its string payload stays in the arena until the arena is
rebuilt.

- **Always:** the array reclaim is part of the mutator — no extra cost.
- **Amortised:** after a compaction, record `(used, cells)`. The average
  bytes-per-cell then estimates live bytes as `FRows * ColumnCount * bytesPerCell`;
  compact when waste (arena `Used` minus that estimate) exceeds about half.
  Dropping a column or 90% of rows trips it in one step; a chain that filters a
  little at a time trips it occasionally. **`Compact`** is public for a caller
  who knows.
- **`Clear`** resets the arena and is the degenerate case.

Compacting on EVERY mutation would deep-copy the live set per stage — exactly
the ~100× cost the mutable design removes.

### The shape invariant (decision 16)

`Length(FCells[c]) = FRows` for every column `c`, **always**.

- **`AddColumn` after rows** pads the new column with `vkNull` (it used to append
  a zero-length array, which made `Cell` raise `ERangeError`).
- **`SetCell(col, row, value)`** fills a cell (copied into the frame's arena) —
  without it a column added late would be all nulls that can never be filled.
  It is also the honest way to make a mutable frame editable.
- Every mutator either preserves the invariant or restores it before returning.

### A `TRowView` is invalidated by mutation

A view holds `Frame` + `Index`; after an in-place `Filter`, index 3 is a different
row. No memory unsafety — the view reads whatever is at that index — but it
silently means something else. Same rule as a mutable container's iterators:
re-take the view. Documented, not guarded.

## The accumulators

`Count` is the row count. `Sum`, `Min`, `Max`, `Mean` scan one column; `Sum` and
`Mean` are numeric (`ckInt64`/`ckDouble`), `Min`/`Max` compare within the column's
kind. `Any`/`All` short-circuit on a row predicate. **All answer a
`TSerializable` scalar** — `vkInt64` for `Count`, `vkDouble` for `Mean`, and the
column's own kind for `Sum`/`Min`/`Max` — so a result encodes with the same codecs.

## Producers

- **`Wirthy.PgQuery`** and **`Wirthy.MyQuery`** hand their rows to a `TDataFrame`
  instead of (or as well as) keeping `FRows`. **The Postgres column list is
  exposed**: `TPgQuery.Columns: TPgColumns` — landed, and it is where the frame's
  column kinds come from.
- **`TDataFrame.ToSerializable`** is the bridge to `JsonEncode`:
  `JsonEncode(TJsonValue(DF.ToSerializable(@Arena)), …)`.
- A **stream frame** (`TStreamFrame`, decisions 21–22) pulls batches from a
  `TRowSource`; `Wirthy.Transform` is retired.
- The **clients' `Rows` IS the frame** (decision 20): `TDbResult.Rows` and
  `TMyResult.Rows` are `TDataFrame`, built by the existing `ToDataFrame`.

## The stream frame (decisions 21, 22)

```pascal
{ Raised when a BLOCKING operator is asked for on a frame that cannot do it. }
EBlockingOperator = class(Exception);

{ THE SOURCE: rows in BATCHES, from the source's own arena. }
TRowSource = interface
  function NextBatch(out ARows: TSerializable): Boolean;
  function AtEnd: Boolean;
end;

TStreamFrame = class(TDataFrame)
  constructor Create(const ASource: TRowSource);
  function NextBatch: Boolean;
  function Sort(const ACol: string; ADescending: Boolean = False): TDataFrame; override;
  function Distinct(const ACol: string): TDataFrame; override;
  function GroupBy(const ACol: string): TGroupBy; override;
end;
```

`TRowSource` and `EBlockingOperator` live in `Wirthy.DataFrame`; `Wirthy.Transform`
is retired. **The frame IS the batch**: `while S.NextBatch do …` reads, filters,
sums and encodes one batch at a time — constant memory, never the set. The read
surface is the parent's, so `S.Row(0).Value('id')` and `S.Sum('id')` work
unchanged; only the ordering class refuses, by name.

**A caveat that WAS, now fixed:** a row that is not a `vkMap` used to raise
`EDataFrame` only once columns existed — on the **first** batch the
column-declaring block skipped a non-map first row, so `NextBatch` returned
`True` with `ColumnCount = 0` and no exception. `NextBatch` now checks the kind
before declaring columns (`AStreamFrameRaisesOnANonMapRow`), and the other two
decision-22 edges — an unknown key ignored, an omitted column read as `vkNull` —
are covered by `AStreamFrameIgnoresAnUnknownKeyAndNullsAnOmittedColumn`.

## Testing requirements

- **The shape**: `AddColumn` / `AddRow` / `RowCount` / `ColumnName` /
  `ColIndex`; a row view reads by name and by ordinal.
- **Column-major access**: `Cell(col, row)` and `Row(i)` agree; a column scan
  visits rows in order.
- **Every transform**: a filter keeps and drops, a select projects, a derive
  reads two columns and emits a third, a cast re-types, a fill-null replaces,
  a limit stops — each **mutates the frame in place and returns Self**.
- **Composition**: a 3-stage chain mutates the one frame and equals the stages
  applied one at a time.
- **`Clone`**: an independent deep copy; mutating the clone leaves the original
  unchanged.
- **`Compact`**: reclaims the arena garbage of dropped rows; the rows read the
  same afterwards.
- **The invariant**: `AddColumn` after rows pads with `vkNull`; `SetCell` fills
  a cell; every column array is `FRows` long.
- **Validate before mutating**: a bad select/rename/cast raises with the frame
  unchanged.
- **Accumulators**: each answers the right value *and the right kind*.
- **Encoding**: `ToSerializable` → `JsonEncode` produces the expected JSON text
  (assert the text, not a row count).
- **Ownership**: `AddRow` copies — reset the producer's arena, then read the
  frame.
- **Errors**: a missing column, a rename collision, a `Sum` on a text column.
- **`ValueCopy`**: copies a scalar, a string, and a nested aggregate; the copy
  survives the source arena being reset.
- **The ordering class** (decisions 17–18): `Sort` is stable, puts nulls last in
  both directions, compares int64/double numerically and text bytewise;
  `Distinct` keeps the first of each run; `GroupBy` sorts an index array without
  mutating the frame, and its `Group` is a read-only view that nests and refuses
  mutation. **`Sort`/`Distinct` are covered by five tests** added after a review
  found `6389e58` shipped them untested (`SortOrdersByValueAndPutsNullsLast`,
  `SortIsStableAndReturnsSelf`, `SortComparesAcrossKinds`,
  `DistinctKeepsTheFirstOfEachRun`, `SortAndDistinctOnAMissingColumnRaise`);
  `GroupBy` has three (`GroupByIteratesContiguousRuns`,
  `GroupByDoesNotMutateTheFrame`, `AGroupIsAReadOnlyFrameAndNests`) plus
  `AViewRefusesMutation`.
- **The stream frame** (decisions 21–22): one batch at a time (never more rows
  than the batch), the columns taken from the first row's keys, the previous
  batch's rows cleared while the columns survive, the inherited transforms
  acting on the current batch, `Sort`/`Distinct`/`GroupBy` raising
  `EBlockingOperator`, and the decision-22 edges — an unknown key ignored, an
  omitted column read as `vkNull`, a non-map row raising `EDataFrame`
  (`AStreamFrameIgnoresAnUnknownKeyAndNullsAnOmittedColumn`,
  `AStreamFrameRaisesOnANonMapRow`).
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

Join, a schema object, an index, an expression language, typed dense columns, a
selection vector, dictionary encoding, and NDJSON. **Sort, group-by and distinct
were out of scope for v1 and shipped in it** (decisions 17–18); a real
`TRowSource` (a queue stream, a paged query) is still open — the only
implementer today is the `TBatchSource` test fixture.
