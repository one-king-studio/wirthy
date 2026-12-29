# Component Specification: Logging v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** done — implemented in `src/log/Wirthy.LogFacade.pas` and
`src/container/Wirthy.ContainerRegistry.pas`.
**Depends on:** [`docs/features/Log_Core/`](../Log_Core/Log_Core_v1.SPEC.md) —
the record, the level, the dispatcher and the sinks.

## Purpose

The **application half** of logging: two things and one container change.

- **`src/log/Wirthy.LogFacade.pas` — the service and the facade.** `TLogService`
  (a `TService`, registered as a singleton) and `TLog`, the globally reachable
  static surface that forwards to it.
- **`src/container/Wirthy.ContainerRegistry.pas` — one accessor added.** A
  `class function Current: TServiceContainer`, set at `Boot`, cleared at
  `Shutdown`.
- **Wiring:** the reactor calls `Drain` once per turn, and the 13 existing
  `WriteLn(StdErr, ...)` sites route through the seam.

The **library** (`Log_Core`) is mechanism and is exercised by a unit test with no
app; this feature is policy and is wired once at boot.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **The service is a singleton `TService`** | Built once at `Boot`, disposed at `Shutdown`, registered in the container so the facade can resolve it |
| 2 | **The facade reaches the container through `TServiceContainer.Current`** | One accessor serves every future facade, not just logging. Set at `Boot`, cleared at `Shutdown` **only if still this container** |
| 3 | **The facade is inert when there is no service** | Nil means discard. A log call before boot, after shutdown, or in a `finalization` block must not fault |
| 4 | **The facade caches the dispatcher, not the service** | One pointer comparison on the hot path; cleared on the service's `Shutdown` under the same "only if still mine" rule |
| 5 | **Configuration is read once at boot, and a bad level is a boot error** | A logger that quietly ignores `--log-level wran` (a typo) is worse than one that refuses |
| 6 | **The reactor drains the queue, it does not own a thread** | `Drain` is called from `CoreOnTurn`. `ServerCluster` states the reactor spawns no threads, and a thread existing at fork time is undefined |
| 7 | **The facade reaches only singletons** | It is a global; reaching a scoped service through it would re-introduce the ambient-request-context bug the board rejected |
| 8 | **The facade lives in its own unit** | A `uses ContainerRegistry` in `Wirthy.LogCore` is the detectable violation of the split |

## Requirements

### Functional

- [ ] `TLogService` registered as `slSingleton`, so it is built once at `Boot`
      and disposed at `Shutdown`.
- [ ] `TLog` facade: `Trace/Debug/Info/Warn/Error/Fatal`, each with a
      message-only and a message-plus-fields overload, plus `Enabled`.
- [ ] The facade is safe before boot and after shutdown.
- [ ] `TServiceContainer.Current`: nil before `Boot`; set at `Boot`; cleared at
      `Shutdown` only if it is still this container.
- [ ] `LogConfigFromStore` reads level, sink list and file path, defaulting to
      `llWarn`; an unknown level raises at boot.
- [ ] The facade's cache is the service's dispatcher, not a second one.
- [ ] The reactor calls `TLog.Drain(64)` from `CoreOnTurn`.
- [ ] The 13 existing `WriteLn(StdErr, ...)` sites route through the seam and
      gain a level and a timestamp.

### Non-Functional

- **Reliability:** no service, dispatcher, sink or `Current` cycle may leak under
  `make test-leak`; a logger failure must never take down the server.
- **Performance:** the facade path on the reactor is `Log_Core`'s `lmAsync`
  path — no I/O, no sink call, no unbounded work.
- **Portability:** Linux and macOS.

## Contracts & Interfaces

```pascal
unit Wirthy.LogFacade;

const
  LogServiceId = 'log';

type
  TLogSinkKind = (lsConsole, lsFile, lsNull);
  TLogSinkKinds = set of TLogSinkKind;

  { What the app chooses at boot. A RECORD, so it crosses a closure and has no
    lifetime of its own. }
  TLogConfig = record
    Level: TLogLevel;
    Sinks: TLogSinkKinds;
    FilePath: string;
  end;

  TLogService = class(TService)
  public
    constructor Create(const AConfig: TLogConfig);
    property Dispatcher: TLogDispatcher read FDispatcher;
  end;

  { THE FACADE. Static by design: this is the one place where reaching a global
    is cheaper than threading a dependency through every call site. }
  TLog = class
  public
    class function Enabled(ALevel: TLogLevel): Boolean;
    class procedure Trace(const AMessage: string); overload;
    class procedure Debug(const AMessage: string); overload;
    class procedure Info(const AMessage: string); overload;
    class procedure Warn(const AMessage: string); overload;
    class procedure Error(const AMessage: string); overload;
    class procedure Fatal(const AMessage: string); overload;
    class procedure Info(const AMessage: string;
      const AFields: array of TLogField); overload;
    { ... the same fields overload for the other five levels ... }
  end;

{ Build a TLogConfig from the config store, which is the app's job to call once
  at boot. Kept OUT of LogCore so the pure layer never sees ConfigStore. }
function LogConfigFromStore(const AStore: TConfigStore): TLogConfig;
```

