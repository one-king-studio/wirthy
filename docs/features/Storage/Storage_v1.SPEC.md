# Component Specification: Storage (the filesystem service) v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Unit:** `src/storage/Wirthy.Storage.pas` (index 12, `uses: support, log`)

## Purpose

One contract for the local filesystem: read, stream, write, append, exists,
size, list, delete, ensure-directory — with **one** set of answers to the three
questions the six private copies in the tree answer differently today:

1. what a **missing path** means (a value, never an exception);
2. what a **partial write** means (nothing observable — temp + rename);
3. who **closes the descriptor** and when (the service, on every path).

It is a **driver** and it is **blocking**. It never knows a reactor, a
connection or a request; a caller that must not block offloads it (`src/work`).

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **A root bounds every path.** `TStorageRoot` carries a root directory; a path that resolves outside it is **refused** | An operator's directory is the authority. A silent clamp would read the wrong file and look fine |
| 2 | **`..` is refused, not normalised** | Normalising `a/../../b` to `b` hides an attack and a mistake alike. Refuse and let the caller build the path it meant |
| 3 | **A symlink that leaves the root is refused** | `fpReadLink` + resolve, or `realpath`; a symlink inside the root pointing out is the same escape as `..` |
| 4 | **A missing path is a value** (`False` + a reason), never a raised exception | The ConfigStore rule: a missing config file is the normal case, not an error. Sibling idiom: `TDbClient.Open(out AError): Boolean` |
| 5 | **Write is atomic**: temp sibling + `Rename` | A reader must never observe a half-written file. A crash mid-write leaves the previous content |
| 6 | **Append is a mode, not a special case** — open, seek to end, write | The `LogCore` sink needs it and it is the one write that must not be atomic-renamed |
| 7 | **Read is bounded**: a streamed read pulls at most `AMax` bytes per call | The `HttpFileBody` rule (RSS flat whatever the size), generalised. A whole-file `ReadAll` is capped by `MaxReadBytes` |
| 8 | **The stream type is the storage's OWN** (`TStorageBodyState`), NOT `Wirthy.HttpResponse.TBodyState` | `src/storage` is index 12 and `src/http` is 17 — the one-way rule forbids the edge. The HTTP layer adapts its `TBodyProduce` to this in a thin wrapper |
| 9 | **Mode at create, not on rewrite** | A file created 0600 stays 0600; an existing file's mode is the operator's, not the writer's |
| 10 | **`uses: support, log`** and nothing else | The architecture gate (`TestArchitecture`) enforces it |
| 11 | **No lock, no thread** | One writer is the v1 ceiling: `ponytail:` a caller needing concurrent writers must serialise them (the `LogCore` critical-section pattern) |
| 12 | **`EnsureDirectory` is idempotent** | `ForceDirectories` appears nowhere in `src/` today, so every feature assumes the operator made the directory |

## Contracts

```pascal
unit Wirthy.Storage;

type
  { The root a path is resolved against. A record over a string so a caller can
    pass one by value and a test can build it without a service. }
  TStorageRoot = record
    Path: string;      { absolute; empty means "no root" - tests only, and the
                         service refuses it unless AllowNoRoot is set }
    AllowNoRoot: Boolean;
  end;

  { The outcome of an operation that can fail for an ordinary reason. Every
    fallible call takes `out AError: string` and returns Boolean - the idiom
    TDbClient.Open and TConfigStore already use. AError is '' on success. }
  TStorageResult = record
    Ok: Boolean;
    Error: string;    { human readable, names the path and the rule broken }
  end;

  { The streamed read's state. Deliberately NOT Wirthy.HttpResponse.TBodyState:
    src/storage is index 12 and src/http is 17, so that edge is forbidden. }
  TStorageBodyState = (sbMore, sbDone, sbError);

  { Pull at most AMax bytes into ABuf. Called repeatedly until sbDone/sbError. }
  TStorageProduce = function(ABuf: PByte; AMax: Integer;
    out AWritten: Integer): TStorageBodyState of object;

  { A bounded reader over one file. The descriptor is opened by Create and
    released as soon as the last byte is read or on Destroy - whichever first,
    idempotently. }
  TStorageReader = class
  public
    constructor Create(const ARoot: TStorageRoot; const ARelPath: string);
    destructor Destroy; override;
    { False when the path was refused or the file could not be opened; AError
      says which. A refused path and a missing file are DIFFERENT messages. }
    function Opened(out AError: string): Boolean;
    { The size from fstat, so a caller can send Content-Length. }
    function Size(out ALength: Int64): Boolean;
    { The bounded pull, as a method pointer the caller can take. }
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TStorageBodyState;
    function AsProduce: TStorageProduce;
    { Release the descriptor early (a cancelled response). Idempotent. }
    procedure Close;
  end;

  { The service. One object, no state beyond its root. }
  TStorage = class
  public
    constructor Create(const ARoot: TStorageRoot);

    { WHOLE-FILE READ. Ok=False with a reason for a missing path or one past
      MaxReadBytes. Never raises. }
    function ReadAll(const ARelPath: string; out AData: string;
      out AError: string): Boolean;
    function Exists(const ARelPath: string): Boolean;
    function SizeOf(const ARelPath: string; out ASize: Int64;
      out AError: string): Boolean;

    { ATOMIC WRITE: temp sibling + Rename over the destination. Ok=False leaves
      the previous content untouched. }
    function WriteAll(const ARelPath, AData: string; AMode: Cardinal;
      out AError: string): Boolean;
    { APPEND: create if absent, seek to end, write. Not atomic - it is the
      log-sink shape. }
    function Append(const ARelPath, AData: string; out AError: string): Boolean;
    function Delete(const ARelPath: string; out AError: string): Boolean;
    { Idempotent. }
    function EnsureDirectory(const ARelPath: string; out AError: string): Boolean;
    { The direct filename of a directory, sorted, as an array of names (not
      paths). A missing directory is Ok=False. }
    function List(const ARelDir: string; out ANames: TStringArray;
      out AError: string): Boolean;

    { THE PATH RULE, exposed so a caller (and a test) can ask why a path was
      refused without doing any I/O. Returns '' when accepted, else the reason. }
    function Refuse(const ARelPath: string): string;

    { A bounded reader for a file too large to hold. Nil when the path is
      refused; the caller checks nothing else - a missing file surfaces on the
      first Produce (sbError) or on Opened. }
    function OpenReader(const ARelPath: string): TStorageReader;
  end;

const
  { The whole-file read cap. 8 MiB: a config file or a JSON blob, not a
    download. A larger file goes through TStorageReader. }
  StorageMaxReadBytes = 8 * 1024 * 1024;
```

