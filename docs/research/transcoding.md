# Transcoding — what skipping the value model is worth, measured

**Question.** Our codecs decode bytes into a `TSerializable` graph and encode the
graph back out. For a payload that is only *passing through* — a JSON request body
answered with JSON, a Postgres `DataRow` served as JSON — the graph is built and
thrown away. What would a **fused text-to-text pass** buy: walk the source
grammar, copy the payload spans verbatim, with no value model, no arena and no
graph at all?

**Answer, measured on this machine (`-O2`):** **5.40×** on a 40 KB mixed JSON
document — 745.2 µs → 137.9 µs, i.e. 54.5 MB/s → 294.3 MB/s.

## The experiment

`examples/transcode_bench.pas`, 20 000 iterations, one 40 587-byte JSON document
(400 records of mixed scalars, a string and a small nested array). Three arms on
the **same input**:

| Arm | µs per pass | MB/s | what it does |
| --- | ---: | ---: | --- |
| **decode+encode** (the current path) | **745.184** | 54.5 | `JsonDecode` into a `TSerializable` graph, `JsonEncode` back out — what `/json` does today |
| **fused** (validate + copy spans) | **137.923** | **294.3** | walks the grammar, copies each literal span, drops inter-token whitespace — no arena, no graph, no allocation |
| **memcpy floor** | 0.721 | — | copy the bytes and do nothing else |

**fused is 5.40× faster** (re-runs: 5.43×, 5.47× — stable). The fused arm spends
**137.2 µs above the memcpy floor**, so ~190× of the floor is still work — the
saving is not "it became a memcpy".

### The two arms do NOT emit the same bytes, and that is honest

`39787` bytes (decode+encode) vs `40587` (fused) — **800 bytes fewer**, and the
difference is exactly **400 × 2**: 400 doubles spelled `1.500` in the source are
re-spelled `1.5` by the value model (it *normalises* the number's spelling), while
the fused pass **preserves** the source spelling byte for byte.

That is the trade in one line: the fused path is a **lexical** pass — validate,
copy, done — so it cannot normalise, coerce, or reject a value whose *value* is
fine but whose *spelling* is unusual. If you need the canonical form, you need the
value model. If you are passing bytes through, you do not.

## What it means

- **The winner is per-value work, not bytes.** This agrees with the two earlier
  measurements: `codec-cost-and-asm.md` (RESP decode is 670–840 ns *per command*,
  a 4 KB value decodes in the same time as a 1-byte one — "the saving is
  structural, not instruction-level") and `resp-vs-json-measured.md` (format
  effect 1.01–1.04×, implementation effect 2–4×). The value model's fixed cost
  is what the fused path removes: a `TSerializable` per token, a chunked
  aggregate, `ValueAppend` walking the chain, the arena.
- **It is a *pass-through* optimization, not a general replacement.** The value
  model stays for anything that must be *inspected*: a route that reads a field,
  a query result that gets filtered, a value that is re-spelled or re-typed. The
  fused path serves the case where the payload is validated and forwarded.

## Where the line is — what a fused pass cannot do

1. **A spelling legal in the source but not the target.** Passthrough is only
   safe when the source's bytes are also legal in the target. JSON → RESP or
   RESP → JSON needs per-kind rules (`_`/`#t` vs `null`/`true`, `$len` framing vs
   `"…"`), and some values need unescaping (a JSON string that is not valid RESP
   bytes; a `1e5` that RESP double parsing accepts but that is not the same
   canonical form). **The same-format case (JSON → JSON) is the one where
   passthrough is unconditionally safe** — which is exactly what the experiment
   measured.
2. **Types with no representation in the target.** `TJsonValue.IsRepresentable`
   refuses `vkSet`, `vkSimpleError`, `vkBlobError`, `vkVerbatim`, `vkBignum`,
   `vkPush` and non-UTF-8 bytes. A transcoder needs a **policy vocabulary**
   (refuse / stringify / marker) where the codecs today only have "refuse".
3. **Anything that needs the value.** If a consumer reads a field, the graph
   has to exist.

## What I'd build, if this is to become a library

`src/support` (index 1, so every library above can use it), beside the codecs:

- **A fused same-format validator/copier** — the arm measured here. For JSON at
  least, and the shape generalises to RESP (`*N` counts + `$len` spans).
- **The property test as the gate**: for every value, `transcode(x)` must equal
  `encode(decode(x))` — the same bytes. That is what stops a fast path becoming
  a second source of truth for the format.
- **The legality table** (which source spelling is legal in which target) —
  research before code.

## Limitations of this measurement, stated

- **One size, one content shape** (40 KB, mixed scalars and strings). The ratio
  will move with content: a document of many small numbers pays more per-value
  cost (so the fused path wins more), a document of one huge string pays almost
  nothing but the copy (so the two converge toward the memcpy floor).
- **A hand-written fused pass vs our decode+encode** — the comparison is ours
  against ours, so it shows the *structural* gap, not a tuned ceiling.
- Not a HTTP measurement: this is codec in, codec out, in-process.
