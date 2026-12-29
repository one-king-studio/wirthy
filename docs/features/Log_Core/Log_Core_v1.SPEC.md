# Component Specification: Log_Core v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** done — implemented in `src/log/Wirthy.LogCore.pas`.
**Unit:** `src/log/Wirthy.LogCore.pas` (index 6).

## Purpose

The logging **library**, and nothing else: the level enum, the record, the open
sink seam, the dispatcher, and four sinks. No container, no global, no reactor,
no configuration. Given a record it delivers it; given no sinks it does nothing.

The application half — `TLogService`, the `TLog` facade and the container's
`Current` accessor — is `docs/features/Logging/`. The split is the design: this
library is *mechanism* and is exercised by a unit test with no app; the service
is *policy* and is wired once at boot.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **Fire-and-forget is the reactor's mode** (`lmAsync`, the default) | One blocking call on the reactor thread stalls every connection — `docs/research/blocking-io.md`. `Emit` copies into a bounded queue and returns; sinks run only from `Drain` on a later turn |
| 2 | **The queue is reused, not built** | `TBoundedQueue<TLogRecord>` from `src/async` is already thread-safe, bounded, drop-oldest and counted. A second one would be a second set of bugs |
| 3 | **A rejected record allocates nothing** | `Enabled` is a comparison. The common case on an idle-level server must cost ~nothing |
| 4 | **Draining is bounded per pass** (`MaxPerDrain`) | A flood must not turn logging into a loop stall. What is left waits for the next turn |
| 5 | **Overflow drops the OLDEST and counts it** | Losing 4,182 lines loudly beats an unbounded heap silently. `Stats.Dropped` is the only thing that makes silent loss visible |
| 6 | **One filter, in the dispatcher** | `MinLevel` on a sink is a second gate, never the primary one. A spy-sink test proves it |
| 7 | **The sink seam is open** | Implementing `ILogSink` is the whole extension mechanism — no registry, no enum to extend |
| 8 | **`Seal` freezes the sink array** | Same pattern as `TServiceContainer.Boot`; after it, `Emit` is safe from any thread (given thread-safe sinks) |
| 9 | **A raising sink does not propagate** | Counted in `SinkFailures`, the next sink still receives. A log failure never takes down the server |
| 10 | **The queue owns its text** (a `string` record, not slices) | A queued slice would dangle the moment `Emit` returns. One small allocation per ACCEPTED record; zero for a rejected call |
| 11 | **CR/LF/TAB are escaped, not dropped** | A message or field must not forge a second line, and must not lose the content an operator needs |
| 12 | **`src/log` uses only `async`, `support` and the RTL** | The one-way rule. A `uses ContainerRegistry` in this unit is the detectable violation of the split |

## Requirements

### Functional

- [ ] `TLogLevel` with `llTrace .. llFatal` plus `llOff` as a configuration
      sentinel.
- [ ] A `TLogRecord` carrying level, timestamp, message and up to
      `LogMaxFields` key/value fields. POD.
- [ ] An open `ILogSink`: `MinLevel`, `Write`, `Flush`.
- [ ] A `TLogDispatcher` that filters once, then delivers inline (`lmSync`) or
      enqueues (`lmAsync`).
- [ ] `lmAsync`: `Emit` copies the record into a `TBoundedQueue<TLogRecord>` and
      returns. It performs no I/O and never blocks.
- [ ] `Drain` moves queued records to the sinks, called once per loop turn from
      the reactor's `OnTurn`.
- [ ] Draining is bounded per pass (`MaxPerDrain`).
- [ ] A dedicated drain thread is available for contexts with no reactor, and is
      started **after fork** only.
- [ ] Queue overflow drops the oldest and is counted.
- [ ] Sinks shipped: `TNullLogSink`, `TConsoleLogSink` (stderr), `TFileLogSink`
      (path, append), `TCaptureLogSink` (tests).
