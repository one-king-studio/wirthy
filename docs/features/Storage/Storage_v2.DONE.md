# Implementation Plan: Storage v2 (DONE)

**Related Specification:** [Storage_v2.SPEC.md](Storage_v2.SPEC.md)
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

**DONE — 37/37 boxes, `make check` green at 1614 tests.** Two commits:
`f81dd0c` (the contract + the local driver, 21 tests) and `4603207` (the SQLite
driver, 7 more). `src/storage` is a real library now: `Wirthy.Storage.pas` plus
`Wirthy.Storage.Test.pas`, suites `TStorageTest` and `TSqliteStorageTest`.

One contract (`IStorage`) and two drivers in `src/storage` (index 12, `uses:
support, log, cache`). Phase 1–3 built the contract and the local-filesystem
driver; Phase 4 added the SQLite driver; Phase 5 the docs and the gate. Every
task started with a failing test.

## Implementation Tasks

### Phase 0 — the ladder slot and the registration

- [x] `FEATURE.md`, `Storage_v1.SPEC.md`, `Storage_v2.SPEC.md`, this file
- [x] `storage` is already in `WIRTHY_LIBS` at index 12 (`wirthy.mk`)
- [x] Register `Wirthy.Storage.Test` in the `uses` clause of `tests/WirthyTests.pas`
      — FPC does not auto-link test units

### Phase 1 — the contract and the key rule

- [x] **Define** in `src/storage/Wirthy.Storage.pas`: `TBlobState`,
      `TBlobProduce`, `TStorageRoot`, `TBlob`, `TBlobWriter`,
      `TStorageCapability`/`TStorageCapabilities`, `TStorageMeta`, `IStorage`,
      the four optional interfaces, `StorageMaxReadBytes`, `StorageDefaultMode`,
      `EStorageError`, and the two factory declarations
- [x] **Test**: `AnEmptyKeyIsRefused`, `AnAbsolutePathIsRefused`,
      `ADotDotPathIsRefused` (a failing test before the rule exists)
- [x] **Implement**: `StorageRefuseKey` — empty, leading `/`, `..` and `.`
      segments refused; `TLocalStorage.Refuse` adds the root rule
- [x] **Test**: `ASymlinkLeavingTheRootIsRefused`
- [x] **Implement**: the symlink check (`fpLStat` + `fpReadLink`, resolve, compare
      against the root)

### Phase 2 — the local driver: read and write

- [x] **Test**: `AFileInsideTheRootRoundTrips` — `WriteAll` then `ReadAll`
- [x] **Implement**: the local driver's `WriteAll` (temp sibling + `fpRename`)
      and `ReadAll` (bounded by `StorageMaxReadBytes`)
- [x] **Test**: `AMissingFileIsAValueNotAnException`
- [x] **Test**: `AWriteIsAtomic` — a temp is renamed over the destination and no
      `*.tmp.*` survives
- [x] **Test**: `ModeIsSetAtCreateOnly` — `AMode = 0` gives `StorageDefaultMode`;
      a rewrite leaves the mode alone
- [x] **Test**: `AppendAddsToTheEnd`, `DeleteRemovesAKeyAndReportsIt`
- [x] **Implement**: `Append`, `Delete`, `EnsureDirectory`, `Rename`, `Exists`,
      `SizeOf`
- [x] **Test**: `RenameMovesAKey`, `EnsureDirectoryIsIdempotent`

### Phase 3 — the blob, the writer and the bounded read

- [x] **Test**: `TheBoundedReaderNeverExceedsMax` — a 1 MiB blob 4 KiB a time
- [x] **Implement**: `TLocalBlob` — `fpOpen`/`fpFStat`/`fpRead`, descriptor
      released at EOF or error, idempotent `Close`
- [x] **Test**: `ABlobReportsWhyAPullFailed` — a missing key is `sbError` with
      `Error = 'no file: <key>'`
- [x] **Test**: `MaterializeIsRefusedOverTheCapNamingTheLimit`
- [x] **Test**: `AStreamedWriteCommitsOrAborts` — abort leaves the prior bytes
- [x] **Implement**: `TLocalWriter` — temp + `Commit` rename, `Abort` unlink

### Phase 4 — the optional interfaces and the SQLite driver

- [x] **Test**: `ListReturnsSortedNames`, `GlobMatchesKeys`
- [x] **Implement**: `IStorageList` (`List`, `Glob`) on the local driver
- [x] **Test**: `StatReportsTheContentTypeTheDriverKnows` — the local driver
      returns `''` and does not guess from the extension