```pascal
{ src/container/Wirthy.ContainerRegistry.pas }

type
  TServiceContainer = class
  public
    { The process-wide container, or nil when none is booted. Set at Boot,
      cleared at Shutdown ONLY if it is still this container. Returned as nil
      rather than raising, because a facade must be usable in a finalization
      block. }
    class function Current: TServiceContainer;
  end;
```

## Architecture

### Component Boundaries

- **`LogFacade` owns:** the service, the facade, config translation, the
  `TLog.Drain` the reactor calls. It is the only unit that may touch the
  container.
- **`ContainerRegistry` gains:** `Current`. Nothing else changes.
- **`LogCore` owns** everything else, and must never `uses` the container.

### Data Flow

1. A caller invokes `TLog.Info('order created')`.
2. The facade checks its cached dispatcher pointer. Nil (before boot, after
   shutdown) means return immediately.
3. `Dispatcher.Enabled(llInfo)` compares against the current level.
4. The facade fills a record: level, `NowUnixMs`, message, fields.
5. `Dispatcher.Emit` filters once and — in `lmAsync` — copies into the bounded
   queue and returns.
6. `TLog.Drain` runs from `CoreOnTurn` once per turn, bounded, and delivers.

### Integration Patterns

- **Fork.** `TDemoApp.Create` calls `Boot`, and the cluster forks afterwards, so
  the singleton — and `Current` — are built once in the parent and inherited. A
  file sink therefore holds an fd every worker shares. Interleaved writes to one
  file are the operator's configuration choice and are documented rather than
  hidden.
- **Threading.** `Emit` is multi-thread safe once the dispatcher is sealed. The
  facade does not lock; the container resolves a singleton.

## Validation Rules

- `ParseLogLevel` failure at boot is an **error**, not a silently defaulted
  level.
- `TFileLogSink.Create` with an empty path raises at construction, so a bad
  `--log-file` fails the boot rather than the first log line.

## Error Handling

- **No facade call raises**, including before boot and after shutdown. That is
  an acceptance criterion: a log line in a `finalization` block that faults would
  turn a clean exit into a crash.

## Testing Requirements

### Unit tests — `Wirthy.LogFacade.Test.pas`

- [ ] The facade does nothing and does not fault when no container is booted.
- [ ] The facade does nothing after `Shutdown`.
- [ ] Once booted, `TLog.Info` reaches the sinks the service was built with.
- [ ] The service is a **singleton**: two resolves return the same instance.
- [ ] The facade's cache is the service's dispatcher (not a second one).
- [ ] `LogConfigFromStore` reads level and sinks, and defaults to `llWarn` when
      absent; a bad level raises at boot.

### Unit tests — `Wirthy.ContainerRegistry.Test.pas` (extended)

- [ ] `Current` is nil before `Boot`.
- [ ] `Boot` sets `Current` to itself; `Shutdown` clears it.
- [ ] Shutting down a **different** container does not clear the current one.

### Integration

- [ ] A socket request that logs produces exactly one line per emitted record on
      stderr, with level and timestamp.
- [ ] The reactor's bind failure and the cluster's fork failure arrive with a
      level, through the seam, not as a bare `WriteLn`.
- [ ] `TLog.Drain` is called from `CoreOnTurn` — without it the queue fills in
      `lmAsync` and nothing is written.

### Leak

- [ ] `make test-leak` exit 0: no dispatcher, sink, service or `Current` cycle
      survives shutdown.

## Performance Targets

| Case | Target |
| --- | --- |
| Per-request cost when a request does not log | zero allocations |
| Facade → service resolve (cached) | one comparison |
| Drain per turn | bounded by `MaxPerDrain` (the reactor passes 64) |

## Security Considerations

- **Secrets:** `LogConfigFromStore` does not log the store's contents; the config
  store refuses to echo a value it may hold a secret in, and the logger must not
  undo that.
- **A log record is attacker-influenced data** whenever a message interpolates a
  header or a URL — escaping is `Log_Core`'s job and is mandatory.

## Success Criteria

### Functional

- [ ] All contracts implemented; all validation rules enforced.
- [ ] Every acceptance criterion from `FEATURE.md` met or explicitly renegotiated.
- [ ] `make check` green, leak gate included.

### Quality

- [ ] `A new sink needs no change to either feature — demonstrated by test.`
- [ ] Performance targets met and measured, not asserted.

## Future Considerations

- `--log-level` honoured at boot (the named gap: the app has no store reference).
- Request-scoped correlation, once `TLifecycle` supplies a request id: a field on
  the record, never an ambient global.
