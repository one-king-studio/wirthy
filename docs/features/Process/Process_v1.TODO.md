# Implementation Plan: Process v1

**Related Specification:** [Process_v1.SPEC.md](Process_v1.SPEC.md)
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Two launch paths and one contract. **Phase 1–3** build the pipe path over
`TProcess` (run, bounded capture, timeout, the streamed reader, stdin);
**Phase 4** adds the PTY path on the RTL primitives, which is a separate launch
because `TProcess` has no pty option and FPC does not bind `openpty`/`forkpty`.
Each phase gates on `make check`; every task starts with a failing test.

## Implementation Tasks

### Phase 0 — the artifact chain and the ladder slot

- [x] `FEATURE.md`, `SPEC.md`, this file
- [x] Add the row to `docs/features/FEATURES.md` (Drivers) and `ROADMAP.md`
- [ ] **Add `process` to `WIRTHY_LIBS` in `wirthy.mk`** — just above `support`
      (`async support process net …`). This is a build change: `LIBDIRS` derives
      from the table (`Makefile:82`), so every `-Fu` root follows, and the
      architecture gate reads the table. `LibOrderMatchesTheDirectories` **will
      fail until `src/process/` exists** — that is the gate working, not a
      mistake
- [ ] **Create `src/process/`** so the gate passes again
- [ ] Register `Wirthy.Process.Test` in the `uses` clause of
      `tests/WirthyTests.pas` — FPC does not auto-link test units

### Phase 1 — the types and the pipe launch

- [ ] **Define** in the interface section only: `TProcessResult`,
      `TProcessOptions`, `TProcessState`, `ProcessMaxCaptureBytes`,
      `EProcessError`; the three `TProcessResult` flags (`TimedOut`,
      `Truncated`, `Failed`) and `Error`
- [ ] **Test**: `EchoRoundTrips` — `RunProcess('/bin/echo', ['hi'])` → exit 0,
      `hi` (red first)
- [ ] **Implement**: `RunProcess` over `TProcess` (`Executable` + `Parameters`,
      `poWaitOnExit`, `poUsePipes`), capturing `Output` and `Stderr`
- [ ] **Test**: `ANonZeroExitIsAValue` — `false` → exit 1, not an exception
- [ ] **Test**: `AMissingExecutableFailsWithAReason` — the errno named
- [ ] **Test**: `AnArgumentIsNeverShellSyntax` — an argument with `; rm -rf`
      reaches the child verbatim; assert `UseShell = False` did not invoke `sh`
- [ ] **Implement**: `RunShell` — the explicit opt-in, one command line
- [ ] **Test**: `RunShellDoesUseAShell` — the opt-in path, the one that may
      interpolate

### Phase 2 — the bounds: capture, timeout, the group kill

- [ ] **Test**: `CaptureIsBounded` — a child writing past the cap is `Truncated`
      and the reason names the limit
- [ ] **Implement**: the capture ceiling (`MaxCaptureBytes`, default
      `ProcessMaxCaptureBytes`), stop the child past it
- [ ] **Test**: `ATimeoutKillsTheProcessGroup` — a child that spawns a child;
      **both** die (`poNewProcessGroup` + a group kill, not `Terminate` on one)
- [ ] **Implement**: `TimeoutMs`, `TimedOut`, the group kill

### Phase 3 — the streamed reader and stdin

- [ ] **Test**: `TheReaderStreamsStdout` — a large output read in chunks
      matches the whole
- [ ] **Implement**: `TProcessReader` — `Create`, `Started`, `Produce` (the
      local `TProcessState`), `Wait`
- [ ] **Test**: `StdinCanBeWrittenAndClosed` — a child (`cat`) echoes what was
      written, and `CloseStdin` makes it finish
- [ ] **Implement**: `Write` (a pipe, or the pty master in Phase 4) and
      `CloseStdin` — closing the child's stdin **without killing it**
- [ ] **Test**: `AReaderTerminateIsIdempotent`, `ACloseLeavesNoDescriptor`
- [ ] **Implement**: `Terminate` (the group, idempotent), `Close` (idempotent)

### Phase 4 — the PTY path

