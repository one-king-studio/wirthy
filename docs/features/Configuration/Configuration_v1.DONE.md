# Implementation Plan: Configuration v1

**Related Specification:** `Configuration_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Task breakdown for the config store specified in `Configuration_v1.SPEC.md`.
Tasks are checkboxes; update them in real time as you work. Each implementation
task starts with a failing test.

Naming note: this plan uses the project's actual conventions
(`src/config/Wirthy.ConfigStore.pas`, `tests/TestConfigStore.pas`), not the
`wirthy.[component]` placeholders in `docs/templates/TODO.md`, which predate the
`src/<library>/<PascalCase>.pas` layout.

## Implementation Tasks

### Phase 1: Setup & Foundation

- [ ] **Create branch**: `feature/configuration/config-store` (or work in place,
      as this session has)
- [ ] **Add `TestConfigStore`** ✅ to the `uses` clause of `tests/WirthyTests.pas`
      (FPC does not auto-link test units)
- [ ] **Define the types** ✅ in `src/config/Wirthy.ConfigStore.pas` interface section
      only: `TConfigKind`, `TConfigLayer`, `TConfigDefinition`, `TConfigValue`,
      `TConfigEnvSource`, `TConfigStore`, `EConfigError`, `EConfigNotReady`

### Phase 2: Core Implementation (TDD, one behaviour at a time)

- [ ] **Red/Green**: `ResolvesDefaultWhenNothingElseSetsIt` ✅
- [ ] **Red/Green**: `UndeclaredKeyRaises` ✅
- [ ] **Red/Green**: `ReadingBeforeBootRaises` ✅
- [ ] **Red/Green**: `DeclaringAfterBootRaises` ✅
- [ ] **Red/Green**: `DuplicateDeclarationRaises` ✅
- [ ] **Red/Green**: `DeclaringABlankNameRaises` ✅
- [ ] **Red/Green**: `FileLayerBeatsTheDefault` ✅
- [ ] **Red/Green**: `EnvironmentBeatsTheFile` ✅
- [ ] **Red/Green**: `OverrideBeatsEverything` ✅ — sets one key at all four
      layers; asserts the VALUE and `LayerOf`. Precedence and provenance are one
      claim, so they get one test.
- [ ] **Red/Green**: `EnvironmentNameIsDerivedFromTheKey` ✅
- [ ] **Red/Green**: `CommentAndBlankLinesAreIgnored` ✅
- [ ] **Red/Green**: `MalformedFileLineIsRejectedWithItsLineNumber` ✅
- [ ] **Red/Green**: `MissingRequiredKeyIsReportedAtBoot` ✅
- [ ] **Red/Green**: `AllMissingRequiredKeysAreReportedTogether` ✅
- [ ] **Red/Green**: `BadIntegerIsReportedWithItsLayer` ✅
- [ ] **Red/Green**: `BooleanAcceptsTheDocumentedForms` ✅
- [ ] **Red/Green**: `BooleanRejectsAnythingElse` ✅
- [ ] **Red/Green**: `MissingFileIsNotAnError` ✅

### Phase 3: Deletion, not addition

The store has no threads, no timers and no I/O beyond one file read, so there is
no concurrency phase. Instead:

- [ ] **Re-read the SPEC's "Prior Art & Reuse"** and confirm nothing was rebuilt
      that `TStringList` or `SysUtils` already provides.
- [ ] **Check the one-way rule holds**: `src/config/Wirthy.ConfigStore.pas` uses only
      `SysUtils`/`Classes`. It must not name the reactor, HTTP or TLS.

### Phase 4: Integration — the reactor settings come from the store

- [ ] **Red**: an integration test that declares ✅ `tls.cert` and `tls.key`,
      builds a `TReactorSettings` from the store, and asserts TLS is on.
- [ ] **Green**: a small builder in the app (not in `src/config`, which may not
      know the reactor exists) that maps keys to `TReactorSettings` fields.
- [ ] **Red/Green**: the same with only `tls.cert` → the existing half-config
      refusal fires. This is the acceptance criterion that ties the feature to
      the bug it is meant to prevent recurring.

### Phase 5: Entrypoint wiring

- [x] `apps/server/WirthyServer.lpr` declares its keys once and reads them from
      the store instead of positional flag parsing.
- [x] A `--config PATH` flag selects the file layer; absent means no file.
- [x] A boot-time `EConfigError` prints one line and exits 2, matching the
      existing TLS refusal. Exit CODE verified (2), not just the message.
- [x] **BUG FOUND BY RUNNING IT:** the environment layer was dead in the binary.
      The store's env layer existed and was unit-tested, but the app never called
      `SetEnvironmentSource`, so `FEnv` stayed nil and every `WIRTHY_*` variable
      was silently ignored — the exact "setting silently absent" class this
      feature exists to end, reproduced inside the feature. All 420 tests were
      green while it was broken, because the suite injects a fake source. Only
      exercising the precedence chain end to end found it.

### Phase 6: Validation

- [x] `make test SUITE=TConfigStoreTest` — 18 tests
- [x] `make test` — 420 tests, 0 failures
- [x] `make test-leak` — clean
- [x] `make check` — all gates passed
- [x] Update `docs/features/FEATURES.md`: `Configuration` → `done`
- [x] Rename this file to `Configuration_v1.DONE.md`

## Dependencies & Ordering

### Must complete before starting

- The types in the interface section, before any test that uses them.

### Can be done in parallel

- The file-layer and environment-layer tests are independent of each other.
- The integration test (Phase 4) can be written against the SPEC's contract
  before the store is finished, and will fail informatively.

### Critical path

1. Types
2. Declaration + default (the smallest useful store)
3. Precedence across layers
4. Typed conversion and its error messages
5. Reactor-settings integration
6. Entrypoint wiring
7. `make check`

## Files to Create/Modify

### New files

```
src/config/Wirthy.ConfigStore.pas
tests/TestConfigStore.pas
```

### Modified files

```
tests/WirthyTests.pas             (add TestConfigStore to uses)
apps/server/WirthyServer.lpr      (declare keys, read from the store)
docs/features/FEATURES.md         (status)
```

### Not modified

```
src/server/Wirthy.ServerSettings.pas     (TReactorSettings stays the WIRING record;
                                   the store is the SOURCE of its values)
