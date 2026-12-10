# Implementation Plan: Configuration v1

**Related Specification:** `Configuration_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Task breakdown for the config store specified in `Configuration_v1.SPEC.md`.
Tasks are checkboxes; update them in real time as you work. Each implementation
task starts with a failing test.

Naming note: this plan uses the project's actual conventions
(`src/config/ConfigStore.pas`, `tests/TestConfigStore.pas`), not the
`wirthy.[component]` placeholders in `docs/templates/TODO.md`, which predate the
`src/<library>/<PascalCase>.pas` layout.

## Implementation Tasks

### Phase 1: Setup & Foundation

- [ ] **Create branch**: `feature/configuration/config-store` (or work in place,
      as this session has)
- [ ] **Add `TestConfigStore`** ✅ to the `uses` clause of `tests/WirthyTests.pas`
      (FPC does not auto-link test units)
- [ ] **Define the types** ✅ in `src/config/ConfigStore.pas` interface section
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
- [ ] **Check the one-way rule holds**: `src/config/ConfigStore.pas` uses only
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

- [ ] `apps/server/WirthyServer.lpr` declares its keys once and reads them from
      the store instead of positional flag parsing.
- [ ] A `--config PATH` flag selects the file layer; absent means no file.
- [ ] A boot-time `EConfigError` prints one line and exits 2, matching the
      existing TLS refusal. **Test the exit code, not just the message** — a
      refusal that prints and continues is the bug this whole session has been
      fixing.

### Phase 6: Validation

- [ ] `make test SUITE=TConfigStoreTest`
- [ ] `make test`
- [ ] `make test-leak`
- [ ] `make check`
- [ ] Update `docs/features/FEATURES.md`: `Configuration` → `done`
- [ ] Rename this file to `Configuration_v1.DONE.md`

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
src/config/ConfigStore.pas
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
src/server/ServerSettings.pas     (TReactorSettings stays the WIRING record;
                                   the store is the SOURCE of its values)
```

## Success Criteria

- [ ] All tasks above checked
- [ ] Every acceptance criterion maps to a passing test
- [ ] `make check` passes
- [ ] The half-TLS refusal is reachable from a config file, not only from flags
- [ ] Adding a setting touches exactly one declaration site

## Notes & Considerations

- **Deviations:** record them here with reasons as they happen.
- **What this plan deliberately does not do:** no INI sections, no hot reload, no
  schema language. If a task starts to need one, the scope is wrong — stop and
  re-read *Out of Scope*.
- **The duplication risk to watch:** `TReactorSettings` and `TConfigStore` both
  smell like "settings". The boundary is written in both files: the store is a
  generic resolver that knows nothing of the reactor; the record is the wiring
  that crosses a fork. Any task that has the store naming a reactor type has
  broken the one-way rule and should be rejected.
