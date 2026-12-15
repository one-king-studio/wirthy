# The supervisor as a reactor

**Status:** design, not implemented. This records the shape the supervisor takes
once the event bus lands, and why.

## Current state

`ServerCluster` runs a polling loop:

```pascal
while not GStopRequested do
begin
  ReapAndRestart;
  Sleep(50);
end;
```

Twenty wakeups a second doing nothing, and up to 50 ms before a dead worker is
noticed. The header says it "never accepts and never parses", which stays true —
what changes is that it must now also carry the **event bus**, which means
watching N socketpairs and writing to them.

## Target: the supervisor is a `TReactorCore` application

`TReactorCore` already supports a listener-less mode, and it is not theoretical —
`examples/bus_bench.pas` uses it. Do not call `Listen`: `FListenFd` stays `-1`,
the tag-0 accept branch never fires, and `Run` dispatches only what was
registered with `AddExternal`. Measured at ~1.5M events/s in that mode, so the
loop is not the bottleneck.

What the supervisor gains:

- The N bus socketpairs become `AddExternal` fds, and readiness is dispatched
  rather than polled.
- Writes to workers are non-blocking with a per-worker bounded outbox — which
  matters because the supervisor writing to a stalled worker must never block
  the supervisor.
- Worker restarts are noticed when the event arrives, not up to 50 ms later.
- Symmetry: workers are `TReactorCore` applications and so is the supervisor.
  That is the strongest available evidence for the runtime thesis, because both
  halves of the deployment use the same foundation.

## SIGCHLD via self-pipe

A reactor cannot `waitpid` on a timer, so `SIGCHLD` has to become something
`Wait` returns.

**Decision: self-pipe.** `fpSignal` (already used in `ServerCluster`) installs a
handler that writes one byte; the reactor watches the read end with
`AddExternal`.

Rejected alternative: `signalfd(2)`. It is Linux-only, and — this is the part
that matters — I could **not verify** that FPC's `BaseUnix` exposes it.
`SIGCHLD = 17` compiles fine; `signalfd` was not confirmed. The self-pipe uses
only what the codebase already relies on and works on every platform the cluster
already supports (`csReusePort` and `csSharedFd`).

### The four details that make it correct

These are the parts that are easy to get subtly wrong, so they are stated
explicitly:

1. **Both pipe ends non-blocking.** A blocking `write` in a signal handler can
   deadlock; a blocking `read` in the reactor stalls the loop.
2. **`EAGAIN` on the write is success, not failure.** A full pipe means at least
   one byte is already pending, which means at least one `SIGCHLD` is already
   noted. Dropping the write is correct.
3. **SIGCHLD COALESCES — 1 byte does not mean 1 death.** Standard signals are not
   queued. Two children dying close together produce one byte. So the reactor's
   handler must **reap in a loop** until `waitpid(WNOHANG)` returns 0, never
   "reap one per byte read".
4. **Drain the pipe completely** before returning, or the fd stays readable and
   the loop spins — the same rule as the bus reader, which the probe drains to
   `EAGAIN` for exactly this reason.

## Ordering: bus before fork, reactor after

The fork must happen before any thread exists — the existing rule. The bus
socketpairs must therefore be created **before fork**, so each child inherits
exactly one end:

```
1. create N socketpairs            (pre-fork: children inherit one each)
2. create the self-pipe            (pre-fork: the handler is inherited)
3. install the SIGCHLD handler     (pre-fork: no thread exists yet)
4. fork N workers                  (each closes the ends it does not own)
5. supervisor builds its reactor, AddExternal for each bus fd + the pipe
6. supervisor Run
```

Step 4 includes closing the parent's copies of the child ends, and vice versa;
without that a worker never sees EOF on its bus fd and the supervisor leaks fds.

## Consequence: the "NO IPC" claim needs qualifying

`ServerCluster`'s header opens with "N worker processes, one reactor each, and NO
IPC on the request path." That stays true and is still the reason the master does
not delegate requests — parsing in the master and shipping slices to children is
self-defeating.

But after this change there **is** IPC: the event bus. The distinction that keeps
both statements honest is **the request path**. No request byte crosses a process
boundary; only application events do, and only when an application publishes
them. The header should say that rather than leaving "NO IPC" to be read as "no
IPC anywhere", which will confuse the next reader.

## What this does not decide

- **Per-worker outbox bound and drop policy — RESOLVED.** `BusOutboxLimit` is
  64 KiB per worker, and the unit of eviction is a **whole frame**: the bound is
  in bytes but `EvictOneFrame` decodes the first frame to find its length, so a
  drop can never split one. That distinction is the point — a partially evicted
  frame would desynchronise the stream permanently, which is the one failure this
  design exists to avoid. Overflow counts in `Stats.Dropped`.
- **Whether the supervisor's reactor shares `TReactorCore` directly** or gets a
  thin wrapper. **Decided: direct.** `TCluster.RunSupervisor` builds a
  `TReactorCore.Create(0)` and calls `AddExternal` per worker fd. Nothing argued
  for a wrapper.
- **How the supervisor writes without write interest — RESOLVED.**
  `AddExternal` watches read interest only and offers no re-arm, so the
  supervisor cannot wait on writability. Rather than add core surface, `Publish`
  attempts the write inline and keeps only the unconsumed **frame suffix** in that
  worker's outbox, retried by `PumpOutboxes` from `OnTurn`. The cost is at most
  one turn of latency for a worker whose socket is already full — a worker that
  is not keeping up, which is when latency is the least of its problems.
- **SIGCHLD — NOT the self-pipe.** The bus fds are dispatched properly, but
  reaping still happens on a timer inside the supervisor loop, with a `ponytail:`
  comment naming the self-pipe as the upgrade path. Reaping is not on the hot
  path, so the timer is the only thing left over; it is deliberately not built
  until a restart latency is measured to matter.
- **Restart backoff interaction with the bus.** A restarted worker's socketpair
  must be re-established; the current `Sleep(200)` backoff has no bus awareness.
