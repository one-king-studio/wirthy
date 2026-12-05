# Memory per connection: measured, not assumed

The Io_Reactor feature promises **10,000 concurrent connections per thread**.
That is a memory question before it is a throughput question, and the answer
decides the design. This document carries the measurements so the SPEC states
figures instead of guesses.

Reproduce with `make mem-probe` (source: `examples/mem_probe.pas`).

## Method

Linux x86-64, FPC 3.3.1, `-O2`. Each strategy runs in **its own process**
because the FPC allocator retains freed blocks, which makes an in-process delta
dishonest. RSS is read from `/proc/self/statm` field 2 (resident pages), after
touching every page with `FillChar` so the kernel actually counts it. 10,000
connections, the target.

Per-connection state is a realistic 240-byte record: fd, state machine,
flags, read/write lengths, last-activity timestamp, pending count, a 64-byte
peer address, and a 128-byte tag area.

## Results

| Strategy | RSS delta at 10k | Per connection |
| --- | --- | --- |
| `contig` — one slab, 10k records | 2.3 MiB | **238.8 B** |
| `indiv` — 10k separate `GetMem` | 2.7 MiB | 287.5 B |
| `objects` — 10k `TObject` + string | 2.3 MiB | 240.0 B |
| `buffers` — 10k × 8 KiB buffers | 79.2 MiB | **8,302.2 B** |

Stable across runs to within allocator/page noise: 238.8, 240.0, 232.2, 233.5 B
across four runs. Read them as **~240 B**, not as four significant figures — the
RSS delta includes the allocator's own bookkeeping and page-rounding.

## What this says

**1. Connection state is nearly free.** 10,000 connections of fixed state cost
**2.3 MiB**. The 240-byte record is the whole cost; the target is trivially
reachable on state alone.

**2. Buffers are 35× the cost of state, and they are the real decision.** An
8 KiB read buffer per connection — Laravel's default, and what a naive
`recv(buf: array[0..8191] of Byte)` server pays whether or not a byte ever
arrives — is **79.2 MiB per thread for idle connections**. At 10k that is the
difference between a 5 MB process and an 85 MB one.

> The 10k floor is met or missed on buffer policy, not on the accept loop.

**3. Slab beats individual allocation by ~49 B/connection.** Modest
(0.46 MiB per 10k) but it also avoids 10,000 allocator blocks, which matters for
fragmentation over a long-lived process. The arena is still worth it, and it is
the *only* reason to prefer it — not the 49 bytes.

**4. An object per connection is not obviously worse at 240 B** — but it costs a
heap header, an indirection, and a managed field per connection, and it makes the
state awkward to move when the arena must grow. Prefer the record.

## The design consequence

Do not preallocate a buffer per connection. Read into a **shared pool** sized by
actual in-flight bytes, and let an idle keepalive connection hold only its
240-byte record:

```
10,000 idle keepalive connections  ≈  2.3 MiB + pool
10,000 connections, 1 KiB in flight each  ≈  2.3 MiB + 10 MiB = 12.3 MiB
10,000 connections, 8 KiB in flight each  ≈  2.3 MiB + 78 MiB  = 80.3 MiB
```

The middle line is the honest one, because real connections rarely hold a full
8 KiB. The point stands: **cost tracks bytes in flight, not connections
accepted.** That is what makes the claim "C-class memory" true rather than
rhetorical — an idle connection in this design costs less than nginx's
preallocated 4–8 KiB buffer, and nginx is the C baseline.

## Calibration against the competition

Treat these as orders of magnitude from published figures and common
measurement, not as benchmarks we ran. They exist to frame the target, not to
prove we hit it.

| Runtime | Rough idle cost per connection | 10k idle |
| --- | --- | --- |
| Node.js (`http`) | tens of KB | hundreds of MiB |
| Go (`net/http`) | ~10–20 KB | ~100–200 MiB |
| nginx (C, preallocated buffers) | 4–8 KiB | ~40–80 MiB |
| **wirthy (this design)** | **240 B + bytes in flight** | **~2.3 MiB** |

So the memory target is not just "competitive" — on idle connections it is an
order of magnitude better, because we pay for bytes moving rather than for
connections accepted.

## The honest caveat: CPU parity is unproven

