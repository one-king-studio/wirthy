# Project review: what jumps out

A fresh-eyes pass over the tree after the POC landed. Ordered by consequence,
not by effort. Each item says what is wrong, why it matters, and the fix.

Verified by inspection, not assumed: the greps that confirmed each one are noted
where the claim is surprising.

## Serious

### 1. No idle timeout anywhere — a one-line slowloris

`grep -c "idle\|timeout\|sweep" src/server/Wirthy.ServerHttpReactor.pas` → **0**.

The reactor has no notion of a connection that has gone quiet. A client that
connects and sends **one byte** occupies a slot, a pooled read buffer and an fd
forever. Ten thousand such connections exhaust `ConnectionCount` and the server
stops accepting — from a few hundred lines of shell.

This is the cheapest denial of service there is, and the design already flagged
it (G-13, G-24, G-25) as P0. It is not a performance nicety; it is the difference
between a service and a toy.

**Fix:** the `LastActive` stamp was removed when buffers were pooled. Restore it
(a 4-byte field), and sweep on the existing 100 ms `Wait` timeout — no timers
needed. A connection idle past `IdleTimeoutMs` is closed. The sweep is O(conns)
per tick, which at 10k is a few microseconds and only runs when `Wait` timed out
(no events), so it costs nothing under load.

Also needed: a **header read timeout**, distinct from the keep-alive idle
timeout, so a client that trickles one byte per second during the request line
cannot hold a slot either. Same mechanism, a shorter budget, and it must be
measured from the first byte of a request rather than from connect.

### 2. `EMFILE` busy-spins the accept loop

`AcceptAll` treats every accept failure identically:

```pascal
Fd := AcceptNonBlocking(FListenFd);
if Fd < 0 then
  Exit;                       { EAGAIN is fine — but so is EMFILE }
```

`EAGAIN` means "no more pending" and exiting is correct. `EMFILE`/`ENFILE` means
"we are out of descriptors **and the connection is still pending**". The listener
stays readable, `epoll_wait` returns immediately, `AcceptAll` fails again, and the
process pins a core at 100% while serving nobody. Under fd pressure the server
does not degrade — it stops.

**Fix:** the standard reserve-fd trick. Hold one spare fd at startup; on
`EMFILE`, close the reserve, `accept` the pending connection, reply `503
Service Unavailable`, close it, and reopen the reserve. That drains the backlog
and keeps the loop honest. At minimum, treat `EMFILE` as "stop accepting for
200 ms" rather than "spin".

### 3. A heap allocation on the hottest path

```pascal
function TEpollMultiplexer.Wait(...): Integer;
var
  Raw: array of TEPoll_Event;      { dynamic array }
begin
  SetLength(Raw, AMaxEvents);      { ALLOCATES, every event loop iteration }
```

`Wait` is called on every reactor turn — tens of thousands of times per second
under load. `SetLength` on a dynamic array is an allocator round-trip plus a
refcount drop, per call. The caller already owns an `AEvents` buffer; the
multiplexer is allocating a second, identical one to marshal between them.

**Fix:** hold the `TEPoll_Event` array as a field, sized once at construction
(capacity is bounded by `AMaxEvents`, which is fixed at 256). Then `Wait`
becomes a single `epoll_wait` plus a copy loop, with zero allocation. The poll
driver already does this correctly (`FFds` is a field) — the epoll driver is the
one that regressed.

### 4. A wasted syscall per accepted connection

```pascal
R := epoll_ctl(FEfd, EPOLL_CTL_MOD, ...);   { fails on a new fd }
if R < 0 then
  R := epoll_ctl(FEfd, EPOLL_CTL_ADD, ...);
```

MOD-first is right for an *existing* fd and wrong for a *new* one: every
new connection pays a failing `epoll_ctl` before the successful one. At 10,000
connections that is 10,000 avoidable syscalls, and the error path is the common
path.

**Fix:** keep a `TBits`/`TBitSize` registration map (fd → registered) in the
driver. `Watch` consults it and issues exactly one `epoll_ctl`. The design note
claimed the upsert collapses add/mod "so the reactor never has to know" — true for
the *interface*, but the driver must still track it, and the note should say so.

