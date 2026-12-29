# Component Specification: Storage v2 (the storage service)

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** specced — no code.
**Supersedes:** [`Storage_v1.SPEC.md`](Storage_v1.SPEC.md) — the local-filesystem v1
design, kept as the record of the settled filesystem decisions (paths, atomic
write, the bounded read). v2 changes the **shape** of the contract: a class
becomes an interface, a blob becomes a first-class object, and capabilities
become explicit.

**Unit:** `src/storage/Wirthy.Storage.pas` (index 12, `uses: support, log`).

## Purpose

One contract for **whatever stores bytes** — the local filesystem, a SQLite file,
an S3 bucket, a WebDAV share — with one set of answers to the three questions the
six private copies in the tree answer differently today (a missing path, a
partial write, who closes the descriptor), **plus** an explicit statement of what
a given driver can and cannot do.

The contract is **small on purpose**. Anything a backend cannot do is a
capability it lacks, refused with a reason that names the driver — not an
emulated promise.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **`IStorage` is an interface** (not the v1 class) | Capability negotiation is `Supports()` — the mechanism `src/net` and `src/server` already use for `IResumableProtocol` / `IHttpHooks`. A class cannot be queried for a capability it may not have |
| 2 | **A small core, capabilities as separate interfaces** | The core is the read/write/delete/exists/size verbs, the path rule, and the three restored verbs of decision 19; everything optional is an interface a driver may also implement. No fat interface with holes |
| 3 | **A capability set for introspection** | `Capabilities: TStorageCapabilities` — cheap, testable, and what a driver's `INFO` and a test assert against. The interfaces are the mechanism; the set is the description |
| 4 | **`TBlob` is the one stream object, named for the domain — not for HTTP** | `src/storage` (12) may not use `src/http` (17), so the stream type is storage's own; `src/http` adapts it in one thin wrapper. It mirrors the HTTP body's shape so the adapter *is* thin |
| 5 | **Streaming is the default; materialization is explicit and capped** | A read pulls at most `AMax` into the caller's buffer. A whole-`string` read is `Materialize`, refused over `StorageMaxReadBytes` — never an implicit read of a 2 GB object |
| 6 | **`TBlobWriter` is the streamed write** | The v1 gap: `WriteAll` only took a whole `string`, so a large export or upload had to hold it all |
| 7 | **Paths are keys, and the root bounds them** (v1 decisions 1–4) | A key resolving outside the root is **refused**, never normalised; `..` refused; a symlink leaving the root refused; a missing key is a **value** (`False` + reason), never an exception |
| 8 | **Write is atomic where the driver can be — and the capability says so** | Local FS: temp + `Rename`. SQLite: one transaction. S3: **not** — `scAtomicWrite` is absent and the call is refused or degraded with a reason. `scWrite` ≠ `scAtomicWrite` |
| 9 | **Rename is split from *atomic* rename** | `scRename` = the operation exists (S3 composes it from `x-amz-copy-source` + delete; R2 and MinIO support both; WebDAV has a native `MOVE`). `scAtomicRename` = no observable intermediate — true only for local FS and SQLite |
| 10 | **Locking is on exact keys only** | `IStorageLock.Acquire(key)` / `Release(key)`. No directory or prefix locks, so `List`/`Glob` is **not** protected from a concurrent writer and the SPEC says so rather than implying otherwise |
| 11 | **Fuzzy matching is subsequence-with-score** | A key matches when its characters appear in order, scored on tightness and anchors (the fzf sense). Edit distance is out: it needs a threshold, costs a matrix per candidate and returns near-misses |
| 12 | **A listing index belongs to the slow drivers only** | S3 pages `ListObjectsV2` (1000 keys, one round trip per page) and needs a local mirror; WebDAV's `PROPFIND` is one request per collection. The **local FS needs no index** (a `readdir` is microseconds) and SQLite *is* an index. So no core index, no inotify, no staleness rule in the contract |
| 13 | **Content search is tabled** (`scSearch` reserved) | The capability name exists so the enum does not churn later; nothing implements it in v1 of this contract |
| 14 | **Compression is a driver capability, not a store feature** | `scCompression`: the driver may store compressed bytes and record it. No backend compresses for you. Compressed blobs are whole-object — no byte ranges — so it is opt-in per blob and the plaintext size goes in the metadata |
| 15 | **The one-way rule holds** | `src/storage` (12) uses `support`, `log`, `cache` (the SQLite binding lives there), `async`, `net` — and never `http` (17), `database`, `session`, `view` or `server` |
| 16 | **`uses: support, log` at the v1 boundary; the SQLite driver may use the binding in `src/cache`** | `Wirthy.Sqlite.pas` is index 9, below storage, and `SQLITE_ENABLE_FTS5` is already compiled in — the driver needs no new dependency |
| 17 | **A driver is a unit, not a new library** — unless it must reach above the ladder | The local and SQLite drivers live in `src/storage`. A driver that needs an HTTP client (S3) is a **separate library above `http`** in `WIRTHY_LIBS`, because storage may not import `src/http` |
| 18 | **A driver is created by a factory FUNCTION, bounded by a `TStorageRoot`** | The contract is an interface, so the caller never holds the concrete class. `LocalStorage(ARoot): IStorage` / `SqliteStorage(APath): IStorage`. The interface's reference count owns the driver, so the "never `Free` through an interface" hazard cannot occur — there is no `Free` to call. `TStorageRoot` is carried forward from v1 unchanged (decision 7 depends on it) |
| 19 | **`Rename`, `EnsureDirectory` and `Append` are core verbs** | v2's capability enum named `scRename`, `scDirectories` and `scAppend` while the contract declared no way to call them; v1 had `EnsureDirectory` and `Append`. `Append` is a core verb and NOT a `TBlobWriter` mode: v1 decision 6 says append must not be atomic-renamed, and a writer carries Commit-then-rename semantics — folding it in would make the non-atomic path the exception inside the atomic one. It is the `LogCore` sink's shape: create if absent, seek to end, write |
| 20 | **`TBlob` reports WHY a pull failed through `Error: string`** | `Produce` keeps the `TBlobState` return so the HTTP bridge stays one thin function (`TBodyProduce`'s shape is unchanged); the reason travels on the object, read after `sbError`, valid until `Close`. A missing key is `sbError` with `Error = 'no file: <key>'` — the same text `ReadAll` gives. An `out AError` on `Produce` would have changed the signature the adapter mirrors |
| 21 | **`AMode` is the create-time permission mode; `0` means `StorageDefaultMode` (`0644`)** | As v1 decision 9: honoured when the key is created, never applied to an existing key. `0` is accepted as "the default" rather than refused, so a caller that does not care about the mode passes nothing |
| 22 | **`TBlob` is a Blob-style HANDLE, not a value record; the content type lives on `TStorageMeta`** | A JS `Blob` is a handle too: immutable bytes, `size`, a stream, a whole-value read — not the bytes in memory. `TBlob` mirrors it: `Size` / `Produce` (the stream) / `Materialize` (opt-in, capped) / `Close`. It carries **no** content type, because the stream handle should not answer a naming question, and because the local filesystem stores no MIME at all. `TStorageMeta.ContentType` is the driver's own knowledge (S3 `Content-Type`, a SQLite meta column), `''` when the driver has none — **never guessed from a key's extension**. The caller (an HTTP route) decides the type, as `HttpFileBody` does today |

## Contracts

```pascal
unit Wirthy.Storage;

type
  { THE ONE STREAM STATE. sbMore: call again. sbDone: finished. sbError: stop,
    the reason is the driver's. Deliberately NOT Wirthy.HttpResponse.TBodyState:
    src/storage is 12 and src/http is 17, so that edge is forbidden. There is no
    bsNotReady - a storage driver is BLOCKING (below), so it has nothing to park on. }
  TBlobState = (sbMore, sbDone, sbError);

  { Pull at most AMax bytes. Same signature shape as TBodyProduce. }
  TBlobProduce = function(ABuf: PByte; AMax: Integer;
    out AWritten: Integer): TBlobState of object;

  { THE ROOT a key is resolved against (v1 decision 1, carried forward by
    decision 18). A record over a string so a caller can pass one by value and a
    test can build it without a service. }
  TStorageRoot = record
    Path: string;          { absolute; empty means "no root" - tests only, and
                             the driver refuses it unless AllowNoRoot is set }
    AllowNoRoot: Boolean;
  end;

  { ONE BLOB: a HANDLE to immutable bytes under one key - the JS Blob model, not
    a value record (decision 22). It holds NO bytes and NO content type: Size,
    Produce (the stream) and Materialize (the whole-value read) are the three
    questions, Close releases the descriptor. The descriptor (or the driver's
    equivalent) is opened by OpenBlob and released at EOF, at the first error,
    or on Close - whichever first, idempotently. Metadata, including the
    content type, is TStorageMeta behind IStorageMeta.Stat. }
  TBlob = class
  public
    { True when the driver knows the size - it becomes Content-Length. }
    function Size(out ALength: Int64): Boolean;
    { The bounded pull. }
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBlobState;
    function AsProduce: TBlobProduce;
    { WHY the pull failed (decision 20). '' until a Produce returns sbError;
      valid until Close. A missing key reads 'no file: <key>'. }
    function Error: string;
    { OPT-IN and CAPPED. Refused over StorageMaxReadBytes, with a reason that
      names the limit - never truncated, never implicit. }
    function Materialize(out AData: string; out AError: string): Boolean;
    procedure Close;
  end;

  { ONE STREAMED WRITE: bytes in chunks, then Commit (atomic where the driver
    can be) or Abort (the temp is discarded). }
  TBlobWriter = class
  public
    function Write(const ABuf: PByte; ALen: Integer;
      out AError: string): Boolean;
    function Commit(out AError: string): Boolean;
    procedure Abort;
  end;

  { WHAT A DRIVER CAN DO. Introspection only - the interfaces below are the
    mechanism; this set is what a test and a driver's INFO read. }
  TStorageCapability = (
    scRead, scWrite, scStreamWrite, scList, scGlob, scMetadata,
    scDirectories, scRename, scAtomicRename, scAtomicWrite, scAppend,
    scLock, scCompression, scSearch);
  TStorageCapabilities = set of TStorageCapability;

  TStorageMeta = record
    Size: Int64;
    MtimeMs: Int64;
    Mode: Cardinal;
    { The driver's OWN content type, when it stores one (S3's Content-Type, a
      SQLite meta column). '' when the driver has none - the local filesystem
      stores no MIME. NEVER guessed from the key's extension: that is a naming
      convention, and the caller (a route) decides it (decision 22). }
    ContentType: string;
    ETag: string;          { the driver's identity for the bytes, when it has one }
    Extra: TSerializable;  { driver-specific metadata - arbitrary per key }
  end;

  { THE CORE: the verbs every driver implements, plus a bounded read.
    AMode is the CREATE-TIME PERMISSION MODE (decision 21); 0 means
    StorageDefaultMode. It is never applied to an existing key (v1 decision 9). }
  IStorage = interface
    ['{B2D6E9A1-4C7F-4F30-9A18-6E5D2C3B7A90}']
    function Capabilities: TStorageCapabilities;
    { THE KEY RULE, exposed so a caller (and a test) can ask why a key was
      refused without doing any I/O. '' when accepted. }
    function Refuse(const AKey: string): string;
    function Exists(const AKey: string): Boolean;
    function SizeOf(const AKey: string; out ASize: Int64;
      out AError: string): Boolean;
    function ReadAll(const AKey: string; out AData: string;
      out AError: string): Boolean;
    { Nil when the key is refused; a missing key surfaces on the first Produce,
      with TBlob.Error = 'no file: <key>' (decision 20). }
    function OpenBlob(const AKey: string): TBlob;
    { Nil when the key is refused or the driver cannot stream-write. }
    function OpenWrite(const AKey: string; AMode: Cardinal): TBlobWriter;
    function WriteAll(const AKey, AData: string; AMode: Cardinal;
      out AError: string): Boolean;
    function Delete(const AKey: string; out AError: string): Boolean;
    { RENAME (decision 19). Atomic only where scAtomicRename is set; a driver
      without it still implements the verb and says so in Capabilities. }
    function Rename(const AFrom, ATo: string; out AError: string): Boolean;
    { Idempotent (v1 decision 12). The only way a directory is created. }
    function EnsureDirectory(const AKey: string; out AError: string): Boolean;
    { APPEND (decision 19): create if absent, seek to end, write. NOT atomic -
      it is the LogCore sink's shape (v1 decision 6). }
    function Append(const AKey, AData: string; out AError: string): Boolean;
  end;

  { OPTIONAL CAPABILITIES - asked for with Supports(IStorageList, L).
    EVERY interface here carries a GUID: FPC refuses `Supports(I, ...)` on an
    interface without one ("Interface type has no valid GUID"), and Supports is
    the whole negotiation mechanism (decision 1). }
  IStorageList = interface
    ['{C4E7A2B3-1D58-4A69-9F03-7B2E6D1C8A44}']
    { KEYS, not bare names - the same thing Glob returns, so a caller can hand
      an element straight back to ReadAll without re-attaching the prefix. }
    function List(const APrefix: string; out AKeys: TStringArray;
      out AError: string): Boolean;
    { A glob over keys. The pattern language is the driver's, bounded and
      documented; a driver may refuse a pattern it cannot evaluate. }
    function Glob(const APattern: string; out AKeys: TStringArray;
      out AError: string): Boolean;
  end;

  IStorageMeta = interface
    ['{D9A1F5C7-3E42-4B8D-A61C-5F0B2E7D9C31}']
    function Stat(const AKey: string; out AMeta: TStorageMeta;
      out AError: string): Boolean;
  end;

  { EXACT-KEY LOCKING ONLY. Not a directory lock, not a prefix lock. }
  IStorageLock = interface
    ['{E2B8C6D4-7A19-4F35-8C02-9D4E1B6A7F58}']
    function Acquire(const AKey: string; AWaitMs: Integer;
      out AError: string): Boolean;
    procedure Release(const AKey: string);
  end;

  { RESERVED - tabled. Named now so the capability enum does not churn later. }
  IStorageSearch = interface
    ['{F5C3D9E1-6B27-4A84-9E15-2C7D0F3B8A62}']
    function Search(const AQuery: string; out AHits: TStringArray;
      out AError: string): Boolean;
  end;

const
  { The whole-blob cap for Materialize / ReadAll. 8 MiB: a config file or a JSON
    blob, not a download. A larger blob goes through TBlob.Produce. }
  StorageMaxReadBytes = 8 * 1024 * 1024;
  { The create-time permission mode when the caller passes AMode = 0
    (decision 21). Not world-writable, and not world-readable either. }
  StorageDefaultMode = &644;

{ THE DRIVERS (decision 18). A factory function returns the interface, so the
  caller never holds - and therefore never frees - the concrete class. The
  interface's reference count owns the driver. }
function LocalStorage(const ARoot: TStorageRoot): IStorage;
function SqliteStorage(const APath: string): IStorage;
```

### The HTTP bridge — one file, in `src/http`

`src/http` (17) may use `src/storage` (12), so the adapter lives there and the
edge stays legal:

```pascal
{ src/http/Wirthy.HttpBlob.pas — the WHOLE of the coupling. }
function BlobBody(const B: TBlob): TBodyProduce;
procedure PipeBlob(var R: TResponse; const B: TBlob);
```

`sbMore → bsMore`, `sbDone → bsDone`, `sbError → bsError`; `bsNotReady` is never
produced. A blob that knows its size supplies `TBodyLength`, so it gets
`Content-Length` rather than chunked framing. This replaces
`HttpFileBody.TFileBody`.

**Upload:** the request body streams into `OpenWrite`, a chunk at a time, with
`Commit` at the end — a 100 MB upload never becomes a 100 MB string.

## Drivers and their capabilities

| capability | local FS (`LocalStorage`) | SQLite (`SqliteStorage`) | S3 | WebDAV |
| --- | :--: | :--: | :--: | :--: |
| read, write, stream write, list, glob | ✔ | ✔ | ✔ (list = driver index) | ✔ |
| metadata | ✔ mode/size/mtime (`ContentType` = `''` — no MIME on disk) | ✔ + arbitrary JSON (`ContentType` from a meta column) | ✔ `x-amz-meta-*`, `Content-Type`, etag | ✔ PROPFIND |
| directories | ✔ | ✔ (a convention row) | ✘ (prefix only) | ✔ `MKCOL` |
| rename / move | ✔ | ✔ | ✔ composed: copy + delete | ✔ native `MOVE` |
| **atomic** rename | ✔ | ✔ (one transaction) | ✘ | ✘ |
| atomic write | ✔ (temp + rename) | ✔ (one transaction) | ✘ | ✘ (PUT in place) |
| append | ✔ (the `LogCore` shape) | ✔ (row rewrite — size ceiling) | ✘ (immutable) | ✘ |
| exact-key lock | ✔ | ✔ (transaction) | ✘ (conditional put via etag) | ✔ `LOCK`/`UNLOCK` |
| compression | ✔ (`.gz` or a marker) | ✔ (a flag column) | ✔ (`Content-Encoding` metadata) | ✔ |
| content search | ✘ (tabled) | ✘ (FTS5 exists, tabled) | ✘ | ✘ |

Two consequences the table states rather than hides:

- **`scAtomicWrite` is false for S3 and WebDAV.** A `PUT` replaces in place; there
  is no rename-over. A caller that needs "never a partial read" must know.
- **An S3 rename is two calls** — `CopyObject` (or `UploadPartCopy` past the 5 GiB
  single-part limit) then `DeleteObject` — with a window in which both keys exist.
  R2 and MinIO both support `x-amz-copy-source`; AWS does too. The copy is
  server-side, so the bandwidth cost is the store's, not the client's.

### The drivers

| driver | where | notes |
| --- | --- | --- |
| **Local FS** | `src/storage` | the v1 design: root-bounded keys, temp + rename, `fstat` length, bounded read |
| **SQLite** | `src/storage` | one file is the store; a `files(path PK, data, size, mtime_ms, mode, is_dir, meta)` table (sqlar-shaped). Listing, glob and metadata are SQL. `Wirthy.Sqlite` (index 9) and `SQLITE_ENABLE_FTS5` are already in the tree. **One serialized writer** (`Wirthy.SqliteDb`'s shape) — the per-driver locking exception to v1 decision 11 |
| **S3 / R2 / MinIO** | **a separate library above `http`** | SigV4 over the vendor's S3 API; `x-amz-copy-source` for rename; `Content-Encoding` for the compression flag. Needs an HTTP client, so it cannot live in `src/storage` (index 12 cannot reach index 17) |
| **WebDAV** | a separate library above `http` | `PROPFIND`, `MKCOL`, `MOVE`, `COPY`, `LOCK`; PUT in place, so no atomic write |

The SQLite driver's unique value: **listing, glob** (`WHERE path GLOB ?`),
**subsequence fuzzy search** over an in-memory key list, **arbitrary per-key
metadata** (`meta` JSON), and **atomic-by-transaction** writes. It is also the
in-memory-ish double that lets session/auth/view tests never touch a disk.

## Architecture

- **Owns:** the key rule and its refusals; the blob and writer lifetimes; the
  capability model; the driver matrix.
- **Needs:** `support` (`TSlice`, `TSerializable`), `log`, and for the SQLite
  driver the `Wirthy.Sqlite` binding in `src/cache` (index 9).
- **Side effects:** creates, writes, renames and deletes bytes. No global state,
  no thread.
- **Blocking.** A driver is blocking by decision; a caller on the reactor
  **must** offload (`src/work`) unless the read is a page-cached local one.

## Error handling

- `AError = ''` exactly when a call returned `True`.
- A refused key names the rule (`path leaves the root: …`, `path may not contain
  "..": …`, `key must be relative: …`).
- An operation a driver does not have is refused with a reason that names the
  driver and the capability — never silently ignored, never emulated without its
  guarantee being stated.
- A missing key is `False` + a reason (the `TDbClient.Open(out AError)` idiom).
- A missing key on `OpenBlob` is not visible until the first `Produce`: it
  returns `sbError` and `TBlob.Error` reads `'no file: <key>'` (decision 20).
- An append to a key inside a directory that does not exist fails with the
  directory named — a write never creates parents implicitly (v1 rule).
- `EStorageError` is for a **programming** error only (a nil driver, use after
  `Destroy`) — never for an ordinary storage condition.

## Testing requirements

Colocated in `src/storage/*.Test.pas`, registered in `tests/WirthyTests.pas`.

- [ ] Every v1 test that still applies (`AFileInsideTheRootRoundTrips`,
      `AMissingFileIsAValueNotAnException`, `AnAbsolutePathIsRefused`,
      `ADotDotPathIsRefused`, `ASymlinkLeavingTheRootIsRefused`, `AWriteIsAtomic`,
      `TheBoundedReaderNeverExceedsMax`, `ReadOverTheCapIsRefusedNamingTheLimit`).
- [ ] `CapabilitiesMatchTheDriver` — the local driver's set, and a driver without
      `scAtomicWrite` refuses rather than pretends.
- [ ] `ABlobNeverExceedsMax` — a 1 MiB blob read 4 KiB at a time.
- [ ] `MaterializeIsRefusedOverTheCap` — and names the limit.
- [ ] `AStreamedWriteCommitsOrAborts` — abort leaves the previous bytes.
- [ ] `TheExactKeyLockIsPerKey` — a lock on `a` does not block `b`; and a
      `List` is documented as not lock-protected.
- [ ] `ASupportsQueryNamesTheMissingCapability` — `Supports(IStorageLock, …)` is
      False on a driver that has none.
- [ ] SQLite driver: a round trip, a glob, a metadata round trip, and a
      transaction rollback leaves the prior bytes.
- [ ] `RenameMovesAKey` and `EnsureDirectoryIsIdempotent` — the two verbs restored
      by decision 19, on both in-tree drivers.
- [ ] `AppendAddsToTheEnd` — create-if-absent then append, and the appended bytes
      are at the end, not over the top (decision 19).
- [ ] `ABlobReportsWhyAPullFailed` — a missing key is `sbError` with
      `Error = 'no file: <key>'` (decision 20).
- [ ] `ModeIsSetAtCreateOnly` — a file created with `AMode = 0` gets
      `StorageDefaultMode`, and a rewrite of an existing file does not change its
      mode (decision 21).
- [ ] `StatReportsTheContentTypeTheDriverKnows` — a SQLite driver returns the
      type stored in its meta column; the local driver returns `''` and does NOT
      invent one from the key's extension (decision 22).
- [ ] `TestArchitecture` green: `src/storage` never uses `http`.
- [ ] `make test-leak` clean: no blob, writer or statement survives.

## Performance targets

- The local read path is **not slower** than the `/static` rows in the existing
  benchmark (`TBlob.Produce` does one `fpRead` per call, as `TFileBody` does).
- `Materialize` allocates exactly one string of the blob's size.
- No allocation per `Produce` call.

## Security considerations

- **Key traversal is the whole attack surface** and the v1 rule is the answer: a
  root bounds every key; `..` and absolute keys are refused, not normalised; a
  symlink that resolves outside is refused.
- **Decompression bombs**: a compressed blob's plaintext size is bounded by the
  recorded metadata and by `StorageMaxReadBytes` for `Materialize`.
- **`AError` names the key and the rule — never the bytes** (the ConfigStore
  rule for secrets).
- **A lock is not a security boundary** — it is an exact-key mutual exclusion,
  not an authorisation.

## Success criteria

- [ ] Every contract is implemented for the local driver and the SQLite driver.
- [ ] Every named test exists and passes; `make check` green.
- [ ] No driver claims a capability it does not have (the matrix is the test).
- [ ] `grep -rn "fpOpen\|TFileStream" src/` outside `src/storage` finds only the
      units the migration phase has not yet moved.

## Future considerations

- **Content search** (`IStorageSearch`): FTS5 for the SQLite driver, a bounded
  line scanner for the local one (offloaded). Tabled; the name is reserved.
- **Migrate the six callers** (`HttpFileBody`, `DeriveFromFile`, `LogCore`,
  `ConfigStore`, `ClusterSupervisor`, `WirthyServer`) onto the service.
- **A quota / `MaxBytes`** bound, the way `TCacheStore` has one.
- **`O_DIRECT`** as a per-read option (`DeriveFromFile`'s `--direct` knob).
- **A listing index for the slow drivers** (S3, WebDAV) — driver-private, not in
  this contract.
- **Byte ranges** (a Blob-style `slice`): `TBlob` reads from byte 0 today, and
  decision 14 already says a compressed blob is whole-object with no ranges. The
  local driver needs one `fpLSeek` and S3 a `Range` header, so it is cheap — but
  it was never specced and nothing needs it yet. Add it to `OpenBlob` (or a
  `TBlob` method) when the first caller wants a range, rather than guessing the
  shape now.
- **Serve-time content type**: decision 22 keeps MIME out of the driver, so an
  app that serves blobs over HTTP needs its own key→type table (a route
  declaration, or a small map in `src/http`). Worth its own unit if more than
  one caller ends up writing one.
