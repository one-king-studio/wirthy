# RESP vs JSON, measured — with fcl-json, and my earlier verdict corrected

An earlier version of this document compared my RESP codec against **my own** JSON
codec and concluded "the win is strings, not size". That conclusion was **right
about the format but for partly the wrong reason**, because comparing two
arena-based codecs I wrote measures our arena model against itself. Adding
**fcl-json** — the reference JSON implementation a Pascal developer would actually
reach for — separates two effects that were previously mixed together.

```
RESP (ours)      format: RESP3   impl: arena, no heap
JSON (ours)      format: JSON    impl: arena, no heap
JSON (fcl-json)  format: JSON    impl: heap objects, TJSONData
```

- **ours-JSON ÷ ours-RESP** = the **FORMAT** effect. Same implementation. *This is
  the only column that answers "is RESP faster than JSON".*
- **fcl ÷ ours-JSON** = the **IMPLEMENTATION** effect. Same format. Answers a
  different question.

## Results

### ~1 KB nested, mixed content

| Codec | Bytes | Encode µs | Decode µs |
| --- | --- | --- | --- |
| RESP (ours) | 457 | 8.20 | 8.15 |
| JSON (ours) | 386 | 6.20 | 8.35 |
| JSON (fcl-json) | 541 | 20.75 | 14.80 |

```
FORMAT effect (ours JSON / RESP):    encode 0.76x   decode 1.02x
IMPL effect   (fcl / ours JSON):     encode 3.35x   decode 1.77x
RESP vs fcl-json (what you'd MEASURE): encode 2.53x  decode 1.82x
```

### ~100 KB nested, mixed content

| Codec | Bytes | Encode µs | Decode µs |
| --- | --- | --- | --- |
| RESP (ours) | 48,862 | 790 | 803 |
| JSON (ours) | 42,057 | 603 | 830 |
| JSON (fcl-json) | 56,962 | 2,193 | 1,633 |

```
FORMAT effect:                          encode 0.76x   decode 1.03x
IMPL effect:                            encode 3.64x   decode 1.97x
RESP vs fcl-json:                       encode 2.78x   decode 2.03x
```

### ~100 KB, long strings

| Codec | Bytes | Encode µs | Decode µs |
| --- | --- | --- | --- |
| RESP (ours) | 99,179 | **80** | 83 |
| JSON (ours) | 98,415 | 685 | 590 |
| JSON (fcl-json) | 99,942 | 693 | **293** |

```
FORMAT effect:                          encode 8.56x   decode 7.15x
IMPL effect:                            encode 1.01x   decode 0.50x
RESP vs fcl-json:                       encode 8.66x   decode 3.55x
```

## What this corrects

**1. "RESP is 2.5–2.8× faster than JSON" is an artefact of comparing against
fcl-json.** The format effect at encode is **0.76×** — RESP is *slower* — while my
arena JSON is 3.4–3.6× faster than fcl-json. The apparent RESP advantage is almost
entirely **my implementation**, not the wire format. Anyone quoting "RESP beats
JSON by 2.5×" is measuring fcl-json's heap objects.

**2. For number-heavy data there is no format advantage at all.** 0.76× encode and
1.03× decode. RESP's integers are ASCII decimal, exactly like JSON's, and a JSON
number is not delimiter-scanned — the parser reads digits and stops. Length
prefixes only pay where the alternative is *scanning*.

**3. For long strings the format effect is real and large** — 8.56× encode, 7.15×
decode. This is the genuine RESP win and it is exactly where the claims put it:
a JSON string must find its closing quote and check every byte for an escape; a
RESP bulk string reads a length and copies n bytes.

**4. My decomposition of the earlier claim was too generous to myself.** The first
verdict said the mixed-document result was "parity, so RESP is fine". The measured
format effect is **0.76× at encode** — a consistent, reproducible *loss* on
scalar-heavy documents, not parity. It is small in absolute terms (8.2 µs vs
6.2 µs per 1 KB document) but it is not noise, and it was hidden by rounding the
conclusion to "roughly equal".

**5. fcl-json is not slow — it is doing more.** It produces *larger* output (541 B
vs 386 B; 56,962 vs 42,057), because it escapes and formats differently. Some of
its encode cost is that extra work, and part of the decode cost is parsing more
bytes. The **implementation** comparison therefore overstates the gap slightly —
but not by 3×.

**6. And fcl-json beats my JSON at decoding long strings by 2×** (293 µs vs
590 µs). My string-decode path appends byte-by-byte with a doubling buffer; fcl
scans first and allocates once. So my arena model is *not* uniformly faster — it
wins on scalar-heavy documents and loses on long-string decode. That is a real gap
in my implementation worth noting before anyone calls it the fast one.

## Why this does not change the design decision

RESP3 was chosen for **binary safety** and a **type model that maps onto
`TValue`** — JSON cannot carry non-UTF-8 bytes without base64, which is a
correctness property. The measurement leaves that reasoning intact.

What it does change is the *justification anyone should use*:

- Do **not** say "RESP because it is 2.5× faster than JSON". That number is
  fcl-json's implementation, not the format's.
- Do say "RESP because it is binary-safe, and it is faster where it matters for
  this project: bulk strings, at ~8× encode and ~7× decode — while being slightly
  *slower* on scalar-heavy documents, which for an event bus is acceptable."

## Method and caveats

`examples/codec_bench3.pas`. In-process, no network, N iterations, microseconds per
operation. `GetTickCount64` millisecond resolution amortised over the iteration
count (~1% error at 100 KB).

**fcl-json's encode number includes building the `TJSONData` tree from our
`TValue`**, because that is what using it actually requires — there is no path from
a `TValue` to text in fcl without a tree. Recorded rather than hidden; it makes
fcl look worse on encode than a pure serialiser would.

**The JSON codec compared here is `SupportJson.pas`, written in this session.** It
is not tuned. A tuned JSON parser would close much of the 3.4× implementation gap
and some of the format gap on scalars — but cannot close the string gap, because
that one is structural: scanning versus not scanning.
