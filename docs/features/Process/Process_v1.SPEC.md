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
| 10 | **No sandbox, no supervision** | Containers and privilege dropping are different features; `src/cluster` supervises its own workers, not your child |
| 11 | **A PTY IS in v1 scope** — for a child that insists on a terminal | An `isatty` check, a prompt, a progress bar, a pager: a pipe alone cannot drive it. **A PTY is not a terminal emulator** — no escape sequences are interpreted, the bytes pass through. FPC binds `unix98pty`'s `fpposix_openpt`/`fpgrantpt`/`fpptsname`/`fpunlockpt`, `BaseUnix`'s `fpFork`/`fpSetsid`/`fpDup2`/`fpExecv`, and `termio`'s `TIOCSCTTY`/`TIOCGWINSZ`/`TCSETATTR` — enough to do the classic dance. `TProcess` has no pty option and `openpty`/`forkpty` are not bound, so this is a **separate launch path** from the `TProcess` path |
| 12 | **Stdin is in v1** | A pipe-driven child (`TProcess.Input`, `poPassInput`) and a PTY-driven one both need an answer to "it asked me something". A process you cannot write to is not driven, it is merely run |
| 13 | **A terminal emulator is out of scope** | VT parsing, a screen model, Unicode width, sixel/kitty graphics — a library the size of libvterm, and only a full-screen TUI needs it. The PTY row (11) is the whole of "drive a CLI" |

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
    { A PTY FOR THE CHILD (decision 11). False = pipes. True = the child gets a
      real terminal: stdin/stdout/stderr on the slave, a controlling tty, a
      window size. NOT an emulator - the bytes are passed through untouched. }
    UsePty: Boolean;
    PtyCols: Integer;               { 0 = 80 }
    PtyRows: Integer;               { 0 = 24 }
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
    { WRITE TO THE CHILD'S STDIN (decision 12): a pipe, or the pty master when
      UsePty is set. Bounded by the caller's chunk - it does not buffer. }
    function Write(const ABuf: PByte; ALen: Integer;
      out AError: string): Boolean;
    { Close the child's stdin WITHOUT killing it: a CLI that reads to EOF and
      then works (cat, sort, an importer) is driven this way. }
    procedure CloseStdin;
    function Wait(out AExitCode: Integer; out AError: string): Boolean;
    procedure Terminate;    { the group; idempotent }
    procedure Close;        { idempotent - the pipes/pty and the process }
  end;

  TProcessState = (psMore, psDone, psError);

const
  ProcessMaxCaptureBytes = 8 * 1024 * 1024;
```

**The PTY launch is a separate path, not a `TProcess` option** (decision 11).
`TProcess` has no pty support and FPC does not bind `openpty`/`forkpty`, so the
pty path is the classic dance on the primitives FPC does bind —
`fpposix_openpt → fpgrantpt → fpunlockpt → fpptsname → open the slave → fpFork →
fpSetsid → ioctl(TIOCSCTTY) → fpDup2(0/1/2) → fpExecv` — and then the master fd
is the child's stdin, stdout and stderr at once. The window size is set with
`TIOCSWINSZ` from `PtyCols`/`PtyRows`. On `Close` the child is terminated (the
group) and both pty ends are closed — a master left open on a dead child is a
descriptor leak the leak gate would catch.

**The state enum is local.** `src/process` sits just above `support`, so it may
not use `TBlobState` (`src/storage`, 12) or `TBodyState` (`src/http`, 17). A
caller adapts at its boundary — the same shape as Storage's decision 8.

## Architecture

- **Owns:** the launch — both paths (pipes via `TProcess`, and the PTY dance on
  the `BaseUnix`/`unix98pty`/`termio` primitives), the argument vector (no shell
  unless asked), the bounded capture, the timeout and the group kill, the
  reader's pipe/pty-master lifetime.
- **Needs:** `support` (`TSlice`), FPC's `fcl-process` (the pipe path) and, for
  the pty path, `BaseUnix`, `unix98pty` and `termio` (all RTL). Nothing else of
  ours.
- **Side effects:** starts a process and reads/writes its pipes or the pty
  master. No global, no thread of its own (the reader does not spawn a thread —
  it pumps when asked), no socket.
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
- `PtyCols`/`PtyRows` of 0 take the defaults (80×24); a negative value is a
  programming error.
- `Write` after `CloseStdin` is refused with a reason — it does not silently
  succeed against a closed descriptor.
- With `UsePty`, stdout and stderr are the SAME stream (the pty merges them,
  as a terminal does); `TProcessResult.StdErr` is empty and says so in the
  contract's prose rather than being fabricated.

## Error handling

| Situation | Answer |
| --- | --- |
| Executable not found | `Failed`, `Error` names the path and ENOENT |
| Not executable / permission | `Failed`, `Error` names EACCES |
| Exit code non-zero | **not** a failure — `ExitCode` is the value |
| Timeout | `TimedOut`, `ExitCode` is the kill's (SIGKILL), the group is dead |
| Capture ceiling | `Truncated`, the reason names the limit |
| `Wait` on a reader | returns the exit code; a missing one is `False` + a reason |
| PTY could not be opened | `Failed`, `Error` names the primitive that failed and the errno |
| `Write` after `CloseStdin` | refused with a reason — never a silent success |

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
- [ ] `StdinCanBeWrittenAndClosed` — a child (`cat`) echoes what was written, and
      `CloseStdin` makes it finish.
- [ ] `APtyChildSeesATerminal` — the child's `isatty` is true under `UsePty` and
      false under pipes. **The test the PTY decision exists for.**
- [ ] `ThePtyWindowSizeIsSet` — `PtyCols`/`PtyRows` reach the child
      (`TIOCGWINSZ` in it, or `tput cols`).
- [ ] `APromptIsAnsweredOverThePty` — a child that waits for input finishes
      because the caller wrote to the master.
- [ ] `APtyCloseKillsTheChild` — the group is dead, both ends closed.
- [ ] `make test-leak` clean: no child, no pipe, no pty master, no object survives.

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
- **A PTY is a terminal, not a sandbox.** The child on the slave can read and
  write its own tty; the caller on the master sees everything it prints. Bytes
  are passed through uninterpreted — this library does not filter escape
  sequences, so a caller that prints a child's output to a real terminal is
  echoing a child's control codes there (the same as running it locally).

## Success criteria

- [ ] Every contract implemented; every named test exists and passes.
- [ ] `make check` green; `src/process` uses only `support`, `fcl-process` and
      the RTL (`BaseUnix`, `unix98pty`, `termio`).
- [ ] A timeout leaves no orphaned process (`ps` shows none).
- [ ] A PTY child sees a real terminal (`isatty` true) and a pipe child does not.
- [ ] The `ctypes` `system()` workaround in `Wirthy.NetTls.Test.pas` has this
      library to move to (a follow-up, not a v1 requirement).

## Future considerations

- **Cancellation** of a running child mid-stream (today a timeout, or `Terminate`).
- **Resize a running PTY** (`TIOCSWINSZ` after the launch) — the v1 contract sets
  the size at launch only.
- **A terminal emulator** — out of scope (decision 13). A full-screen TUI would
  need one; a CLI that is *driven* does not.
- **Replacing the TLS test's `ctypes` call** with `RunProcess` — a test-only
  simplification, not part of the contract.
