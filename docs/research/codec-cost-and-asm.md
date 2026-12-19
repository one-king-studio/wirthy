# The RESP decode's cost, and whether inline assembly helps

**Question.** Our cache at 8 workers does 2.04M pipelined commands/s against
Redis 8.12.2 at 900k (1 process). Per core ours is ~2.3× slower pipelined and
~11% slower unpipelined. Where does the per-command time go, and would FPC
inline assembly recover it?

**Answer, measured on the 12-core machine, `-O2`** (and with `-Crtio` where
noted):

| stage | cost per command |
| --- | ---: |
| `DecodeResp3` (SET k v) | **670–840 ns** |
| — `ReadLine`'s CRLF scan on a 28-byte frame | 11 ns |
| — one `ValueAppend` (of 3) | ~50 ns |
| — the arena chunk `AllocZeroed` | 44 ns |
| `TCacheStore.SetValue` | 70 ns |
| `RespEncode` "+OK" | 130 ns |
| protocol layer only (OnData + TakeOutput, pipelined 64) | ~1,484 ns |

## 1. The cost is fixed per command, not per byte

A **4096-byte** value decodes in **770 ns**, the same as a **1-byte** value
(840 ns). The arena copy of the bulk payload is not the cost — the memory
bandwidth is absorbed by cache and the fixed overhead dominates.

By argument count: `PING` 510 ns, `GET k` 560 ns, `SET k v` 670 ns. So
~450–500 ns is fixed per command and ~55–70 ns per argument. That fixed cost is
the general codec's structure: a `TSerializable` per argument, a chunked
aggregate (`ValueFirstCapacity = 4`), `ValueAppend` walking the chunk chain,
`ValueIsAggregate` checks, per-argument fill.

So **making the decode lazy would not help**: the thing you would defer (the
copy) is not where the time is, and a cache command is always dispatched.

## 2. Where the lever actually is

The saving is structural, not instruction-level: **a zero-copy argv parse for
the cache's hot path** — walk `*N\r\n$len\r\n`, hand `TCacheProtocol` an array
of `TSlice`s pointing into `FInput` (no `TSerializable`, no arena, no
`ValueAppend`), which is what Redis does with `c->argv` pointers into the read
buffer. It would remove most of the 450 ns fixed cost and the ~60 ns/arg, and
would make the cache's decode about Redis's price. The trade is a second,
narrower parser beside `Wirthy.Resp` (which stays the general codec for
round-trip fidelity and every other protocol). Not built.

A cheaper, non-duplicating option: `ValueAppend` walks the chunk chain on every
append — a tail pointer removes that; the first chunk is sized for 4 items, so a
3-argument command leaves it under-used. Small wins (5–15%).

## 3. Inline assembly: available, and mostly the wrong tool

FPC inline asm compiles and runs (`{$asmmode intel}`, x86-64, FPC 3.3.1). The
one genuinely data-parallel loop in the tree is the WebSocket mask
(`WsApplyMask` — `ABuf[I] := ABuf[I] xor AKey[I mod 4]`, 64 KiB payload):

| implementation | per 64 KiB | per byte |
| --- | ---: | ---: |
| byte loop (what the tree does today) | 37,000 ns | 0.56 ns |
| **QWord loop, portable Pascal** | **2,000 ns** | 0.03 ns |
| SSE2 inline asm (16 bytes/iter) | 1,000 ns | 0.02 ns |

So asm is ~37× the current loop — **but a portable QWord loop is 18.5× and
within 2× of the SSE2 version.** The ordering matters: reach for multi-byte
Pascal first; asm is last and only for a loop a profile has named.

And asm is not the lever for the decode at all: the CRLF scan is 11 ns of a
670 ns command. Hand-writing the parse's inner loops would shave a few ns.

**Costs of asm here**: x86-64 only (so a Pascal fallback is needed for every
other target — two implementations, one untested); correctness risk is highest
exactly where asm helps (a tail-length bug is a buffer overrun, and
`WsApplyMask` runs on untrusted bytes). In the probes for this note, a broken
SSE counter and an unsigned tail underflow (`for I := 0 to Tail - 1` with
`Tail = 0`) both crashed — in a 60-line experiment.

**Disposition: keep in the back pocket.** If a loop is ever measured to justify
it, `WsApplyMask` is the candidate; behind an `{$ifdef CPUX86_64}` with a
Pascal fallback and a test pinning the output for every tail length 0..15.
Nothing is built.

## Caveats

The numbers are single-machine, loopback, `-O2` (with `-Crtio` where noted),
N = 200,000–2,000,000, cache-resident. Good for the ordering, not precision.
The probes lived in the gitignored `build/asmprobe/`; the Redis comparison is
in `benchmarks.md`.
