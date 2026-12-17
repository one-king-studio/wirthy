
---

# Blocking I/O: measured head-of-line blocking

The question: **does Async Core give non-blocking I/O, so files and DB calls do
not block the shared process?** Answer: **no.** And this is what it costs.

Routes added to the demo app: `/health` (constant), `/slow` (blocking `Sleep`),
`/file` (blocking `TFileStream.Read` from disk).

## The measurement

Loopback, release build, one reactor thread.

| Scenario | rps | p50 | p95 | p99 | max |
| --- | --- | --- | --- | --- | --- |
| `/health` alone, c=50 | **120,252** | 0 ms | 1 ms | 1 ms | 2 ms |
| `/health` while 8 clients loop `/slow` | **254** | 0 ms | **301 ms** | **302 ms** | **401 ms** |

**A 473× collapse in throughput, and a 300 ms p95 on a route that does no work.**

And the single-shot version, which is the clearest demonstration:

```
20 concurrent /slow requests in flight, then one /health:
  health #1: 0.794350s      <- 4,400x its normal 0.00018s
  health #2: 0.000181s      <- queue already drained
```

One `Sleep(50)` in a handler holding 20 connections stalls an *unrelated* request
for 794 ms. The `/health` handler never touched the disk, the network, or anything
blocking — it was simply waiting its turn behind a thread that was asleep.

## Why, precisely

There is one thread. `Sleep` and blocking `read(2)` do not yield it. The reactor
cannot return to `epoll_wait` until the call returns, so:

- no other connection's bytes are read,
- no other connection's response is written,
- no timers fire, and
- the timeout sweep does not run.

This is not contention, which would be proportional. It is a **full stop**, which
is why p95 lands at exactly the duration of the blocking work.

## The three kinds of I/O, verified on this machine

| I/O | Non-blocking possible? | Evidence |
| --- | --- | --- |
| Sockets | **Yes** | epoll + non-blocking fds; the reactor works |
| **Files** | **No, not at all** | `epoll_ctl(ADD, file_fd)` → **`-1, EPERM(1)`** |
| DNS | No implementation | FPC binds only blocking `ResolveName`/`ResolveHostByName` |
| Files via `io_uring` | Would work | **not bound** — only `syscall_nr_io_uring_*` constants |

`epoll_ctl` refusing regular files with `EPERM` is the crux: there is no readiness
notification for a file, in principle, on Linux. Polling a regular fd always
returns "ready", which is why the kernel refuses to register it.

`sendfile(1, file_fd, nil, 64)` **works** (verified, returned 11 bytes). That is
the escape hatch for static files: zero-copy, and on a page-cached file it returns
immediately, so it barely blocks.

## The consequence for the framework

**The reactor never blocks; anything that must block goes to a worker.** That is
the contract, and it is currently unenforced — which is exactly what this demo
shows. A handler that calls `read(2)` on a cold file has the whole server's
latency in its hands.

The fix is the executor pool from Async Core (`TExecutorScheduler`), with one
refinement over libuv: **separate pools for files and DNS.** libuv uses one
4-thread pool for both, which is why a `getaddrinfo` can queue behind four slow
disk reads. Costs one extra field to avoid.

## A separate limit this exposed

The response path copies the whole body into ONE pooled buffer capped at
`BufClassLarge` = **16 KiB**. So `/file` truncates anything larger — a real static
file handler needs `sendfile`, not a buffer. Recorded as a distinct issue: it is a
*buffering* decision, not the *blocking* one under test.

**LATER (2026-12-17):** the cap and the truncation are gone — a file is streamed
through a bounded buffer (`HttpFileBody.TFileBody`, one 16 KiB chunk per read),
so a large file never needs one big buffer. `sendfile` is no longer used: a
protocol hands out bytes, and kernel-to-socket copy is unreachable from it.

---

# After the offload pool: 254 rps -> 107,667 rps under the same blocking load

The fix: move blocking work off the reactor thread entirely.

## The A/B, same load, same machine

8 clients looping `/slow` (50 ms of blocking work each) while `ab` measures
`/health`:

| | rps on /health | p50 | p95 | p99 | max |
| --- | --- | --- | --- | --- | --- |
| Inline (no `--offload`) | **254** | 0 ms | 301 ms | 302 ms | 401 ms |
| Offloaded (`--offload`) | **107,667** | 0 ms | **0 ms** | **0 ms** | 1 ms |

**424x more throughput, and the tail latency disappears entirely** — p95 went
from 301 ms to under the clock's resolution. `/health` is no longer aware that
anything else is happening.

That is the whole point, stated precisely: offloading does not make blocking work
faster, it **stops blocking work from stopping everything else**.

## How it works

`ServerWorkPool` uses Async Core's `TExecutorScheduler` as the thread pool, plus
an **eventfd** the reactor already watches. A worker never touches reactor state;
it writes 8 bytes to that fd, and the completion arrives as an ordinary readiness
event on the reactor thread. Same mechanism libuv uses with its async pipe, and
it keeps every mutation of reactor state on one thread.

