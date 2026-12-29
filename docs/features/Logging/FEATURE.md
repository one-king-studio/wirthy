# Feature: Logging (the logging service and the facade)

**Status:** done — `src/log/Wirthy.LogFacade.pas` plus the `TServiceContainer.Current`
accessor. Split out of the original single Logging feature on 2026-12-29; the
library half is `docs/features/Log_Core/`.
**See:** `docs/features/Logging/Logging_v1.SPEC.md` — the design.

## Overview

**The application-level half of logging**, and only that:

- **`src/log/Wirthy.LogFacade.pas` — the service and the facade.** `TLogService`
  (a `TService`, registered as a singleton) and `TLog`, the globally reachable
  static surface that forwards to it.
- **`src/container/Wirthy.ContainerRegistry.pas` — one accessor added.** A
  `class function Current: TServiceContainer`, set at `Boot`, cleared at
  `Shutdown`. This is what "callable globally via the global service container"
  requires, and it is the only new surface in an existing library.
- **The 13 existing `WriteLn(StdErr, ...)` call sites** routed through the seam,
  so they gain a level and a timestamp.

The **library** it is built on — the record, the level, the sink seam, the
dispatcher, the four sinks — is `Log_Core`, a foundation library with no
container and no global. This feature is the *policy* half: it decides where
records go and makes `Log.Info(...)` reachable from anywhere in an application,
wired once at boot.

**The split is the design.** Conflating the two is what produces a logging
"library" that cannot be used without a running server, which is most of why
logging went unbuilt for so long.

## Problem Statement

`Log_Core` gives the runtime a seam; what an application still needs is:

- **One call site, no plumbing.** `Log.Info('order created', ['id', OrderId])`
  from anywhere in the app, without threading a logger through every
  constructor.
- **A destination chosen at boot** — level, sink list, file path — from
  configuration, with a quiet `warn` default.
- **Safety at the edges.** A log call before boot, after shutdown, or in a
  `finalization` block must discard records, never fault.
- **The existing 13 sites** gain a level and a timestamp instead of shouting
  unconditionally.

## Goals

- In the reactor app, `Log.Info(...)` works from anywhere via the global
  container, and costs nothing when nobody subscribed.
- Levels, sinks and formatting are configuration, not code.
- Logging is never the reason a request is slow, and never the reason the
  reactor stalls.
- A log call in a `finalization` block cannot turn a clean exit into a crash.

## Non-Goals

- The record, the level, the dispatcher, the sinks, the escaping — `Log_Core`.
- Log rotation, sampling, metrics, distributed tracing, remote shipping.

## User Stories

- As an application developer, I want `Log.Info('order created', ['id', OrderId])`
  from anywhere in the app, so that I do not thread a logger through every
  constructor.
- As an operator, I want `--log-level warn` and a destination I chose, so that
  production is quiet and diagnosable.
- As a runtime author, I want the reactor and the cluster supervisor to log
  through the same seam, so that their diagnostics are filterable like any app's.

## Acceptance Criteria

### Functional

- [ ] The **logging service** is a `TService` registered as a **singleton**, so
      it is built once at `Boot` and disposed at `Shutdown`.
- [ ] A facade resolves the logging service **from the global container** and
      forwards `Trace/Debug/Info/Warn/Error/Fatal`. It is callable from the
      reactor, from a worker, and from app code with no injection.
- [ ] The facade is **safe before boot and after shutdown**: no service bound
      means records are discarded, never a fault.
- [ ] `TServiceContainer.Current` exists, set at `Boot` and cleared at
      `Shutdown` **only if it is still this container**.
- [ ] The facade's cached dispatcher is the **service's** dispatcher, not a
      second one.
- [ ] Configuration: level, sink list and file path, with default level `llWarn`
      so an unconfigured server stays quiet. An unknown level is an error at
      boot, not a silently defaulted level.
- [ ] The 13 existing `WriteLn(StdErr, ...)` sites route through the seam.
- [ ] The reactor calls `TLog.Drain` once per turn from `CoreOnTurn`, so the
      queue is actually drained — without it the queue fills in `lmAsync` and
      nothing is ever written.

### Non-Functional

- [ ] The facade call on the reactor thread performs no I/O and never blocks —
      it is `Log_Core`'s `lmAsync` path.
- [ ] No sink, dispatcher, service or `Current` binding leaks.
- [ ] Portability: Linux and macOS.

## Success Metrics

- A log call at a rejected level costs no allocation and no formatting.
- `--log-level` and the sink list are configurable at boot.

**Known gap, deliberately not closed:** `--log-level` is not yet honoured.
`TDemoApp` is constructed after `Config.Boot` with no reference to the store, so
the service is built from `DefaultLogConfig` (console at `warn`). Wiring it means
passing the store or a `TLogConfig` into the app's constructor — a change to the
boot sequence rather than a line.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- Both units live in `src/log`, index 6, which may use `container` (3) and
  `config` (5) — already true; no reordering is needed.
- The facade is the **only** unit that may touch the container. A
  `uses ContainerRegistry` in `Wirthy.LogCore` is the detectable violation of
  the split.

## Dependencies

### Internal

| Depends on | Why |
| --- | --- |
| `Log_Core` | the dispatcher, the sinks, the record |
| `src/container` | the singleton registration and the facade's resolution |
| `src/config` | level and sink selection at boot |

### External

None.

## Risks

| Risk | Mitigation |
| --- | --- |
| The facade re-introduces ambient global state. | The container is the global; the facade reaches only singletons, never request-scoped services. |
| The library and the service merge back together over time. | Two units and two features, and `LogCore` using `ContainerRegistry` is the detectable violation. |
| A feature is tested but never wired. | Phase 6's lesson: the service had to be registered in `TDemoApp.Create` **and** `TLog.Drain` called from `CoreOnTurn`. A green gate is evidence about the units, not the deployment. |
| Fork interaction: the singleton is built in the parent, inherited by every worker, all writing one file. | Interleaved writes are the operator's configuration problem, stated in the spec. |

## Out of Scope

- Rotation, compression, retention, sampling, rate limiting, metrics, tracing.
- A remote/network sink or an external collector.
- A durable sink — that is `src/queue`'s job.

## Future Considerations

- An event-bus sink — a record is a natural event.
- `--log-level` honoured at boot (the named gap above).
- Request-scoped correlation, once a lifecycle supplies a request id: a *field*
  on the record, never an ambient global.

## Notes

**ICE:** Impact 7, Confidence 8, Ease 6.

**On the ordering.** `ROADMAP.md` Tier 1 listed `Io_Reactor` as depending on
"async, log, config", but `NetReactorCore` (index 2) cannot use `log` — it emits
one `WriteLn(StdErr, ...)`. That row overstated the edge and was corrected when
this landed.
