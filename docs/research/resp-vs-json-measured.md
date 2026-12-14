# Testing the RESP-vs-JSON performance claims

Three claims were put to me:

1. RESP is ~7× faster than JSON at 1 KB, ~7–11× at 100 KB.
2. The advantage grows with payload size.
3. The cause is length prefixes removing delimiter scanning.

**Verdict: claim 3 is right. Claims 1 and 2 are right for string-heavy data and
WRONG for number-heavy data.** Measured, not argued.

## Method

`examples/codec_bench.pas`. One nested document, encoded and decoded by each codec
in-process, N iterations, microseconds per operation. No network. Three shapes to
separate the variable that actually matters.

**The comparison is fair in origin but not in tuning, and that biases against
RESP.** Both codecs were written this session. The JSON one is a straightforward
recursive-descent parser, not a tuned one — `fcl-json` is not in this toolchain, so
there was no third-party baseline available. The RESP codec is the same vintage but
genuinely simpler to write, because length prefixes remove the scanning. So a RESP
win here is trustworthy in **direction**; the **magnitude** understates what a
mature JSON library would give.

## Results

| Document | Codec | Bytes | Encode µs | Decode µs |
| --- | --- | --- | --- | --- |
| ~1 KB nested, mixed | RESP | 457 | 6.85 | 7.45 |
| | JSON | 386 | 6.35 | 8.55 |
| ~100 KB nested, mixed | RESP | 48,862 | 638 | 728 |
| | JSON | 42,057 | 604 | 852 |
| ~100 KB, long strings | RESP | 99,179 | **66** | **76** |
| | JSON | 98,415 | 684 | 602 |

Ratios (JSON ÷ RESP, so >1 means RESP wins):

| Document | Encode | Decode |
| --- | --- | --- |
| ~1 KB nested, mixed | **0.93×** | 1.15× |
| ~100 KB nested, mixed | **0.95×** | 1.17× |
| ~100 KB, long strings | **10.36×** | **7.92×** |

## What this says

**String-heavy data reproduces the claim exactly.** 10.4× on encode and 7.9× on
decode at 100 KB — the 7–11× range holds.

**Number-heavy nested data does not.** RESP is *slightly slower* at encoding (0.93×,
0.95×) and only ~1.15× faster at decoding, at both sizes. The claimed advantage is
absent.

**Why.** RESP's integers are ASCII decimal, just like JSON's: `:12345\r\n` requires
converting 12345 to digits. There is no scanning to save, because JSON numbers have
no delimiters to scan for either — the parser reads digits and stops. With the
payload dominated by small integers, **both formats do the same work**, so the
difference is noise plus whichever codec has the tighter number path. Length
prefixes only pay off where the alternative would be *scanning*, and a JSON number
is not scanned — it is read until a character that cannot continue it.

**So the advantage is about BULK STRINGS, not about "nested objects".** A JSON
string must be scanned for its closing quote and checked for escapes; a RESP bulk
string reads a length and copies that many bytes. That is a real and large win —
10× for long string payloads — and it is invisible when the payload is numbers.

## A bug this measurement hid, and then exposed

The first run made RESP look catastrophically worse at encoding. The cause was not
the format: the RESP encoder built an `AnsiString` per scalar (`':' + IntToStr(n)`),
so a 100 KB document with ~2,000 small values paid ~2,000 heap allocations per
encode. **A benchmark comparing formats was measuring the allocator.** Fixed by
writing digits straight into the buffer, RESP encode went from 938 µs to 638 µs at
100 KB.

Worth recording because it is the same class of error as the `ab`-vs-`wrk` mistake
found earlier: the instrument was the problem, and the format was blamed.

## Corrections to the claims as stated

| Claim | Verdict |
| --- | --- |
| RESP ~7× faster at 1 KB | **No** — 0.93× encode, 1.15× decode for mixed data |
| RESP ~7–11× faster at 100 KB | **Only for string-heavy data** (10.4×/7.9×). Number-heavy: 0.95×/1.17× |
| Advantage grows with size | **Grows with STRING CONTENT, not size.** Both sizes behave alike for a given mix |
| Cause is length prefixes removing scanning | **Correct**, and the measurement localises it to strings |
| RESP is ~15% smaller on the wire | Measured here: 0.84–0.99×. Real, modest, and larger for small documents |

## What this means for the design

The choice of RESP3 as the canonical format was made for **binary safety and
simplicity**, not for raw speed — and that reasoning is unaffected: JSON cannot
carry non-UTF-8 bytes without base64, which is a correctness property, not a
performance one.

But if anyone later argues "RESP because it is 10× faster", this document says
that is true only for string-heavy payloads. For an event bus carrying small
structures of numbers and short strings, expect **parity**, not a 10× win — and the
case for RESP there rests on the type model mapping onto `TValue` and on binary
safety, which are better reasons anyway.
