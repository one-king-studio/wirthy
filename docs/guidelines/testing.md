# Testing Guidelines

How tests are written and run in wirthy. The workflow (red, green, refactor)
lives in `spec-driven-development.md`; this document is the practical companion:
gates, conventions, and hard-won findings.

## The loop

Every behaviour starts as a failing test:

1. **Red** — add a test in `tests/` expressing the next SPEC requirement. Run it
   and *watch it fail for the right reason*.
2. **Green** — implement the minimum in `src/` to pass it.
3. **Refactor** — tidy while green.
4. `make check` before moving on.

A test that passes the first time you run it has proven nothing. If it is not
failing, either the behaviour already exists (delete the test, or delete the
code) or the test is not asserting what you think.

## Commands

| Command | What it does |
| --- | --- |
| `make test` | build & run the whole suite |
| `make test SUITE=<name>` | one suite or a single test method |
| `make test SUITE=A,B` | a comma-separated list |
| `make test-leak` | the suite under heaptrc; **exit 203** on leaks |
| `make async-isolation` | the Async Core extraction gate |
| `make check` | **all gates**: test + test-leak + async-isolation |

The gate is `make check`. Nothing is done until it passes.

## Conventions

- **Unit tests are COLOCATED.** A unit test lives next to the unit it tests,
  as `src/support/Wirthy.Arena.Test.pas` beside `src/support/Wirthy.Arena.pas`, with the unit
  named `Arena.Test` (a dotted unit name — FPC accepts it and `uses Arena.Test;`
  resolves it). A test that needs only its own library goes here.
- **Integration tests stay in `tests/`.** A test that spans libraries (a reactor
  plus a client, a fork, a cluster), or that has no single source unit, lives in
  `tests/Test<What>.pas` as before. That is the only reason a test stays there.
- **Every test unit must be added to the `uses` clause of
  `tests/WirthyTests.pas`** — dotted name for a colocated one, plain for an
  integration one. FPC does not auto-link test units; a suite that is not listed
  silently does not run.
- Suite and method names describe the behaviour, not the implementation
  (`ContentLengthBodyIsExact`, not `TestParse3`). Every acceptance criterion maps
  to at least one named test.
- Tests are hermetic: no network, no fixed ports, no dependence on the operator's
  home directory. Temporary directories get cleaned up.
- Tests compile under `-Sew`: a test that does not compile is not a passing
  test.

## The leak gate

`make test-leak` links heaptrc (`-gh`) and sets
`HEAPTRC=haltonnotreleased:skipifnoleaks`, so the process exits **203** if
anything is still allocated. It is the gate that catches:

- an object created and never freed;
- a thread never joined (and everything it owned);
- a block from `GetMem` with no matching `FreeMem`.

An arena is the exception worth understanding: `TArena` owns exactly one block
and frees it in `Done`, so a test that forgets `Done` leaks the whole block and
the gate names it.

## Never `Free` through an interface

An object handed over as an interface is owned by the interface reference. Call
`Free` on it and you will double-free when the last reference drops. If a test
double must outlive the call, hold an extra reference deliberately.

## Measure, don't assert

Two classes of claim need different treatment, and conflating them is how
projects end up with performance marketing:

- **Behaviour** — a test that can fail. `ContentLengthBodyIsExact` is behaviour.
- **Calibration** — a measurement against real hardware or a real allocator.
  `examples/mem_probe.pas` and `examples/buf_probe.pas` are calibration: they run
  one strategy per process and print numbers, because the FPC allocator retains
  freed blocks and an in-process delta is dishonest.

A calibration probe is not a test and does not belong in `make check` unless it
asserts a threshold. When a claim matters (e.g. "≤ 240 B per connection"), the
honest form is a probe that prints the number plus a documented threshold that a
regression would breach. Do not turn a measurement into a pass/fail assertion
without recording what the ruler can actually resolve — an RSS delta quantised
to 0.1 MiB over 10,000 connections carries ±5 B/connection of pure display noise.

## Isolation

If a suite fails only when run with others, that is intra-process state
pollution, not a real defect. When it happens, the fix is to run that suite in
its own process rather than to paper over the shared state. At this size the
suite runs in one process; if pollution appears, add a per-suite runner rather
than reordering tests.

The architecture test reads the filesystem, so it depends on the working
directory being the repo root. `make` guarantees that; a bare
`./build/debug/bin/wirthy-tests` from elsewhere will fail it for the wrong reason.

## FPC findings specific to tests

Collected here because they cost real time. The general list is in
`fpc-gotchas.md`.

- **An uninitialised managed result is a warning, and warnings are errors.**
  Start every function returning a dynamic array or string with `Result := nil;`
  (or `Result := '';`).
- **The for-loop variable is read-only.** Do not write
  `for Item in X do Item := Trim(Item)`. Copy to a local, or index the array.
- **`TryStrToInt` takes an out parameter** — `TryStrToInt(S, N)`, not
  `TryStrToInt(S)`. The single-argument form does not exist.
- **Assigning `SizeOf` multiples to arena capacity under-sizes.** A 232-byte
  record rounds up to a 240-byte aligned block, so `N * SizeOf` exhausts the
  arena. Size by the aligned block, or by `HighWater`. The arena raises
  `EArenaExhausted` with the numbers, which is why the error message carries
  them.
- **A `var` array parameter needs a real array variable**, not a pointer: see
  `FpPoll` in `fpc-gotchas.md`.

## Related

- `spec-driven-development.md` — the artifact chain and the TDD loop.
- `fpc-gotchas.md` — language and RTL traps.
- `architecture.md` — the one-way rule, enforced by `tests/TestArchitecture.pas`.
