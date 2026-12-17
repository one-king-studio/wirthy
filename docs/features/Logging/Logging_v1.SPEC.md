# Component Specification: Logging v1

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

Two units and one container change.

- **`src/log/Wirthy.LogCore.pas` — the pure library.** The level enum, the POD record,
  the open `ILogSink` seam, the dispatcher, and four sinks (null, console, file,
  capture). No container, no global, no reactor, no sockets. Given a record it
  delivers it; given no sinks it does nothing.
- **`src/log/Wirthy.LogFacade.pas` — the service and the facade.** `TLogService` (a
  `TService`, registered as a singleton) and `TLog`, the globally reachable
  static surface that forwards to it.
- **`src/container/Wirthy.ContainerRegistry.pas` — one accessor added.** A
  `class function Current: TServiceContainer`, set at `Boot`, cleared at
  `Shutdown`. This is what "callable globally via the global service container"
  requires, and it is the only new surface in an existing library.

The split is the design: the library is *mechanism* and is exercised by a test
that is a unit test; the service is *policy* and is wired once at boot.

## Requirements

### Functional

- [ ] `TLogLevel` with `llTrace .. llFatal` plus `llOff` as a configuration
      sentinel.
- [ ] A POD `TLogRecord` carrying level, timestamp, message slice and up to
      `LogMaxFields` key/value slices. No managed fields.
- [ ] Open `ILogSink`: `MinLevel`, `Write`, `Flush`. Any implementation is a
      destination; the library has no registry to extend.
- [ ] A `TLogDispatcher` that filters once, then either delivers inline
      (synchronous mode) or **enqueues** (asynchronous mode).
- [ ] **Asynchronous mode, which is the reactor's mode.** `Emit` copies the
      record into a `TBoundedQueue<TLogRecord>` — reused from `src/async`, index
      0 — and returns. It performs **no I/O**, and it never blocks.
- [ ] `Drain` moves queued records to the sinks. It is called **once per loop
      turn** from the reactor's `OnTurn`, which is what makes a log call
      fire-and-forget without adding a thread.
- [ ] Draining is **bounded per pass** (`MaxPerDrain`), so a flood cannot convert
      the log path into a loop stall. What is left waits for the next turn.
- [ ] A **dedicated drain thread** is available for contexts with no reactor
      (tests, `apps/`, non-reactor tools). It must be started **after fork** —
      `ServerCluster`'s header already states that rule.
- [ ] Queue overflow **drops the oldest** and is counted. `TBoundedQueue.Push`
      already does exactly this and reports it, which is why it is reused rather
      than reinvented.
- [ ] Sinks shipped: `TNullLogSink`, `TConsoleLogSink` (stderr),
      `TFileLogSink` (path, append), `TCaptureLogSink` (retains copies, for
      tests).
- [ ] The dispatcher **seals** after boot: `Add` raises once sealed, which makes
      the sink array immutable and `Emit` safe to call from any thread.
- [ ] A sink that raises does not propagate: the dispatcher counts the failure
      and continues to the next sink.
- [ ] `TLogService` registered as **`slSingleton`**, so it is built once at
      `Boot` and disposed at `Shutdown`.
- [ ] `TLog` facade: `Trace/Debug/Info/Warn/Error/Fatal`, each with a
      message-only and a message-plus-fields overload, plus `Enabled`.
- [ ] The facade is safe **before boot and after shutdown**: no service bound
      means records are discarded, never a fault.
- [ ] Configuration: level, sink list, and file path, with default level
      `llWarn` so an unconfigured server stays quiet.
- [ ] The 13 existing `WriteLn(StdErr, ...)` sites route through the seam and
      gain a level and a timestamp.

### Non-Functional

- **Performance:** a call at a level the dispatcher rejects costs no allocation
  and no formatting; target ≤ 5 ns.
- **Reliability:** no sink, dispatcher, service or cache may leak under
  `make test-leak`; a logger failure must never take down the server.
- **Portability:** Linux and macOS. stderr and file I/O are RTL facilities only.

