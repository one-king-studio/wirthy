# Extracting the HTTP half out of `ServerHttpReactor` — the plan

**Status:** plan, not started. Companion to
[`server-http-reactor-decomposition.md`](server-http-reactor-decomposition.md)
(what is in there and why it should move) and to
[`reactor-migration-step3.md`](reactor-migration-step3.md) (the migration that
worked, and what it cost).

That migration's lesson is the shape of this one: **attempted three times, and it
survived only when the order of work was written down with a gate between each
step.** This is that order.

## What is being extracted

From `docs/design/reactor-layers.md`, step 2: *"Protocols become plugins."* The
core is already extracted and HTTP-free; this is the second half.

| Metric | Now | Target |
| --- | --- | --- |
| `ServerHttpReactor.pas` | 3,146 lines | ~900–1,400 |
| Private fields on `TReactor` | 57 | ~25 |
| Interface `uses` entries | 34 | ~18 |
| Per-slot parallel arrays | 8 | 2–3 |

Measured by method size, the bulk is: `ServeRequests` (243), `OnWritable` (242),
`DispatchTerminal` (165), `OnReadable` (100), `BuildResponseFrom` (94),
`BuildResponse` (93), `ServeFromFile` (81), `DrainStep` (65).

## What must not be attempted first

Four constraints, each of which turns a promising-looking first step into a trap.

1. **Do not move the per-slot arrays one at a time.** They are parallel arrays
   indexed by slot, and the invariant "all the same length, cleared together in
   `ReleaseSlot`" is maintained by hand. A single array moved out leaves
   `ReleaseSlot` clearing some state and not other state — the classic slot-reuse
   bug, and it manifests as *a fresh connection inheriting the last one's
   `TlsState` or `BodyMode`*, silently.
2. **Do not move the TLS state machine before the protocol seam is real for
   HTTP.** `IConnectionProtocol` exists and WebSocket uses it, but HTTP does not
   sit behind it. A handshake state machine moved into a protocol that HTTP's
   dispatch is not yet speaking to is a half-connected seam.
3. **Do not move `CoreOnAccept`/`CoreOnReadable`/`CoreOnWritable` before the
   dispatcher they call.** The callbacks are the seam; the thing on the other
   side has to exist first.
4. **Do not merge the two deadline mechanisms in the same step as anything
   else.** It touches the core's `Sweep` and the reactor's `SweepTimeouts` at
   once, and it is the single most likely regression: the existing tests cover
   handshake abandonment, trickled handshakes and the slowloris guard, and
   `reactor-layers.md` says as much.

## The order, each step gated

Each step is `make check` green and committed, and each is small enough to
abandon without a half-moved table.

### Step 0 — the pure helpers (no reactor state)

`ReasonPhrase`, the date helper, and any other function that reads no `F` field.
Move them to a new `src/http/Wirthy.HttpRespond.pas` (or into `HttpResponse.pas`, which
already owns serialisation).

- **Gate**: `make check`; the unit's line count drops and nothing else changes.
- **Why first**: it cannot break anything, and it establishes the new unit and
  its `uses` clause before anything depends on it.

### Step 1 — the response serialiser

`BuildResponse`, `BuildResponseFrom`, `ResetResponseState` move to that unit.
They take an explicit status/body plus a keep-alive flag today — the extraction
is mostly a matter of passing the buffer rather than reaching through `Conn(ASlot)`.

- **Gate**: `make check`; plus the `/big` and `/stream` behaviour re-verified
  against the release binary (`scripts/bench.sh` or a smoke request).
- **Watch**: these are the paths where response-splitting guards live. A guard
  lost in the move is a security regression, so the adversarial response tests in
  `TestHttpResponse` must still cover them.

### Step 2 — the lifecycle stage machine

`EnsureLifecycle`, `AdvanceStage`, `FinishLifecycle`, `EnsureScope`,
`FinishScope`, `EnsureConnScope`, `FinishConnScope` move out.

- **Gate**: `make check`, and `TestHttpLifecycle`'s 14 tests still cover the
  `rsCompleted`-fires-exactly-once invariant. That invariant is load-bearing: it
  is what stops a subject leaking subscribers and an arena.
- **Constraint**: the request scope still belongs to `src/http`; the container
  must not learn about HTTP. What moves is the *orchestration*, not the container.

### Step 3 — the HTTP dispatch

`DispatchTerminal`, `DispatchAsLink`, `ServeRequests`, `OnReadable`,
`OnWritable` move into a `THttpKernel` that the reactor owns and calls through
one seam.

- **Gate**: `make check`; `make boot-smoke`; a throughput re-measure to confirm
  the extra indirection costs nothing measurable.
- **This is the step that makes `IConnectionProtocol` cover HTTP**, so a step 4
  exists.

### Step 4 — TLS behind the protocol seam

`StartTls`, `DriveTls`, `CloseTls`, `FTlsSessions`, `FTlsFileBuf`,
`FHandshakeTimeoutMs` become a protocol implementation.

- **Gate**: `make check` — and `TestTlsReactor` (21 tests) is the proof, together
  with the boot-smoke gate at `--tls-*` if that is wired.

### Step 5 — one deadline mechanism

Either register HTTP's header deadline and TLS's handshake deadline through
`TReactorCore.SetDeadline` (the intent in `reactor-layers.md`), or delete the
core's unused deadline path.

- **Gate**: `make check`; the three timeout policies are covered by existing
  tests, and `OnDeadlineExpired` gaining a registrar is the deliverable either
  way.
- **Note**: the core's `Sweep` now early-exits on `FDeadlineCount <= 0`, so this
  is a *duplication* to remove, not a cost to avoid. See the corrected section in
  `server-http-reactor-decomposition.md`.

## The traps, from the last migration

- **A splice can silently drop a declaration.** The previous attempt's `head`/`tail`
  splice dropped the `Conn` accessor body. After any splice, grep for every symbol
  the replaced range defined.
- **Verify green only at the end.** A half-moved table does not compile, so there
  is no useful intermediate gate inside a step — keep steps small instead.
- **Concurrent edits to one file lose a write.** `file_edit` on the same path in
  parallel dropped one of two edits this session; do them sequentially.

## Why this is a plan and not a start

The extraction is a multi-session refactor of a 3,146-line unit with 34 interface
dependencies, and the last comparable migration took three attempts and one
checkpoint restore. Starting it in a thin turn is what produced that checkpoint.
This document means the next session begins at step 0 rather than at step -1.

Nothing here is blocking: the reactor is HTTP-free, the one-way rule is enforced
including the implementation clause, and the gate is green.
