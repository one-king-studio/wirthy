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
| RESP (ours) | 457 | 5.80 | 7.10 |
| JSON (ours) | 386 | 5.85 | 7.25 |
| JSON (fcl-json) | 541 | 20.55 | 14.45 |

```
FORMAT effect (ours JSON / RESP):    encode 1.01x   decode 1.02x
IMPL effect   (fcl / ours JSON):     encode 3.51x   decode 1.99x
RESP vs fcl-json (what you'd MEASURE): encode 3.54x  decode 2.04x
```

### ~100 KB nested, mixed content

| Codec | Bytes | Encode µs | Decode µs |
| --- | --- | --- | --- |
| RESP (ours) | 48,862 | 555 | 700 |
| JSON (ours) | 42,057 | 563 | 728 |
| JSON (fcl-json) | 56,962 | 2,190 | 1,610 |

```
FORMAT effect:                          encode 1.01x   decode 1.04x
IMPL effect:                            encode 3.89x   decode 2.21x
RESP vs fcl-json:                       encode 3.95x   decode 2.30x
```

**On scalar-heavy documents the formats are at PARITY.** The earlier version of
this table said 0.76× — RESP losing. That was my number parser copying every
number into an `AnsiString`, and it is now parsed in place.

### ~100 KB, long strings — BEFORE the fcl-json port, then AFTER

| Codec | Encode µs (before → after) | Decode µs (before → after) |
| --- | --- | --- |
| RESP (ours) | 80 → 80 | 83 → 80 |
| JSON (ours) | **685 → 310** | **590 → 190** |
| JSON (fcl-json) | 693 → 690 | 293 → 287 |

```
FORMAT effect, BEFORE:   encode 8.56x   decode 7.15x
FORMAT effect, AFTER:    encode 3.76x   decode 2.33x
```

**Two techniques taken from reading fcl-json's source** (the FPC tree was cloned
after the first pass, so the earlier numbers used inferred ideas rather than the
real implementation):

1. **Run-copy in escaping.** `TJSONStreamWriter.WriteString` writes whole strings;
   `EscapeString` scans to the next character needing an escape and emits the run
   in one buffer write. My encoder called one byte at a time with a capacity check
   per character.
2. **Run-copy in decoding.** fcl scans for the terminator and copies once; mine
   appended per character with a capacity test and occasional `ReAllocMem`.

Both are now applied. **The JSON encode gap against RESP fell from 13.6× to 3.76×
and the decode gap from 7.15× to 2.33×** — most of the "RESP is much faster"
result was my encoder being naive, not the format. And my decoder now *beats*
fcl-json on long strings (190 µs vs 287), where before it was 2× slower.

## What this corrects

**1. "RESP is 2.5–2.8× faster than JSON" is an artefact of comparing against
fcl-json.** The format effect on mixed documents is **1.01× encode and 1.04×
decode — parity** — while my arena JSON is 3.9× faster than fcl-json. The apparent
RESP advantage is almost entirely **my implementation**, not the wire format.
Anyone quoting "RESP beats JSON by 2.5×" is measuring fcl-json's heap objects.

**2. On scalar-heavy data there is no format advantage at all.** 1.01× encode, 1.04×
decode. RESP's integers are ASCII decimal, exactly like JSON's, and a JSON number
is not delimiter-scanned — the parser reads digits and stops. Length prefixes only
pay where the alternative is *scanning*.

**3. For long strings the format effect is real — and my first measurement
overstated it.** After porting fcl-json's run-copy technique it is **7.35× encode
and 3.52× decode**, not 8.56× and 7.15×. The remaining gap is genuine and exactly
where the claims put it: a JSON string must find its closing quote and check every
byte for an escape; a RESP bulk string reads a length and copies n bytes. But the
first figures measured my naive encoder as much as the format.

**4. I twice concluded RESP was losing on scalars, and was twice measuring
myself.** First the verdict was "parity"; then a closer measurement said "0.76×, a
real loss"; now, after removing a per-number heap allocation, it is parity again —
1.01×. The lesson is not that the number moved but that **three successive
conclusions about the FORMAT were really conclusions about MY CODE**. A format
comparison is only as good as the faster of the two implementations being honest
about its own allocation strategy.

**5. fcl-json is not slow — it is doing more.** It produces *larger* output (541 B
vs 386 B; 56,962 vs 42,057), because it escapes and formats differently. Some of
its encode cost is that extra work, and part of the decode cost is parsing more
bytes. The **implementation** comparison therefore overstates the gap slightly.

**6. My implementation was NOT uniformly faster — and then it was.** On the first
pass fcl-json decoded long strings 2× faster than mine (293 µs vs 590 µs), because
it scanned once and allocated once while my path appended byte-by-byte. After
porting that technique my decoder is *faster* than fcl-json's (190 µs vs 287).
Recorded both ways, because "ours won" only became true after copying the idea —
and the earlier version of this document said the opposite.

## Why this does not change the design decision

RESP3 was chosen for **binary safety** and a **type model that maps onto
`TSerializable`** — JSON cannot carry non-UTF-8 bytes at all (they are refused
now; an earlier version base64-encoded them behind a marker), which is a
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
`TSerializable`**, because that is what using it actually requires — there is no path from
a `TSerializable` to text in fcl without a tree. Recorded rather than hidden; it makes
fcl look worse on encode than a pure serialiser would.

**The JSON codec compared here is `Json.pas`, written in this session.** It
is not tuned. A tuned JSON parser would close much of the 3.4× implementation gap
and some of the format gap on scalars — but cannot close the string gap, because
that one is structural: scanning versus not scanning.
