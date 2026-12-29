# Feature: Process (running a host process)

**Status:** specced — no code. **See:** [Process_v1.SPEC.md](Process_v1.SPEC.md) — the design.

## What exists in the tree today

**No general capability.** Two places reach for a process, and neither is one:

| site | what it does | is it "launch a host app"? |
| --- | --- | --- |
| `src/cluster/Wirthy.ClusterSupervisor.pas:532` | `fpFork` — the child re-enters `RunWorker` in the same binary | **no** — fork without exec; a worker is the same program |
| `src/net/Wirthy.NetTls.Test.pas:137` | libc `system()` via `ctypes`, for `openssl` | **no** — test-time only, and it says so: "FPC exposes no fpSystem" |

## What FPC gives us (verified on this machine)

| facility | what it offers | verdict |
| --- | --- | --- |
| `BaseUnix` | `fpFork`, `fpExecv`, `fpExecve`, `fpWaitPid`, `fpKill`, `fpPipe`, `fpDup` | the raw POSIX primitives — enough, but you would rebuild `TProcess` |
| **`fcl-process`** — `TProcess` | `Executable`, `Parameters`, `Options` (`poWaitOnExit`, `poUsePipes`, `poDetached`, `poNewProcessGroup`, `poNoConsole`, `poRunSuspended`, …), `Output`/`Stderr`/`Input`, `ExitStatus`, `Running`, `CurrentDirectory`, `Environment`, `CommandLine` | **the fit** — compiled and ran `/bin/echo hello` → exit 0, captured the output |
| `posix_spawn` | — | **not bound** by FPC's RTL (checked the unit tree) |
| `fpSystem` | — | **does not exist** — hence the test's `ctypes` workaround |

## Problem Statement

An application needs to run an external program — a CLI, an importer, a migration
tool, a formatter, `git`, anything not in the binary. Today it either writes raw
`fpFork`/`fpExecv` (and gets `waitpid` wrong) or reaches into libc through
`ctypes` for `system()`, which is a **shell** — with the injection surface that
implies — and blocks the calling thread with no bound on the output.

## Goals

- One contract: **run a program, get its exit code, its stdout and its stderr** —
  without a shell unless one is asked for.
- **Bounded output.** A child that writes forever must not grow the parent's
  memory; capture is capped and exceeding it names the limit.
- **Streamable stdout** — a `TBlob`-shaped pull, so a child's output can go
  straight to an HTTP body without being held.
- **A timeout**, and a kill that actually kills the process (the process group).
- **Offloadable by construction**: a process is blocking, so the caller on a
  reactor runs it on `src/work` — the same rule as `DeriveFromFile`.
- **No shell by default** — `Executable` + argv, so a caller's data can never
  become shell syntax.

## Non-Goals

- A job queue — that is `src/queue`; this runs a process now, on a worker.
- A PTY / terminal emulator.
- Supervision of long-lived daemons — `src/cluster` supervises *its own* workers;
  this is a child you launched.
- Sandboxing / containers / privilege dropping.

## Scope

- `src/process/Wirthy.Process.pas` — the unit (proposed; the ladder slot is
  decision 1 in the SPEC).
- `docs/features/Process/Process_v1.SPEC.md` — the design.

## User stories

- As an application author, I want to run `ffmpeg`/`git`/an importer and capture
  its exit code and output, so that I do not hand-roll `fpFork`.
- As a handler author, I want to stream a child's stdout to an HTTP response, so
  that a large output is not buffered whole.
- As an operator, I want a child that hangs to be killed after a timeout rather
  than leaking a process.

## Acceptance Criteria

### Functional

- [ ] `Run(exe, args, opts)` returns `(exit code, stdout, stderr)`; a non-zero
      exit is a value, not an exception.
- [ ] Output capture is **bounded** (`MaxCaptureBytes`), refused past the ceiling
      with a reason that names the limit.
- [ ] A streaming pull of stdout exists for a child whose output is large.
- [ ] A timeout: on expiry the child is killed (the process group, so a shell's
      children die too) and the result says so.
- [ ] **No shell** unless requested — arguments are argv, never interpolated.
- [ ] `CurrentDirectory` and `Environment` can be set per run.
- [ ] A missing executable is a value (`False` + a reason), the errno named.

### Non-functional

- [ ] Offload-only: the unit never touches a reactor, and no blocking call on the
      reactor path is required by the contract.
- [ ] No child or descriptor leaks: a run that times out, or is cancelled, leaves
      nothing behind (`make test-leak`).
- [ ] Linux and macOS.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- **The fork rule** (`src/cluster/Wirthy.ClusterSupervisor.pas:52-53`): "a worker
  spawns no threads; if it ever starts one it must do so AFTER the fork". A
  process launch in a cluster worker follows the same rule — and a launch on the
  reactor thread is forbidden regardless (it blocks).
- `cthreads` stays first in any program that uses the runtime (the FPC gotcha).

## Dependencies

### Internal

- `src/work` — where the blocking call is offloaded from a reactor.
- `src/support` — slices, for the streamed pull.

### External

- FPC's bundled **`fcl-process`** (`TProcess`), or `BaseUnix` if the contract
  needs something `TProcess` cannot do.
- **No vendored dependency.**