```

## Success Criteria

- [ ] All tasks above checked
- [ ] Every acceptance criterion maps to a passing test
- [ ] `make check` passes
- [ ] The half-TLS refusal is reachable from a config file, not only from flags
- [ ] Adding a setting touches exactly one declaration site

## Results

### Precedence, verified on the real release binary

| Invocation | Port |
| --- | --- |
| nothing | 8080 (default) |
| `--config` with `server.port = 18201` | 18201 (file) |
| + `WIRTHY_SERVER_PORT=18203` | 18203 (environment beats file) |
| + `--port 18204` | 18204 (flag beats environment) |

Refusals all exit **2** with one line: a non-numeric value, a malformed file
line, half a TLS configuration.

### Benchmarks after this work

Release build, `ab` (wrk not installed), c=50, 3–5 s per row, three runs:

| Route | rps | Note |
| --- | --- | --- |
| `/health` | ~84,200 (as measured) | ±0.6% across runs — **later found to be a regression**, see below |
| `/probe` | ~86,600 (as measured) | parsing vs constant |

**No regression from the configuration work.** An interleaved A/B against
`d6ea920` measured the baseline at ~83,800/85,500 — level within noise.

**A first conclusion here was WRONG and is corrected.** This file originally
claimed the archived 113,821 rps (for `/health`) did not reproduce on this
machine. The operator pointed out the figure predates several architecture
layers; checking took twenty minutes and disproved it: building `6891ac2` — the
commit that recorded the number — measures **112k–115k today**. The figure was
accurate all along. The A/B above was misleading because its "baseline" arm,
`d6ea920`, was *already past* the regression, so both arms were slow.

The regression is real and was in the tree:

| Commit | rps |
| --- | --- |
| `6891ac2` (recorded 113,821) | 112,259 / 114,779 |
| `2430d52` (before Date) | 109,148 / 107,639 |
| `8d4334e` (Date emitted) | 84,792 / 84,813 |

Interleaved A/B, two rounds each: pre 107,919 / 108,147 — date 85,152 / 84,697.
**A 21% regression** caused by `HttpDateNow` running a varargs RTL `Format()`
plus three `Decode*` passes per response, rebuilding the same one-second-granular
string ~100,000×/s.

Fixed by caching the header per integer second (`6804e2a`): **103,436 / 102,527
rps**, ~+21% recovered, header verified still exact against `date -u`.

**Quote ~103k rps for `/health`** (release, `ab`, c=50, interleaved). Not 84k
(pre-fix) and not 113k (pre-Date).

### Deviations

- **TDD inversion in the store.** `ConfigStore.pas` was written before its
  tests, inverting the loop for that one unit. Compensated with two mutation
  checks (file/env precedence swapped; only the first missing key reported),
  both of which fail the suite. Recorded rather than glossed.
- **The environment-layer bug**, above, was found only by running the binary.
- **A wrong benchmark conclusion**, above, was caused by choosing the wrong
  baseline and then explaining the result with a plausible mechanism instead of
  testing it. The lesson worth keeping: an A/B proves something only when one arm
  is the state you actually mean to compare against.

## Notes & Considerations

- **Deviations:** recorded above.
- **What this plan deliberately does not do:** no INI sections, no hot reload, no
  schema language. If a task starts to need one, the scope is wrong — stop and
  re-read *Out of Scope*.
- **The duplication risk to watch:** `TReactorSettings` and `TConfigStore` both
  smell like "settings". The boundary is written in both files: the store is a
  generic resolver that knows nothing of the reactor; the record is the wiring
  that crosses a fork. Any task that has the store naming a reactor type has
  broken the one-way rule and should be rejected.
