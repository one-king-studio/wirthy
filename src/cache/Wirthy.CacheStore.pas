unit Wirthy.CacheStore;
{ The cache's data: one open-chained hash table with TTLs, a byte bound and a
  resumable sweep.

  PURE DATA, AND NOTHING ELSE. No RESP, no socket, no reactor, no wall clock -
  the clock is injected. Its dependencies are SysUtils and Wirthy.Slice, so a
  change to the wire format cannot reach it (docs/features/Cache/).

  ONE GetMem BLOCK PER ENTRY: the record, then the key bytes, then the value
  bytes. That is what makes a rehash move POINTERS rather than copy bytes, and a
  delete a single FreeMem.

  THREADING: not thread-safe, and not pretending to be. Every method must be
  called on the thread that owns the reactor - which is what removes every lock
  from the hot path.

  OWNERSHIP: a value returned as a TSlice points INTO the store's own block. It
  is valid until the next mutation of that key (or of the store); the protocol
  driver encodes it inside the same call, which is why a GET hit needs no copy. }

{$mode delphi}{$H+}

interface

uses
  {$ifdef unix}BaseUnix,{$endif} SysUtils, Wirthy.Slice;

const
  { 64 MiB. Sized for an in-process cache in front of a database, not for a
    dataset. An operator raises it; nothing can unbound it. }
  CacheDefaultMaxBytes = 64 * 1024 * 1024;
  { 32 KiB. A session, a rendered fragment or a page of JSON - and the number
    the input-buffer cap is derived from. }
  CacheDefaultMaxValueBytes = 32 * 1024;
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

  { THE SHARED BUDGET. ONE byte counter for the whole instance, checked against
    ONE MaxBytes, in a small MAP_SHARED block created BEFORE the fork so every
    worker's child inherits the same memory.

    WHY IT IS SHARED and the store's heap is not: only the owner reads a key, so
    nothing about a key needs sharing. The BUDGET is the one number every worker
    must agree on - and splitting MaxBytes N ways is the wrong answer, because a
    worker holding a few large values runs out while its siblings sit empty.

    RESERVE-THEN-COMMIT: the write adds its projected delta first, and if that
    takes the total past MaxBytes it adds it back and refuses. The reservation is
    atomic, so two workers cannot both see room for the same last byte.

    A store with no budget in its config makes its own, so a single-worker
    deployment is the same code path with nobody else to notice. }
  TCacheBudget = class
  private
    { The shared block. FMaxBytes is NOT in it: the bound is fixed at creation,
      before the fork, and is the same number in every worker by construction. }
    FBlock: Pointer;
    FMaxBytes: Int64;
    function GetBytesUsed: Int64;
  public
    constructor Create(AMaxBytes: Int64);
    destructor Destroy; override;

    { Reserve AProjectedDelta. False when that would pass MaxBytes - and the
      counter is left EXACTLY as it was. }
    function Reserve(AProjectedDelta: Int64): Boolean;
    { Give AReleasedDelta back. A no-op for a non-positive delta. }
    procedure Release(AReleasedDelta: Int64);

    property BytesUsed: Int64 read GetBytesUsed;
    property MaxBytes: Int64 read FMaxBytes;
  end;

  { A store with NO BOUND IS NOT A CONFIGURATION. A zero field takes the
    default; there is no way to say "unlimited". }
  TCacheStoreConfig = record
    MaxBytes: PtrUInt;
    MaxValueBytes: PtrUInt;
    MaxKeyBytes: PtrUInt;
    SweepBucketsPerTurn: Integer;
    { NIL means this store makes its own budget (single worker). Set by a
      supervisor that created one BEFORE the fork so every worker checks the
      same counter against the same bound. NOT owned by the store. }
    Budget: TCacheBudget;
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

  { ONE ENTRY, as a single block: this record, then the key bytes, then the value
    bytes. Key and value are reached by pointer arithmetic from the block, which
    is why a rehash moves POINTERS and never copies bytes - and why the record
    is declared here, before the store's bucket array names it.

    Its fields are the store's business; nothing outside this unit sees one. }
  PCacheEntry = ^TCacheEntry;
  TCacheEntry = record
    Next: PCacheEntry;
    Hash: QWord;
    KeyLen: PtrUInt;
    ValueLen: PtrUInt;
    { Absolute monotonic ms; 0 means no deadline. }
    ExpireAt: Int64;
  end;

  { THE STORE. One instance per reactor thread, shared by every connection on
    it. }
  TCacheStore = class
  private
    FBuckets: array of PCacheEntry;
    FBucketCount: Integer;
    FCount: Integer;
    { THE BUDGET: shared across workers, or this store's own when the config
      named none. FOwnsBudget is true in the second case, and then Destroy frees
      it - the store that made it is the store that cleans it up. }
    FBudget: TCacheBudget;
    FOwnsBudget: Boolean;
    { THIS STORE'S contribution, for the release a FlushAll or Destroy must do:
      the shared counter holds every worker's bytes, and a flush must give back
      only its own. }
    FMyBytes: Int64;
    FMaxValueBytes: PtrUInt;
    FMaxKeyBytes: PtrUInt;
    FSweepBucketsPerTurn: Integer;
    FSweepCursor: Integer;
    FClock: TCacheClockMs;
    FStats: TCacheStats;
    function GetBytesUsed: PtrUInt;
    function GetMaxBytes: PtrUInt;
    { Reserve ABytes against the shared budget, keeping FMyBytes in step. False
      when it would pass the bound - and then nothing was reserved. }
    function Take(ABytes: Int64): Boolean;
    { Release ABytes back to the budget, and out of this store's share. }
    procedure Give(ABytes: Int64);
    function HashOf(const AKey: TSlice): QWord;
    function FindEntry(const AKey: TSlice; AHash: QWord;
      out ABucket: Integer; out APrev: PCacheEntry): PCacheEntry;
    procedure RemoveEntry(ABucket: Integer; APrev, AEntry: PCacheEntry;
      ACountExpired: Boolean);
    procedure Grow;
  public
    { AClock nil means GetTickCount64. The store never calls the wall clock. }
    constructor Create(const AConfig: TCacheStoreConfig;
      AClock: TCacheClockMs = nil);
    destructor Destroy; override;

    { O(1). False for a missing OR expired key - the two are the same answer.
      AValue points into the store and is valid until the next mutation. }
    function Get(const AKey: TSlice; out AValue: TSlice): Boolean; virtual;

    { O(1). AExpireAtMs is an ABSOLUTE monotonic deadline, 0 for none.
      AOverwrite must already have been decided by the caller (NX/XX), and
      byte-for-byte identical replacement must be a no-op that allocates
      nothing. Atomic: on any refusal, nothing is changed. }
    function SetValue(const AKey, AValue: TSlice; AExpireAtMs: Int64;
      AOnlyIfAbsent, AOnlyIfPresent: Boolean): TCacheSetResult; virtual;

    { O(1). True when a key was removed - including an already-expired one,
      which counts as removed. }
    function Del(const AKey: TSlice): Boolean; virtual;
    function Exists(const AKey: TSlice): Boolean; virtual;

    { -2 missing/expired, -1 present with no TTL, else milliseconds remaining.
      NEVER 0 for a live key: a deadline that has passed is missing, so the
      answer is -2 and never a zero that a client reads as "about to expire". }
    function TtlMs(const AKey: TSlice): Int64; virtual;

    { Sets or clears the deadline. False when the key is missing.
      ADeadlineMs <= NowMs deletes the key and returns True, matching Redis's
      `EXPIRE key 0`. }
    function SetDeadline(const AKey: TSlice; ADeadlineMs: Int64): Boolean; virtual;
    function Persist(const AKey: TSlice): Boolean; virtual;

    { Read-modify-write of a base-10 Int64, preserving the TTL. ADelta is
      pre-signed: DECR is IncrBy(-1). Refuses non-integers and overflow without
      changing the key - which is the whole point of doing it inside the store
      rather than as GET+SET in the driver. }
    function IncrBy(const AKey: TSlice; ADelta: Int64;
      out ANewValue: Int64): TCacheIncrResult; virtual;

    { Reclaim up to ASweepBucketsPerTurn buckets, continuing from a rotating
      cursor. Returns how many keys were removed. Called once per turn; O(1)
      amortised, bounded worst case. }
    function Sweep: Integer; virtual;

    { Drop every key and the byte accounting, keeping the bucket array and the
      cumulative stats. }
    procedure FlushAll; virtual;

    { The store's own clock, so a caller and the store cannot disagree about
      "now" inside one command. }
    function NowMs: Int64; virtual;
    function ExpireAtMs(AFromNowMs: Int64): Int64;

    property Count: Integer read FCount;
    { The BUDGET's counter, which is what the bound is checked against - so in
      a cluster every worker reports the instance's usage, not its own slice. }
    property BytesUsed: PtrUInt read GetBytesUsed;
    property MaxBytes: PtrUInt read GetMaxBytes;
    property Stats: TCacheStats read FStats;
    { The budget this store accounts against, so a deployment can inspect or
      share it. Nil never. }
    property Budget: TCacheBudget read FBudget;
  end;

function DefaultCacheStoreConfig: TCacheStoreConfig;

{ THE SHARDING FUNCTIONS, public because a CLIENT has to compute the same
  answer. FNV-1a 64 over the key's bytes. }

{ The key's 64-bit hash. The same bytes always give the same number, in this
  process and in any client that implements it - which is the property
  client-side sharding rests on.

  FNV-1a 64 FOLLOWED BY AN AVALANCHE FINALIZER, and the finalizer is not
  decoration. Sharding splits this number: CacheOwnerOf takes the TOP bits and
  the bucket takes the LOW bits, so BOTH halves have to be uniform. Raw FNV-1a
  is not, for the keys a cache actually holds: measured over 4000 sequential
  keys, the top 2 bits came out [100, 1410, 900, 1590] for `key:N`, and
  `%016x` keys gave worker 0 ZERO of 4000. That is a worker sitting idle while
  its siblings take the load - the opposite of what sharding is for.

  The finalizer is MurmurHash3's `fmix64` (two multiply-shift-xor rounds with
  its published constants), applied to the FNV result. After it the same
  top-2-bit spread is within ~5% of even for every family measured. The rule is
  therefore: FNV-1a 64 for the mixing, fmix64 for the avalanche, and a client
  that wants to shard computes BOTH - see the SPEC's decision 14. }
function CacheKeyHash(const AKey: TSlice): QWord;

{ WHICH WORKER OWNS THE KEY. The TOP bits of the hash, so the bucket can keep
  the low bits without the two fighting over the same bits.

  AWorkerCount <= 1 means one worker owns everything. For a power of two it is
  the top k bits (2^k >= AWorkerCount); otherwise the hash modulo the count -
  the spec's rule for a count that is not a power of two. Deterministic from the
  hash and the count, which is fixed before the fork: no ring, no rebalancing. }
function CacheOwnerOf(AHash: QWord; AWorkerCount: Integer): Integer;

implementation

{ ---- TCacheBudget -------------------------------------------------------

  ONE Int64 in an anonymous MAP_SHARED block. Anonymous because there is nothing
  to name and nothing to clean up: the mapping dies with the last worker, and the
  kernel zeroes it. Shared because every worker's child inherits the same page
  across the fork - which is the whole point.

  The counter is only ever moved by an interlocked add. That is what lets two
  workers race for the last byte and have exactly one of them win. }

constructor TCacheBudget.Create(AMaxBytes: Int64);
begin
  inherited Create;
  if AMaxBytes <= 0 then
    AMaxBytes := CacheDefaultMaxBytes;
  FMaxBytes := AMaxBytes;
  {$ifdef unix}
  FBlock := fpmmap(nil, 4096, PROT_READ or PROT_WRITE,
    MAP_SHARED or MAP_ANONYMOUS, -1, 0);
  if FBlock = MAP_FAILED then
    raise Exception.Create('TCacheBudget: mmap failed: errno ' +
      IntToStr(fpgeterrno));
  {$else}
  GetMem(FBlock, SizeOf(Int64));
  {$endif}
  PInt64(FBlock)^ := 0;
end;

destructor TCacheBudget.Destroy;
begin
  if FBlock <> nil then
  begin
    {$ifdef unix}
    fpMunmap(FBlock, 4096);
    {$else}
    FreeMem(FBlock);
    {$endif}
    FBlock := nil;
  end;
  inherited;
end;

function TCacheBudget.GetBytesUsed: Int64;
begin
  Result := PInt64(FBlock)^;
end;

function TCacheBudget.Reserve(AProjectedDelta: Int64): Boolean;
var
  NewTotal: Int64;
begin
  if AProjectedDelta <= 0 then
    Exit(True);
  { THE ATOMIC STEP. InterlockedExchangeAdd returns the value BEFORE the add, so
    NewTotal is this caller's own view of the total after its reservation. }
  NewTotal := InterLockedExchangeAdd64(PInt64(FBlock)^, AProjectedDelta)
    + AProjectedDelta;
  if NewTotal > FMaxBytes then
  begin
    { ROLLED BACK: a refusal must leave the counter exactly as it was, or every
      failed write would shrink the cache a little more. }
    InterLockedExchangeAdd64(PInt64(FBlock)^, -AProjectedDelta);
    Exit(False);
  end;
  Result := True;
end;

procedure TCacheBudget.Release(AReleasedDelta: Int64);
begin
  if AReleasedDelta <= 0 then
    Exit;
  InterLockedExchangeAdd64(PInt64(FBlock)^, -AReleasedDelta);
end;

function EntryBlock(ABytes: PtrUInt; AKeyLen, AValueLen: PtrUInt): PtrUInt; inline;
begin
  { The whole block's LOGICAL size. BytesUsed accounts this, not the physical
    allocation: an overwrite with a shorter value leaves the block as it was
    (no realloc) but the accounting follows the value, which is what
    "OverwriteWithASmallerValueShrinksBytesUsed" asks for. }
  Result := ABytes + AKeyLen + AValueLen;
end;

function EntryKey(AEntry: PCacheEntry): TSlice; inline;
begin
  Result.P := PByte(AEntry) + SizeOf(TCacheEntry);
  Result.Len := AEntry^.KeyLen;
end;

function EntryValue(AEntry: PCacheEntry): TSlice; inline;
begin
  Result.P := PByte(AEntry) + SizeOf(TCacheEntry) + AEntry^.KeyLen;
  Result.Len := AEntry^.ValueLen;
end;

function DefaultCacheStoreConfig: TCacheStoreConfig;
begin
  Result.MaxBytes := CacheDefaultMaxBytes;
  Result.MaxValueBytes := CacheDefaultMaxValueBytes;
  Result.MaxKeyBytes := CacheDefaultMaxKeyBytes;
  Result.SweepBucketsPerTurn := CacheDefaultSweepBucketsPerTurn;
  Result.Budget := nil;
end;

constructor TCacheStore.Create(const AConfig: TCacheStoreConfig;
  AClock: TCacheClockMs);
var
  MaxB: PtrUInt;
begin
  inherited Create;
  MaxB := AConfig.MaxBytes;
  if MaxB = 0 then
    MaxB := CacheDefaultMaxBytes;
  { THE BUDGET: the deployment's when it made one before the fork, otherwise a
    private one so a single store is the same code with nobody else to notice.

    THE BUDGET'S BOUND WINS, and the store never writes to it: the block is
    shared across the fork, so a worker that "corrected" the bound would be
    disagreeing with its siblings about a number that must be one number. }
  if AConfig.Budget <> nil then
  begin
    FBudget := AConfig.Budget;
    FOwnsBudget := False;
  end
  else
  begin
    FBudget := TCacheBudget.Create(Int64(MaxB));
    FOwnsBudget := True;
  end;
  FMyBytes := 0;
  FMaxValueBytes := AConfig.MaxValueBytes;
  if FMaxValueBytes = 0 then
    FMaxValueBytes := CacheDefaultMaxValueBytes;
  FMaxKeyBytes := AConfig.MaxKeyBytes;
  if FMaxKeyBytes = 0 then
    FMaxKeyBytes := CacheDefaultMaxKeyBytes;
  FSweepBucketsPerTurn := AConfig.SweepBucketsPerTurn;
  if FSweepBucketsPerTurn <= 0 then
    FSweepBucketsPerTurn := CacheDefaultSweepBucketsPerTurn;
  FClock := AClock;
  FBucketCount := CacheMinBuckets;
  SetLength(FBuckets, FBucketCount);
  FCount := 0;
  FSweepCursor := 0;
end;

destructor TCacheStore.Destroy;
var
  I: Integer;
  E, Next: PCacheEntry;
begin
  for I := 0 to FBucketCount - 1 do
  begin
    E := FBuckets[I];
    while E <> nil do
    begin
      Next := E^.Next;
      FreeMem(E);
      E := Next;
    end;
  end;
  SetLength(FBuckets, 0);
  { HAND THE BYTES BACK: a worker that exits must not leave its share on the
    counter, or every sibling is refused at a bound nobody is using. }
  if FBudget <> nil then
  begin
    FBudget.Release(FMyBytes);
    FMyBytes := 0;
    if FOwnsBudget then
      FreeAndNil(FBudget);
  end;
  inherited;
end;

function TCacheStore.GetBytesUsed: PtrUInt;
begin
  Result := PtrUInt(FBudget.BytesUsed);
end;

function TCacheStore.GetMaxBytes: PtrUInt;
begin
  Result := PtrUInt(FBudget.MaxBytes);
end;

function TCacheStore.Take(ABytes: Int64): Boolean;
begin
  Result := FBudget.Reserve(ABytes);
  if Result then
    Inc(FMyBytes, ABytes);
end;

procedure TCacheStore.Give(ABytes: Int64);
begin
  if ABytes <= 0 then
    Exit;
  FBudget.Release(ABytes);
  Dec(FMyBytes, ABytes);
end;

{$PUSH}{$Q-}{$R-}
{ HASH ARITHMETIC. FNV-1a is DEFINED to wrap; -Crtio (the build's range and
  overflow checks) raises ERangeError on every byte. The same directive pair
  Wirthy.HttpRouter.RouteHash uses, and for the same reason - one pair around
  the whole block, not piecemeal.

  64 BITS, not 32: the hash is the SHARDING function too (CacheOwnerOf takes the
  top bits for the owning worker, the bucket takes the low bits), and a 32-bit
  hash split between owner and bucket would leave the bucket with almost nothing
  once the worker count grows. FNV-1a 64 is the published function - a client
  hashing the same key must name the same owner, so the constants are not ours
  to choose. }
function CacheKeyHash(const AKey: TSlice): QWord;
var
  I: PtrUInt;
begin
  Result := QWord($cbf29ce484222325);
  { WHILE, not `for I := 0 to AKey.Len - 1`: AKey.Len is a PtrUInt, so on an
    empty key Len - 1 underflows to High(PtrUInt) and the loop reads off the end
    of nothing. An empty key is legal here (BinaryKeysAndValuesRoundTrip). }
  I := 0;
  while I < AKey.Len do
  begin
    Result := Result xor AKey.P[I];
    Result := Result * QWord($100000001b3);
    Inc(I);
  end;
  { THE AVALANCHE. Without it the top bits - the OWNER - are not uniform for
    sequential keys; see the header. fmix64's published constants. }
  Result := Result xor (Result shr 33);
  Result := Result * QWord($ff51afd7ed558ccd);
  Result := Result xor (Result shr 33);
  Result := Result * QWord($c4ceb9fe1a85ec53);
  Result := Result xor (Result shr 33);
end;

function CacheOwnerOf(AHash: QWord; AWorkerCount: Integer): Integer;
var
  K: Integer;
begin
  if AWorkerCount <= 1 then
    Exit(0);
  { A power of two: the TOP bits, 2^k >= the count, so the owner is the hash
    shifted down by the bits the count needs. The low bits stay the bucket's. }
  if (AWorkerCount and (AWorkerCount - 1)) = 0 then
  begin
    K := 0;
    while (QWord(1) shl K) < QWord(AWorkerCount) do
      Inc(K);
    { AWorkerCount = 2^K, so the top K bits are the hash shifted right by
      64 - K. K is at most 63 here (a count above 2^63 is not a deployment). }
    Result := Integer(AHash shr (64 - K));
  end
  else
  begin
    { NOT a power of two: the spec's fallback - the hash modulo the count. The
      low-bit residue is the bucket's, so the top half of the hash is used to
      keep the two independent; `AHash mod AWorkerCount` is what the spec
      states, and it is what a client computes. }
    Result := Integer(AHash mod QWord(AWorkerCount));
  end;
end;
{$POP}

function TCacheStore.HashOf(const AKey: TSlice): QWord;
begin
  Result := CacheKeyHash(AKey);
end;

function TCacheStore.FindEntry(const AKey: TSlice; AHash: QWord;
  out ABucket: Integer; out APrev: PCacheEntry): PCacheEntry;
var
  E: PCacheEntry;
begin
  Result := nil;
  ABucket := Integer(AHash and QWord(FBucketCount - 1));
  APrev := nil;
  E := FBuckets[ABucket];
  while E <> nil do
  begin
    if (E^.Hash = AHash) and (E^.KeyLen = AKey.Len)
      and ((AKey.Len = 0)
        or (CompareByte((PByte(E) + SizeOf(TCacheEntry))^, AKey.P^,
              AKey.Len) = 0)) then
    begin
      Result := E;
      Exit;
    end;
    APrev := E;
    E := E^.Next;
  end;
end;

procedure TCacheStore.RemoveEntry(ABucket: Integer; APrev, AEntry: PCacheEntry;
  ACountExpired: Boolean);
begin
  if APrev = nil then
    FBuckets[ABucket] := AEntry^.Next
  else
    APrev^.Next := AEntry^.Next;
  Dec(FCount);
  Give(Int64(EntryBlock(SizeOf(TCacheEntry), AEntry^.KeyLen, AEntry^.ValueLen)));
  if ACountExpired then
    Inc(FStats.ExpiredKeys);
  FreeMem(AEntry);
end;

procedure TCacheStore.Grow;
var
  NewCount, I, B: Integer;
  NewBuckets: array of PCacheEntry;
  E, Next: PCacheEntry;
begin
  NewCount := FBucketCount * 2;
  SetLength(NewBuckets, NewCount);
  for I := 0 to FBucketCount - 1 do
  begin
    E := FBuckets[I];
    while E <> nil do
    begin
      Next := E^.Next;
      B := Integer(E^.Hash and QWord(NewCount - 1));
      E^.Next := NewBuckets[B];
      NewBuckets[B] := E;
      E := Next;
    end;
  end;
  FBuckets := NewBuckets;
  FBucketCount := NewCount;
  Inc(FStats.Rehashes);
end;

function TCacheStore.NowMs: Int64;
begin
  if Assigned(FClock) then
    Result := FClock()
  else
    Result := Int64(GetTickCount64);
end;

function TCacheStore.ExpireAtMs(AFromNowMs: Int64): Int64;
begin
  Result := NowMs() + AFromNowMs;
end;

function TCacheStore.Get(const AKey: TSlice; out AValue: TSlice): Boolean;
var
  Hash: QWord;
  Bucket: Integer;
  Prev, E: PCacheEntry;
begin
  Result := False;
  AValue := SliceEmpty;
  Hash := HashOf(AKey);
  E := FindEntry(AKey, Hash, Bucket, Prev);
  if E = nil then
    Exit;
  if (E^.ExpireAt <> 0) and (NowMs() >= E^.ExpireAt) then
  begin
    RemoveEntry(Bucket, Prev, E, True);
    Exit;
  end;
  AValue := EntryValue(E);
  Result := True;
end;

function TCacheStore.SetValue(const AKey, AValue: TSlice; AExpireAtMs: Int64;
  AOnlyIfAbsent, AOnlyIfPresent: Boolean): TCacheSetResult;
var
  Hash: QWord;
  Bucket: Integer;
  Prev, E: PCacheEntry;
  Need, Delta, Logical: PtrUInt;
  Block: PCacheEntry;
  Same: Boolean;
begin
  if AKey.Len > FMaxKeyBytes then
    Exit(srKeyTooLarge);
  if AValue.Len > FMaxValueBytes then
    Exit(srValueTooLarge);

  Hash := HashOf(AKey);
  E := FindEntry(AKey, Hash, Bucket, Prev);

  { An already-expired key is MISSING - indistinguishable, which is the
    contract. Reclaim it here so the insert below sees an empty slot. }
  if (E <> nil) and (E^.ExpireAt <> 0) and (NowMs() >= E^.ExpireAt) then
  begin
    RemoveEntry(Bucket, Prev, E, True);
    E := nil;
    Prev := nil;
  end;

  if E <> nil then
  begin
    if AOnlyIfAbsent then
      Exit(srNotSet);

    Logical := EntryBlock(SizeOf(TCacheEntry), AKey.Len, AValue.Len);
    { THE DELTA RULE: what matters is the change in accounted bytes, not the new
      total, so an overwrite that shrinks is allowed even at the bound. }
    Delta := Logical;
    if Delta >= EntryBlock(SizeOf(TCacheEntry), E^.KeyLen, E^.ValueLen) then
      Delta := Delta - EntryBlock(SizeOf(TCacheEntry), E^.KeyLen, E^.ValueLen)
    else
      Delta := 0;
    { RESERVE FIRST: the delta is taken atomically, so two workers cannot both
      see room for the same last byte. A refusal rolls it back inside Take. }
    if not Take(Int64(Delta)) then
    begin
      Inc(FStats.RejectedWrites);
      Exit(srOutOfMemory);
    end;

    Same := (E^.ValueLen = AValue.Len) and (AValue.Len > 0)
      and (CompareByte(EntryValue(E).P^, AValue.P^, AValue.Len) = 0);
    if Same then
    begin
      { Byte-for-byte identical replacement: no allocation, no copy, and the
        reservation made above is handed straight back - nothing changed. }
      Give(Int64(Delta));
      E^.ExpireAt := AExpireAtMs;
      Exit(srOk);
    end;

    if AValue.Len <= E^.ValueLen then
    begin
      { IN PLACE: the block is already big enough. Delta is zero here (the new
        value is not longer), and the shrink is released. }
      if AValue.Len > 0 then
        Move(AValue.P^, EntryValue(E).P^, AValue.Len);
      Give(Int64(E^.ValueLen - AValue.Len));
      E^.ValueLen := AValue.Len;
      E^.ExpireAt := AExpireAtMs;
      Exit(srOk);
    end;

    { A LONGER value: a fresh block, because one block per entry is the shape.
      The delta was reserved above, so the counter already carries the net
      change: the old block's bytes are NOT released separately, or the
      difference would be counted twice. }
    Block := GetMem(Logical);
    FillChar(Block^, SizeOf(TCacheEntry), 0);
    Block^.Next := E^.Next;
    Block^.Hash := E^.Hash;
    Block^.KeyLen := AKey.Len;
    Block^.ValueLen := AValue.Len;
    Block^.ExpireAt := AExpireAtMs;
    if AKey.Len > 0 then
      Move(AKey.P^, (PByte(Block) + SizeOf(TCacheEntry))^, AKey.Len);
    if AValue.Len > 0 then
      Move(AValue.P^, (PByte(Block) + SizeOf(TCacheEntry) + AKey.Len)^,
        AValue.Len);
    if Prev = nil then
      FBuckets[Bucket] := Block
    else
      Prev^.Next := Block;
    FreeMem(E);
    Exit(srOk);
  end;

  { MISSING. }
  if AOnlyIfPresent then
    Exit(srNotSet);

  Logical := EntryBlock(SizeOf(TCacheEntry), AKey.Len, AValue.Len);
  if not Take(Int64(Logical)) then
  begin
    Inc(FStats.RejectedWrites);
    Exit(srOutOfMemory);
  end;

  Block := GetMem(Logical);
  FillChar(Block^, SizeOf(TCacheEntry), 0);
  Block^.Hash := Hash;
  Block^.KeyLen := AKey.Len;
  Block^.ValueLen := AValue.Len;
  Block^.ExpireAt := AExpireAtMs;
  if AKey.Len > 0 then
    Move(AKey.P^, (PByte(Block) + SizeOf(TCacheEntry))^, AKey.Len);
  if AValue.Len > 0 then
    Move(AValue.P^, (PByte(Block) + SizeOf(TCacheEntry) + AKey.Len)^,
      AValue.Len);
  Block^.Next := FBuckets[Bucket];
  FBuckets[Bucket] := Block;
  Inc(FCount);
  if FCount > FBucketCount * CacheGrowNumerator div CacheGrowDenominator then
    Grow;
  Result := srOk;
end;

function TCacheStore.Del(const AKey: TSlice): Boolean;
var
  Hash: QWord;
  Bucket: Integer;
  Prev, E: PCacheEntry;
begin
  Result := False;
  Hash := HashOf(AKey);
  E := FindEntry(AKey, Hash, Bucket, Prev);
  if E = nil then
    Exit;
  { An expired key counts as removed: it was already gone as far as any reader
    is concerned. }
  RemoveEntry(Bucket, Prev, E, (E^.ExpireAt <> 0) and (NowMs() >= E^.ExpireAt));
  Result := True;
end;

function TCacheStore.Exists(const AKey: TSlice): Boolean;
var
  Hash: QWord;
  Bucket: Integer;
  Prev, E: PCacheEntry;
begin
  Result := False;
  Hash := HashOf(AKey);
  E := FindEntry(AKey, Hash, Bucket, Prev);
  if E = nil then
    Exit;
  if (E^.ExpireAt <> 0) and (NowMs() >= E^.ExpireAt) then
  begin
    RemoveEntry(Bucket, Prev, E, True);
    Exit;
  end;
  Result := True;
end;

function TCacheStore.TtlMs(const AKey: TSlice): Int64;
var
  Hash: QWord;
  Bucket: Integer;
  Prev, E: PCacheEntry;
  Now: Int64;
begin
  { -2: no such key (or expired - indistinguishable, which is the contract). }
  Result := -2;
  Hash := HashOf(AKey);
  E := FindEntry(AKey, Hash, Bucket, Prev);
  if E = nil then
    Exit;
  if E^.ExpireAt = 0 then
    Exit(-1);                 { -1: present, no deadline }
  Now := NowMs();
  if Now >= E^.ExpireAt then
  begin
    RemoveEntry(Bucket, Prev, E, True);
    Exit;                     { -2: the deadline passed, so it is missing }
  end;
  Result := E^.ExpireAt - Now;
  { NEVER 0 for a live key: a client reads 0 as "about to expire", and a live
    key is not about to expire. Any positive remainder is at least 1 by
    construction - ExpireAt > Now - so the guard below is a statement of that,
    not a clamp that can hide a rounding bug. }
  if Result = 0 then
    Result := 1;
end;

function TCacheStore.SetDeadline(const AKey: TSlice; ADeadlineMs: Int64): Boolean;
var
  Hash: QWord;
  Bucket: Integer;
  Prev, E: PCacheEntry;
begin
  Result := False;
  Hash := HashOf(AKey);
  E := FindEntry(AKey, Hash, Bucket, Prev);
  if E = nil then
    Exit;
  if (E^.ExpireAt <> 0) and (NowMs() >= E^.ExpireAt) then
  begin
    { Already expired: it is missing, so there is nothing to set a deadline on. }
    RemoveEntry(Bucket, Prev, E, True);
    Exit;
  end;
  { A deadline that is now or in the past DELETES the key and reports success -
    Redis's `EXPIRE key 0`. }
  if ADeadlineMs = 0 then
  begin
    E^.ExpireAt := 0
  end
  else if ADeadlineMs <= NowMs() then
  begin
    RemoveEntry(Bucket, Prev, E, False);
    Exit(True);
  end
  else
    E^.ExpireAt := ADeadlineMs;
  Result := True;
end;

function TCacheStore.Persist(const AKey: TSlice): Boolean;
var
  Hash: QWord;
  Bucket: Integer;
  Prev, E: PCacheEntry;
begin
  { True only when a deadline was actually cleared: Persist on a key with no TTL
    is False, or a client calling it in a loop would believe it did something. }
  Result := False;
  Hash := HashOf(AKey);
  E := FindEntry(AKey, Hash, Bucket, Prev);
  if E = nil then
    Exit;
  if (E^.ExpireAt <> 0) and (NowMs() >= E^.ExpireAt) then
  begin
    RemoveEntry(Bucket, Prev, E, True);
    Exit;
  end;
  if E^.ExpireAt = 0 then
    Exit;
  E^.ExpireAt := 0;
  Result := True;
end;

{$PUSH}{$Q-}{$R-}
{ Base-10 Int64 out of a value's bytes. No copy: the digits are read in place.

  Accepts an optional sign, then ONE OR MORE digits, and nothing else - so a
  trailing newline or a space makes it not a number, which is the honest answer
  (a client that stored "12 " did not store a counter). Out-of-range digits are
  irNotANumber too: a value that cannot be parsed is not a counter, and the
  store's refusal to touch it is the same either way.

  The arithmetic is guarded so it cannot wrap: the build has overflow checking
  on, which would raise instead. }
function ParseInt64Slice(const S: TSlice; out V: Int64): Boolean;
var
  I: PtrUInt;
  Neg: Boolean;
  Acc, Limit: QWord;
  Digit: Integer;
begin
  Result := False;
  V := 0;
  if S.Len = 0 then
    Exit;
  I := 0;
  Neg := False;
  if S.P[0] = Ord('-') then
  begin
    Neg := True;
    I := 1;
  end
  else if S.P[0] = Ord('+') then
    I := 1;
  if I >= S.Len then
    Exit;                        { a sign with no digits }

  if Neg then
    Limit := QWord(High(Int64)) + 1
  else
    Limit := QWord(High(Int64));

  Acc := 0;
  while I < S.Len do
  begin
    if (S.P[I] < Ord('0')) or (S.P[I] > Ord('9')) then
      Exit;
    Digit := S.P[I] - Ord('0');
    if Acc > (Limit - QWord(Digit)) div 10 then
      Exit;                      { would not fit an Int64 }
    Acc := Acc * 10 + QWord(Digit);
    Inc(I);
  end;

  if Neg then
  begin
    if Acc = QWord(High(Int64)) + 1 then
      V := Low(Int64)
    else
      V := -Int64(Acc);
  end
  else
    V := Int64(Acc);
  Result := True;
end;
{$POP}

function TCacheStore.IncrBy(const AKey: TSlice; ADelta: Int64;
  out ANewValue: Int64): TCacheIncrResult;
var
  Hash: QWord;
  Bucket: Integer;
  Prev, E: PCacheEntry;
  Cur, ExpireAt: Int64;
  Text: AnsiString;
  Res: TCacheSetResult;
begin
  ANewValue := 0;
  if AKey.Len > FMaxKeyBytes then
    Exit(irKeyTooLarge);

  Hash := HashOf(AKey);
  E := FindEntry(AKey, Hash, Bucket, Prev);

  { An expired key is MISSING - the counter starts from zero, and the stale
    block goes now so the SetValue below sees an empty slot. }
  if (E <> nil) and (E^.ExpireAt <> 0) and (NowMs() >= E^.ExpireAt) then
  begin
    RemoveEntry(Bucket, Prev, E, True);
    E := nil;
  end;

  if E = nil then
  begin
    Cur := 0;
    ExpireAt := 0;
  end
  else
  begin
    if not ParseInt64Slice(EntryValue(E), Cur) then
      Exit(irNotANumber);
    ExpireAt := E^.ExpireAt;
  end;

  { OVERFLOW CHECKED BEFORE THE ADDITION: the build has overflow checks on, so
    Cur + ADelta would RAISE rather than wrap - and the refusal has to leave the
    key untouched, which an exception thrown from here could not promise. }
  if (ADelta > 0) and (Cur > High(Int64) - ADelta) then
    Exit(irOverflow);
  if (ADelta < 0) and (Cur < Low(Int64) - ADelta) then
    Exit(irOverflow);
  ANewValue := Cur + ADelta;

  Text := AnsiString(IntToStr(ANewValue));
  if E = nil then
    { A fresh key: no deadline of its own. }
    Res := SetValue(AKey, SliceOf(PAnsiChar(Text), PtrUInt(Length(Text))), 0,
      False, False)
  else
    { AOnlyIfPresent: the entry was just found, so this can only update it -
      and the deadline is carried over, which is what "preserves the TTL"
      means. }
    Res := SetValue(AKey, SliceOf(PAnsiChar(Text), PtrUInt(Length(Text))),
      ExpireAt, False, True);

  { Every branch named: -Sew turns an unhandled enum branch into a warning, and
    one of them would be an enum value added later going unconsidered. }
  case Res of
    srOk:            Result := irOk;
    srOutOfMemory:   Result := irOutOfMemory;
    srKeyTooLarge:   Result := irKeyTooLarge;
    srValueTooLarge: Result := irOutOfMemory;  { a counter is <= 20 digits, so
                                                 this cannot fire; there is no
                                                 irValueTooLarge to map it to }
    srNotSet:        Result := irOk;           { cannot happen: the flags above
                                                 never decline on a found key }
  end;
end;

function TCacheStore.Sweep: Integer;
var
  Checked, I, Bucket: Integer;
  Now: Int64;
  E, Prev, Next: PCacheEntry;
begin
  { BOUNDED PER CALL: at most FSweepBucketsPerTurn buckets, continuing from a
    rotating cursor, so the cost is amortised and worst-case bounded - a turn
    never stalls reclaiming an arbitrary number of expired keys. }
  Result := 0;
  if FBucketCount = 0 then
    Exit;
  Now := NowMs();
  Checked := 0;
  while Checked < FSweepBucketsPerTurn do
  begin
    Bucket := FSweepCursor;
    E := FBuckets[Bucket];
    Prev := nil;
    while E <> nil do
    begin
      Next := E^.Next;
      if (E^.ExpireAt <> 0) and (Now >= E^.ExpireAt) then
      begin
        if Prev = nil then
          FBuckets[Bucket] := Next
        else
          Prev^.Next := Next;
        Dec(FCount);
        Give(Int64(EntryBlock(SizeOf(TCacheEntry), E^.KeyLen, E^.ValueLen)));
        Inc(FStats.ExpiredKeys);
        Inc(FStats.SweptKeys);
        FreeMem(E);
        Inc(Result);
      end
      else
        Prev := E;
      E := Next;
    end;
    FSweepCursor := (FSweepCursor + 1) mod FBucketCount;
    Inc(Checked);
  end;
end;

procedure TCacheStore.FlushAll;
var
  I: Integer;
  E, Next: PCacheEntry;
begin
  { Keys and the byte accounting go; the bucket ARRAY stays (it is the shape the
    table has grown into, and re-growing it on the next write would be pointless),
    and the cumulative stats stay - an operator reading RejectedWrites after a
    FLUSHALL must not see them reset.

    ONLY THIS STORE'S SHARE is released: the counter is shared with its
    siblings, so zeroing it would erase their accounting. }
  for I := 0 to FBucketCount - 1 do
  begin
    E := FBuckets[I];
    while E <> nil do
    begin
      Next := E^.Next;
      FreeMem(E);
      E := Next;
    end;
    FBuckets[I] := nil;
  end;
  FCount := 0;
  Give(FMyBytes);
  FMyBytes := 0;
  FSweepCursor := 0;
end;

end.