## Real, but smaller

### 5. `--once-ms` does not work

```pascal
Reactor.Stop;      { sets FRunning := False }
Reactor.Run;       { sets FRunning := True, then blocks }
...
Break;             { unconditional on the first pass }
```

`Stop` before `Run` is a no-op, and the loop breaks after one iteration
regardless. So **every invocation with `--once-ms` exits immediately**, and
without it the flag is ignored. A dead flag that looks implemented.

**Fix:** the demo loop needs no wrapper at all. Either give `Run` a deadline
parameter, or install a `SIGTERM` handler and run until signalled. Simplest
honest version: `Run` takes an optional `AStopAtMs` and checks it after each
`Wait` timeout, since that is already the idle tick.

### 6. Two different header caps

`DefaultParseLimits.MaxHeaderCount = 64` but the reactor passes
`AHeaderCapacity = MaxHeaders`, which is **48**. The parser checks capacity first,
so the 64 constant is dead — the real limit is 48 differenced at a layer the
limit record does not know about. Anyone tuning `MaxHeaderCount` changes nothing.

**Fix:** one constant. Make `MaxHeaders` the reactor's scratch size and set
`DefaultParseLimits.MaxHeaderCount` to match, or pass a limits record derived
from it. The two must not be independently editable.

## Architecture drift

### 7. The reactor knows about HTTP

`docs/design/connection-layers.md` is explicit: **the reactor knows nothing about
HTTP**; protocols are tenants behind `IConnectionProtocol`. The implementation in
`src/server/Wirthy.ServerHttpReactor.pas` imports `HttpTypes`, `HttpParser` and calls
`ParseRequest` directly. The seam exists on paper and nowhere in code.

That is defensible as a POC shortcut, but it means the WebSocket claim is
currently unproven in the only way that matters. The honest status is:
**not yet a tenant system.**

**Fix:** extract `TConnection` + the read/write loop into `src/net/NetConnection`
with a `TProtocolAction` callback, and move the HTTP handling into an
`IHttpProtocol`-shaped adapter in `src/server`. The connection layer then has no
`uses HttpTypes`. This is also what makes the reactor testable with a scripted
protocol double — item 7 and the missing reactor tests are the same job.

### 8. Design doc says `IIoMultiplexer`, code has `TIoMultiplexer` (class)

The design note specifies an interface; the implementation is an abstract class
with virtual methods. Both work, but they are different contracts and the doc is
now wrong. Either change the doc to match (simpler — a single-implementation
abstract class is fine and avoids refcounting) or move to an interface. Prefer
changing the doc, and say *why* in it.

### 9. No graceful shutdown

`SIGTERM` kills the process mid-request. Design flagged this as P0 (G-17).
Minimum viable: on `SIGTERM`, stop accepting, flush in-flight writes, close
idle connections, exit. A `Shutdown` state on the reactor plus a signal handler.

## Hygiene

- **No `README.md`.** A repository with `AGENTS.md`, `ROADMAP.md` and nine
  design documents but no README is uninviting to anyone arriving cold, and
  unreadable on a forge. It needs: what this is, one paragraph; how to build;
  how to run the POC; where the docs start.
- **No `LICENSE`.** Every dependency we vendor states one; we state none.
- **No `CHANGELOG.md`.** The reference project has one and it is the cheapest
  way to answer "what changed".
- **`make help` is stale.** It omits `poc`, `mem-probe` and `buf-probe`.

## Dead or vestigial

- `TParseResult.Detail` is always `SliceEmpty`. Either populate it with the
  rejection reason (a slice into a static string table — POD, no allocation) or
  drop the field. A field that is always empty invites a caller to trust it.
- `TConnection.RequestsServed` is incremented and never read. Either expose it
  for the idle/keepalive policy or remove it.
- `examples/loadgen.pas` has an unused `Name: string` local in `ContentLengthOf`.

## What is genuinely good and should not be touched