- [ ] The dispatcher seals after boot: `Add` raises once sealed.
- [ ] A sink that raises does not propagate.

### Non-Functional

- **Performance:** a call at a level the dispatcher rejects costs no allocation
  and no formatting; target ≤ 5 ns.
- **Reliability:** no sink, dispatcher or queue may leak under `make test-leak`.
- **Portability:** Linux and macOS. stderr and file I/O are RTL facilities only.

## Contracts & Interfaces

```pascal
unit Wirthy.LogCore;

type
  { Ordered, so filtering is a comparison. llOff is the GREATEST value: it is a
    configuration sentinel meaning "emit nothing", never a level a record may
    carry. }
  TLogLevel = (llTrace, llDebug, llInfo, llWarn, llError, llFatal, llOff);

  LogMaxFields = 8;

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

  { OPEN SEAM. Implementing this is the whole extension mechanism. }
  ILogSink = interface
    ['{8C2A5E14-7D3B-4F90-B6A1-5E0C9D4B71F2}']
    function MinLevel: TLogLevel;
    { MUST NOT block for an unbounded time, and MUST NOT raise. }
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
  end;

  TLogStats = record
    Emitted: Int64;
    Filtered: Int64;
    SinkFailures: Int64;
    Dropped: Int64;
    Pending: Integer;
  end;

  TLogMode = (lmAsync, lmSync);

  TLogDispatcher = class
  public
    constructor Create(AMode: TLogMode = lmAsync; ACapacity: Integer = 4096);
    destructor Destroy; override;
    procedure Add(const ASink: ILogSink);
    procedure Seal;
    function Sealed: Boolean;
    function Enabled(ALevel: TLogLevel): Boolean;
    procedure Emit(const ARecord: TLogRecord);
    function Drain(AMax: Integer = DefaultMaxPerDrain): Integer;
    procedure StartDrainThread(AIntervalMs: Integer = 20);
    procedure Flush;
    function Stats: TLogStats;
    property Level: TLogLevel read FLevel write FLevel;
    property Mode: TLogMode read FMode;
  end;

  TNullLogSink = class(TInterfacedObject, ILogSink) ... end;
  TConsoleLogSink = class(TInterfacedObject, ILogSink) ... end;  { stderr }
  TFileLogSink = class(TInterfacedObject, ILogSink) ... end;     { path, append }
  TCaptureLogSink = class(TInterfacedObject, ILogSink) ... end;  { tests }

  function LogField(const AKey, AValue: string): TLogField;
  function LogLevelName(ALevel: TLogLevel): string;
  function ParseLogLevel(const AText: string; out ALevel: TLogLevel): Boolean;
```

> **A change forced during implementation.** The FEATURE first said fields are
> `TSlice`. A slice points at the caller's stack, so a *queued* slice dangles
> the moment `Emit` returns. `TLogRecord` therefore holds strings — the queue
> owns its text. One small allocation per accepted record; a rejected call still
> allocates nothing.

## Architecture

- **Owns:** the record, the level, the dispatcher, the sinks, the formatter.
- **Needs:** `support` (`TSlice`), `async` (`TBoundedQueue` for `lmAsync`), the
  RTL. **Never** `container`, `config` or `server` — that `uses` is the
  detectable violation of the split.
- **Side effects:** none beyond what a sink does. No global state, no thread
  except the optional drain thread.
- **Data flow:** `Enabled` (a comparison) → `Emit` (filter once, enqueue or
  deliver) → `Drain` per turn → sink `Write` inside a `try/except`.

## Validation Rules

- An unknown level token is a **failure** of `ParseLogLevel`, never a silently
  defaulted level.
- `LogMaxFields` is enforced: fields past the eighth are dropped and counted,
  never written past the array.
- A record whose level is `llOff` is dropped.
- `TFileLogSink.Create` with an empty path raises; a path that cannot be opened
  raises at construction, so a bad `--log-file` fails boot rather than the first
  line.
