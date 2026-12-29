# Feature: Storage (the filesystem service)

**Status:** specced — no code. **See:** [Storage_v2.SPEC.md](Storage_v2.SPEC.md)
(the contract: an interface, capabilities, `TBlob`) and
[Storage_v1.SPEC.md](Storage_v1.SPEC.md) (the local-filesystem design it
supersedes, kept as the record of the settled filesystem decisions).
**See:** `docs/guidelines/architecture.md` (`src/storage` — filesystem abstraction,
`uses: support, log`).

## Overview

A **filesystem service** for the framework: the one place that answers "where
does this live" and "how do I read, write, list and delete it", so no feature
has to call `fpOpen` itself.

`src/storage` is index 12 — below `database` (which `uses` it for migrations)
and below `session` (which `uses` it for the store). It is a **driver**: the
capability is the OS filesystem, and what the framework adds is one contract
instead of six private copies of the syscall sequence.

## Problem Statement

Filesystem work is done in six places today, each by hand and each with a
different opinion about the same three questions (missing file, partial write,
descriptor lifetime):

| Where | Today |
| --- | --- |
| `src/http/Wirthy.HttpFileBody.pas` | its own `fpOpen`/`fstat`/`fpRead`/`fpClose`, bounded, fd released on last byte |
| `src/work/Wirthy.WorkPool.pas` (`DeriveFromFile`) | its own `FileExists` + `O_DIRECT` open + chunk loop, for the offload route |
| `src/log/Wirthy.LogCore.pas` | its own `TFileStream` append-vs-create dance and a critical section |
| `src/config/Wirthy.ConfigStore.pas` | `FileExists` then `TStringList.LoadFromFile` |
| `src/cluster/Wirthy.ClusterSupervisor.pas` | its own pid-file and log-path handling |
| `apps/server/WirthyServer.lpr` | `/file` and `/static` paths |

Three concrete costs:

1. **The same bug gets fixed twice.** The inline route used a `TFileStream` that
   truncated at 14 KB while the offloaded route read the whole file — an A/B
   that compared two different workloads and proved nothing. `DeriveFromFile`
   was exported to make them identical. That is a symptom of there being no
   shared reader.
2. **`O_DIRECT` and the plain path disagree** — the direct read is a benchmark
   knob (`--direct`) implemented inside the work pool, not a property a caller
   can ask for.
3. **Nothing creates a directory.** `grep` for `ForceDirectories`/`CreateDir`
   across `src/` finds nothing, so every feature that needs a directory assumes
   the operator made it — the private Postgres clusters under `build/` are the
   test scripts' job, not the framework's.

**Rung 1 and 2 of the Ponytail ladder, asked honestly:** does this need to be
built? The *capability* already exists — the OS has a filesystem. Rung 2 asks
what already exists in the tree: six unbounded copies of the same read loop.
The gap is not "write files" — it is **one contract with one set of rules
about the three questions**, which is why the copies diverge.

## Goals

- One interface for read/write/list/delete/exists, so a caller names a path and
  never a descriptor.
- A **bounded read** (the `TFileBody` rule, generalised): a caller supplies the
  buffer, RSS stays flat whatever the size.
- **Atomic write**: a write either lands whole or leaves the previous content —
  no half-written file is ever observable.
- Path rules in one place: `..` traversal refused, a relative path resolved
  against a configured root, not the process CWD.

## User Stories

- As a feature author, I want to read a whole file without working out the
  `O_DIRECT` / chunk / fd-lifetime sequence myself, so that two paths over the
  same file cannot disagree.
- As an operator, I want the demo's `/static` and `/file` routes to be served
  through the same reader the rest of the framework uses, so the numbers in
  `docs/research/benchmarks.md` price the code that ships.
- As a developer writing a session store, I want to persist and load a small
  blob by key without inventing a file-naming scheme and a locking rule.

## Acceptance Criteria

### Functional Requirements

- [ ] A **root** bounds every path: a path that resolves outside the root is
      refused (an error, not a silent clamp), including via `..` and symlinks.
- [ ] **Read** returns the whole content as a string, and reports a missing
      file **as a value** (`ok=false`, a reason) rather than raising — a missing
      optional file is normal (the ConfigStore rule).
- [ ] A **streamed read** exists for a file too large to hold, bounded by the
      caller's buffer, with the descriptor released at EOF or on cancel.
- [ ] **Write** is atomic: the bytes are written to a sibling temp file and
      renamed over the destination, so a reader never sees a partial file.
