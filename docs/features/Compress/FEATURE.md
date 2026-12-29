# Feature: Compress (the compression library)

**Status:** scoped — this file; **no SPEC yet**.
**See:** `docs/guidelines/architecture.md` (`src/support` — leaf helpers).

## Overview

A small **compression library** in `src/support` (index 1): deflate/inflate on
byte buffers, a stream pair for large data, and a bounded decompression so a
compressed bomb cannot exhaust memory.

It exists because the framework needs deflate in two places and has it in
neither:

- **Storage** wants a compression capability (a compressed blob with the plaintext
  size recorded), and no backend compresses for you — S3 stores a
  `Content-Encoding` *label*, it does not compress the bytes.
- **WebSocket** deferred `permessage-deflate` (RFC 7692) explicitly, and the
  Autobahn conformance run reports its 216 compression cases as
  UNIMPLEMENTED.

Both need the same primitive, so it is a library of its own rather than a helper
inside a driver.

## Problem Statement

There is **no compression in the tree at all** today: no `zstream`, `paszlib` or
`zlib` in any `uses` clause, no `Content-Encoding` handling in `src/http`, and the
only mentions of the word are in SHA-256's block function and a note in
`Wirthy.NetWebSocketMessage.pas` saying compression is deferred.

The tempting shortcut is FPC's `zlib` unit — but it is a **dynamic binding to
`libz.so`**, which puts a runtime dependency on the host's library into a binary
whose premise is "one compiled binary with no runtime" (`README`, AGENTS.md).

**Rung 3 of the Ponytail ladder, asked honestly:** does the standard library
already do it? **Yes** — `paszlib` ships with FPC and is **pure Pascal**. A
probe on this machine: `TCompressionStream(clDefault)` compressed 2,000 bytes to
**25**, and `ldd` reported *not a dynamic executable* — paszlib links statically,
no `libz.so` anywhere. No vendored dependency, no C, no new unit to fetch.

So the gap is not "can we deflate" — it is **a library with a stated contract,
a bound on decompression, and a name the rest of the tree can depend on**.

## Goals

- `Deflate`/`Inflate` on byte buffers, and a `TStream` pair for data too large to
  hold — both over `paszlib`, **statically** (never the dynamic `zlib` unit).
- **Both wire formats**: the zlib wrapper (RFC 1950, what HTTP and WebSocket
  per-message deflate use) and the gzip container (RFC 1952, what a `.gz` file is).
- **A bounded inflate.** A decompression bomb is the same class of problem as a
  deeply nested `TSerializable` — the output is capped by a declared size or an
  explicit ceiling, and exceeding it is an error, never an OOM.
- One dependency: `sysutils`/`classes` and FPC's own `paszlib`. Nothing of ours.
- A **capability-free leaf**: `src/support` may use nothing of ours, so every
  library above it can use this.

## Non-Goals

- No streaming `zstd`/`lz4` — not in FPC's standard distribution, and neither is
  used anywhere in the tree.
- No archive formats (zip/tar), no file naming, no encryption.
- No HTTP content negotiation: whether a response is compressed is `src/http`'s
  decision; this library only deflates and inflates bytes.
- No `permessage-deflate` negotiation — that is WebSocket's, using this library.

## Scope

- `src/support/Wirthy.Compress.pas` — the unit.
- `docs/features/Compress/Compress_v1.SPEC.md` — the design (the next artefact).

## Acceptance Criteria

### Functional

- [ ] `Deflate`/`Inflate` on byte buffers (zlib format) round-trip.
- [ ] `GzipEncode`/`GzipDecode` (RFC 1952 container) round-trip, and a gzip file
      written by another tool decodes.
- [ ] A stream pair (`TCompressionStream`-shaped) for data too large to hold.
- [ ] `InflateBounded` refuses output past a declared size or an explicit ceiling,
      and names the limit — never truncates and never OOMs.
- [ ] A corrupt stream is a value (`False` + a reason), never an exception —
      the `TDbClient.Open(out AError)` idiom.

### Non-Functional

- [ ] **Static**: the binary has no `libz.so` dependency (`ldd` shows no dynamic
      zlib).
- [ ] No compaction/compression ratio promise: correctness and boundedness are
      the contract, not a ratio.
- [ ] Linux and macOS.

## Success Criteria

- [ ] `make check` green.
- [ ] A round-trip test per format, plus a bomb-bounded test that can fail.
- [ ] The WebSocket `permessage-deflate` deferral and the Storage compression
      capability both have something to build on.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- `src/support` is index 1 — leaf: it may use nothing of ours.
- Use **`paszlib`**, never the dynamic `zlib` unit.

## Dependencies

### Internal

- `src/support` — the library lives here.

### External

- FPC's bundled **`paszlib`** (pure Pascal, statically linked).
