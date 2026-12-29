# Component Specification: Process v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** specced — no code.
**Unit:** `src/process/Wirthy.Process.pas` (proposed ladder slot — decision 1).

## Purpose

Run a host process and get its exit code, its stdout and its stderr — bounded,
with a timeout, **without a shell** unless one is asked for. The capability the
tree does not have: the only `fpFork` is the cluster supervisor's (fork without
exec, same binary) and the only `system()` is a test's `ctypes` call to openssl.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **A new library `src/process`, just above `support`** (`uses: support`) | A process is runtime infrastructure, not an application concern — it could run in a program that never speaks HTTP (classification question 1). It needs only slices, so it sits low on the ladder. Adding the name to `WIRTHY_LIBS` is a build change, and the architecture gate (`TestArchitecture`) reads that table — it fails by design until the directory exists |
| 2 | **`TProcess` from FPC's `fcl-process`, not hand-rolled fork/exec** | Verified: `TProcess` compiles and runs `/bin/echo hello` → exit 0, output captured; it has `Executable`, `Parameters`, `Options`, `Output`/`Stderr`/`Input`, `ExitStatus`, `Running`, `CurrentDirectory`, `Environment`. `posix_spawn` is not bound by FPC and `fpSystem` does not exist, so the alternatives are raw `BaseUnix` (rebuild `TProcess`) or `ctypes` (what the TLS test does). `TProcess` is the Rung-3 answer and adds no dependency |
| 3 | **No shell by default** | `Executable` + argv, never a command string: a caller's data cannot become shell syntax. A shell is opt-in (`RunShell`), and then the caller has chosen the injection surface knowingly |
| 4 | **Bounded capture** (`MaxCaptureBytes`, 8 MiB default) | A child that writes forever must not grow the parent's memory. Past the ceiling the run is stopped and the reason names the limit — the `StorageMaxReadBytes` rule generalised |
| 5 | **A streamed pull for stdout**, not just a string | A large output (a dump, an export) is read chunk by chunk, so it can go straight to an HTTP body. The same shape as `TBlob` — a `Produce`, so the HTTP adapter is thin |
| 6 | **A timeout, and it kills the process GROUP** | A shell's children must die with it; `poNewProcessGroup` + a group kill is what makes that true. A timeout that leaves an orphan is a leak |
| 7 | **A non-zero exit is a value**, not an exception | The `TDbClient.Open(out AError)` idiom; a child failing is a normal outcome, not a programming error |
| 8 | **Blocking, and therefore offload-only** | The contract never mentions a reactor. A caller on the loop runs this on `src/work` — the same rule as `DeriveFromFile`, and the 473× blocking measurement is why |
| 9 | **It never becomes a job queue** | Run now, on a worker. Durable/retryable is `src/queue`'s job: a queue *job* that launches a process is an application of the two libraries, not a feature of this one |
| 10 | **No PTY, no sandbox, no supervision** | A terminal emulator, containers and privilege dropping are different features; `src/cluster` supervises its own workers, not your child |

## Contracts

```pascal
unit Wirthy.Process;

type
  { What a run produced. A non-zero AExitCode is a normal result, not a failure -
    AFailed is True only when the process could not be run or was stopped. }
  TProcessResult = record
    ExitCode: Integer;
    StdOut: string;
    StdErr: string;
    TimedOut: Boolean;     { the timeout killed it }
    Truncated: Boolean;    { capture hit the ceiling and was stopped }
    Failed: Boolean;       { could not start, or errored }
    Error: string;         { why, when Failed }
  end;

  TProcessOptions = record
    WorkingDir: string;             { '' = inherit }
    Environment: TStringArray;      { '' entries inherit; else KEY=VALUE }
    TimeoutMs: Integer;             { 0 = none }
    MaxCaptureBytes: Integer;       { 0 = the default (8 MiB) }
    UseShell: Boolean;              { OPT-IN; false means argv, never a string }
  end;

  { THE CORE. Ran to completion (or stopped by the timeout). }
  function RunProcess(const AExe: string; const AArgs: TStringArray;
    const AOpts: TProcessOptions; out AResult: TProcessResult): Boolean;

  { THE SHELL FORM, explicit. AArgs is joined into one command line - the caller
    has chosen to trust it. Same options, same bounded capture. }
  function RunShell(const ACommand: string; const AOpts: TProcessOptions;
    out AResult: TProcessResult): Boolean;

  { THE STREAMED PULL: start a process and read its stdout a chunk at a time. }
  TProcessReader = class
  public
    constructor Create(const AExe: string; const AArgs: TStringArray;
      const AOpts: TProcessOptions);
    destructor Destroy; override;
    function Started(out AError: string): Boolean;
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TProcessState;
    function Wait(out AExitCode: Integer; out AError: string): Boolean;
    procedure Terminate;    { the group; idempotent }
    procedure Close;        { idempotent - the pipes and the process }
  end;

  TProcessState = (psMore, psDone, psError);

const
  ProcessMaxCaptureBytes = 8 * 1024 * 1024;
```