- [ ] A **write-append** mode exists for a log-shaped consumer (open, seek to
      end, write) — the `LogCore` need.
- [ ] **Exists**, **Size**, **List(dir)** and **Delete** behave as named,
      with a missing path reported as a value.
- [ ] **EnsureDirectory** exists and is idempotent.
- [ ] Permission/mode is set at create time (a file is not world-readable by
      default), and an existing file's mode is not changed by an overwrite.

### Non-Functional Requirements

- [ ] No leak: every descriptor closed on every path, including errors
      (`make test-leak`).
- [ ] No blocking call on the reactor thread: the API is a plain blocking unit
      in `src/storage`; a caller **offloads** it (the `src/work` pool) — the
      library must not require the reactor, and must not assume it is on it.
- [ ] `uses: support, log` and nothing else (the one-way rule; enforced by
      `TestArchitecture`).

## Success Metrics

### Quantitative

- One read loop in `src/` instead of six: the units above call the storage
  service, and `grep -rn "fpOpen\|TFileStream" src/` outside `src/storage`
  finds only tests and the storage driver itself.
- Read throughput is **not worse** than `TFileBody` today (measured by the
  existing `/static` rows in `make bench`).

### Qualitative

- A caller reads a path without naming a descriptor, an open flag, or a buffer
  size unless it wants a stream.
- The error model is one shape: `ok` + a reason, never a raised exception for
  an ordinary condition (missing file, path refused).

## Constraints

### Technical

- Builds with Free Pascal 3.3.1, `{$mode delphi}`; `make check` stays green.
- `src/storage` sits at index 12 in `wirthy.mk`, `uses: support, log`.
- This is a **driver** (see `docs/design/batteries-and-drivers.md`): it must
  not reach into `src/http`, `src/net` or `src/session`.
- No new dependency: `BaseUnix`/`SysUtils` cover the syscalls.

### Business / Time

- No deadline. It is the next feature in the roadmap order and unblocks
  `session` (cookie + store, which needs a place to put the store) and the
  `database` row's deferred **migrations**.

## Dependencies

### Internal

- `src/support` — `TSlice`, the `ok`/reason idiom the ConfigStore established.
- `src/log` — the service reports a refusal rather than swallowing it.
- `src/work` — **the consumer's** choice to offload a read; not a dependency of
  this unit.
- `docs/design/batteries-and-drivers.md` — the driver/core split.
- `docs/guidelines/architecture.md` — index 12, the allowed edges.

### External

- `BaseUnix` (`fpOpen`/`fpRead`/`fpWrite`/`fpClose`, `O_DIRECT`),
  `SysUtils` (`FileExists`, `Rename`).

## Risks

- **Risk:** becoming a VFS. **Mitigation:** the contract is the local
  filesystem only; no network mounts, no cloud drivers, no plugin registry. A
  later driver can satisfy the same interface.
- **Risk:** the atomic-write requirement adds a temp file and a rename to a
  hot path. **Mitigation:** it is the *write* path only; the read path is
  unchanged, and a writer that wants durability can ask for fsync.
- **Risk:** refactoring `HttpFileBody` to use it could regress `/static`.
  **Mitigation:** the existing `/static` rows in `make bench` are the guard;
  the read is priced there and must not get worse.

## Out of Scope

- Cloud/object storage, S3, NFS, any distributed filesystem.
- A cache or a lock service *over* the filesystem (that is `src/cache`'s
  territory).
- File watching / inotify.
- A URL path → filesystem path router (that is the HTTP layer's job; it calls
  Storage with a path it has already decided).

## Future Considerations

- `ponytail:` if a caller needs concurrent writers, a per-file lock is the
  upgrade path; v1 names "one writer" as the ceiling and says so.
- A quota/`MaxBytes` bound, the way `TCacheStore` has one.

## Notes

**ICE score:** Impact 6 (unblocks session + migrations, deletes six copies),
Confidence 8 (the syscall sequence is already written six times and works),
Ease 7 (no new dependency, no protocol). **Not the highest-impact feature in
the tree** — it is the next one in the dependency order, and the only one whose
absence is currently costing measurable duplication.

**The first thing to settle in the SPEC** is whether `TFileBody`'s bounded
produce becomes the stream interface (it is already a `TBodyProduce` and the
HTTP layer knows that type) or is wrapped — the former keeps one reader, the
latter keeps `src/storage` free of `Wirthy.HttpResponse`.
