# Feature: Log_Core (the logging library)

**Status:** done — `src/log/Wirthy.LogCore.pas` (44 tests across `TestLogCore`
and `TestLogFacade`). Split out of `docs/features/Logging/` 2026-12-29; that
feature keeps the service and the facade.
**See:** `docs/features/Log_Core/Log_Core_v1.SPEC.md` — the design.

## Overview

The logging **library**: one record, one level enum, one sink interface, a
dispatcher, and four sinks. No container, no global, no reactor, no socket.
Given a record it delivers it; given no sinks it does nothing.

This is a **foundation** library in the same sense as `Contract`: it is the
runtime's own facility, finished and dependency-light, and everything above it
(a cache, a queue, a database driver) may log through it without going anywhere
near an application's boot sequence.

**The split is the design** — see `docs/features/Logging/` for the other half.
The library is *mechanism* and is exercised by a unit test with no app; the
service and the `TLog` facade are *policy*, wired once at boot. Conflating them
is what produces a logging "library" that cannot be used without a running
server.

## Problem Statement

There was no logging, only **13 `WriteLn(StdErr, ...)` calls** across
`src/server` (7) and `src/net` (1), emitted unconditionally:

- **No level.** A bind failure and a TLS handshake diagnostic were equally loud.
- **No fields.** Diagnostics were sentences for a human; nothing could filter,
  aggregate, or alert on them.
- **No timestamp.** Nothing could be correlated with anything else.
- **No destination choice.** stderr only.

And the absence had already cost real time, recorded in `fpc-gotchas.md`: SIGPIPE
silently killed the server, and the empty log was the only tell.

## Goals

- One record type, one level enum, one sink interface — usable with no app, no
  container and no reactor.
- Sinks are **open**: any implementation of the interface is a destination, with
  no registry to modify and no enum to extend.
- **A log call on the reactor thread never performs I/O and never blocks.** It
  copies the record into a bounded queue and returns.
- A rejected-level call costs no allocation and no formatting.
- Dropping records is **counted**, never silent.

## Non-Goals

- No service, no facade, no global, no configuration reading — that is
  `Logging`.
- No rotation, sampling, rate limiting, metrics or remote shipping.

## User Stories

- As a library author, I want to implement one interface to add a destination, so
  that I do not modify this library to do it.
- As a test author, I want an in-memory sink that captures records, so that "did
  it log?" is an assertion rather than a grep of process output.
- As a runtime author, I want the reactor and a worker to log through the same
  seam, so that their diagnostics are filterable like any application's.

## Acceptance Criteria

### Functional

- [ ] `TLogLevel` with `llTrace .. llFatal` plus `llOff` as a configuration
      sentinel.
- [ ] A `TLogRecord` carrying level, timestamp, message and up to
      `LogMaxFields` key/value fields. POD.
- [ ] An open `ILogSink`: `MinLevel`, `Write`, `Flush`.
- [ ] A `TLogDispatcher` that filters **once**, then delivers inline (`lmSync`)
      or enqueues (`lmAsync`, the default).
- [ ] `lmAsync`: `Emit` copies the record into a `TBoundedQueue<TLogRecord>`
      (reused from `src/async`) and returns. No I/O, never blocks.
- [ ] `Drain` moves queued records to the sinks, **bounded per pass**
      (`MaxPerDrain`), so a flood cannot turn logging into a loop stall.
- [ ] A dedicated drain thread for contexts with no reactor, started **after
      fork** only.
- [ ] Overflow **drops the oldest** and counts it in `Stats.Dropped`.
- [ ] Sinks shipped: null, console (stderr), file (path, append), capture.
- [ ] The dispatcher **seals** after boot: `Add` raises once sealed, so the sink
      array is immutable and `Emit` is safe from any thread.
- [ ] A sink that raises does not propagate; the failure is counted and the next
      sink still receives.
- [ ] A message or field containing CR or LF cannot forge a second line.

### Non-Functional

- [ ] A rejected-level call costs **no allocation** and no formatting.
- [ ] No sink, dispatcher or queue leaks under `make test-leak`.
- [ ] `Wirthy.LogCore` uses only `support`, `async` and the RTL — never
      `container`, `config` or `server`. That `uses` is the detectable violation
      of the split.
- [ ] Linux and macOS. stderr and file I/O are RTL facilities only.

## Success Metrics

- Rejected-level call: **≤ 5 ns**, zero allocations (measured — 1.5 ns).
- Accepted `Emit` (`lmAsync`): measured and recorded — ~237 ns.
- `Drain`, per record: measured and recorded — ~2.5 µs, off the reactor's stack.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- `src/log` is index 6 in `wirthy.mk`; the pure layer may use `async` and
  `support` and nothing higher.
- `TLogRecord` is POD, so it can cross a thread boundary and sit in an array
  without the managed-field traps in `fpc-gotchas.md`.

## Dependencies

### Internal

| Depends on | Why |
| --- | --- |
| `src/async` | `TBoundedQueue<TLogRecord>` for `lmAsync` — reused, not reinvented |
| `src/support` | `TSlice` |

### External

None.

## Risks

| Risk | Mitigation |
| --- | --- |
| A blocking sink stalls the reactor. | Removed by design: `lmAsync` enqueues and returns; sinks run only from `Drain` on a later turn. A test asserts `Emit` calls no sink and opens no file. |
| The queue becomes the new unbounded buffer. | Bounded, drop-oldest, drops counted. |
| Draining becomes the stall it removed. | `Drain` is capped at `MaxPerDrain` per turn. |
| The library and the service merge back together. | Two units; `LogCore` using `ContainerRegistry` is the detectable violation. |

## Out of Scope

- The service, the facade, the container accessor, configuration reading.
- Log rotation, compression, retention.
- Sampling, rate limiting, distributed tracing, metrics.
- A remote or network sink.
- Routing the 13 existing call sites — that is `Logging`'s work.

## Notes

**Carried over from `docs/features/Logging/`.** The split was made on 2026-12-29:
the chain that was written as one feature described two deliverables with
different reasons to change, and the first of them (`Wirthy.LogCore`) is a
foundation library by dependency and by intent. The application half stays at
`docs/features/Logging/`.
