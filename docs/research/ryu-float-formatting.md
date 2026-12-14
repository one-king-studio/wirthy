# Ryu: the float→string path is 93% of a double-heavy encode

`ulfjack/ryu` is the float→**string** counterpart to Eisel-Lemire's string→**float**.
It is the fastest known implementation, Apache 2.0 / Boost 1.0 licensed, and it
targets precisely the allocation I had recorded as unavoidable — `FloatToStrF`
building an `AnsiString` per double because FPC offers no formatter that writes into
a caller's buffer.

## What it would fix, measured

`examples/float_format_bench.pas`:

```
FloatToStrF, 1,000,000 calls       320.0 ms   ->  320 ns/call
JSON encode, 12,000 doubles       4130.0 us   ->  344 ns/value
```

**344 ns per double, of which 320 is `FloatToStrF` — 93%.** A double-heavy document
is almost entirely a float-formatting benchmark. Ryu claims several times faster
than `sprintf`-class formatting on the same hardware, so this is the largest single
remaining win in either codec.

For contrast, the earlier findings were 24 ns/item for `ValueAppend` and 19 ns for
integer conversion. **Float formatting is an order of magnitude larger.**

## Why this is a real port, not a quick change

Ryu is not a formatting tweak. The shortest-round-trip path needs:

1. **128-bit multiplication** — `__int128` in C. FPC has no native 128-bit integer on
   x86-64 in `{$mode delphi}`; it would need a two-limb 64×64→128 helper written by
   hand (`Mul128` returning hi/lo), used in the hot path.
2. **Precomputed power-of-5 tables** — roughly 2 × 326 × 16 bytes for doubles. Ported
   as constant data, or generated at boot.
3. **The shortest-representation proof** — the trickiest part. Ryu computes the
   shortest decimal that round-trips, which requires the "accept small interval" /
   general-case paths. Getting this wrong produces values that parse back to a
   *different* double, which is silent data corruption on a wire protocol.
4. **IEEE-754 edge cases** — subnormals, zero, infinities, NaN.

That is a multi-session port with a correctness bar that a smoke test cannot meet:
the only acceptable test is **round-trip over a large corpus of random doubles**,
asserting `Val(format(x)) = x` bit-exactly.

## What I would do before porting it

**Check whether JSON's `FloatToStrF` output is even spec-compliant first.** FPC's
`ffGeneral, 17, 0` emits 17 significant digits, which is more than JSON needs and more
than Ryu's shortest form. If the current output is over-precise, switching to 15–16
digits is a one-line change with no port — smaller win, near-zero risk.

**Then ask whether double-heavy encoding matters here.** `canada.json` is 111,000
floats but they are *decoded*, not encoded. The event bus encodes small structures of
integers and short strings. A JSON API returning scientific data would care; a
delivery pipeline would not. This is a product question, and the answer decides
whether a 3× on float formatting is worth a multi-session port.

## Recommendation

**Do not port Ryu yet.** Not because it would not work — the measurement says it
targets 93% of a double-heavy encode, which is the biggest single number found in
this whole investigation — but because:

- It is a multi-session, correctness-critical port (128-bit multiply, shortest
  round-trip proof) whose failure mode is silent corruption on the wire.
- Whether the workload exists is unanswered, and `canada.json` suggests it might not.
- The cheap version (fewer digits) has not been tried.

Order of work if float formatting becomes a requirement:

1. Reduce `FloatToStrF` precision to 15–16 significant digits — one line.
2. Measure again. If doubles are still 90% of an encode, the workload is real.
3. Port Ryu for the shortest path only, with a property test over millions of random
   doubles as the acceptance gate.

## Reproducing

```sh
fpc -O2 -Crtio -Fusrc/async -Fusrc/support \
    -o/tmp/ff examples/float_format_bench.pas && /tmp/ff
```

`GetTickCount64` millisecond resolution amortised over 1,000,000 calls and 200
iterations respectively, so clock error is negligible here.