## Architecture

### Prior art & reuse

- **Rung 3 (RTL):** `BaseUnix` (`fpOpen`/`fpRead`/`fpWrite`/`fpClose`,
  `fpStat`/`FpFStat`, `O_DIRECT`), `SysUtils` (`Rename`, `ForceDirectories`),
  `Classes` (`TStringList` for `List`). Nothing here needs a new dependency.
- **Already in the tree, and this REPLACES it (later, not in v1):**
  `src/http/Wirthy.HttpFileBody.pas` (`TFileBody` — the bounded read, the fstat
  length, the idempotent close), `src/work/Wirthy.WorkPool.pas`
  (`DeriveFromFile` — the O_DIRECT path + scan), `src/log/Wirthy.LogCore.pas`
  (the append sink), `src/config/Wirthy.ConfigStore.pas` (`FileExists` then
  `LoadFromFile`), `src/cluster/Wirthy.ClusterSupervisor.pas` (pid/log paths),
  `apps/server/WirthyServer.lpr` (`/file`, `/static`).
- **The genuine gap:** the *contract*. Six copies of a read loop is not a
  missing capability — it is six answers to "what does a missing file mean".

### Component boundaries

- **Owns:** the path-to-absolute resolution and its refusal rules; the read,
  write, append and stream mechanics; the descriptor's lifetime.
- **Needs:** `Wirthy.Slice` (the `TSlice` a streamed body may want),
  `Wirthy.Log`? — **no**: `log` is allowed and the FEATURE says `uses:
  support, log`, but v1 logs nothing; an operator reads the `AError` and the
  caller logs. The edge stays available and unused.
- **Side effects:** creates, writes, renames and deletes files; creates
  directories. Nothing else — no global state, no threads, no sockets.

### Data flow

1. **Resolve:** `ARelPath` → absolute, via the root; `Refuse` is the single
   gate (syntax first, then `..`, then symlink resolution).
2. **Open:** for a read, `fpOpen` with `O_RDONLY`; the syscall's errno is
   turned into a message that names the path and the reason (ENOENT = "no file",
   EACCES = "not readable" — they are different answers).
3. **Transfer:** a bounded read into the caller's buffer, or the whole-string
   read up to `StorageMaxReadBytes`.
4. **Write:** temp file `dest + ".tmp.<pid>.<n>"` in the same directory, write,
   close, `Rename`. On any failure the temp is deleted and the destination is
   untouched.
5. **Close:** the descriptor is released at EOF, at the first error, or in the
   destructor — whichever comes first, idempotently.

### Integration patterns

- **Synchronous and blocking.** No thread, no lock, no callback.
- **A caller on the reactor must offload.** `DeriveFromFile`'s existing note
  is the rule: a blocking read on the loop stalls every connection.
- **One owner per object.** `TStorageReader` owns its descriptor; `TStorage`
  owns nothing but its root string.

## Validation rules

### Input

- A path is **relative** (an absolute path is refused: the root is the only
  authority) — including a leading `/`.
- `..` is refused (decision 2). `.` is refused too: a path is a name.
- An empty path is refused.
- A symlink whose resolution leaves the root is refused.
- `WriteAll`'s `AMode` is honoured at *create* only (decision 9).
- `ReadAll` over `StorageMaxReadBytes` is refused with a reason naming the
  limit — not truncated.

### Output guarantees