## Contracts & Interfaces

> Types only. The implementer decides every body.

### The pure library

```pascal
unit LogCore;

type
  { Ordered, so filtering is a comparison. llOff is the GREATEST value: it is a
    configuration sentinel meaning "emit nothing", never a level a record may
    carry. The dispatcher drops a record whose level is llOff. }
  TLogLevel = (llTrace, llDebug, llInfo, llWarn, llError, llFatal, llOff);

  LogMaxFields = 8;

  { POD. Both slices and the message slice point at storage owned by the CALLER
    and are valid ONLY for the duration of the sink call - the same contract
    TSerializable has, and for the same reason: no allocation on the log path. A sink
    that retains a record (TCaptureLogSink) must copy it into its own storage. }
  TLogField = record
    Key: TSlice;
    Value: TSlice;
  end;

  TLogRecord = record
    Level: TLogLevel;
    { UTC, milliseconds since the Unix epoch. Not TDateTime: no floating point
      and no locale in a record that may cross a thread. }
    TimeUnixMs: Int64;
    Message: TSlice;
    FieldCount: Integer;
    Fields: array[0..LogMaxFields - 1] of TLogField;
  end;

  { OPEN SEAM. Implementing this is the whole extension mechanism; there is
    nothing to register and no enum to extend. }
  ILogSink = interface
    ['{8C2A5E14-7D3B-4F90-B6A1-5E0C9D4B71F2}']
    { Records below this are never handed to Write. The dispatcher filters, so
      this is a second gate, not the primary one. }
    function MinLevel: TLogLevel;
    { MUST NOT block for an unbounded time, and MUST NOT raise. A raise is
      caught and counted, not propagated. Called only when the level admits. }
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
  end;

  TLogStats = record
    Emitted: Int64;      { records that reached at least one sink }
    Filtered: Int64;     { records dropped by level }
    SinkFailures: Int64; { a sink raised or refused }
    { Records lost to the bound. Non-zero means the sinks could not keep up and
      an operator is missing exactly this many lines - the only way "silent loss"
      stops being silent. }
    Dropped: Int64;
    { Records still waiting at the moment Stats was taken. }
    Pending: Integer;
  end;

  { HOW a record reaches a sink.

    lmSync delivers on the caller's stack. Correct for a tool, and WRONG on a
    reactor: a sink that blocks there stalls every connection, which
    docs/research/blocking-io.md measured.
    lmAsync enqueues and returns. This is the reactor's mode, and the default. }
  TLogMode = (lmAsync, lmSync);

  TLogDispatcher = class
  public
    { ACapacity is the queue bound in RECORDS, not bytes. 4096 is ~1 MB at the
      maximum record size, which is the memory this is willing to hold. }
    constructor Create(AMode: TLogMode = lmAsync; ACapacity: Integer = 4096);
    destructor Destroy; override;
    { Raises ELogSealed once sealed. }
    procedure Add(const ASink: ILogSink);
    { Freeze the sink array. Idempotent. After this Emit may be called from any
      thread, provided each sink is itself thread-safe. }
    procedure Seal;
    function Sealed: Boolean;
    { THE FAST PATH. False means the caller must not build a message or fields.
      Allocation-free. }
    function Enabled(ALevel: TLogLevel): Boolean;
    { Filter once, then deliver (lmSync) or enqueue (lmAsync). Never raises.

      In lmAsync this COPIES the record's text into the queue, so the caller's
      slices need only outlive the call. The copy is the price of
      fire-and-forget, and it is why the message overloads take strings. }
    procedure Emit(const ARecord: TLogRecord);
    { Move up to AMax records from the queue to the sinks. Returns how many were
      delivered. No-op in lmSync.

      Called once per reactor turn. BOUNDED so a flood cannot turn logging into
      a loop stall: whatever is left is delivered next turn. }
    function Drain(AMax: Integer = DefaultMaxPerDrain): Integer;
    { Start a dedicated drain thread, for a context with no reactor (tests, the
      CLI, any non-reactor app).

      MUST be called AFTER fork, never before: ServerCluster's header records
      that the reactor spawns no threads, and a thread existing at fork time is
      inherited in an undefined state. Idempotent; stopped by Flush. }
    procedure StartDrainThread(AIntervalMs: Integer = 20);
    { Drain what remains, bounded, then flush the sinks. Safe to call at most
      once and only after the reactor has stopped: a sink flush on a live loop
      is exactly the blocking call this design removes. }
    procedure Flush;
    function Stats: TLogStats;
    property Level: TLogLevel read FLevel write FLevel;
    property Mode: TLogMode read FMode;
  end;

  { Sinks. Each takes what it needs at construction and owns nothing else. }
  TNullLogSink = class(TInterfacedObject, ILogSink) ... end;
  TConsoleLogSink = class(TInterfacedObject, ILogSink) ... end;  { stderr }
  TFileLogSink = class(TInterfacedObject, ILogSink) ... end;     { path, append }
  TCaptureLogSink = class(TInterfacedObject, ILogSink) ... end;  { tests }

  { A text field, for the facade's field-bearing overloads. The caller's strings
    must outlive the call; they do, because they are arguments. }
  function LogField(const AKey, AValue: string): TLogField;
  function LogLevelName(ALevel: TLogLevel): string;
  function ParseLogLevel(const AText: string; out ALevel: TLogLevel): Boolean;
```