**The state enum is local.** `src/process` sits just above `support`, so it may
not use `TBlobState` (`src/storage`, 12) or `TBodyState` (`src/http`, 17). A
caller adapts at its boundary — the same shape as Storage's decision 8.

## Architecture

- **Owns:** the launch, the argument vector (no shell unless asked), the bounded
  capture, the timeout and the group kill, the reader's pipe lifetime.
- **Needs:** `support` (`TSlice`) and FPC's `fcl-process`. Nothing else of ours.
- **Side effects:** starts a process and reads its pipes. No global, no thread of
  its own (the reader does not spawn a thread — it pumps when asked), no socket.
- **Never:** touches a reactor, or the cluster's signal handlers.

### The fork rule, stated because this library makes it easy to break

`src/cluster/Wirthy.ClusterSupervisor.pas:52-53` says a worker spawns no threads,
"if it ever starts one it must do so AFTER the fork". A process launch in a
cluster worker follows the same rule, and a launch on the reactor thread is
forbidden regardless — it blocks the loop for the child's lifetime.

## Validation rules

- The executable is a path or a name on `PATH`; a missing one is `Failed` + the
  errno named.
- `AArgs` are argv entries, passed verbatim (decision 3).
- `MaxCaptureBytes` is a ceiling: past it the run stops and `Truncated` is True.
- `TimeoutMs = 0` means no timeout; a negative value is a programming error.
- `WorkingDir` is not created for you; a missing directory is `Failed`.

## Error handling

| Situation | Answer |
| --- | --- |
| Executable not found | `Failed`, `Error` names the path and ENOENT |
| Not executable / permission | `Failed`, `Error` names EACCES |
| Exit code non-zero | **not** a failure — `ExitCode` is the value |
| Timeout | `TimedOut`, `ExitCode` is the kill's (SIGKILL), the group is dead |
| Capture ceiling | `Truncated`, the reason names the limit |
| `Wait` on a reader | returns the exit code; a missing one is `False` + a reason |

`EProcessError` is for a **programming** error only (a nil option record, use
after `Close`) — never for a child's ordinary misbehaviour.

## Testing requirements

Colocated `src/process/Wirthy.Process.Test.pas`, registered in
`tests/WirthyTests.pas`.

- [ ] `EchoRoundTrips` — `RunProcess('/bin/echo', ['hi'])` → exit 0, `hi`.
- [ ] `ANonZeroExitIsAValue` — `false` → exit 1, not an exception.
- [ ] `AMissingExecutableFailsWithAReason` — the errno named.
- [ ] `AnArgumentIsNeverShellSyntax` — an argument with `; rm -rf` reaches the
      child verbatim (no `sh -c`).
- [ ] `RunShellDoesUseAShell` — the opt-in path, the one that may interpolate.
- [ ] `CaptureIsBounded` — a child that writes more than the cap is `Truncated`
      and the limit is named.
- [ ] `ATimeoutKillsTheProcessGroup` — a child that spawns a child; both die.
- [ ] `TheReaderStreamsStdout` — a large output read in chunks matches the whole.
- [ ] `AReaderTerminateIsIdempotent`, `ACloseLeavesNoDescriptor`
- [ ] `make test-leak` clean: no child, no pipe, no object survives.

## Performance targets

- No target on the child's speed — it is another program.
- The parent's cost per chunk is one read; no allocation per `Produce` beyond
  the caller's buffer.
- The bound that matters is memory: capture is capped, so a chatty child cannot
  OOM the parent.

## Security considerations

- **No shell by default** is the whole of the injection answer (decision 3).
- An argument is passed to `execve` as an element of `argv`; it never becomes
  shell syntax unless `UseShell` is true.
- The child inherits the environment unless `Environment` is set — a caller
  about to pass a secret sets it explicitly.
- `WorkingDir` is not created and is not a sandbox: this library does not drop
  privileges or confine a child.

## Success criteria

- [ ] Every contract implemented; every named test exists and passes.
- [ ] `make check` green; `src/process` uses only `support` and `fcl-process`.
- [ ] A timeout leaves no orphaned process (`ps` shows none).
- [ ] The `ctypes` `system()` workaround in `Wirthy.NetTls.Test.pas` has this
      library to move to (a follow-up, not a v1 requirement).

## Future considerations

- **Cancellation** of a running child mid-stream (today a timeout, or `Terminate`).
- **Stdin streaming** — the contract is stdout-first; a child that wants input
  gets `Input` on the reader if a caller asks.
- **Replacing the TLS test's `ctypes` call** with `RunProcess` — a test-only
  simplification, not part of the contract.