The connection parks in `csWaiting` and is **unwatched** while its work is in
flight — no read interest, no write interest, nothing to spin on.

## Two bugs found by building it

**1. The connection hung forever.** `OnReadable` unconditionally switched a
connection to write interest once `ServeRequests` returned. For an offloaded
request the socket never *became* writable, so it hung; and `DrainWork` then found
the state was no longer `csWaiting` and silently dropped the result. Fixed by
checking for `csWaiting` and unwatching instead — in both `OnReadable` and
`OnWritable` (the pipelined path had the same gap).

**2. `/slow` returned "no file at".** A pure delay passes an empty path, and the
worker ran the file derivation anyway. Fixed by distinguishing "delay only" from
"derive from file" — which is honest, because a slow *dependency* (database,
upstream API) is the common case and has no file at all.

## The memory-safety detail that matters

A request's components are **slices into the connection's read buffer**, and that
buffer is reused as soon as the reactor moves on. A worker given a slice would
read freed memory. So `Submit` takes **copies** (the path as a string) and the
outcome carries an owned body.

This is the POD-handoff rule from the design notes, and this is the first place it
stopped being theoretical: the request record is POD and safe to *copy*, but a
*view* into a recycled buffer is not safe to share.

## What offloading does NOT fix

`/slow` itself still caps at roughly **pool_threads / work_duration** — 4 threads
and 50 ms is ~80 req/s of *that* route. The pool size is the knob, and it trades
memory plus context-switching for concurrency. Offloading is not a way to make
blocking work free; it is a way to contain it.

## Deliberately bounded

`MaxPendingWork = 4096`, and `Submit` **refuses** when full, answering `503`
rather than queueing without limit. An unbounded queue turns a slow disk into an
out-of-memory crash.

---

# Correction and the real disk measurement

## What `/slow` actually was

`Sleep(50)`. No file I/O at all. `/file` is the only route that touches disk.

That matters because it means **the 473x figure measured architectural blocking,
not disk contention.** It was a valid demonstration of the problem — a blocking
call on the one reactor thread stops everything — but it did not demonstrate file
I/O, and it was presented as though it did.

## Why the first file measurement showed nothing

`/file` against a 10.8 MB file, inline, under load: **no stall at all** (82,824
rps, p99 = 0 ms). A single read took 0.000335 s — about 32 GB/s. That is the
**page cache**, not a disk. The file had just been written, so the kernel served
it from RAM.

Measuring file I/O on Linux without defeating the cache measures memcpy.

## O_DIRECT: verified, with two traps

| Fact | Result |
| --- | --- |
| `O_DIRECT` constant | 16384, exported by FPC's BaseUnix |
| **`/tmp`** | **tmpfs — O_DIRECT fails there** |
| `/home` (this repo) | **btrfs — verified working** |
| Requirements | buffer aligned to 4096, read length a multiple of it, or `EINVAL` |

Verified end to end on a 200 MB file: `bytes=209715200, direct_io=yes`.

The response reports `direct_io=yes|no` and names the errno on fallback, so a
silently cached read cannot masquerade as a disk measurement. That was worth
doing: the first attempt at this ran with `--direct` while the app never wired
the flag through, and every number was quietly cached.

## A flaw found before measuring

The inline route truncated at 14 KB while the offloaded route read the whole
file. An A/B between them compared two different workloads and would have proved
nothing. `DeriveFromFile` is now exported and **both paths call it**, so the
comparison is real.

## The A/B, real disk, 200 MB, 2 clients looping `/file`

| | rps on `/health` | p50 | p95 | p99 | max |
| --- | --- | --- | --- | --- | --- |
| Inline + `O_DIRECT` | **77** | 0 ms | **1,143 ms** | 1,392 ms | 2,241 ms |
| **Offload + `O_DIRECT`** | **57,239** | 0 ms | **0 ms** | **0 ms** | 1 ms |

**743x**, against a baseline of 120,252 rps with no file load. The tail latency
goes from over a second to below the clock's resolution.

This is the measurement the previous one was standing in for. Real disk I/O,
cache genuinely bypassed, confirmed by `direct_io=yes` on both sides.

## A second finding: CPU work blocks too

Even with the file **cached**, the 200 MB byte scan stalled `/health` to 79 rps
(p95 843 ms).

So the cost is not only disk latency. Scanning 200 MB is CPU work, and doing it on
the reactor thread blocks exactly as effectively as waiting on a disk. Offloading
addresses *waiting*; a CPU-heavy handler will still starve the loop unless the
work itself is cheap or chunked.

## Honest state of the claim

| Claim | Status |
| --- | --- |
| Blocking work stalls unrelated requests | Measured (473x via Sleep; 1,560x via disk) |
| Offloading removes that stall | Measured (424x via Sleep; 743x via disk) |
| Files cannot be non-blocking on Linux | Verified (`epoll_ctl` → `EPERM`) |
| `O_DIRECT` defeats the cache here | Verified on btrfs, fails on tmpfs |
| CPU-heavy handlers also stall the loop | Measured (79 rps, cached) |
| This makes blocking work *fast* | **No** — `/file` still caps at pool_threads / duration |