Worth saying explicitly, because a review that only lists faults is misleading:

- **The parser's refusal stance** is right: `CL+TE` → 400, duplicate
  `Content-Length` → 400, bare LF → 400, obs-fold → 400, and truncation is
  distinct from rejection. 28 adversarial tests hold that line.
- **The tri-state `Connection` resolution** is now correct in both directions.
- **The buffer pool's lazy acquisition** is the right shape, and the measurement
  proves it (98 MB → 23.5 MB).
- **`TestArchitecture`** keeps earning its keep — it caught `src/net` missing
  from the order table on a real change.
- **The arena's fixed-size contract** (never grow during a request, fail closed
  instead) is what lets every request component be a plain pointer slice.

## Suggested order

1. **Idle + header timeouts** (item 1) — security, and it is a field plus a
   sweep on an existing tick.
2. **`EMFILE` handling** (item 2) — the reserve-fd trick, ~20 lines.
3. **`Wait` allocation** (item 3) — a field instead of a local; a 5-line fix
   with a measurable effect.
4. **Register map for `Watch`** (item 4) — removes a syscall per connection.
5. **`--once-ms` and the header cap** (items 5, 6) — small correctness fixes.
6. **README + LICENSE + `make help`** (hygiene) — an hour, high visibility.
7. **`IConnectionProtocol` extraction + reactor tests** (item 7) — one job, and
   the next real milestone.
8. **Graceful shutdown** (item 9).

Items 1–6 are all small and independent. Item 7 is the one with architectural
weight, and it is the same work as testing the reactor properly.

---

# Status after the fix pass

| # | Item | State |
| --- | --- | --- |
| 1 | Idle + header timeouts | **done** |
| 2 | `EMFILE` handling | open |
| 3 | `Wait` allocation | **done** |
| 4 | `Watch` register map | **done** |
| 5 | `--once-ms` dead code | open |
| 6 | Conflicting header caps | open |
| 7 | `IConnectionProtocol` extraction + reactor tests | open |
| 8 | Doc/code drift (`IIoMultiplexer`) | open |
| 9 | Graceful shutdown | open |
| — | README / LICENSE / `make help` | open |

## 1. Timeouts, verified

Two budgets, both swept only when `Wait` reports **no events** — so they cost
nothing under load and one linear pass per idle tick otherwise:

- `HeaderTimeoutMs = 10000` — from a request's **first byte** to its completion.
  This is the slowloris guard.
- `IdleTimeoutMs = 60000` — between requests on a keep-alive connection.

`RequestStartMs` is zeroed when a request completes, so the slowloris clock only
runs while a request is genuinely incomplete. The sweep never reaps a connection
in `csWriting`, so an in-flight response always flushes.

**Verified by hand:** five connections opened, each sending a single `G` and
nothing else. All five were closed by the server within the 10-second budget
(sockets moved to `TIME-WAIT`), and a subsequent `/health` request still
succeeded — the server was not starved.

**Measurement trap worth recording:** `ss -tn "( sport = :PORT )"` counts
`TIME-WAIT` as well as `ESTABLISHED`, so it showed "5 established" *after* the
server had closed them. Use `ss -tan state established ...` when the question is
"is the connection still open". This bit me once already with the concurrency
figures.

## 3. `Wait` no longer allocates

`TEpollMultiplexer.Wait` held `Raw: array of TEPoll_Event` as a **local** and
called `SetLength(Raw, AMaxEvents)` on every call — a heap round-trip on the
reactor's hottest path, tens of thousands of times a second. It is now a field
sized once at construction (256, matching the reactor) and grown only if a caller
asks for more. The poll driver already worked this way.

## 4. One `epoll_ctl` per `Watch`

The old code tried `EPOLL_CTL_MOD` first and fell back to `ADD`, so **every new
connection paid a failing syscall** before the successful one — the error path
was the common path. A `FRegistered: array of Boolean` keyed by fd now selects
`ADD` or `MOD` up front. Unwatch clears the bit, so a recycled fd is
re-registered correctly.
