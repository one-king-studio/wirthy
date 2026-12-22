# Component Specification: Cache v1

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

Three units and one gate.

- **`src/cache/Wirthy.CacheStore.pas` — the store.** Byte keys, byte values,
  TTL, a memory bound, and a bounded expiry sweep. Pure: no socket, no reactor, no
  thread, and a clock the caller supplies. A store test is a unit test.
- **`src/cache/Wirthy.CacheProtocol.pas` — the RESP driver.** The
  `IConnectionProtocol` implementation and the command dispatch: bytes in, argv
  out, reply bytes out. It owns connections; it owns no data.
- **`src/cache/Wirthy.CacheWorker.pas` — the deployment.** An `IClusterWorker`
  that puts a `TReactorCore`, a `TCacheStore` and a cache protocol factory
  together, so a cache clusters without `src/http`.

`src/cache` is index 9 in `wirthy.mk`'s order and may use `async`, `support`,
`net`, `container`, `work`, `config`, `log`, `events` and `cluster`.

**The codec is not rewritten.** `src/support/Wirthy.Resp.pas` already decodes and
encodes complete RESP3 (and RESP2 emission) over `TSerializable`, with
`drNeedMore`/`drError` returned rather than raised. That unit's own header says
where the boundary is: *"No socket, no connection state, no command dispatch -
those belong to the cache's protocol driver."* This spec builds exactly that
thing and nothing of the codec.

## Settled decisions

Read this table first; everything below defends it.

