# Where decode time actually goes — and the real-document answer

Research suggested two number-parsing accelerations: **Eisel-Lemire** for doubles
and **SWAR** (8 digits per 64-bit register) for integers. My first verdict, from
synthetic documents, was "they would not pay — number conversion is only 26% of a
numeric decode". **Real-world documents revise that**, and the revision matters.

## The three standard documents

`examples/realdoc_bench.pas`, parsing the nativejson-benchmark corpus:

| Document | Size | Ours | fcl-json | Speedup |
| --- | --- | --- | --- | --- |
| `canada.json` (111,000 floats) | 2.25 MB | **26.6 ms · 80.7 MB/s** | 59.8 ms · 35.9 MB/s | 2.25× |
| `citm_catalog.json` (objects/ints) | 1.73 MB | **11.2 ms · 147.1 MB/s** | 22.6 ms · 72.9 MB/s | 2.02× |
| `twitter.json` (strings/UTF-8) | 632 KB | **4.6 ms · 130.9 MB/s** | 8.2 ms · 73.4 MB/s | 1.78× |

Per-MB cost, which is the comparable figure:

```
canada (floats)      11.8 ms/MB   <- 80% more expensive than either other document
citm   (objects/ints) 6.5 ms/MB
twitter (strings)     7.3 ms/MB
```

Booleans, integers and strings all land around 6.5–7.3 ms/MB. **Floats cost 11.8** —
and that gap is float parsing.

## Isolating `Val`

`build/bench/valcost.pas` scans canada.json for the same 111,126 numeric tokens and
times `Val` separately:

```
scan only      5.0 ms/pass
scan + Val    13.3 ms/pass     -> Val itself costs 8.3 ms
```

**`Val` is 8.3 ms of the 26.6 ms full decode — 31%.** That is materially more than
the 26% my synthetic document suggested, because canada.json is 111,000 floats and my
synthetic document was a mix.

## Revised verdict: Eisel-Lemire has real headroom for float-heavy input

My earlier "do not implement" was based on an integer-heavy synthetic document. On
floats the picture is different:

- **31% of canada.json's decode is `Val`**, and Eisel-Lemire exists precisely to beat
  `strtod`-class conversion by several times. If it halves that, canada decode drops
  ~15%, and the float-vs-integer document gap closes from 80% to ~50%.
- **SWAR remains uninteresting**: integers parse at 6.5 ms/MB with everything else,
  so the digit loop is not a distinguishing cost.
- The remaining 69% of canada is per-element overhead shared with every other
  document — still the bigger target, still unprofiled.

So: **Eisel-Lemire is worth doing for float-heavy payloads specifically**, not as a
general decode win. Whether this project has float-heavy payloads is a product
question, not a benchmarking one — `canada.json` is a synthetic geographic dataset,
and a web API or an event bus is unlikely to resemble it.

## What I would do before implementing it

1. **Profile the 6.5 ms/MB baseline first.** That cost is paid by *every* document;
   31% is the float ceiling and 69% is the floor of everything else. A 2× on the floor
   beats a 2× on the ceiling.
2. Ask whether float-heavy parsing is actually a requirement. If not, Eisel-Lemire is
   a correct, impressive, and unused optimisation.

## Reproducing

```sh
mkdir -p build/bench/json && cd build/bench/json
for f in twitter canada citm_catalog; do
  curl -sL -O "https://raw.githubusercontent.com/serde-rs/json-benchmark/master/data/$f.json"
done
```

`GetTickCount64` millisecond resolution, 5 iterations per document (build/ is
gitignored, so the corpus is not committed — it is 4.6 MB of benchmark data).
