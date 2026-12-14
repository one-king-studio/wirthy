# Bus framing: measured, and the simpler design lost

**Question:** should the event bus use `SOCK_STREAM` with a length prefix, or
`SOCK_SEQPACKET` so one datagram *is* one event?

**Answer: `SOCK_STREAM` with a 4-byte length prefix.** `SOCK_SEQPACKET` is
**1.75× slower**, despite removing the parse entirely.

## Why this was worth measuring rather than reasoning about

`SOCK_SEQPACKET` on `AF_UNIX` looks strictly better on paper:

- record boundaries are preserved by the kernel, so no framing at all;
- no partial frame can be left behind by a slow reader, so no per-fd
  reassembly state;
- no corrupt-length resync path, which the `SOCK_STREAM` reader in
  `examples/bus_bench.pas` has to defend against (`Len := 0` on a bad length);
- "read returned 0" cannot be confused with EOF, so the drain-to-`EAGAIN` loop
  is unambiguous.

Every one of those is a real simplification of the reader, and the reader is the
supervisor — the hot path, the thing the whole design is budgeted around. The
temptation to adopt it was strong, and I wrote the design around it before
checking.

**The cost that reasoning could not see:** a datagram socket allocates an
`sk_buff` per message. The prefix parse is a few instructions on a contiguous
buffer; an skb allocation is a heap operation plus a copy in the kernel. The
parse was never the expensive part.

## Method

`examples/seqcost_bench.pas` — the *same* receiver loop over both socket types,
so the comparison is like-for-like: identical buffer, identical
drain-to-`EAGAIN`, identical counting. One writer thread per pair, blocking
writes, 3 seconds per run, `-O2`, two pairs.

| Framing | Events/s | ns/event |
| --- | --- | --- |
| `SOCK_STREAM`, 4-byte prefix, parsing | **1,743,125** | **574** |
| `SOCK_SEQPACKET`, one datagram per event, no parse | 997,368 | 1,002 |

The `SOCK_STREAM` figure reproduces the existing ceiling
(`docs/research/event-bus-ceiling.md`: 1.5M events/s, 675 ns/event) within
measurement noise, which is the check that the harness is measuring the same
thing.

## What was ruled out along the way

The obvious objection to `SOCK_SEQPACKET` is a message-size limit — a datagram
larger than the socket buffer fails with `EMSGSIZE` rather than being split, so
a large event would need a fallback path. Measured anyway, for completeness: a
**200,000-byte** datagram wrote successfully. So the size ceiling was *not* the
disqualifying factor, which is worth recording because it is the reason someone
would expect this design to be rejected.

## Consequence for the bus spec

- **Wire format:** 4-byte little-endian length, then the payload. That is what
  the ceiling was measured on, so the budget and the design agree.
- **The reader keeps its reassembly state and its corrupt-length guard.** Those
  were the things `SOCK_SEQPACKET` would have removed, and they cost
  approximately nothing: the parse is inside the 574 ns.
- **`examples/seqcost_bench.pas` is kept** as the reproducible evidence, in the
  same spirit as `bus_bench.pas`. A future reader who proposes datagrams should
  find this document rather than re-run the experiment.

## The general lesson

This is the second time in this project that the cheaper-looking design lost to
measurement: `docs/research/ryu-float-formatting.md` records the same shape
(an obviously-better algorithm whose constant cost was worse). **A simplification
of the hot path is a performance claim.** Measure it before speccing it, because
after the spec is written the temptation is to defend it.
