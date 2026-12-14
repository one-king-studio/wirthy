# Where decode time actually goes — and why Eisel-Lemire would not pay

Research suggested two number-parsing accelerations: **Eisel-Lemire** for doubles
and **SWAR** (8 digits per 64-bit register) for integers. Both are real and both are
used by Rust, Go, simd-json and Apache Arrow. The question is whether they would pay
*here*, and the only way to answer that is to measure what number conversion costs
relative to everything else.

## Method

`examples/numcost_bench.pas`. Four documents, **the same element count (12,000)**,
varying only what each element costs to convert:

| Document | Bytes | Total µs | ns/element |
| --- | --- | --- | --- |
| booleans (no conversion at all) | 60,001 | 646.7 | **53.9** |
| single digits | 24,001 | 690.0 | 57.5 |
| multi-digit integers | 70,416 | 876.7 | 73.1 |
| 6-character strings | 108,001 | 1,473.3 | 122.8 |

## The answer: number conversion is 26% of a numeric decode

```
multi-digit ints  -  booleans  =  19.2 ns/element
```

**26% of a multi-digit decode is number conversion.** The other 74% is per-element
overhead that happens whether the element is a number or not — the `TValue`
construction, the `ValueAppend` chain walk, the dispatch.

So Eisel-Lemire and SWAR are optimising the smaller half. Concretely:

- **SWAR** helps by processing 8 digits per iteration. Our integers are 4–6 digits,
  so it removes *one* loop iteration out of five. The 19.2 ns is mostly the
  overflow guard and the `TValue` write, not the loop count. Realistic gain:
  a few nanoseconds per number, i.e. low single-digit percent of decode.
- **Eisel-Lemire** targets decimal→binary floating point, where it beats `strtod`
  by several times. But doubles are rare in the documents this project parses, and
  FPC's `Val` is already a competent path — the win would apply to a narrow slice.
- **Preserving the number as text** (hifijson's approach) is the opposite trade: it
  makes *parsing* free and pushes the cost to first access. That contradicts
  `TValue`'s design — callers index into it expecting a value, not a lazily-parsed
  slice — and the research itself warns that serde_json's `arbitrary_precision`
  traps users into an intermediate representation.

## What the measurement says to do instead

**The 53.9 ns/element baseline is the actual target.** That cost is paid per element
regardless of type, and it is 74% of a numeric decode. Before optimising conversion,
the question worth asking is why *constructing a boolean* costs 53.9 ns.

Measured earlier and left alone deliberately: `ValueAppend` walks the chunk chain
from the head on every append (10,000 items in <1 ms, 200,000 in 8 ms — not a
problem at realistic sizes). So the per-element cost is more likely the `FillChar` in
`ValueNext`, or the dispatch, or arena allocation churn. That is where a 2× would
come from, not from digit loops.

## Verdict

**Do not implement Eisel-Lemire or SWAR.** Not because they are wrong — they are the
state of the art — but because measurement says the ceiling on their benefit here is
26% of one code path, and realistically a fraction of that, while the remaining 74%
sits untouched.

This is the Ponytail ladder applied honestly: the impressive optimisation is not the
one that helps. If decode speed becomes a requirement, profile the 53.9 ns baseline
first. That is a bigger, duller, more valuable target.

## Reproducing

```sh
fpc -O2 -Crtio -Fusrc/async -Fusrc/support \
    -o/tmp/numcost examples/numcost_bench.pas && /tmp/numcost
```

`GetTickCount64` millisecond resolution amortised over 300 iterations per document
(~3% error at these magnitudes).