Memory efficiency is now **measured**. Throughput competitiveness with Node is
**not**, and cannot be claimed from a memory probe. JavaScript's advantage is a
mature, well-tuned event loop and HTTP parser; ours does not exist yet.

The claim is therefore split, and the SPEC carries it that way:

- **Memory: measured and won.** 240 B/connection, buffers on demand.
- **Throughput: a target with a gate, not a promise.** The Io_Reactor feature
  must ship with a benchmark harness (in the shape of the reference project's
  `async-bench`) so "competitive" becomes a number the gate can fail.

A performance claim without a benchmark that can fail is marketing. The
benchmark is a deliverable of the feature, not a nice-to-have.

## FPC platform findings from this work

- **`epoll_create` / `epoll_ctl` / `epoll_wait` are bound** in FPC's `linux`
  unit, and `TEPoll_Event` is correctly 12 bytes (4 events + 8 data) on x86-64.
- **`EPOLLRDHUP` is NOT exported.** The constant is not in FPC's `linux` unit;
  declaring `MY_EPOLLRDHUP = $2000` is correct and is the stable Linux ABI value
  (`0x2000`). Needed for edge-triggered half-close detection.
- **`EPOLLET`, `EPOLLIN`, `EPOLLOUT`, `EPOLLERR` are exported** and usable.
- **Darwin's `kqueue` is not bound by FPC at all.** There is no `kevent` in the
  RTL, so a macOS reactor needs a hand-written binding or a C shim. This is why
  the reactor is specced Linux-first behind a multiplexer seam
  (`IIoMultiplexer`), so a kqueue backend is an addition rather than a rewrite.

---

# Read-buffer strategies compared

Reproduce with `examples/buf_probe.pas`. 10,000 connections, request-size mix
90% 1 KiB / 9% 4 KiB / 1% 32 KiB (a realistic HTTP/1.1 shape — small requests
dominate; cookies, auth headers and form posts make up the tail).

| Strategy | Delta at 10k | Per conn | Bytes requested |
| --- | --- | --- | --- |
| `none` — no buffer | 0.1 MiB | 13 B | 0 |
| `fixed8k` — 8 KiB each | **79.2 MiB** | 8309 B | 78.13 MiB |
| `alloc` — per-conn, drawn from mix | **16.4 MiB** | 1722 B | 15.80 MiB |
| `slab` — size-class arena | 19.5 MiB | 2045 B | 35.08 MiB |

## The counterintuitive result

**Per-connection dynamic allocation beats the size-class arena on footprint**
(16.4 vs 19.5 MiB), and both beat a fixed 8 KiB buffer by ~5×.

Why the slab loses: a size-class arena must reserve per-class capacity up front.
With 25% headroom for distribution jitter it reserves 35 MiB to satisfy 15.8 MiB
of demand. Per-connection allocation pays allocator overhead (~1.9%) and nothing
else, because it never reserves for a class a connection does not use.

So the trade is not "slab saves memory" — it is:

| | Footprint | Alloc latency | Fragmentation |
| --- | --- | --- | --- |
| dynamic per-conn | **best** | allocator call | possible over time |
| size-class slab | worse (headroom) | **O(1) bump** | none within a class |

Choose the slab for *latency determinism and fragmentation resistance*, not for
footprint. Choose dynamic for footprint. A fixed 8 KiB is the worst of both and
is what a naive server does.

## Bounded growth is the actual recommendation

The measured answer, and the one the SPEC will carry:

1. **A small fixed initial buffer (2 KiB) per *active* connection.** Connections
   that are accepted but idle cost 240 B of state and no buffer at all.
2. **Bounded geometric growth** — double, at most twice, so a connection never
   holds more than 8 KiB unless it is genuinely receiving a large request.
3. **A hard cap per request (8 KiB headers, separate configurable body limit).**
   Without a cap, unbounded growth is a memory-exhaustion DoS.
4. **A pooled large buffer** for the rare over-cap request, returned on
   completion. Bounded pool, so a burst cannot exhaust the process.

Steady state approximates the `alloc` line (16.4 MiB at 10k) rather than the
`fixed8k` line (79.2 MiB), with a hard worst case instead of unbounded growth.

## Why "grow logarithmically" is the wrong shape