- Timestamps are UTC and fixed-width; level names are fixed-width, so the
  message column never shifts.

## Error Handling

```pascal
type
  ELogError = class(Exception);
  ELogSealed = class(ELogError);      { Add after Seal }
  ELogSinkFailed = class(ELogError);  { a sink raised during Flush }
```

- A sink raising during `Write` is caught, counted, and does not stop the
  remaining sinks.
- A disabled call cannot fail; it is a comparison.

## Testing Requirements

### Unit tests — `Wirthy.LogCore.Test.pas`

- [ ] Every level filters correctly, boundaries included (`llOff` admits
      nothing).
- [ ] A rejected record calls **no** sink (spy sink asserting `Write` count 0).
- [ ] A rejected `Enabled` call allocates nothing (measured, not asserted).
- [ ] Multiple sinks receive in registration order; a sink's own `MinLevel`
      still filters.
- [ ] A raising sink does not propagate and increments `SinkFailures`.
- [ ] A sink defined in the test unit receives records with no change to
      `LogCore` — the extensibility criterion, as a test.
- [ ] `Seal` makes `Add` raise, and is idempotent.
- [ ] CR/LF in a message or a field value cannot produce a second line.
- [ ] `ParseLogLevel` round-trips every level and rejects an unknown token.
- [ ] More than `LogMaxFields` fields are dropped and counted.
- [ ] `TFileLogSink` appends, and reopening a path keeps prior content.

#### The fire-and-forget contract — `lmAsync`

- [ ] **`Emit` in `lmAsync` invokes NO sink.** The single most important test:
      it fails if the dispatcher is ever "simplified" back to delivering inline.
- [ ] **`Emit` in `lmAsync` opens no file** — the same property at the
      filesystem.
- [ ] `Drain` delivers in publication order and respects `MaxPerDrain`.
- [ ] Overflow drops the oldest and counts it.
- [ ] A record's text survives enqueue (the caller's buffer is overwritten after
      `Emit`).
- [ ] `Flush` drains what remains before flushing sinks.
- [ ] `lmSync` delivers inline and the two modes agree on WHAT is delivered.

### Leak

- [ ] `make test-leak` exit 0: no dispatcher, sink or queue survives.

## Performance Targets

| Case | Target | Measured |
| --- | --- | --- |
| Rejected-level call, no message built | ≤ 5 ns, zero allocations | **1.5 ns/op**, 0 allocations |
| `Emit` in `lmAsync`, accepted | bounded copy + `Push`; no I/O, no sink call | **~237 ns/op** |
| `Drain`, per record | bounded by `MaxPerDrain` | **~2.5 µs** |
| Sink incl. formatting (`lmSync`) | contrast only | **~1.7 µs** |

The load-bearing assertion is not a nanosecond figure but an **allocation and
call-graph** one: in `lmAsync`, `Emit` invokes no sink and opens no file.

## Security Considerations

- **Log injection:** CR, LF and TAB are escaped in the message and in every
  field value. A record is attacker-influenced data whenever a message
  interpolates a header or a URL.
- **Denial of service:** field count is bounded; the queue is bounded; the file
  sink never buffers without limit.
- A record is never a place to put a secret the config store refused to echo.

## Success Criteria

- [ ] Every contract above is implemented.
- [ ] Every named test above exists and passes.
- [ ] `make check` green.
- [ ] `Wirthy.LogCore` contains no `uses` of `container`, `config` or `server`.
- [ ] A new sink needs no change to this library.

## Future Considerations

- A bounded ring-buffer sink with off-loop draining, once a blocking console
  sink is measured to matter.
- An event-bus sink — a record is a natural event.
- A `TSerializable` field overload, once a caller needs a nested structure.
- Request-scoped correlation, once a lifecycle supplies a request id: a *field*
  on the record, never an ambient global.
