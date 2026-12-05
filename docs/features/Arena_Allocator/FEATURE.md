# Arena Allocator

## Overview

A bump allocator with a single reset. It serves two very different consumers
with one mechanism: the **per-request arena** (allocations that all die together
when the response is produced) and the **per-connection state** the reactor
holds for 10,000 concurrent connections.

## Problem Statement

Per-request allocation is the dominant CPU cost in a web framework, and it is
also where the memory story is won or lost. Two facts drive this:

1. **Measured:** 10,000 connections of fixed state cost 2.3 MiB when allocated
   from one slab, versus 2.7 MiB when allocated one-by-one. See
   `docs/research/memory-per-connection.md`.
2. **Measured:** the read-buffer strategy decides everything — 79.1 MiB for a
   fixed 8 KiB per connection versus 16.3 MiB for dynamic allocation at 10k.

Every `GetMem`/`Free` pair is also a possible contention point, and the FPC heap
is a general-purpose allocator optimised for mixed-size lifetime, which is
exactly what a request is *not*. A request allocates many small things and frees
them all at once.

Ponytail first rung: does this need to exist? The RTL has `GetMem`, the heap
manager, and `TList`. None of them offers "free everything at once", which is the
whole point. This is the gap.

## Goals

- Allocate in O(1) with no allocator call per item.
- Free an entire generation in O(1) — one pointer reset, not N frees.
- Be POD: a record, no hidden lifecycle, no ownership ambiguity across threads.
- Support size-class sub-arenas for the reactor's connection table.
- Fail loudly on exhaustion rather than silently returning memory that is not
  there.

## User Stories

- As a request handler, I want to allocate small request-scoped values without
  a `GetMem` each, so that a cheap request stays cheap.
- As the reactor, I want one contiguous block for the connection table, so that
  10,000 connections cost 2.3 MiB instead of 2.7 MiB and one pointer to walk.
- As a worker thread, I want to receive owned data with no hidden refcounts, so
  that handoff needs no synchronization beyond the queue.

## Acceptance Criteria

### Functional

- [x] `New` returns a naturally-aligned block of the requested size.
- [x] `NewZeroed` returns zero-initialised memory.
- [x] Allocation is O(1) and does not call the system allocator per item.
- [x] `Reset` reclaims everything without freeing, in O(1).
- [x] Exhaustion of a fixed capacity raises a typed error rather than
      overrunning.
- [x] `Used` and `HighWater` report consumption.
- [x] A growable mode exists for callers that cannot size the arena up front.

### Non-Functional

- [x] No memory leak under `make test-leak` (the arena frees its own block).
- [x] Capacity above 2 GiB is rejected (32-bit overflow safety).
- [x] Alignment: a 16-byte request never returns a misaligned pointer.

## Success Metrics

### Quantitative

- 10,000 fixed-size state allocations from one arena: the aligned block is
  **240 B** for a 232-byte record (16-byte alignment rounds it up), and the
  RSS-measured figure is **~249 B/connection** - within page-quantization noise
  of the aligned size. See `docs/research/memory-per-connection.md`.
- Note the honest comparison: a raw `GetMem` slab of the same shape measures
  232 B/connection because it pays no alignment padding. The arena's 16-byte
  guarantee costs 3.4% here (78 KB per 10,000 connections) and buys misaligned-
  access safety for every scalar. Recorded as a deliberate trade, not an
  oversight.
- `New` costs a pointer bump plus an alignment mask — no lock, no header.

### Qualitative

- A reader can tell from the API that memory is freed in bulk, not individually.

## Constraints

- Must build with FPC 3.3.1, `{$mode delphi}`, under `-Sew`.
- Must be POD-friendly: usable from another thread without refcount traffic.
- Must live in `src/support` (leaf-most of our libraries).

## Dependencies

- Internal: nothing (leaf).
- External: `SysUtils` for the typed exception only.

## Risks

- **Escaping references.** An arena pointer stored in a long-lived object dangles
  after `Reset`. Mitigation: the SPEC says so explicitly; the API has no Free, so
  the mistake is visible at the call site.
- **Over-allocation.** A fixed capacity sized too large wastes memory; too small
  raises. Mitigation: growable mode, and `HighWater` to calibrate initial size.

## Out of Scope

- Individual free. There is deliberately none.
- Fragment compaction. A bump allocator cannot fragment.
- Finalizers or managed types. The arena is for POD only; a caller needing a
  `string` allocates one normally.
- Concurrency. One arena is single-threaded by contract; sharing it would need a
  lock, which would serialise the reactor. Each thread owns its own.

## Future Considerations

- A pooled set of request arenas, reset and reused between requests.
- A debug mode that fills freed memory with a poison pattern.