### The service and the facade

```pascal
unit LogFacade;

const
  { The container id. A constant, because a string literal repeated at three
    call sites is a typo waiting to happen. }
  LogServiceId = 'log';

type
  { What the app chooses at boot. A RECORD, so it crosses a closure and has no
    lifetime of its own. }
  TLogConfig = record
    Level: TLogLevel;
    Sinks: TLogSinks;   { a set: lsConsole, lsFile, lsNull }
    FilePath: string;
  end;

  TLogService = class(TService)
  public
    constructor Create(const AConfig: TLogConfig);
    property Dispatcher: TLogDispatcher read FDispatcher;
    { The facade's cache target. Set in Boot, cleared in Shutdown. }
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

### The container change

```pascal
type
  TServiceContainer = class
  public
    { The process-wide container, or nil when none is booted.

      Set at Boot, cleared at Shutdown ONLY if it is still this container, so a
      later Boot is not undone by an earlier Shutdown. Returned as nil rather
      than raising, because a facade must be usable in a finalization block. }
    class function Current: TServiceContainer;
  end;
```

## Architecture

### Prior Art & Reuse

Climbed before designing:

| Rung | Answer |
| --- | --- |
| Need it at all? | Yes — 13 unconditional `WriteLn(StdErr, ...)` sites with no level, no fields, no timestamp, and no `--log-level`. `fpc-gotchas.md` records SIGPIPE killing the server where "the empty log was the tell". |
| Already in the codebase? | `TSlice` for all text (no copies). The **seal** pattern from `TServiceContainer.Boot`: an immutable table read lock-free after boot. `TService` for the built-once lifecycle. `TConfigStore` for level and paths. Reused rather than reinvented. |
| Standard library? | `SysUtils.FormatDateTime`, `WriteLn(StdErr, ...)`, `TFileStream`. No new dependency. |
| Platform? | None needed. A `signalfd`-style shortcut was not considered; logging is not signal-driven. |
| One line? | No. |

**Changed from the FEATURE, deliberately.** The FEATURE said structured fields
are carried as `TSerializable`. They are **slices**, not `TSerializable`. Reasons, in order:

1. `TSerializable` is **arena-owned**, so every structured log call would need a caller
   arena and an allocation per field. `TLog.Info('x', ['id', 42])` would become
   plumbing instead of a line of code, which is how loggers stop being used.
2. A POD key/value slice pair is allocation-free, and needs no arena to be
   valid for the sink call.
3. The value it was supposed to buy — no parsing in a JSON sink — is not real,
   because the values are text either way.

The ceiling is stated: no nested structures in a field. `ponytail:` in the code
should name it, with "a `TSerializable` overload once a caller needs depth" as the
upgrade path. The FEATURE's bullet is corrected to match.

### Component Boundaries

- **`LogCore` owns:** the record, the level, the dispatcher, the sinks. Uses
  `support` (`TSlice`), `async` (`TBoundedQueue` for `lmAsync`), and the RTL.
  That `async` edge is legal — `async` is index 0 and `log` is index 5 — and it is
  why the bounded queue is **reused rather than written**: the Async Core already
  has a thread-safe, bounded, drop-oldest queue with a drop counter, and a second
  one would be a second set of bugs.
  **It must never** `uses ContainerRegistry`, `ConfigStore` or anything in
  `src/server`. That `uses` is the detectable violation of the split.
- **`LogFacade` owns:** the service, the facade, config translation. It is the
  only unit that may touch the container.
- **`ContainerRegistry` gains:** `Current`. Nothing else changes.

Both units are in `src/log`, index 5, which may use `container` (3) and `config`
(4) — **already true; no reordering is needed**, and `TestArchitecture`'s table
stays as it is.

### Data Flow

1. A caller invokes `TLog.Info('order created')`.
2. The facade checks its cached dispatcher pointer. Nil (before boot, after
   shutdown) means return immediately — the pre-boot path is one comparison.
3. `Dispatcher.Enabled(llInfo)` compares against the current level. False means
   the caller's message is never built and no record is made.
4. The facade fills a stack `TLogRecord`: level, `NowUnixMs`, the message slice,
   the fields as-is. No heap.
5. `Dispatcher.Emit` filters once, then calls `Write` on each admitting sink
   inside a `try/except`. A raise increments `SinkFailures` and continues.
6. A sink formats and writes. `TConsoleLogSink` writes one line to stderr and
   flushes, because a buffered log that vanishes on a crash is not a log.

### Integration Patterns

- **Threading and the blocking rule.** This is the constraint the design is
  organised around. `docs/research/blocking-io.md` measured that one blocking
  call on the reactor thread stalls *unrelated* requests, because there is one
  thread and `write(2)` does not yield it. So:

  | Mode | `Emit` does | Used by |
  | --- | --- | --- |
  | `lmAsync` (default) | copies into a bounded queue, returns | the reactor, every worker |
  | `lmSync` | delivers on the caller's stack | tests, single-shot tools |

  In `lmAsync` the only work on the reactor thread is a level compare, a bounded
  copy, and a lock-held `Push` that never blocks. Delivery is `Drain`, called
  from the reactor's `OnTurn` once per turn, bounded by `MaxPerDrain`. Nothing a
  sink does can reach the reactor's stack.

- **Why not a dedicated thread on the reactor.** Because `ServerCluster.pas`
  states the reactor "is single-threaded and spawns none… if a worker ever starts
  a thread, it must do so AFTER the fork". Draining per-turn on the existing loop
  honours that rule and costs no thread. The dedicated thread exists for contexts
  that have no reactor — it is not used by the reactor path.

- **Lifetime.** Sinks are refcounted interfaces held by the dispatcher; the
  dispatcher is owned by `TLogService`, which the container owns. The queue owns
  copies of the records it holds and frees them on `Clear`, so an abandoned queue
  does not leak text.

- **Threading.** `Emit` is single-threaded by default and becomes multi-thread
  safe once `Seal` has run, because the sink array is then immutable. The
  shipped console and file sinks take an internal critical section, so they are
  safe under concurrent `Write`; `TCaptureLogSink` is documented single-threaded.
  The dispatcher does **not** lock.
- **Lifetime.** Sinks are refcounted interfaces held by the dispatcher; the
  dispatcher is owned by `TLogService`, which the container owns. Nothing is
  freed by the facade.
- **Fork.** `TDemoApp.Create` calls `Boot`, and `TCluster` forks afterwards, so
  the singleton — and `Current` — are built **once in the parent and inherited**.
  A file sink therefore holds an fd every worker shares. Interleaved writes to
  one file are the operator's configuration choice and are documented rather
  than hidden.

## Validation Rules

### Input

- `TLogLevel` from config is parsed by `ParseLogLevel`; an unknown token is an
  **error at boot**, not a silently defaulted level. A logger that quietly
  ignores `--log-level wran` (a typo) is worse than one that refuses.
- `LogMaxFields` is enforced by the facade: fields past the eighth are dropped
  and counted, never written past the array.
- `TFileLogSink.Create` with an empty path raises; a path that cannot be opened
  raises at construction, so a bad `--log-file` fails the boot rather than the
  first log line.
- A record whose level is `llOff` is dropped by the dispatcher.

### Output Guarantees

- **Log injection is prevented.** A message or field value containing CR or LF
  must not be able to forge a second line. Sinks escape CR, LF and TAB in the
  message and in every field value before writing. There is already precedent in
  this codebase: `TResponse`'s guards raise on CR/LF in a name or value, and the
  same reasoning applies to a log line that an operator will grep.
- Timestamps are UTC and fixed-width, so lines sort lexicographically.
- Level names are fixed-width, so the message column does not shift.

## Error Handling

```pascal
type
  ELogError = class(Exception);
  ELogSealed = class(ELogError);        { Add after Seal }
  ELogSinkFailed = class(ELogError);    { a sink raised during Flush }