The separate launch: `TProcess` has no pty option, so this is the classic dance
on the primitives FPC binds — `fpposix_openpt`, `fpgrantpt`, `fpunlockpt`,
`fpptsname` (unix98pty); `fpFork`, `fpSetsid`, `fpDup2`, `fpExecv` (BaseUnix);
`TIOCSCTTY`, `TIOCSWINSZ`, `TCSETATTR` (termio).

- [ ] **Test**: `APtyChildSeesATerminal` — the child's `isatty` is true under
      `UsePty` and false under pipes. **The test the PTY decision exists for**
- [ ] **Implement**: `UsePty` — open the master, fork, `setsid`,
      `ioctl(TIOCSCTTY)`, `dup2(0/1/2)` onto the slave, `execv`
- [ ] **Test**: `ThePtyWindowSizeIsSet` — `PtyCols`/`PtyRows` reach the child
- [ ] **Implement**: `TIOCSWINSZ` from the options (defaults 80×24)
- [ ] **Test**: `APromptIsAnsweredOverThePty` — a child that waits for input
      finishes because the caller wrote to the master
- [ ] **Implement**: `Produce`/`Write` work on the master fd; stderr is the same
      stream (`TProcessResult.StdErr` empty, as the SPEC says)
- [ ] **Test**: `APtyCloseKillsTheChild` — the group is dead, both ends closed
- [ ] **Implement**: `Close` on the pty path — terminate the group, close both
      ends (a master left open is a descriptor leak the gate would catch)

### Phase 5 — example, docs, validation

- [ ] An example exercising the pipe path (a run + a streamed read) and the PTY
      path (an `isatty`-gated child)
- [ ] Update the SPEC if the implementer finds a divergence (record it below)
- [ ] `make test SUITE=TProcessTest` (green)
- [ ] `make test` (whole suite)
- [ ] `make test-leak` (no child, no pipe, no pty master, no object survives)
- [ ] `make check` (all gates, including `TestArchitecture` with the new ladder
      slot)

## Dependencies & Ordering

### Must Complete Before Starting

- Phase 0 before everything — the ladder slot and the directory must exist or
  the architecture gate fails
- Phase 1 before 2 — a launch before its bounds
- Phase 2 before 4 — the timeout/group-kill is shared by the PTY path
- Phase 3 before 4 — the reader's shape is reused on the master fd

### Can Be Done in Parallel

- The Phase 2 bounds (capture vs timeout) are independent
- `RunShell` alongside the Phase 1 tests

### Critical Path

1. the ladder slot + `src/process/`
2. types, `RunProcess`, the missing-executable value
3. capture bound, timeout + group kill
4. the streamed reader and stdin
5. the PTY path
6. example, docs, `make check`

## Files to Create/Modify

### New Files

```
src/process/Wirthy.Process.pas
src/process/Wirthy.Process.Test.pas
examples/process_smoke.pas        (or similar - the smoke for both paths)
```

### Modified Files

```
wirthy.mk                    (add `process` to WIRTHY_LIBS, just above support)
tests/WirthyTests.pas        (add Wirthy.Process.Test to uses)
docs/features/FEATURES.md    (row -> building -> done)
docs/features/Process/Process_v1.TODO.md -> Process_v1.DONE.md on completion
```

## Success Criteria

- [ ] All tasks above checked
- [ ] Every acceptance criterion maps to a passing test
- [ ] `make check` passes (tests + leak gate + isolation + boot smoke)
- [ ] `src/process` uses only `support`, `fcl-process` and RTL units
- [ ] A timeout leaves no orphaned process (`ps` shows none)
- [ ] A PTY child sees a real terminal; a pipe child does not

## Notes & Considerations

- **The `WIRTHY_LIBS` edit fails the gate by design** until `src/process/`
  exists — do both in the same change.
- **`openpty`/`forkpty` are not bound.** The PTY launch is the classic dance;
  read the man pages for `posix_openpt`/`grantpt`/`unlockpt`/`ptsname`.
- **The fork rule** (`ClusterSupervisor.pas:52-53`): a worker spawns no threads,
  and any it starts must be after the fork. A process launch from a cluster
  worker follows the same rule; a launch on the reactor thread is forbidden — it
  blocks the loop for the child's lifetime (offload to `src/work`).
- **A file named `process.ppu` already exists** in FPC's `fcl-process` — the
  unit here is `Wirthy.Process`, so there is no collision, but the `-Fu` order
  matters if anyone adds a bare `process` name.
- Record any deviation from the SPEC here, with the reason.