Geometric (doubling) growth gives **amortized O(1)** append: n appends cost O(n)
total. *Logarithmic* growth — adding log(n) bytes each time — gives
O(n / log n) reallocations and is **not** amortized constant; it is worse than
doubling for exactly the case growth is meant to solve. If the intent was
"growth that tapers", geometric-with-a-cap is the correct construction: it is
amortized constant, and the cap supplies the taper.

The costs that remain with any growable buffer, and how the design answers them:

- **Reallocation invalidates interior pointers.** A parser holding a pointer into
  the buffer, or a `writev` iovec array, dangles after a grow. Answer: index by
  offset, never by pointer, and re-derive after any grow.
- **Peak memory doubles during the copy.** Old and new coexist. At 2→8 KiB this
  is negligible; at megabyte scale it is not, which is why the cap is small.
- **"Shared" must mean pooled, never concurrently shared.** Two connections
  writing one growable buffer requires a lock, and the lock serializes the
  reactor. Buffers are *retasked* between connections, never simultaneously
  owned.
- **Head-of-line blocking.** One large request holding a pooled buffer can starve
  others if the pool is bounded and small. Answer: the cap plus a pool sized to
  expected concurrent large requests.
- **DoS.** Attacker sends endless headers. Answer: the hard cap, and closing the
  connection when it is crossed — not growing.

## FPC platform findings: the portable multiplexer

This changes the macOS answer substantially.

- **`FpPoll(Fds, Count, Timeout)` IS bound** in `BaseUnix`, taking a `var` array
  of `TPollFd`. Verified by compiling and calling it. `TPollFd` carries
  `fd`/`events`/`revents`, and `POLLIN`/`POLLOUT` are exported.
- **Therefore macOS needs no bindings to ship.** `poll()` is POSIX and present on
  every Unix FPC targets, so a poll driver is the portable baseline and works on
  day one.
- **`select()` is not a good fallback**: `FD_SETSIZE` caps it at 1024 descriptors
  on most systems, which is *below* our per-thread target. `poll()` has no such
  compile-time cap.
- **The cost of `poll()` is O(n) per wakeup** — the kernel scans the whole array
  each call. At 1–2k descriptors that is acceptable; at 10k it is measurable
  overhead, which is exactly why epoll exists.
- **`kqueue` is not bound by FPC at all** (verified: no `kevent` anywhere in the
  installed unit tree). It would need a hand-written binding or a C shim.

Conclusion: a driver seam with **epoll (Linux, fast) and poll (portable,
including macOS)**, with kqueue as a later optimisation behind the same
interface. macOS ships correct-but-slower on poll; it reaches 10k on kqueue.

---

# The arena, measured through the real unit

`make mem-probe` now includes an `arena` mode that allocates the 10,000-record
connection table through `TArena` rather than a raw `GetMem` slab, so the
Arena_Allocator feature is accountable for a number instead of an intention.

| Mode | Delta at 10k | Per conn |
| --- | --- | --- |
| `arena` — `TArena.AllocZeroed` per record | 2.4 MiB | **248.6 B** |
| `contig` — one raw `GetMem` slab | 2.2 MiB | 232.2 B |
| `indiv` — 10k `GetMem` | 2.7 MiB | 281.0 B |

Three honest notes:

1. **232 bytes rounds up to 240.** `SizeOf(TConnRec)` is 232; 16-byte alignment
   makes each arena block 240. The 16-byte guarantee costs 3.4% (78 KB per 10k)
   and buys misaligned-access safety on every scalar. Kept deliberately.
2. **248.6 vs 240 is display noise.** The probe's RSS delta is quantized to
   0.1 MiB, which at 10k connections is ±5 B/connection. The aligned block size
   (240) is the real figure; 248.6 is what a 0.1 MiB ruler can resolve.
3. **The first arena run raised `EArenaExhausted`** because sizing with
   `N * SizeOf` under-sizes by the alignment padding — exactly the mistake the
   typed error exists to name. Fixed by sizing on the aligned block. In
   production, size by `HighWater`.

Net: the arena costs ~3.4% over a hand-rolled slab and produces the same
footprint as one contiguous block, while giving per-record atomicity, alignment
guarantees, and O(1) reset. That is the trade it was built for.