```

- **A sink raising during `Write`** is caught, counted in `SinkFailures`, and
  does not stop the remaining sinks. It never reaches the reactor.
- **A sink raising during `Flush`** is counted, and `Flush` on shutdown
  aggregates the failures without masking the first.
- **A disabled log call** cannot fail; it is a comparison.
- **No facade call raises**, including before boot and after shutdown. That is
  an acceptance criterion, not a nicety: a log line in a `finalization` block
  that faults would turn a clean exit into a crash.

## Testing Requirements

### Unit tests — `tests/TestLogCore.pas`

- [ ] Every level filters correctly, boundaries included (`llOff` admits nothing).
- [ ] A rejected record calls **no** sink. Proven with a spy sink that counts
      `Write` calls, so a regression to "filter in the sink" fails.
- [ ] A rejected `Enabled` call allocates nothing (instrumented allocator or a
      count of formatting calls).
- [ ] Multiple sinks receive in registration order.
- [ ] A sink whose `MinLevel` is higher than the dispatcher's still filters.
- [ ] A raising sink does not propagate and increments `SinkFailures`; the next
      sink still receives.
- [ ] A user-written `ILogSink` in the test receives records with no change to
      `LogCore` — this is the extensibility criterion, as a test.
- [ ] `Seal` makes `Add` raise, and is idempotent.
- [ ] CR/LF in a message or a field value cannot produce a second output line.
- [ ] `ParseLogLevel` round-trips every level and rejects an unknown token.
- [ ] More than `LogMaxFields` fields are dropped and counted, not written out of
      bounds.
- [ ] `TFileLogSink` appends, and reopening a path keeps prior content.

#### The fire-and-forget contract — `lmAsync`

These are the tests that protect the reactor, so they assert *absence* of work
rather than its result.

- [ ] **`Emit` in `lmAsync` invokes NO sink.** A spy sink counting `Write` calls
      asserts 0 after `Emit`, and only becomes non-zero after `Drain`. This is
      the single most important test in the suite: it is what fails if the
      dispatcher is ever "simplified" back to delivering inline.
- [ ] **`Emit` in `lmAsync` performs no I/O.** A file sink pointed at a path is
      constructed, `Emit` is called, and the file is still empty until `Drain`.
- [ ] `Drain` delivers records in publication order.
- [ ] `Drain` respects `MaxPerDrain`: publish 100 with a cap of 10, assert 10
      delivered and 90 still `Pending`, then that successive drains catch up.
- [ ] `Drain` on an empty queue returns 0 and calls no sink.
- [ ] **Overflow drops the OLDEST and counts it**: capacity 4, publish 10, drain,
      assert the four most recent arrive and `Stats.Dropped` is 6.
- [ ] A record's text survives enqueue: the caller's buffer is overwritten after
      `Emit` and the drained record still has the original text (proves the copy).
- [ ] `Flush` drains what remains before flushing sinks, so no accepted record is
      lost at shutdown.
- [ ] `lmSync` delivers inline, so the sync path has its own coverage rather than
      being untested by default.
- [ ] The drain thread (where used) is safe to start twice and stops on `Flush`
      without leaking — under `make test-leak`.

### Unit tests — `tests/TestLogFacade.pas`

- [ ] The facade does nothing and does not fault when no container is booted.
- [ ] The facade does nothing after `Shutdown`.
- [ ] Once booted, `TLog.Info` reaches the sinks the service was built with.
- [ ] The service is a **singleton**: two resolves return the same instance.
- [ ] The facade's cache is the service's dispatcher (not a second one).
- [ ] `LogConfigFromStore` reads level and sinks, and defaults to `llWarn` when
      absent.
- [ ] A bad level in the store raises at boot.

### Unit tests — `tests/TestContainerRegistry.pas` (extended)

- [ ] `Current` is nil before `Boot`.
- [ ] `Boot` sets `Current` to itself; `Shutdown` clears it.
- [ ] Shutting down a **different** container does not clear the current one
      (the "only if it is still this container" rule).

### Integration

- [ ] A socket request that logs produces exactly one line per emitted record on
      stderr, with level and timestamp.
- [ ] The reactor's bind failure and the cluster's fork failure now arrive with a
      level, through the seam, not as a bare `WriteLn`.

### Leak

- [ ] `make test-leak` exit 0: no dispatcher, sink, service or `Current` cycle
      survives shutdown.

## Performance Targets

| Case | Target |
| --- | --- |
| Rejected-level call, no message built | ≤ 5 ns, zero allocations (measured) |
| **`Emit` in `lmAsync`, accepted** | bounded copy + `Push`; **no I/O, no sink call, must not block**. Measured and recorded. |
| `Drain` per turn | bounded by `MaxPerDrain`; record the cost so a flood cannot cost an unbounded turn |
| Per-request cost when a request does not log | zero allocations |
| Sink cost | **off the reactor's stack entirely** in `lmAsync`, which is the point: a slow disk changes drain latency, not request latency |

The load-bearing assertion is not a nanosecond figure but an **allocation and
call-graph** one: in `lmAsync`, a test asserts that `Emit` invokes **no sink**
and opens **no file**. A future refactor that "simplifies" the dispatcher back to
delivering inline then fails a test rather than a production incident.

Measurement note: `GetTickCount64` is millisecond resolution, so the rejected
path must be amortised over millions of calls or it measures zero.

## Security Considerations

- **Log injection:** escaped, per the validation rules above.
- **Secrets:** a config value is never echoed by `TConfigStore` because it may be
  a secret. The logger must not undo that: `LogConfigFromStore` does not log the
  store's contents, and the file sink does not print an absolute path it was not
  asked to print beyond the one boot line.
- **Denial of service:** field count is bounded, and the file sink never buffers
  without limit.
- **A log record is attacker-influenced data** whenever a message interpolates a
  header or a URL. That is exactly why escaping is mandatory rather than
  stylistic.

## Success Criteria

### Functional

- [ ] All contracts implemented; all validation rules enforced.
- [ ] Every acceptance criterion from `FEATURE.md` met or explicitly renegotiated.
- [ ] `make check` green, leak gate included.

### Quality

- [ ] `LogCore` contains no `uses` of `container`, `config`, or `server`.
- [ ] A new sink needs no change to this feature — demonstrated by test.
- [ ] Performance targets met and measured, not asserted.

## Future Considerations

- A bounded ring-buffer sink with off-loop draining, once a blocking console sink
  is measured to matter. That is the stated ceiling of the synchronous sink.
- An event-bus sink, once `Events` lands: a record is a natural event.
- A `TSerializable` field overload, once a caller needs a nested structure.
- Request-scoped correlation, once `TLifecycle` supplies a request id: a field on
  the record, never an ambient global.
