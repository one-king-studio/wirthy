# Component Specification: Arena Allocator v1

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

A bump allocator: hand out sequential blocks, reclaim all at once. Used for
per-request allocations and for the reactor's per-connection state.

## Requirements

### Functional

- [ ] Bump allocation, O(1), no system allocator call per item.
- [ ] Single-reset bulk reclaim, O(1).
- [ ] Typed error on exhaustion rather than an overrun.
- [ ] Fixed and growable modes.
- [ ] Stats (`Used`, `HighWater`, `Capacity`) for calibration and tests.

### Non-Functional

- Performance: `New` is a compare, an align, and an increment.
- Reliability: owns exactly one block; frees it in `Destroy`; leak-clean.
- Portability: pure FPC, no platform calls.

## Contracts & Interfaces

### Public API

```pascal
type
  { Raised when a fixed-capacity arena cannot satisfy a request. }
  EArenaExhausted = class(Exception);

  { A bump allocator. POD: no managed fields, safe to copy by value as long as
    exactly one copy is used (it is a handle, not a reference type). }
  TArena = record
  public
    { Reserve ACapacity bytes. AGrowable allows doubling instead of failing. }
    procedure Init(ACapacity: Int64; AGrowable: Boolean = False);
    { Release the block. Safe on an already-released arena. }
    procedure Done;

    { A naturally-aligned block of ASize bytes, or raise EArenaExhausted. }
    function New(ASize: PtrUInt): Pointer;
    { The same, zero-initialised. Use for POD records with padding. }
    function NewZeroed(ASize: PtrUInt): Pointer;
    { Typed convenience: one zeroed record. }
    function NewRecord(ASize: PtrUInt): Pointer;

    { Reclaim everything. O(1). Does NOT free the block. }
    procedure Reset;

    function Used: PtrUInt;
    function Capacity: PtrUInt;
    { Largest Used ever seen since Init - the number to size a fixed arena by. }
    function HighWater: PtrUInt;
  end;
```

### Data Contracts

```pascal
type
  { Alignment contract: every pointer returned is aligned to this. Chosen to
    hold any scalar FPC can produce on x86-64/aarch64 without a split access. }
  TArenaAlignment = 16;
```

Alignment, not packing, is the contract: `New(17)` returns a block of at least
17 usable bytes with the *next* block 16-aligned again. The requested size is
rounded up, so `Used` may exceed the sum of requested sizes.

## Architecture

### Prior Art & Reuse

- **RTL `GetMem`/`FreeMem`**: the underlying block source. The arena calls them
  exactly twice (allocate in `Init`, free in `Done`).
- **`mem_probe` measurements**: established that a contiguous slab allocates
  ~2.3 MiB at 10k versus 2.7 MiB for individual allocations. This unit is the
  mechanism behind that number.
- **Nothing else in the tree**: `src/support` currently holds only
  `SupportVersion`.
- **Rejected**: `TMemoryStream` (copies on grow, not a bump allocator);
  `TList<T>` (per-item capacity growth, not bulk-free).

### Component Boundaries

- **Responsibilities:** block ownership, bump pointer, alignment, exhaustion.
- **Dependencies:** `SysUtils` for `Exception`.
- **Side effects:** none outside its own block.

### Data Flow

1. `Init(n)` reserves one block, records `Base`, `Cur = Base`, `Capacity = n`.
2. `New(sz)` rounds `sz` to the alignment, checks `Cur + rounded <= Base + Capacity`,
   returns `Cur`, advances `Cur`. Growable mode doubles first.
3. `Reset` sets `Cur = Base`, preserving the block and the high-water mark.
4. `Done` frees the block and zeroes the handle.

### Integration Patterns

**Synchronous and single-threaded by contract.** One arena is owned by one
thread at a time. Cross-thread safety comes from *not sharing*, which is why the
type is POD: a handler that must hand work to a worker `Move`s the data out
first, as records, with no ordering hazard.

This is the deliberate inverse of the connection buffer finding: buffers are
**pooled, never concurrently owned**. An arena is the same rule.

## Validation Rules

### Input

- `ACapacity <= 0` is rejected (`EArgumentException`).
- `ACapacity > 2 GiB` is rejected: `PtrUInt` arithmetic for a single block must
  not wrap on a 32-bit build.
- `New(0)` is rejected; a zero-size request is a caller bug, not a vtable.
- Growable mode rejects growth past the 2 GiB ceiling.

### Output Guarantees

- Every returned pointer is `TArenaAlignment`-aligned.
- No pointer is ever returned twice without an intervening `Reset`.
- `Used <= Capacity` always.

## Error Handling

```pascal
type
  { Exhaustion is not fatal-by-exception-by-accident: it means the arena was
    sized wrong, and the caller must learn the size. The message carries the
    numbers needed to fix it. }
  EArenaExhausted = class(Exception);
  { Configuration errors (bad capacity) are the other class. }
```

- `EArenaExhausted` — a fixed arena cannot satisfy the request; message names
  requested, used, and capacity.
- `EArgumentException` — invalid capacity or zero-size request.
- **No silent truncation and no overrun.** Returning nil would push a nil check
  into every caller; overrunning is memory corruption.

## Testing Requirements

- [ ] O(1) bump: N allocations are strictly increasing and non-overlapping.
- [ ] Alignment: every pointer from a mixed-size sequence is 16-aligned.
- [ ] Reset reclaims: after `Reset`, the next pointer equals the first.
- [ ] Exhaustion raises `EArenaExhausted`, and a growable arena instead doubles.
- [ ] `NewZeroed` is actually zero, including padding.
- [ ] `HighWater` survives `Reset`; `Used` does not.
- [ ] Invalid capacity, zero size, and >2 GiB are rejected.
- [ ] No leak under `make test-leak`.

## Performance Targets

- `New`: a compare, an alignment mask, an add. No lock, no header, no branch on
  the common path.
- 10,000 × 232-byte records from one arena: 240 B aligned block per record,
  ~249 B/connection as measured by `mem-probe` (the gap is RSS quantization).
  A raw slab of the same shape measures 232 B because it pays no alignment
  padding - the 16-byte guarantee costs 3.4% and is kept for misaligned-access
  safety.

## Security Considerations

- Exhaustion must fail closed (raise), never overrun: an overrun in a connection
  table is remote memory corruption.
- Zero-size rejection prevents a zero-size allocation from returning the same
  pointer twice, which would alias two live records.

## Success Criteria

- [ ] All contracts implemented.
- [ ] All validation rules enforced.
- [ ] `make check` green.
- [ ] `mem-probe` still reports ≤ 240 B/connection.

## Future Considerations

- A pooled `TRequestArenaSet` (N arenas, reset and reused).
- Poison-on-reset in debug builds.
- Page-backed growth (`mmap`) for very large arenas, so `Done` returns pages.