- `AError = ''` exactly when the function returned `True`.
- A failure never leaves a partial file at the destination (decision 5).
- `List` returns names, sorted, with no `.`/`..` entries.
- No descriptor survives a call that returns — the leak gate is the check.

## Error handling

| Situation | Answer |
| --- | --- |
| File absent | `Ok=False`, `AError='no file: <path>'` |
| Path escapes the root | refused, `AError='path leaves the root: <path>'` |
| Path is absolute | refused, `AError='path must be relative: <path>'` |
| `..` in the path | refused, `AError='path may not contain "..": <path>'` |
| Not readable / not writable | `AError` names the errno ('not readable' / 'not writable') |
| Read over the cap | refused, `AError='file is <N> bytes, over the <cap> read limit'` |
| Write fails mid-way | temp deleted, destination untouched, `AError` names the syscall |
| Directory absent (write/append) | `Ok=False` — the caller decides to `EnsureDirectory`; a write does not create parents implicitly |

`EStorageError` exists for a **programming** error only (a nil root, a
`TStorage` used after `Destroy`) — never for an ordinary filesystem condition.

## Testing requirements

Colocated unit tests in `src/storage/Wirthy.Storage.Test.pas` (dotted name,
registered in `tests/WirthyTests.pas`). Every test is hermetic: a `mktemp -d`
under `build/`, removed at teardown.

### Unit tests

- [ ] `AFileInsideTheRootRoundTrips` — `WriteAll` then `ReadAll` gives the bytes.
- [ ] `AMissingFileIsAValueNotAnException` — `Ok=False`, `AError` non-empty, no raise.
- [ ] `AnAbsolutePathIsRefused`
- [ ] `ADotDotPathIsRefused` — `a/../../b` refused, not normalised.
- [ ] `ASymlinkLeavingTheRootIsRefused`
- [ ] `AWriteIsAtomic` — the destination holds the OLD bytes while a temp exists; after `WriteAll` it holds the new ones; no `.tmp.*` survives.
- [ ] `AFailedWriteLeavesThePreviousContent` — point the temp at an unwritable directory; the destination is unchanged.
- [ ] `TheModeIsSetAtCreateAndNotOnRewrite`
- [ ] `AppendAddsToTheEnd`
- [ ] `TheBoundedReaderNeverExceedsMax` — a 1 MiB file read 4 KiB at a time; every call `AWritten <= 4096`; the assembled bytes equal the file.
- [ ] `TheReaderReleasesItsDescriptorAtEof` and `CloseIsIdempotent`
- [ ] `ListReturnsSortedNames`
- [ ] `EnsureDirectoryIsIdempotent`
- [ ] `ReadOverTheCapIsRefusedNamingTheLimit` (build the file with a real 9 MiB write, or a configurable cap for the test — do NOT lower the constant's meaning)
- [ ] `AnUnreadableFileSaysSo` — chmod 000, and the message is `not readable`, not `no file`.

### Integration tests

- [ ] `TestArchitecture` still passes: `src/storage` uses only libraries before
      it (`support`, `log`), never `http`.
- [ ] `make test-leak` is clean: no descriptor and no object survives.

## Performance targets

- **Not** slower than the existing `/static` rows: `TStorageReader` reads the
  same way `TFileBody` does (one `fpRead` per call into the caller's buffer).
  The guard is the existing `/static` rows in `make bench`.
- `ReadAll` allocates exactly one string of the file's size.
- No per-call allocation in the streamed loop.

## Security considerations

- **Path traversal is the whole attack surface**, and decision 1–3 are the
  answer: the root is the only authority; `..` and absolute paths are refused,
  not normalised; a symlink that resolves outside is refused.
- **Mode at create** so a file written by the framework is not world-readable
  by accident (decision 9).
- The atomic write is a **security** measure too: a reader (another process)
  never sees a half-written file.
- `AError` names the **path** and the rule — never the file's content (the
  ConfigStore rule for secrets).

## Success criteria

### Functional

- [ ] Every contract above is implemented.
- [ ] Every named test above exists and passes.
- [ ] `make check` green (tests, leak gate, isolation gates, boot smoke).

### Quality

- [ ] `grep -rn "fpOpen\|TFileStream" src/` outside `src/storage` finds only
      tests and the units this feature has not yet migrated (the FEATURE's
      success metric; the migration of the six callers is a `TODO` phase, not
      v1's first commit).
- [ ] No thread, no lock, no socket in `Wirthy.Storage`.

## Future considerations

- **Migrate the six callers** (`HttpFileBody`, `DeriveFromFile`, `LogCore`,
  `ConfigStore`, `ClusterSupervisor`, `WirthyServer`) onto the service — the
  point of the feature, and a TODO phase of its own.
- **A quota / `MaxBytes`** bound, the way `TCacheStore` has one.
- **`O_DIRECT`** as a per-read option (`DeriveFromFile`'s `--direct` knob) —
  v1 leaves it out; the benchmark knob can stay where it is until the read
  path moves.
- **A per-file lock** for concurrent writers — the v1 ceiling named in
  decision 11.