- [x] **Implement**: `IStorageMeta` on the local driver (`fpStat`)
- [x] **Test**: `TheExactKeyLockIsPerKey` — a lock on `a` does not block `b`
- [x] **Implement**: `IStorageLock` (in-process, exact key)
- [x] **Test**: `CapabilitiesMatchTheDriver` (`ASupportsQueryNamesTheMissingCapability` is covered by `TheExactKeyLockIsPerKey`'s Supports probe)
- [x] **Test**: SQLite driver — `ASqliteRoundTrip`, `ASqliteGlob`,
      `ASqliteStatMetadata`, `ASqliteAbortLeavesThePriorBytes`, plus
      `ASqliteAppendRoundTripsNulBytes`, `ASqliteBlobReadsInChunks`,
      `ASqliteMissingKeyIsAValue` (7 tests, suite `TSqliteStorageTest`)
- [x] **Implement**: `TSqliteStorage` — the `files(path PK, data, size,
      mtime_ms, mode, is_dir, content_type)` table over `Wirthy.Sqlite`;
      Append is a READ-CONCAT-WRITE because SQLite's `||` truncates a BLOB at
      its first NUL (probed)

### Phase 5 — validation and docs

- [x] `make test SUITE=TStorageTest` green (21 tests)
- [x] `make test` whole suite (1607 tests, 0 failures)
- [x] `make test-leak` — clean on the storage suite and in the full `make check`
- [x] `make check` — all gates passed
- [x] Update the SPEC on any divergence (List returns KEYS; the optional
      interfaces gained GUIDs; the deviations below)
- [x] Rename this file to `Storage_v2.DONE.md`

## Dependencies & Ordering

- Phase 1 before 2 — the key rule is the whole attack surface
- Phase 2 before 3 — a blob needs bytes to read
- Phase 3 before 4 — the optional interfaces wrap the same resolved path

## Files to Create/Modify

```
src/storage/Wirthy.Storage.pas
src/storage/Wirthy.Storage.Test.pas
tests/WirthyTests.pas        (add Wirthy.Storage.Test to uses)
docs/features/Storage/Storage_v2.DONE.md   (this file; renamed from TODO)
docs/features/FEATURES.md    (Storage row -> done)
```

## Notes & Considerations

- v1's `TStorageReader` is renamed `TBlob` and `TStorage` (class) becomes
  `IStorage` + drivers; v1's SPEC is kept as the record of the path rules.
- The local driver is blocking; nothing here may run on the reactor thread.
- `IStorageLock` v1 is in-process and exact-key only; `AWaitMs > 0` is not
  implemented (a refusal names it).
- Record any deviation from the SPEC here.

## Deviations recorded during implementation (f81dd0c)

- **The optional interfaces needed GUIDs.** FPC refuses `Supports(IStorageList, L)`
  on an interface with no valid GUID ("Interface type has no valid GUID"), and
  Supports IS the negotiation mechanism (decision 1). The SPEC's four optional
  interfaces gained `['{...}']` GUIDs; the code mirrors them.
- **`fpReadLink` takes the link path first**, then the buffer
  (`fpReadLink(link, buf, len)`), not the other way round — a probe settled it
  after the first call silently returned -1.
- **`TStorageRoot.AllowNoRoot`** with an empty Path gives a pass-through driver
  (the key is used as the path) — useful in tests; decision 18 did not forbid it.
- **`IStorageLock.Acquire` with AWaitMs > 0 is refused** (named), as the notes
  above anticipated; v1 is in-process exact-key only.
- **SQLite `||` truncates a BLOB at its first NUL.** Probed: four zero bytes
  concatenated onto a blob became a one-byte TEXT value. So `Append` is a
  read-concat-write under the write lock, not `data || ?`.
- **`List` returns KEYS, not bare names** (both drivers): the contract's
  `List(APrefix, out AKeys)` hands an element straight back to `ReadAll`. v1
  said "names, sorted, with no `.`/`..` entries"; v2's `AKeys` wins, and the
  SPEC now says so.
- **One connection, one writer lock** in the SQLite driver (a driver is
  blocking by contract, so there is no concurrency to pool for); `Wirthy.SqliteDb`
  owns the pool and is not reused, because its schema is the cache's.

## Completion (4603207)

- `src/storage/Wirthy.Storage.pas` + `Wirthy.Storage.Test.pas`: 28 tests
  (`TStorageTest` 21, `TSqliteStorageTest` 7), both drivers, all four optional
  interfaces on both.
- `make check` all gates passed; 1614 tests, 0 failures; leak gate clean.
