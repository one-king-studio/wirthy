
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