| # | Decision | Value |
| --- | --- | --- |
| 1 | Command surface | **20 commands**, listed in *The command surface*. No other command is recognised; an unknown one is a clean error, not a close. |
| 2 | Data type | **Byte strings only.** Keys and values are `TSlice` — binary-safe, no encoding, no NUL termination. |
| 3 | Store shape | One open-chained hash table. Each entry is **one `GetMem` block** (record + key bytes + value bytes). |
| 4 | Expiry | Absolute **monotonic milliseconds** from an injected clock. Lazy on every read path, plus a **bounded rotating sweep** of buckets per turn. No thread, no timer wheel. |
| 5 | Bound | `MaxBytes` (default 64 MiB) **shared by every worker**, enforced by an atomic reserve-then-commit on the projected delta. When the global budget is full, eviction runs (see 14-16) and a write that still cannot fit is refused with `-OOM` — store unchanged on refusal. |
| 6 | Value/key limits | `MaxKeyBytes` default **512 B**. Values up to **1 MiB** in memory; **larger values are a SQLite BLOB** (see 17). The input buffer cap stays derived from the largest in-memory value — it is *not* sized for BLOBs, which stream. |
| 7 | Threading | **One reactor thread per worker, and one worker per key.** A key's hash fixes its owning worker, so every key is single-threaded: no lock, no critical section, and `INCR` is atomic because nobody else touches that key. A lock in `src/cache` is still a spec violation. |
| 8 | Reply version | A new connection speaks **RESP2**; `HELLO 3` switches it to RESP3; `HELLO 2` switches back. |
| 9 | Reply-then-close | The driver returns `paClose` with pending output and relies on **`TReactorCore` honouring it** — a named prerequisite (P1). |
| 10 | Pipelining | At most **64 commands per `OnData`** and one output cap per turn; the remainder stays buffered and drains on the next `OnData(SliceEmpty)` — prerequisite P2. |
| 11 | Arena | One **fixed-capacity** arena per connection, `Reset` after every command. Never growable — a grow relocates the block and dangles pointers already stored in the value graph. |
| 12 | Bind address | Loopback by default; exposing the cache is opt-in — prerequisite P3. |
| 13 | `redis_version` in `INFO` | **Not reported.** A version we are not is a lie that makes clients feature-detect wrong. |
| 14 | Sharding | **64-bit non-cryptographic hash** of the key: **FNV-1a 64 followed by an avalanche finalizer** (MurmurHash3 `fmix64`) — see *Sharding* §1 for the measurement that makes the finalizer required, not decoration. The top bits pick the **owning worker**; the low bits mask pick the bucket. Deterministic from the key and the worker count, so no ring and no rebalancing. |
| 15 | Memory model | **Each worker owns its heap** (today's `GetMem` per entry) — no shared mapping, because only the owner reads a key. What is shared is the **budget**: one global atomic byte counter. |
| 16 | Eviction | **Shared, and a waterfall — not a request/reply.** A write over budget evicts from **itself first**; if that is not enough it sets the shared `TrimRequested` flag and refuses (`-OOM`). Every worker's `OnTurn` trims its own **sampled LRU** until the counter is back under a low-water mark. `allkeys-lru`; never evict the key being written; expired keys are reclaimed first. |
| 17 | Storage modes | **Three: memory, disk, hybrid.** Disk is **SQLite (WAL)** — vendored amalgamation, a direct binding like hildi's `HildiSQLITE` ([hildi](https://github.com/one-king-studio/hildi)), `PRAGMA journal_mode=WAL`, BLOB columns. Hybrid keeps the hot tier in RAM and SQLite as the source of truth; RAM evicts **to disk**, not to nowhere. |
| 18 | Big values | A value over the in-memory cap is stored as a **SQLite BLOB** and is **streamed**, never decoded into the per-connection arena. The arena stays small. |
| 19 | Queue | **Not part of the cache.** `src/queue` is a separate library above `cache`; the cache stays best-effort and evictable, the queue owns durability and ack/redelivery. |

## Requirements

### Functional

- [ ] The store holds byte keys and byte values, binary-safe in both.
- [ ] The 20 commands of *The command surface* behave as specified, including
      the exact error strings.
- [ ] An expired key is **indistinguishable from a missing key** on `GET`,
      `EXISTS`, `TTL`, `PTTL` and `DEL` the instant its deadline passes —
      without waiting for the sweep.
- [ ] `SET` options `EX`, `PX`, `NX`, `XX`; every invalid combination is a
      `-ERR syntax error` that leaves the connection open and in sync.
- [ ] `INCR`/`DECR`/`INCRBY`/`DECRBY` refuse a non-integer value and refuse
      Int64 overflow, and **preserve the key's TTL**.
- [ ] A write that would exceed `MaxBytes` is refused with `-OOM` and the store
      is **byte-for-byte unchanged**.
- [ ] `HELLO 3` switches the connection to RESP3; a miss then replies `_\r\n`
      instead of `$-1\r\n`.
- [ ] `QUIT` and `CLOSE` (fatal protocol error) deliver their reply **before**
      the socket closes.
- [ ] A malformed frame, an oversized input buffer, a non-string command
      argument, or an arena exhaustion each answer with an error and **close**.
- [ ] A command that is merely unknown, mis-arity'd, syntactically bad, OOM,
      or non-integer leaves the connection **open and aligned** on the next
      command boundary.
- [ ] Every error string built from client bytes is sanitised (see *Security*):
      a command name containing CRLF cannot forge a second reply.
- [ ] The cache runs as an `IClusterWorker`, and the isolation gate proves the
      closure contains no `src/http` and no `src/server`.
- [ ] The store is mutated on the reactor thread only. No lock anywhere in
      `src/cache`.

### Non-Functional

- [ ] **A `GET` hit allocates nothing**: the reply encodes a view over the
      store's own value bytes (prerequisite P4), so no copy of the value is
      made.
- [ ] `DBSIZE`, `GET`, `SET`, `DEL`, `EXISTS`, `TTL` are **O(1)**. No command
      is O(n) in the key count.
- [ ] Work per turn is bounded: ≤ 64 commands, ≤ `MaxOutputBytes` of reply, and
      ≤ `SweepBucketsPerTurn` buckets swept, per connection per turn.
- [ ] Buffers shrink back: a connection whose input and output are empty
      releases anything above the retain threshold (`CacheRetainBytes`), so an
      idle connection does not hold 64 KiB it once needed.
- [ ] No exception crosses `IConnectionProtocol`; an unexpected one becomes
      `-ERR internal error`, a log record, a counter, and a close.
- [ ] `make check` green, leak gate included. The store's `GetMem` blocks are
      freed in `Destroy`, `Del`, `FlushAll` and expiry.
- [ ] Linux (`csReusePort` cluster) and macOS (`csSharedFd`).

## Contracts & Interfaces

> Types only. The implementer decides every body.

### The store — `Wirthy.CacheStore.pas`

```pascal
unit Wirthy.CacheStore;

interface

uses
  SysUtils, Wirthy.Slice;

const
  { 64 MiB. Sized for an in-process cache in front of a database, not for a
    dataset. An operator raises it; nothing can unbound it. }
  CacheDefaultMaxBytes = 64 * 1024 * 1024;
  { 1 MiB. A session, a rendered fragment, a page of JSON, a small image - and
    the number the protocol's input and output caps are DERIVED from (decisions
    6 and 18). Larger values are a SQLite BLOB, streamed, never in the arena. }
  CacheDefaultMaxValueBytes = 1024 * 1024;
  CacheDefaultMaxKeyBytes = 512;
  { Buckets checked for expiry per Sweep call. 16 of a 4096-bucket table is a
    1/256 pass per turn: a key is reclaimed within a few hundred turns of
    expiry if nobody reads it, and a turn never stalls. }
  CacheDefaultSweepBucketsPerTurn = 16;
  { A bucket count is always a power of two, so the modulo is a mask. }
  CacheMinBuckets = 16;
  { Load factor as a shift: grow when Count > Buckets * 3 div 4. }
  CacheGrowNumerator = 3;
  CacheGrowDenominator = 4;

type
  { MONOTONIC MILLISECONDS, and injectable. Not a wall clock: a TTL must not be
    affected by an NTP step. Not GetTickCount64 directly: a test that expires a
    key must not sleep. }
  TCacheClockMs = function: Int64 of object;

  { A store with NO BOUND IS NOT A CONFIGURATION. A zero field takes the
    default; there is no way to say "unlimited". }
  TCacheStoreConfig = record
    MaxBytes: PtrUInt;
    MaxValueBytes: PtrUInt;
    MaxKeyBytes: PtrUInt;
    SweepBucketsPerTurn: Integer;
  end;

  { Why a write did not happen. srNotSet is NX/XX declining - NOT an error, and
    the command answers $-1/nil for it, exactly as Redis does. }
  TCacheSetResult = (
    srOk,
    srNotSet,          { NX on an existing key, or XX on a missing one }
    srOutOfMemory,     { the projected delta would exceed MaxBytes }
    srValueTooLarge,   { beyond MaxValueBytes }
    srKeyTooLarge);    { beyond MaxKeyBytes }

  { A counter write. Separate from TCacheSetResult because its failures are
    different: a non-integer value is the client's fault, and overflow is not
    memory pressure. }
  TCacheIncrResult = (
    irOk,
    irNotANumber,      { the stored bytes are not a base-10 Int64 }
    irOverflow,        { the result does not fit an Int64 }
    irOutOfMemory,
    irKeyTooLarge);

  { An argument the store takes from a command. A SLICE, never a string: a
    command's argv lives in the connection's arena and the store copies what it
    must keep. }
  TCacheKeyValue = record
    Key: TSlice;
    Value: TSlice;
  end;

  { Counters an operator reads. Int64 because they are cumulative. }
  TCacheStats = record
    CommandsProcessed: Int64;
    KeyspaceHits: Int64;
    KeyspaceMisses: Int64;
    ExpiredKeys: Int64;        { reclaimed lazily OR by the sweep }
    SweptKeys: Int64;          { the sweep's share of ExpiredKeys }
    RejectedWrites: Int64;     { srOutOfMemory refusals }
    Rehashes: Int64;
  end;

  { THE STORE. One instance per reactor thread, shared by every connection on
    it.

    THREADING: not thread-safe, and not pretending to be. Every method must be
    called on the thread that owns the reactor. That is what removes every lock
    from the hot path, and it is the design - not an omission.

    OWNERSHIP: a value returned as a TSlice points INTO the store's own block.
    It is valid until the next mutation of that key (or of the store). The
    protocol driver encodes it inside the same call, which is why a GET hit
    needs no copy. }
  TCacheStore = class
  public
    { AClock nil means GetTickCount64. The store never calls the wall clock. }
    constructor Create(const AConfig: TCacheStoreConfig;
      AClock: TCacheClockMs = nil);
    destructor Destroy; override;

    { O(1). False for a missing OR expired key - the two are the same answer.
      AValue points into the store and is valid until the next mutation. }
    function Get(const AKey: TSlice; out AValue: TSlice): Boolean;

    { O(1). AExpireAtMs is an ABSOLUTE monotonic deadline, 0 for none.
      AOverwrite must already have been decided by the caller (NX/XX), and
      byte-for-byte identical replacement must be a no-op that allocates
      nothing. Atomic: on any refusal, nothing is changed. }
    function SetValue(const AKey, AValue: TSlice; AExpireAtMs: Int64;
      AOnlyIfAbsent, AOnlyIfPresent: Boolean): TCacheSetResult;

    { O(1). True when a key was removed - including an already-expired one,
      which counts as removed. }
    function Del(const AKey: TSlice): Boolean;
    function Exists(const AKey: TSlice): Boolean;

    { -2 missing/expired, -1 present with no TTL, else milliseconds remaining
      (never 0 for a live key: a deadline that has passed is missing). }
    function TtlMs(const AKey: TSlice): Int64;

    { Sets or clears the deadline. False when the key is missing.
      ADeadlineMs <= NowMs deletes the key and returns True, matching Redis's
      `EXPIRE key 0`. }
    function SetDeadline(const AKey: TSlice; ADeadlineMs: Int64): Boolean;
    function Persist(const AKey: TSlice): Boolean;

    { Read-modify-write of a base-10 Int64, preserving the TTL. ADelta is
      pre-signed: DECR is IncrBy(-1). Refuses non-integers and overflow without
      changing the key - which is the whole point of doing it inside the store
      rather than as GET+SET in the driver. }
    function IncrBy(const AKey: TSlice; ADelta: Int64;
      out ANewValue: Int64): TCacheIncrResult;

    { Reclaim up to ASweepBucketsPerTurn buckets, continuing from a rotating
      cursor. Returns how many keys were removed. Called once per turn; O(1)
      amortised, bounded worst case. }
    function Sweep: Integer;

    procedure FlushAll;

    { The store's own clock, so a caller and the store cannot disagree about
      "now" inside one command. }
    function NowMs: Int64;
    function ExpireAtMs(AFromNowMs: Int64): Int64;

    property Count: Integer read FCount;
    property BytesUsed: PtrUInt read FBytesUsed;
    property MaxBytes: PtrUInt read FMaxBytes;
    property Stats: TCacheStats read FStats;
  end;

function DefaultCacheStoreConfig: TCacheStoreConfig;
```

### The driver — `Wirthy.CacheProtocol.pas`

```pascal
unit Wirthy.CacheProtocol;

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Resp,
  Wirthy.NetProtocol, Wirthy.CacheStore;

const
  { THE OUTPUT CAP IS DERIVED, not a constant: `MaxOutputBytes` and
    `MaxBufferedCommandBytes` are both set to `MaxValueBytes +
    CacheCommandOverhead` by DefaultCacheProtocolConfig, because a single reply
    is at most MaxValueBytes + a small header. A constant would either be too
    small for a 1 MiB value (the bug that was fixed) or too big for a store
    configured with a small cap. }
  { Commands served per OnData call before the reactor is handed control back.
    Bounds a pipelining client's share of a turn. }
  CacheMaxCommandsPerTurn = 64;
  { Shell of a command: `*N`, `$len` per argument, CRLFs, the verb. A 5-argument
    SET with a max-value payload is ~= MaxValueBytes + 64 bytes. }
  CacheCommandOverhead = 1024;

type
  TCacheProtocolConfig = record
    { SHARED, not owned. Every connection on the thread points at the same
      store, and the store outlives every protocol. }
    Store: TCacheStore;
    { DERIVED from the store's MaxValueBytes by DefaultCacheProtocolConfig, so
      it cannot be configured too small. A field only so a test can shrink it. }
    MaxBufferedCommandBytes: PtrUInt;
    MaxOutputBytes: PtrUInt;
    { First-and-last chance for one connection's buffers: a buffer that is
      empty and above this is released at the end of the turn. }
    RetainBytes: PtrUInt;
  end;

function DefaultCacheProtocolConfig(AStore: TCacheStore): TCacheProtocolConfig;

type
  { ONE CONNECTION.

    THREADING: every method is called on the reactor thread, for this
    connection only - the seam's contract, and it is what lets the store be
    lock-free.

    PER-CONNECTION STATE IS THREE THINGS: the bytes not yet consumed, the
    reply bytes not yet taken, and the negotiated reply version. Nothing else
    lives here - the data belongs to the store. }
  TCacheProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    { The shape of the private section - not a required layout. What it must
      hold is the store (shared, not owned), the config, the host and slot the
      factory was given, the unconsumed input, the reply bytes and how many of
      them are still to be taken, the per-connection arena, the negotiated reply
      version, a closed flag, and the per-turn counters. }
    FStore: TCacheStore;
    FConfig: TCacheProtocolConfig;
    FHost: IProtocolHost;
    FSlot: Integer;
    FInput: AnsiString;
    FOut: AnsiString;
    FOutLen: PtrUInt;
    FArena: TArena;
    FVersion: TRespVersion;
    FClosed: Boolean;
  public
    constructor Create(AStore: TCacheStore; const AConfig: TCacheProtocolConfig;
      AHost: IProtocolHost; ASlot: Integer);
    destructor Destroy; override;

    { IConnectionProtocol. A partial frame leaves the bytes buffered, produces
      no reply, and returns paContinue - the codec's own
      stateless-return-need-more contract, which is why no PARSER STATE is
      stored here at all.

      `paClose` with `FOutLen > 0` is how QUIT and a fatal protocol error
      answer: the seam's documented meaning of paClose is "flush whatever is
      pending, then close", and P1 makes the core honour it. }
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;

    { Test surface: reachable with no socket and no reactor. }
    property ReplyVersion: TRespVersion read FVersion;
    property PendingOutput: PtrUInt read FOutLen;
    property Store: TCacheStore read FStore;

    { Bytes buffered and not yet a complete command. A METHOD, not a property,
      because the buffer is an AnsiString and its length is not a field. Exposed
      so a test can assert that nothing is left behind after a served command. }
    function PendingInputBytes: Integer;
  end;

  { THE FACTORY. TProtocolFactory is `of object`, so it must be a method of
    something: one maker per store, passed to the reactor as
    `Core.ProtocolFactory := Maker.MakeOne`. }
  TCacheMaker = class
  public
    constructor Create(AStore: TCacheStore;
      const AConfig: TCacheProtocolConfig);
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;
```

### The deployment — `Wirthy.CacheWorker.pas`

```pascal
unit Wirthy.CacheWorker;

interface

uses
  SysUtils, Wirthy.ClusterSupervisor, Wirthy.EventBus, Wirthy.EventIpc,
  Wirthy.NetReactorCore, Wirthy.CacheStore, Wirthy.CacheProtocol;

type
  { A cache worker. IClusterWorker is in src/cluster (index 8) - BELOW cache -
    so this needs no HTTP to exist. That is the whole point of the feature and
    the reason the worker hook was lifted out of src/server first. }
  TCacheWorker = class(TInterfacedObject, IClusterWorker)
  public
    constructor Create(APort: Integer; const AStoreConfig: TCacheStoreConfig);
    destructor Destroy; override;
    { The bus, and nothing to do with it: a cache worker publishes no events in
      v1. Implemented so the worker is a cluster citizen, and so a later
      keyspace-notification feature has somewhere to attach. }
    procedure AttachWorkerBus(ABus: TWorkerBus);
    procedure AttachLocalBus(ABus: IBus);
    function Listen: Boolean;
    function AdoptListener(AFd: Integer): Boolean;
    procedure Run;
    procedure Stop;
    property BoundPort: Integer read FBoundPort;
    { An absolute GetTickCount64 deadline, the same knob TClusterSupervisor has
      and for the same reason: an unbounded run hangs the gate. }
    property DeadlineMs: Int64 read FDeadlineMs write FDeadlineMs;
    property Store: TCacheStore read FStore;
  end;

  { The supervisor that builds one. CreateWorker is the seam; this override is
    the whole of a cache deployment's clustering. }
  TCacheClusterSupervisor = class(TClusterSupervisor)
  protected
    function CreateWorker: IClusterWorker; override;
  end;
```

### Scaling and storage — the v1 shape after the design review

This section is the agreed direction for the parts of v1 that are **not yet
built**: sharding across workers, a shared budget, eviction, big values, and
the disk/hybrid storage modes. Decisions 14-19 in the table above are the
summary; this is the reasoning and the contracts.

#### 1. Sharding: one owner per key

Each worker owns a slice of the **64-bit hash space** of the key.

- **Hash**: FNV-1a 64 **followed by an avalanche finalizer** (`Hash: QWord` on
  the entry — today's `LongWord` widens). Non-cryptographic; sha256 has no
  locality here and costs ~100-200 ns a key.
- **Owner** = the top `k` bits of the hash, where `2^k >= WorkerCount`
  (or `hash mod WorkerCount` when the count is not a power of two).
  **Bucket** = the remaining bits masked to the table size, exactly as today.
- Deterministic from the key and the worker count. The count is fixed before
  the fork, so there is **no ring, no rebalancing, no coordination**.

**The finalizer is required, and here is the measurement.** Sharding splits the
hash — the owner reads the TOP bits and the bucket reads the LOW bits — so both
halves must be uniform. Raw FNV-1a 64 is not uniform in the high bits for the
keys a cache actually holds. Owner counts for 4000 sequential keys, 4 workers:

| Keys | Raw FNV-1a 64 (top 2 bits) | + `fmix64` |
| --- | --- | --- |
| `key:0` … `key:3999` | 100, 1410, 900, 1590 | 1038, 1017, 953, 992 |
| `user:0` … `user:3999` | 600, 1090, 900, 1410 | 1039, 990, 1012, 959 |
| `session:00000000` … | 512, 768, 1280, 1440 | 993, 1003, 997, 1007 |
| `%016x` | **0**, 1952, 1792, 256 | 1001, 998, 1002, 999 |
| `10.0.0.0` … | 682, 1320, 1180, 818 | 982, 965, 969, 1084 |

An even split is 1000 each. With raw FNV one worker took **zero** of 4000 `%016x`
keys while a sibling took half the load — a worker sitting idle, which is the
opposite of what sharding is for. The low bits (the bucket) are fine either way;
it is the high bits that need the avalanche. `fmix64` is MurmurHash3's published
finalizer (two multiply-xor-shift rounds with its published constants), and
`CacheKeyHash` is therefore **FNV-1a 64 then `fmix64`** — a client that wants to
shard computes both, and `CacheKeyHashMatchesFnv1a64Vectors` pins the result so
it cannot drift.

**Why this is the whole concurrency design.** A key is only ever touched by its
owner, and an owner is one reactor thread. So:

- no locks, no critical sections, no atomics on the table;
- `INCR` is atomic **because it is one thread doing read-modify-write** with
  nobody else in that key — the reason sharding was chosen over shared reads;
- a reader can never see a torn value, because no other worker reads that key.

**A misrouted command** (a client on worker A touching a key owned by B) is
either forwarded or redirected. Client-side sharding — the client hashes and
connects to the right worker, memcached style — removes the question entirely.
Multi-key commands (`EXISTS a b`, `DEL a b`) span shards and need a fan-out or
a per-node semantic (`DBSIZE` is per-node, as in Redis Cluster).

**DECIDED: client-side sharding with a port per worker.** Measured against the
alternatives, and the measurement made the choice (2026-12-18, loopback, 64
clients, 2 s, O2):

| shape | depth 1 (sync client) | depth 16 (pipelined) |
| --- | --- | --- |
| **direct, 8 workers (client hashes, own port per worker)** | **348k cmd/s** | **2.08M** |
| direct, 4 workers | 269k | 1.37M |
| router pool, 4 routers x 8 workers | 190k | 1.15M |
| router pool, 8 routers x 8 workers | 237k | 1.12M |
| router pool, 1 router x 8 workers | 68k | — |

Direct wins at every point and scales with the worker count; the router pool
does not (a router is a second thread of work per command, ~10 µs at depth 1),
and it needs K x M peer links plus a per-client reorder buffer. It is also the
leanest: no extra process, no mesh, no second copy of every frame.

What it requires:

- **A port per worker.** The supervisor currently gives every worker the SAME
  port under `SO_REUSEPORT`; direct needs `port = base + index` (or a distinct
  `BindHost` — loopback `127.0.0.(1+index)` gives 254 addresses on one port).
  `CreateWorker` takes no index today; `FWorkerIndex` is set in the child but
  private, so the index must reach the seam.
- **The client hashes.** `CacheKeyHash` + `CacheOwnerOf` are public and pinned
  by a test — that is the whole contract, and it is why both are public.
- **A misrouted key**: `MOVED <owner> <host>:<port>` is the cheap safety net
  (one hash, 111 ns, no IPC) and lets a wrong client self-correct; a multi-key
  command spanning owners is a `CROSSSLOT`-style refusal, not a fan-out.

**Pipelining is the CLIENT's job (decided 2026-12-19).** With a port per worker
and a client that hashes, one pipelined batch can span workers — so the client
computes each command's owner (`CacheOwnerOf(CacheKeyHash(key), WorkerCount)`)
and groups the commands that route to the same destination, one connection per
worker and one batch per connection. The server never reorders across
connections: there is no cross-worker ordering to preserve and no request IDs
in RESP, so a client that batches across workers would have to reorder itself.
Grouping by destination means each worker sees its commands in order, so no
reorder buffer is needed anywhere. A multi-key command spanning owners stays a
`CROSSSLOT`-style refusal, not a fan-out.

Rejected, with the reason: a **router pool** (measured above — slower and
heavier than direct, and its capacity is a separate thing to scale);
**forwarding between workers** (a mesh of N(N-1)/2 links and a reorder buffer
per client for pipelined traffic); **proxying every command** (copies every
payload and puts a parser on the request path).

#### 2. Memory: per-worker heap, one shared budget

**No shared mapping.** Since only the owner reads a key, there is nothing to
share; a `MAP_SHARED` arena would add fixed offsets, seqlocks and deferred
frees to serve reads nobody performs. Each worker keeps its own heap (today's
one `GetMem` block per entry).

**The budget is shared.** Splitting `MaxBytes` N ways is the wrong answer: a
worker holding a few large values runs out while the others sit empty. So

- one **global atomic byte counter** (`BytesUsed`, `Int64`, in a small
  `MAP_SHARED` block created before the fork), checked against **one**
  `MaxBytes` for the whole instance;
- the write path is **reserve-then-commit**: `InterlockedExchangeAdd` the
  projected delta; if the result exceeds `MaxBytes`, add it back and refuse;
  a free subtracts;
- this also fixes what is wrong today: `TCacheClusterSupervisor.CreateWorker`
  hands every worker the same `FStoreConfig`, so N workers currently mean
  **N x MaxBytes**, not one bound.

Known cost, stated: with per-worker heaps the counter is **logical**. A worker
that evicts returns the block to its own allocator, not the OS, so RSS can sit
above `MaxBytes` by per-worker fragmentation. Acceptable for a cache; the fix
if it ever matters is a trim, or mmap'ing large values so a free `munmap`s.

#### 3. Eviction: shared, as a waterfall

Eviction is everyone's job, because the budget is everyone's. It is **not** a
request/reply over the bus: `src/events` is at-most-once and non-blocking, a
reply that is dropped stalls a write, and the driver is deliberately stateless
(no `IResumableProtocol`, no parked connection). The cheap mechanism is a flag
in the same shared block as the counter:

1. a write that would exceed `MaxBytes` **evicts from itself first** —
   synchronous, local, no IPC. That alone covers the common case;
2. if that is still not enough, it sets **`TrimRequested`** and refuses
   (`-OOM`), store unchanged;
3. **every worker's `OnTurn`** (already called once per loop iteration) sees the
   flag and evicts a bounded batch from its own LRU, until `BytesUsed` is back
   under a **low-water mark** (90% of `MaxBytes`), then clears the flag.

Single-worker mode is the same code with nobody else to notice — which is the
point of "including itself". Latency is bounded by the turn (the loop waits up
to 100 ms), the same guarantee the TTL sweep already gives.

**`LastUsed`** — one `Int64` tick on the entry, set on `Get` — buys a
**sampled LRU**: sample a few entries, evict the oldest. Cheaper than a linked
list on every access; Redis's compromise. Policy starts at **`allkeys-lru`**;
`volatile-lru` (only keys with a TTL) is one check away. Two rules: **never
evict the key being written**, and **reclaim expired keys first** (the sweep
already finds them).

A write that still cannot fit is `-OOM`, as today. If a real workload shows
that refusal is wrong, the upgrade path is a request/reply protocol with a
parked connection — deliberately not built first.

#### 4. Big values: 1 MiB in memory, larger is a BLOB

**BUILT.** The in-memory cap is **1 MiB** (`CacheDefaultMaxValueBytes`), and
`MaxBufferedCommandBytes` and `MaxOutputBytes` are **derived** from it
(`MaxValueBytes + CacheCommandOverhead`). They were hard-coded to
`1024 + 32 KiB` and `256 KiB` regardless, which was a real divergence: a `SET`
bigger than 32 KiB was refused as "request too large" before the store saw it.

The cap is load-bearing for **per-connection memory**, so the arena does NOT
grow to the cap: it starts at `CacheArenaFloorBytes` (8 KiB) and
`EnsureArenaFor` doubles it to the command in hand, between commands — safe
because the arena is `Reset` after every command and nothing points into it.
An idle connection therefore holds 8 KiB, not 1 MiB.
`AnIdleConnectionDoesNotHoldTheMaximumArena` is the test that pins it.

- **larger than the cap**: a value over the cap is a **SQLite BLOB** (see
  below), **streamed** and never decoded into the arena. This is what keeps the
  arena small. (Not built — see the DONE.)

#### 5. Storage modes: memory, disk, hybrid

| Mode | RAM | Disk | Notes |
| --- | --- | --- | --- |
| **memory** | the store | — | today's implementation; sharded, with eviction |
| **disk** | — | **SQLite (WAL)** | durable; one writer, many concurrent readers |
| **hybrid** | hot tier (bounded) | SQLite, source of truth | RAM evicts **to disk**; a miss promotes |

**Disk is SQLite, and the reference is [hildi](https://github.com/one-king-studio/hildi)**:

- a **vendored amalgamation** (`deps/sqlite3/`, pinned + SHA-checked, fetched by
  a script), compiled to a **static archive** and linked — no system library,
  no SQLDB, no `dlopen`;
- a **direct binding** of `external 'sqlite3'` functions — `HildiSQLITE.pas`
  is ~100 lines and already written;
- **`PRAGMA journal_mode=WAL`** set after open (outside a transaction, or
  SQLite refuses it), plus `busy_timeout` and `foreign_keys=ON`;
- **BLOB columns** for values (`sqlite3_bind_blob`/`sqlite3_column_blob`), as
  [hildi](https://github.com/one-king-studio/hildi)'s `HildiBlobs` does for images; content-addressing is optional;
- **`PRAGMA user_version`** + a migrations unit, [hildi](https://github.com/one-king-studio/hildi)'s schema discipline;
- the store file chmod 0600 (`ChmodOwnerOnly`).

**WAL is the concurrency model**: one writer, many concurrent readers, no
blocking between them — which is the "1 write worker, N readers" shape, from
the engine rather than from us.

**DECIDED (2026-12-19): SQLite is imported as a NON-BLOCKING service — reads
are concurrent, writes are serialized and atomic.** Reference: Cloudflare D1's
shape (one writer per database, readers don't block).

- **Reads: non-blocking and concurrent.** A SQLite call is still a synchronous
  call on whichever thread makes it, so a read must NOT run on the reactor
  thread — it is dispatched to the work pool and the connection parks
  (`paPark` + `IResumableProtocol`, the seam `src/server` already uses for
  offload). Under WAL, N readers proceed alongside the writer without blocking
  each other; reader connections are pooled.
- **Writes: ATOMIC, with EXCLUSIVE access.** Any statement that writes takes
  the ONE writer slot — serialized, one write transaction at a time — so a
  multi-statement write is atomic against every other writer and every reader
  sees a committed state. This is the guarantee the "one writer" WAL model gives
  for free and that a pool of write connections would silently lose. Writes are
  dispatched the same way as reads (work pool + park), never on the reactor
  thread.
- **The reactor never blocks on SQLite.** No `sqlite3_step` on the loop thread,
  ever — the same rule as any blocking call on the reactor
  (`docs/research/blocking-io.md`). A `busy_timeout` is a last resort for
  contention, not a licence to block the loop.
- Consequence for the cache's **disk and hybrid modes**: the store holds a
  reader pool and one writer; `GET` in disk/hybrid mode is a parked read, `SET`
  is a parked write on the single writer. The in-memory mode is unchanged (it
  never touches SQLite).

**BUILT (2026-12-22): disk mode is reachable from a client.** While the hybrid
row above is still unbuilt, the **disk** row is live:

- `TCacheStorageMode` (`csmMemory` default, `csmDisk`) on
  `TCacheProtocolConfig`; a disk-mode protocol is created with a **nil
  `Store`** and parks every data command through `ICacheDiskHost`
  (`Wirthy.CacheDiskSeam`), so the reactor never calls SQLite.
- Every data verb is routed: GET, SET, DEL, EXISTS, TTL/PTTL, DBSIZE,
  FLUSHALL, EXPIRE/PEXPIRE, PERSIST, INCR/DECR/INCRBY/DECRBY. The reply is
  rendered by `TCacheProtocol.OnResume` through the ONE serialiser.
- A miss is the same nil bulk string the memory store answers, never an error.
- `INCR` is atomic: its read-modify-write runs under ONE acquisition of the
  writer lock, preserves the TTL, and refuses a non-integer or an overflow
  without touching the row.
- **Three deliberate refusals**, each a readable error rather than a racy or
  wrong answer: SET's `NX`/`XX` (a read-then-write two pool threads could
  interleave), a multi-key `DEL`/`EXISTS` (one park is one outcome), and any
  verb nobody routed.

**Hybrid** — RAM is a cache of SQLite rows. `GET`: RAM → miss → SQLite (its
page cache is usually warm) → promote. `SET`: write SQLite, put in RAM. When
RAM fills, an LRU eviction **drops it from RAM, not from the world** — this is
where the current "refuse, because evicted to where?" finally has an answer.

**BUILT (2026-12-22): `csmHybrid`.** A GET checks RAM first and answers inline
on a hit — no disk round trip. A miss parks a **promote-get** that returns the
value and the key's **remaining** lifetime (8 bytes of Int64 remaining ms, then
the value bytes), so the promoted entry keeps the exact TTL; the prefix never
reaches the client. A SET writes through; a refused SET writes nothing.
Everything else (DEL, EXISTS, TTL, EXPIRE, PERSIST, INCR) **invalidates** the
key rather than trying to patch it — a dropped entry costs one round trip, a
stale one costs a wrong answer. FLUSHALL clears the whole tier.
`TCacheDisk.GetWithDeadline` is the primitive the promotion needs.

**TTLs** are already absolute monotonic ms; the deadline is recorded in the
durable record too. **fsync** policy is a setting (every write vs group commit);
`write()` alone survives a process crash but not a power cut.

#### 6. Not in the cache: the queue

A message queue is **`src/queue`** (index 10, above `cache`) — a separate
library, already slotted in `wirthy.mk` and planned in `ROADMAP.md` as
"reactor-pluggable: jobs, workers, retries, delayed dispatch".

It is a different **guarantee class**: a queue needs ack/visibility-timeout,
redelivery, durability before ack, delayed retry and dead-letter — a state
machine the cache does not have — and the cache's own policy (evictable,
best-effort) actively fights a queue (losing a queued job is data loss, not a
cache miss). So the cache stays what it is; the queue **uses** it (a hot head
in memory) and owns the guarantees.

The metal already gives the queue most of what it needs: **blocking pop is a
reactor park** (`paPark` + `IResumableProtocol`, as `src/server` parks on
offload and outbound calls), atomic per-key ops come from the sharded owner
model, and durability from the SQLite/WAL work above. `Events` is the
fan-out side (at-most-once); a work queue is the other shape.

### Prerequisites — the four things that are not the cache's to write

Each is a small change in a library the cache already uses, each is a **failing
test first** in that library's own test suite, and each is Phase 0 of the TODO.
Named here because the driver's design depends on them and a reader must be able
to see which behaviour is the core's and which is the cache's.

```pascal
{ P1 — TReactorCore must honour paClose when output was queued in the same turn.

  THE BUG, verified by reading src/net/Wirthy.NetReactorCore.pas:831-895:
  DriveProtocol reads `Action := OnData(...)`, then takes output, and when that
  is non-empty it queues it, sets ccWriting, watches write and RETURNS - before
  the `case Action of ... paClose: CloseSlot`. DriveProtocolWritable then flushes
  and goes back to ccReading. Nothing in src/net remembers the decision: there
  is no PendingClose/CloseAfter state anywhere in the library.

  WHY HTTP HAS NOT BEEN BITTEN: src/server works around it.
  Wirthy.ServerHttpReactor.pas:~953 checks `HttpFor(P)^.CloseAfterWrite` at the
  end of the flush and closes there; QueueProtocolOutput sets it from
  `Action = paClose`. Verified live: `GET /health` with `Connection: close` gets
  EOF in 0.000 s.

  WHY THE CACHE IS: it is the first protocol on TReactorCore with no HTTP reactor
  above it, and QUIT is exactly reply-then-close. The existing
  TCloseProtocol test (Wirthy.NetReactorCore.Test.pas:181) returns an EMPTY
  TakeOutput, which is why the gap has always passed the suite.

  THE FIX is in TReactorCore, where the seam already documents the behaviour
  (Wirthy.NetProtocol.pas:40, paClose = "Finished: flush whatever is pending,
  then close"): record the pending close when Action = paClose and output was
  queued; honour it in DriveProtocolWritable once WriteLen reaches 0. The
  src/server duplicate then becomes deletable - out of scope here, noted for
  whoever owns that file. }
procedure SetPendingClose(ASlot: Integer);          { WILL EXIST in TReactorCore }

{ P2 — TReactorCore must give a protocol one OnData(SliceEmpty) after a flush.

  THE SEAM ALREADY PROMISES THIS (Wirthy.NetProtocol.pas): "May be called
  repeatedly without new bytes arriving when the reactor has buffered data to
  drain". src/server does it itself at ~974 and ~1173 - again a workaround in the
  higher layer, and again a copy the core should own. Without it, a client that
  pipelines 65 commands (`CacheMaxCommandsPerTurn` = 64) gets 64 replies and the
  65th sits in the driver's buffer forever: no readable event will come for bytes
  that have already arrived. }
{ no new type - a call, not a declaration }

{ P3 — Wirthy.NetListen must be able to bind loopback.

  ListenOnPort binds :: (lfDualStack) or 0.0.0.0 (lfIPv4Only). There is no way to
  bind 127.0.0.1, and TListenFamily has only those two values (and
  tests/TestTcpConnect.pas asserts the set). A cache with no auth that can only
  listen on every interface is unsafe by default, so:

    function ListenOnHost(APort: Word; const AHost: string; ABacklog: Integer;
      out ABoundPort: Word; out AFamily: TListenFamily;
      out AError: string): Integer;

  with ListenOnPort delegating to it with '' - and a BindHost string in
  TCoreConfig ('' = today's behaviour), so HTTP is untouched. }
function ListenOnHost(APort: Word; const AHost: string; ABacklog: Integer;
  out ABoundPort: Word; out AFamily: TListenFamily;
  out AError: string): Integer;                      { WILL EXIST in Wirthy.NetListen }

{ P4 — Wirthy.Serializable needs a NON-COPYING bytes view.

  ValueBytes/ValueKindOf allocate from an arena and Move the bytes. A GET hit
  that used them would memcpy every value on every read, which contradicts
  "a hit allocates nothing" - and for a 32 KiB value it is 32 KiB per read, the
  single most expensive thing the hot path could do.

    function ValueBytesView(AData: PByte; ALen: PtrUInt): TSerializable;

  is the same record with Data pointing at the caller's bytes and no arena: the
  encoder only reads Data/DataLen, and ValueAppend copies the record BY VALUE
  without touching what it points at. The lifetime rule is the caller's, and it
  is stated on the function: the value must not outlive AData. The store's
  guarantee is exactly that - its bytes live until the next mutation, and the
  driver encodes within the call. }
function ValueBytesView(AData: PByte; ALen: PtrUInt): TSerializable;
                                                     { WILL EXIST in Wirthy.Serializable }
```

## Architecture

### Prior Art & Reuse

The Ponytail ladder, rung by rung, before anything is designed.

**Rung 1 — does this need to be built?** Yes: `docs/design/batteries-and-drivers.md`
names the cache as one of the four core framework libraries and as step 5 of the
plan, and states the test it exists to answer.

**Rung 2 — what already exists here?**

| Need | Already exists | How it is used |
| --- | --- | --- |
| RESP3 decode | `Wirthy.Resp.DecodeResp3` | **The** decoder. Stateless, returns `drNeedMore` with `AConsumed = 0`, returns errors rather than raising, bounded by `TDecodeLimits`. Used unmodified. |
| RESP3/RESP2 encode | `Wirthy.Resp.RespEncode` | **The** encoder. `TEncodeOptions.Version` selects rv2/rv3, which is how `HELLO` switches a connection's replies. Returns False with the buffer untouched when the capacity is short - the grow-and-retry contract the driver relies on. |
| Value model | `Wirthy.Serializable` | argv is a `TSerializable` aggregate of string-shaped items; replies are `TSerializable`. Cross-codec by construction: the same reply could be JSON. |
| Byte views | `Wirthy.Slice` | every key, value and argv element. `SliceEqNoCase` for the command verb (a client may send `get` or `GET`). |
| Arena | `Wirthy.Arena` | one fixed arena per connection, `Reset` per command: the argv's O(1) bulk free. |
| Connection seam | `Wirthy.NetProtocol.IConnectionProtocol` | implemented; nothing new. |
| Reactor | `Wirthy.NetReactorCore` | `TReactorCore`, `ProtocolFactory`, `OnTurn` (the sweep), `AdoptListener` (the cluster). |
| Cluster | `Wirthy.ClusterSupervisor.IClusterWorker` | the worker hook exists *specifically* so a cache clusters without `src/http`. This is its first user. |
| Logging | `Wirthy.LogFacade.TLog` | a handful of records, not per-command. |
| Version | `Wirthy.Version` | `INFO`'s `wirthy_version` field. |

**Rung 3 — the RTL/FCL.** Considered and rejected for the store's hash table:
`TDictionary<string, …>` (Generics.Collections, already used in `src/async`)
allocates a `string` copy of the key on **every lookup**, which makes `GET` an
allocating path and doubles the key's memory; it is also generic, so it cannot be
`FillChar`'d or reused for the sweep's bucket cursor. `TFPHashList` (contnrs) has
the same key-copy problem and no delete-with-cursor. The table is ~80 lines of POD
records, and it needs a per-bucket sweep those containers do not offer. **This is
the one place the ladder is climbed past rung 3, and the reason is stated rather
than assumed.**

Everything else stays on the RTL: `GetTickCount64` for the clock, `GetMem`/
`FreeMem` for the entry blocks, `SetLength` on an `AnsiString` for the buffers
(the idiom `Wirthy.HttpProtocol` uses for its input buffer).

**Rung 4/5/6 — platform, deps, one-liner.** No platform feature covers an
in-process RESP store; no `deps/` unit is relevant; and nothing here is one line.

**What genuinely remains to be built**, in full:

1. A hash table with TTL, a byte bound and a resumable sweep.
2. A command dispatch over an argv.
3. An `IConnectionProtocol` that resumes partial frames and answers errors.
4. An `IClusterWorker` wiring.
5. The four prerequisites.

### Component Boundaries

- **`Wirthy.CacheStore` owns** the data, the TTLs, the accounting and the sweep.
  It knows nothing about RESP, connections, the reactor or time — it is handed a
  clock. Its dependencies are `SysUtils` and `Wirthy.Slice`: it does not even use
  `Wirthy.Resp`, so a change to the wire format cannot reach it.
- **`Wirthy.CacheProtocol` owns** bytes and the command surface. It owns every
  connection's input, output, arena and negotiated version. It owns **no data**:
  it never holds a key or a value between calls. Its dependencies are the codec,
  the seam, and the store.
- **`Wirthy.CacheWorker` owns** the wiring: one reactor, one store, one factory,
  one listener, one bus hook.
- **Side effects**: the store mutates only its own memory; the driver mutates
  only its own buffers; neither touches the filesystem, the environment, or a
  socket. Sockets belong to the reactor.

### Data Flow

1. **Bytes arrive.** `TReactorCore.DriveProtocol` hands the protocol a
   `TSlice` pointing into the reactor's **shared** read buffer, valid only for
   the call (`Wirthy.NetProtocol.pas`: "AIncoming is valid only for the duration
   of the call"). The driver copies it into `FInput`.
2. **Decode.** `FArena.Reset`, then
   `DecodeResp3(SliceOf(FInput), @FArena, Limits, Value, Consumed, Err)`.
   - `drNeedMore` → keep every byte, return `paContinue` with no reply. **No
     parser state is stored**, because the codec's contract is a stateless
     re-scan from the same offset; the cost is the O(n²) re-scan the codec's
     header states, bounded by the 64 KiB input cap.
   - `drError` → sanitised `-ERR Protocol error: …`, then close.
   - `drComplete` → dispatch, then `Delete(FInput, 1, Consumed)`.
3. **Validate.** The value must be a non-empty aggregate of string-shaped items.
   Anything else is a protocol error (close), because a client that sends an
   integer where an argument belongs is not framing the protocol.
4. **Dispatch.** The verb is `argv[0]`, matched with `SliceEqNoCase` against a
   table. Arity is checked against the same table before any store call.
5. **Mutate and reply.** The store is called with slices into the arena; the
   reply is a `TSerializable` built in the same arena - a view for a value
   (`ValueBytesView`), a fresh value for a count, `ValueNull` for a miss, a
   `vkSimpleError` for an error.
6. **Encode.** `RespEncode(Reply, Opts, @FOut[FOutLen], Cap, Written, EncErr)`,
   retrying with a grown buffer on False, into the connection's own output
   buffer at offset `FOutLen`.
7. **Loop** until the input is exhausted, `CacheMaxCommandsPerTurn` is reached,
   or the next reply would not fit `MaxOutputBytes`. Then `FArena.Reset` and
   `result := paRespond` — or `paClose` if a fatal error was answered.
8. **Take.** `TakeOutput` returns a slice over the output bytes and clears
   `FOutLen`, keeping the capacity — the shape `Wirthy.HttpProtocol.TakeOutput`
   already uses, and it satisfies the seam's "a returned slice must stay valid
   until the next call to TakeOutput".

### Integration Patterns

- **Single-threaded, and deliberately.** `TReactorCore` spawns no thread
  (verified: no `TThread`/`BeginThread` anywhere in it) and forks before any
  connection is served. One store per thread, mutated only by the thread's
  protocol calls and its `OnTurn` sweep. **A lock in `src/cache` is a spec
  violation**, not a conservative choice.
- **Ownership.** The reactor owns the protocol instance (`SwapProtocol` and
  `CloseSlot` free it, calling `OnClosed` first). The **store outlives every
  protocol** and is owned by the deployment - the worker or the test - and freed
  after the reactor. `TCacheProtocol` does not free it: the field is not
  `FOwnsStore`, because there is no case where a connection owns the cache.
- **The sweep is an `OnTurn` hook**, the same way the event-bus supervisor drives
  its own turn: `FReactor.OnTurn := CacheOnTurn`, which calls `FStore.Sweep` and
  `TLog.Drain`, then returns True while not stopping. One turn per loop
  iteration (the loop waits up to 100 ms), so a quiet server still reclaims
  expired keys.
- **The bus** is attached and ignored in v1 (see `TCacheWorker`). It is wired
  because the supervisor's contract says a worker that holds a bus fd nobody
  reads will silently drop every event for it.

## The command surface

**Twenty commands, and no more.** Every one is listed with its arity, its reply
and its errors; anything not in the table does not exist.

| # | Command | Arity | Reply |
| --- | --- | --- | --- |
| 1 | `PING [message]` | 1–2 | `+PONG`, or the message as a bulk string |
| 2 | `ECHO message` | 2 | the message as a bulk string |
| 3 | `QUIT` | 1 | `+OK`, then close (after the flush) |
| 4 | `HELLO [protover]` | 1–2 | a map: `server`, `version`, `proto`, `id`, `mode`, `role`, `modules` |
| 5 | `GET key` | 2 | the value, or null |
| 6 | `SET key value [EX s｜PX ms] [NX｜XX]` | 3–7 | `+OK`, or null when NX/XX declined |
| 7 | `DEL key [key …]` | 2+ | integer: how many were removed |
| 8 | `EXISTS key [key …]` | 2+ | integer: how many exist |
| 9 | `INCR key` | 2 | integer: the new value |
| 10 | `DECR key` | 2 | integer: the new value |
| 11 | `INCRBY key n` | 3 | integer: the new value |
| 12 | `DECRBY key n` | 3 | integer: the new value |
| 13 | `EXPIRE key s` | 3 | integer: 1 if the deadline was set, 0 if the key is missing |
| 14 | `PEXPIRE key ms` | 3 | the same, in milliseconds |
| 15 | `TTL key` | 2 | integer: `-2` missing, `-1` no TTL, else whole seconds (rounded up) |
| 16 | `PTTL key` | 2 | integer: the same, in milliseconds |
| 17 | `PERSIST key` | 2 | integer: 1 if a TTL was removed, 0 otherwise |
| 18 | `DBSIZE` | 1 | integer: the stored entry count |
| 19 | `INFO [section]` | 1–2 | a bulk string of `key:value\r\n` lines |
| 20 | `FLUSHALL` | 1 | `+OK` |

**Settled semantics** (each is a test):

- **Verb matching** is ASCII case-insensitive (`SliceEqNoCase`). Command names are
  ASCII; the *keys* are raw bytes and are never folded.
- **`SET` options** may appear in any order after the value. `EX` and `PX`
  together, `NX` and `XX` together, an unknown token, or a repeated option is
  `-ERR syntax error`. `EX 0` / `PX 0` / a negative value is
  `-ERR invalid expire time in 'set' command`. A non-integer option value is
  `-ERR value is not an integer or out of range`. A seconds value whose
  milliseconds overflow Int64 is the invalid-expire-time error, not a wrap.
  `SET` **clears** any existing TTL unless EX/PX is given (`KEEPTTL` is out of
  scope).
- **`SET` with NX on an existing key** replies **null** (`$-1\r\n` in RESP2,
  `_\r\n` in RESP3) and changes nothing. `XX` on a missing key is the same. Both
  are counted as `KeyspaceMisses`, not as writes.
- **`INCR`/`DECR`/`INCRBY`/`DECRBY`** create the key at 0 if missing, parse the
  stored bytes as a base-10 Int64 (no whitespace, no `+`, no leading zeros
  beyond `0` itself), refuse anything else with
  `-ERR value is not an integer or out of range`, refuse an out-of-range result
  with `-ERR increment or decrement would overflow`, and **preserve the TTL**.
- **`EXPIRE`/`PEXPIRE` with a non-positive value** deletes the key and replies 1
  if it existed (`EXPIRE key 0`), matching Redis.
- **`TTL` rounds up**, so a key with 1 ms left reports `1`, never `0`. `0` is
  never a valid reply — a deadline that has passed is already missing.
- **`DBSIZE`** is the stored entry count, which **may include keys whose TTL has
  passed but which the sweep has not yet reclaimed.** Stated because an operator
  will notice: `DBSIZE` is exact only after a sweep. `INFO keyspace` reports the
  same number.
- **`INFO`** sections are `server`, `memory`, `stats`, `keyspace`; no argument
  means all four; an unknown section yields an empty string, not an error.
  Fields: `wirthy_version` (`Wirthy.Version.WirthyVersion`), `proto`
  (the connection's negotiated version), `used_memory_bytes`, `maxmemory_bytes`,
  `keys`, `expires`, `total_commands_processed`, `keyspace_hits`,
  `keyspace_misses`, `expired_keys`, `evicted_keys`, `rejected_writes`.
  `evicted_keys` counts keys dropped **for room** (the waterfall) and not keys
  reclaimed by expiry, which are `expired_keys`. **`redis_version` is not
  reported** — see *Settled decisions*. **No key name and no value ever appears.**
- **`HELLO`** with no argument reports the current version and changes nothing;
  `HELLO 2` and `HELLO 3` set it, and **the reply to `HELLO` is encoded in the
  version it just selected** (so `HELLO 3` answers with a RESP3 map and
  `HELLO 2` with a flat array, which is the codec's own RESP2 down-conversion).
  Any other argument is `-ERR NOPROTO unsupported protocol version`. There is no
  `AUTH` after `HELLO` in v1, so the `SETNAME`/`AUTH` forms are refused.
- **`QUIT`** answers `+OK` and then closes — after the bytes are flushed.
- **`FLUSHALL`** clears keys, TTLs and the accounting, and keeps the bucket
  array (so a flush does not churn the allocator). It does **not** reset the
  statistics: an operator wants the counters to survive a flush.

**The exact error strings** (testable, and it matters that they are exact - a
client library keys on the prefix):

| Condition | Reply |
| --- | --- |
| unknown verb | `-ERR unknown command 'XYZ'` |
| wrong arity | `-ERR wrong number of arguments for 'get' command` |
| bad option / option clash | `-ERR syntax error` |
| non-integer argument, or a value that is not an integer | `-ERR value is not an integer or out of range` |
| counter overflow | `-ERR increment or decrement would overflow` |
| `SET ... EX 0`, negative or overflowing | `-ERR invalid expire time in 'set' command` |
| a write that would pass `MaxBytes` | `-OOM command not allowed when used memory > 'maxmemory'.` |
| a value above `MaxValueBytes` | `-ERR string exceeds maximum allowed size` |
| a key above `MaxKeyBytes` | `-ERR key exceeds maximum allowed size` |
| a value that is not a string | `-ERR value is not a valid string` |
| `HELLO 4` | `-ERR NOPROTO unsupported protocol version` |
| malformed frame | `-ERR Protocol error: <detail>` then **close** |
| input above `MaxBufferedCommandBytes` | `-ERR Protocol error: request too large` then **close** |
| arena exhausted | `-ERR Protocol error: command too large` then **close** |
| an unexpected exception | `-ERR internal error` then **close** |

Every message that embeds **client-supplied bytes** (the unknown command name,
the arity's command name, the protocol detail) is sanitised: the fragment is
truncated to 32 bytes, and every byte outside `$20..$7E` is replaced with `?`.
**This is load-bearing.** The codec writes a `vkSimpleError` as `-`, the bytes,
then CRLF: a command name containing CRLF would otherwise inject a second,
forged reply into the stream. The arity message quotes the **canonical
lower-case verb from the dispatch table**, never the client's bytes.

## Validation Rules

### Input

- **Framing** is the codec's: RESP arrays of string-shaped items, with
  `TDecodeLimits` of `MaxDepth` 8 (a command nests one level),
  `MaxBytes` = `MaxBufferedCommandBytes` and `MaxItems` = `RespDefaultMaxItems`.
  The codec already refuses a negative length, an odd map count, a huge declared
  length without reserving memory, and deep nesting.
- **The argument type** must be `vkBytes` or `vkSimpleString` (the codec's
  `ValueIsStringKind` covers verbatim and bignum too; the cache accepts only
  those two and refuses the rest) - anything else is a protocol error and a
  close.
- **A non-empty verb**: `*0\r\n` and `*1\r\n$0\r\n\r\n` are
  `-ERR Protocol error: empty command`.
- **Arity** is checked against the table **before** any store call, so a
  mistyped command cannot half-apply.
- **Bounds at the trust boundary**: key length ≤ `MaxKeyBytes`, value length ≤
  `MaxValueBytes`, and `SET`'s EX/PX arithmetic is range-checked before it
  becomes a deadline. These are checked in the store, not only the driver, so a
  second caller cannot bypass them.

### Output guarantees

- Every reply is one `TSerializable` encoded by the project's one encoder. There
  is no hand-written reply string anywhere - the only writer is `RespEncode`.
- A reply is either **fully encoded into the output buffer** or the output
  buffer is grown; a partially written reply is never emitted (the codec's own
  contract: a failed encode leaves the buffer untouched).
- Input is consumed **exactly** `Consumed` bytes, so a pipelined command behind a
  bad one still starts at a frame boundary.

## Error Handling

Two classes, and the difference is whether the stream is still trustworthy.

```pascal
type
  { Why the driver decided to close. The reply text is the message above; this
    is what the log record and the counter carry. }
  TCacheFatalKind = (
    cfNone,            { not closing }
    cfBadFrame,        { the codec returned drError }
    cfEmptyCommand,
    cfNotAString,      { a non-string-shaped argument }
    cfInputTooLarge,   { past MaxBufferedCommandBytes }
    cfArenaExhausted,  { a complete-but-unallocatable command }
    cfInternal);       { an unexpected exception - always the last resort }
```

- **Recoverable** (unknown command, arity, syntax, non-integer, overflow, OOM,
  too large a key or value): the error reply, the connection stays **open** and
  aligned. A client can retry with a good command.
- **Fatal** (`cfBadFrame` and the rest): the error reply, then **close**. The
  input is no longer known to be at a frame boundary — the codec consumed
  nothing on `drError` — so continuing would be guessing.
- **Codes.** No numeric error codes: RESP has none, and the reply text is the
  contract. The cache's own `TCacheSetResult`/`TCacheIncrResult`/`TCacheFatalKind`
  enums are internal and are what the tests assert on; the wire text is what the
  tests also assert.
- **Nothing raises past the seam.** `TCacheProtocol.OnData` wraps the decode,
  dispatch and encode in a `try/except`; the handler is the `cfInternal` path.
  `EArenaExhausted` is caught separately, before it, because it is the one
  expected failure of a fixed arena.
- **A failing connection never affects another.** All per-connection state is in
  the protocol instance; the store sees only a completed command.
- **Logging** is at most one record per fatal close and one per OOM refusal
  (rate-limited: the first and then every 1024th). Not per command, not per hit.

## Testing Requirements

> What to test; the implementer decides how. Each item becomes a named fpcunit
> `TTestCase` method. Names describe behaviour.

### Unit tests — the store (`src/cache/Wirthy.CacheStore.Test.pas`)

Colocated, because it needs only its own library. No socket, no reactor, and **no
sleeps**: the clock is injected.

- [ ] `SetThenGetReturnsTheSameBytes`, `GetOfAMissingKeyIsFalse`
- [ ] `BinaryKeysAndValuesRoundTrip` — embedded NUL, bytes `$80..$FF`, a key that
      is a CRLF, an empty value, an empty key
- [ ] `OverwriteReplacesValueAndCountIsUnchanged`; `OverwriteWithASmallerValue
      ShrinksBytesUsed`
- [ ] `DelRemovesAndShrinksBytesUsed`; `DelOfAMissingKeyIsFalse`
- [ ] `ExistsCountsLiveKeys`
- [ ] `TtlOfAMissingKeyIsMinusTwo`; `TtlOfAKeyWithNoDeadlineIsMinusOne`
- [ ] `SetDeadlineThenTtlReportsRemaining`, and that **`TTL` never reports 0**:
      with 1 ms left at the injected clock the answer is not 0
- [ ] `AnExpiredKeyIsMissingOnEveryPath` — advance the fake clock past the
      deadline and assert `Get` False, `Exists` False, `TtlMs` = -2, `Del`
      removing it and reporting True. **This is the criterion "indistinguishable
      from missing".**
- [ ] `SetDeadlineWithNowOrEarlierDeletesTheKey` (`EXPIRE key 0`)
- [ ] `PersistClearsTheDeadline`; `PersistOnAKeyWithoutATtlIsFalse`
- [ ] `IncrOnAMissingKeyStartsAtOne`; `DecrFromZeroIsMinusOne`
- [ ] `IncrByNegativeDeltaDecrements`
- [ ] `IncrRefusesANonIntegerValueAndLeavesItUnchanged` — assert the stored bytes
      are still the original
- [ ] `IncrRefusesOverflowAndLeavesTheKeyUnchanged` — `Low(Int64)` and
      `High(Int64)` boundaries, both directions
- [ ] `IncrPreservesTheTtl`
- [ ] `AWritePastMaxBytesIsRefusedAndTheStoreIsUnchanged` — assert `BytesUsed`,
      `Count`, and that `Get` still returns the previous value
- [ ] `AnInPlaceOverwriteThatFitsIsAllowedAtTheBound` — the delta rule, not the
      total
- [ ] `ADeleteFollowedByAWriteIsAllowedAgain`
- [ ] `OverMaxValueBytesIsRefused`; `OverMaxKeyBytesIsRefused`
- [ ] `SweepReclaimsExpiredKeys`; `SweepReturnsZeroWhenNothingExpired`
- [ ] `SweepIsBoundedPerCall` — with many expired keys, one `Sweep` removes at
      most `SweepBucketsPerTurn` buckets' worth; repeated calls reclaim
      everything
- [ ] `SweepCursorWrapsAndReachesEveryBucket` — insert, expire, sweep to
      exhaustion, assert the store is empty
- [ ] `GrowthKeepsEveryKeyRetrievable` — insert 10 000 keys (well past
      `CacheMinBuckets`), assert every one still reads back, and that `Rehashes`
      exceeded 0
- [ ] `FlushAllEmptiesKeysAndBytesButKeepsTheStats`
- [ ] `BytesUsedIsExactAfterACycleOfWritesAndDeletes` — insert, delete
      everything, assert `BytesUsed` is back to whatever it was (0 for a fresh
      store)
- [ ] `DestroyFreesEveryBlock` — the leak gate is the assertion; the test is the
      one that leaves the store with live keys when it goes out of scope

### Byte-level tests — the driver (`src/cache/Wirthy.CacheProtocol.Test.pas`)

Colocated: its fixtures are a store, a config, and byte arrays. **No socket, no
thread, no reactor.** `Feed(const S: AnsiString)` builds a slice, calls
`OnData`, and collects `TakeOutput`.

- [ ] `PingAnswersPong` — `*1\r\n$4\r\nPING\r\n` → `+PONG\r\n`
- [ ] `SetThenGetRoundTrips` — two commands in sequence, assert both reply bytes
      exactly
- [ ] `AGetMissIsNullInResp2AndResp3` — `$-1\r\n` before `HELLO 3`, `_\r\n` after
- [ ] `EveryTruncationOfACommandNeedsMore` — a **loop** over every offset of one
      command: truncated input produces no bytes and `paContinue`, then feeding
      the rest produces exactly the one reply. This is the property that lets a
      partial frame be resumed without parser state.
- [ ] `TwoPipelinedCommandsGetTwoRepliesInOrder`
- [ ] `APipelineIsBoundedAtSixtyFourPerTurn` — 65 `PING`s: the first `OnData`
      yields 64 replies and `paRespond`; `OnData(SliceEmpty)` yields the last.
      (Depends on P2.)
- [ ] `ABadCommandDoesNotDesynchroniseTheNext` — `*1\r\n$3\r\nFOO\r\n` followed
      by a `PING` in the same buffer: an error reply and then `+PONG\r\n`
- [ ] `AnUnknownCommandIsCaseFoldedInItsError` and
      `AnUnknownCommandNameIsTruncatedAndSanitised` — a verb containing CRLF must
      produce one `-ERR` line and **no** forged reply
- [ ] `WrongArityNamesTheCommandAndStaysOpen`
- [ ] `SetOptionClashesAreSyntaxErrors` — EX+PX, NX+XX, unknown option, repeated
- [ ] `SetExZeroIsInvalidExpireTime`; `SetExOverflowIsInvalidExpireTime`
- [ ] `SetNxOnAnExistingKeyRepliesNullAndChangesNothing`
- [ ] `IncrOnANonIntegerIsAnErrorAndTheConnectionStaysOpen`
- [ ] `QuitRepliesOkAndReportsClose` — asserts `TakeOutput` is `+OK\r\n` **and**
      the returned action is `paClose` (the pair P1 makes work)
- [ ] `HelloThreeSwitchesToResp3MapsAndHelloTwoSwitchesBack`
- [ ] `HelloWithAnUnknownVersionIsNoProto`
- [ ] `AMalformedFrameRepliesAndCloses` — e.g. `*1\r\nX\r\n`; assert the error
      bytes **and** `paClose`
- [ ] `AnOversizedInputRepliesAndCloses` — feed past
      `MaxBufferedCommandBytes`; assert `cfInputTooLarge`'s text and `paClose`
- [ ] `ANonStringArgumentRepliesAndCloses`
- [ ] `AnEmptyCommandRepliesAndCloses`
- [ ] `AnArenaExhaustionRepliesAndCloses` — a store whose config allows a value
      whose decoded argv cannot fit the arena
- [ ] `AnUnexpectedExceptionBecomesAnInternalErrorAndAClose` — a store stub that
      raises from `Get`; assert `-ERR internal error`, `paClose`, and that the
      counter moved
- [ ] `CommandsPerTurnIsResetBetweenCalls`
- [ ] `OutputIsCappedAndTheRestStaysBuffered` — with a small `MaxOutputBytes`,
      assert the turn ends early and the remainder is served next call
- [ ] `BuffersShrinkBackAfterUse` — feed a large command, serve it, assert the
      pending sizes are 0 and the retained capacity is at or below
      `RetainBytes`
- [ ] `IsLongLivedIsTrue` — a cache connection is not request/response
- [ ] `TakeUpgradeIsNil`
- [ ] `AGetHitDoesNotGrowTheArena` — assert `Arena.Used` is unchanged across a
      `GET` hit with `ValueBytesView` (the no-copy criterion, measurable)
- [ ] `TheStoreIsOutlivedByNoProtocol` — free the protocol, assert the store's
      `Count` is intact (nothing double-freed)

### Unit tests — the worker (`src/cache/Wirthy.CacheWorker.Test.pas`)

- [ ] `ListenBindsAnEphemeralPortAndReportsIt`
- [ ] `AdoptListenerTakesAnExistingDescriptor`
- [ ] `AttachLocalBusIsAcceptedAndRunStopsOnTheDeadline` — a bounded run
      (`DeadlineMs`), which is the reason that property exists
- [ ] `NoHttpUnitIsReferenced` — the unit compiles with only
      `async support net container work config log events cluster cache` on the
      search path; the compile is the check

### One socket-level test (`tests/TestCacheServer.pas`)

Integration, because it spans libraries: a reactor, a socket, and the cache.
**One** test file, and the only place a socket appears.

- [ ] `ServesSetAndGetOverATcpSocket` — a `TReactorCore` on port 0 with
      `ProtocolFactory := Maker.MakeOne`, a client socket, `SET k v` then `GET k`,
      asserting `+OK\r\n` and `$1\r\nv\r\n` on the wire
- [ ] `QuitClosesTheConnectionAfterItsReply` — read `+OK\r\n`, then `fpRecv`
      returns 0. **This is the acceptance criterion that P1 exists for.**
- [ ] `TwoClientsHaveIndependentState` — client A `HELLO 3`, client B does not;
      B still gets `$-1\r\n` for a miss, and both share the one store
- [ ] `APartialCommandArrivesInTwoWritesAndIsAnsweredOnce` — send a `SET` split
      across two `fpSend` calls; assert exactly one reply
- [ ] `StopEndsTheLoopAndTheStoreIsFreed` — the leak gate covers the rest

### The isolation gate (`examples/cache_standalone.pas`)

The plan's stated test of the structure, made mechanical:

- [ ] A program compiled with **only** `$(call wirthy-fu,cache)` on the search
      path — the closure `async support net container work config log events
      cluster cache`, which **stops at `cache` and so contains no `http` and no
      `server`**.
- [ ] It builds a store, a protocol and a reactor, serves one in-process command
      round trip through the protocol seam (no socket), and exits 0.
- [ ] A `Makefile` target `cache-isolation` mirroring `async-isolation`, and
      `check:` gaining it. **Owned by whoever owns the Makefile** — the task is
      in the TODO, the edit is not this feature's to make.
- [ ] The negative proof, recorded in the DONE: adding `uses Wirthy.HttpTypes`
      to any cache unit makes that target fail to compile, which is what makes
      the gate a gate.

### What the tests must NOT need

- No sleep: expiry is tested with an injected clock.
- No fixed port: port 0 everywhere, read back via `BoundPort`.
- No `redis-cli` in the gate: an external binary is not a test dependency. A
  manual check against a stock client is recorded in the DONE, not asserted.

## Performance Targets

- **Unpipelined**, loopback, one connection, one worker: **≥ 100,000 commands/s**.
  This is a target, not a measurement — it is recorded with its harness in the
  DONE phase, and a regression is visible against it thereafter.
- **Pipelined** (64 per batch): **≥ 500,000 commands/s**.
- **Latency**: a `GET` hit on a 1 KiB value **< 20 µs** at p99 on the loopback
  harness, excluding client cost.

**Measured (2026-12-18/19; `docs/research/benchmarks.md`, `Cache_v1.DONE.md`).**
The two single-connection *rate* targets are **not met and cannot be on this
machine**: 24k–30k cmd/s unpipelined is ~85% of the 28.7 µs loopback round-trip
floor, and pipelined (64 per batch) is 723k–760k, so that one is met. Across
clients the cache does 348k unpipelined / 2.04M pipelined on 8 workers; the
in-process `Get` is 64 ns; the `/cache` HTTP route is 200.9k req/s at 4 workers
and 2,392 req/s at 1 MiB. Against Redis 8.12.2 it is ~11% slower per core
unpipelined and 2.3× slower pipelined, and 2.6× faster with 4 workers on one
box. The decode's cost breakdown is in `docs/research/codec-cost-and-asm.md`.
- **A `GET` hit allocates nothing** (asserted, not measured — see the
  `AGetHitDoesNotGrowTheArena` test).
- **Memory**: `BytesUsed` is exact; the bound is hard. The pathological
  per-connection cost is the input buffer, so it is derived from
  `MaxValueBytes` rather than left free.

These are the ceilings the design is responsible for. The codec's own measured
floor is recorded in `docs/research/resp-vs-json-measured.md` (~7 µs to decode and
~6 µs to encode a 457-byte nested value) — a cache command is far smaller, but
the codec is where the time will go and it is not this feature's to change.

## Security Considerations

- **No auth in v1, so the bind address is the control.** The cache binds
  **loopback** by default (P3) and exposing it takes an explicit setting. This is
  stated in the feature's out-of-scope list, and it is the reason P3 is a
  prerequisite rather than a nicety.
- **Reply injection is the real vulnerability here**, and it is why the
  sanitisation rule exists: the encoder writes `-` + text + CRLF, so any
  client-controlled byte reaching an error string could inject a reply a client
  would believe came from the server. **Every** interpolation is truncated and
  filtered to `$20..$7E`; the tests assert a CRLF-bearing verb yields one reply.
- **Bounded allocations from untrusted input**: the input cap, the value cap and
  the key cap are all enforced before allocation; the codec's `MaxDepth`/`MaxItems`/
  `MaxBytes` stop the adversarial frames its own tests enumerate. An arena
  exhaustion is a clean close, not a crash.
- **No O(n) work is reachable from a client**: no `KEYS`/`SCAN`, `DBSIZE` is a
  counter, the sweep is bounded, and a pipeline is capped per turn. A client
  cannot turn one connection into a stall for every other connection.
- **Memory exhaustion is refused, not survived**: the store's bound is on the
  delta and the refusal is atomic; the connection caps keep a slow client from
  reserving 64 MiB per socket.
- **Information disclosure**: `INFO` reports counters and totals only. No key
  name, no value, no client address.
- **The value a `GET` returns is a view into the store** (P4). The driver encodes
  it inside the same call, on the same thread, with no yield in between — the
  lifetime rule the fix depends on is documented on `ValueBytesView` and asserted
  by `TheStoreIsOutlivedByNoProtocol`.

## Success Criteria

### Functional

- [ ] All contracts implemented; the store unit uses no RESP type.
- [ ] All 20 commands behave per the table, including the exact error strings.
- [ ] All validation rules enforced; all fatal kinds close and all recoverable
      ones stay open.
- [ ] `make check` green, including the leak gate and the new isolation gate.

### Quality

- [ ] Every acceptance criterion in `FEATURE.md` maps to a named test.
- [ ] **The plan's test holds, mechanically**: `make cache-isolation` compiles
      with the `cache` closure only, and the closure contains no `http`.
- [ ] No lock, no thread, no `TThread` anywhere in `src/cache`.
- [ ] No memory leak; the store's blocks are freed in every path that can hold
      one.
- [ ] Documentation complete: SPEC updated on any divergence; `FEATURES.md`
      status updated by whoever owns it.

## Future Considerations

- **Eviction** — a sampled LRU, or `allkeys-lru`, once refusal is observed to be
  the wrong policy. The store's bucket-walk cursor is the natural place to put
  the sampler; nothing else about the design changes.
- **Incremental rehash** — the store rehashes in one turn today.
  `ponytail:` ceiling, stated with its upgrade path: a 1M-key `SET` causes an
  O(n) rehash inside one turn. Upgrade is a second bucket array and a per-turn
  migration of a bounded number of buckets, in the same cursor style as the
  sweep.
- **The wider string family** (`GETSET`, `SETNX`, `GETDEL`, `APPEND`, `STRLEN`,
  `GETRANGE`) — each a dispatch branch, a row in the table, and a test.
- **`KEEPTTL`, `EXAT`, `PXAT`, `GET` option on `SET`.**
- **Zero-copy decode** of the argv straight out of `FInput`, if a profile says
  the arena copy matters.
- **`CLIENT ID`/`CLIENT SETNAME`**, and an idle deadline driven through
  `IsLongLived` — the seam exposes it and the reactor currently only records it.
- **Pub/sub and keyspace notifications** on `src/events`, which is why the worker
  already attaches a bus.
- **TLS** with no cache change: `TTlsProtocol` wraps any `IConnectionProtocol`.
- **`AUTH`**, once there is a settings source to hold a credential (P3 becomes a
  defence-in-depth default rather than the only one).
