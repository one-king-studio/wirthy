# Component Specification: Compress v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** specced — no code.
**Unit:** `src/support/Wirthy.Compress.pas` (index 1, `uses: paszlib` and the RTL only).

## Purpose

Deflate and inflate, for the two places the framework needs them and has neither:
the **Storage** compression capability, and WebSocket's deferred
`permessage-deflate`.

It is a leaf: `src/support` uses nothing of ours, so every library above can
use it.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **`paszlib`, never the `zlib` unit** | `zlib` is a dynamic binding to `libz.so` — a runtime dependency in a binary whose premise is "one file, no runtime". `paszlib` is pure Pascal and links statically: verified, a probe's `ldd` says *not a dynamic executable* |
| 2 | **Two formats: zlib (RFC 1950) and gzip (RFC 1952)** | The zlib wrapper is what HTTP and WebSocket per-message deflate use; the gzip container is what a `.gz` file is. Both come from the same deflate engine, one header/trailer apart |
| 3 | **Inflate is bounded** | A decompression bomb is the same class of problem as a deeply nested `TSerializable`: the output is capped by a declared size or an explicit ceiling, and exceeding it is an error — never an OOM |
| 4 | **A corrupt stream is a value**, not an exception | `False` + a reason, the `TDbClient.Open(out AError)` idiom. Compression data is untrusted input |
| 5 | **No ratio promise** | Correctness and boundedness are the contract. A ratio is a benchmark, not a guarantee |
| 6 | **A stream pair for large data** | The same reason Storage has `TBlob`: a buffer API forces the whole thing into memory |
| 7 | **No content negotiation, no archive formats, no encryption** | `src/http` decides whether a response is compressed; this library only moves bytes. zip/tar and crypto are different features |
| 8 | **No zstd / lz4** | Not in FPC's standard distribution and used nowhere in the tree. Adding a vendored C library for a ratio is a decision for a benchmark, not for v1 |

## Contracts

```pascal
unit Wirthy.Compress;

type
  { How hard to work. clNone stores, clFastest/clDefault/clMax trade ratio for
    time. The names mirror paszlib's TCompressionLevel so the mapping is obvious. }
  TCompressLevel = (clNone, clFastest, clDefault, clMax);

  { A compressible buffer: the caller supplies both sides, so nothing allocates
    behind the caller's back and the bound is explicit. }
  function Deflate(const AIn: PByte; AInLen: PtrUInt;
    AOut: PByte; AOutCap: PtrUInt; out AOutLen: PtrUInt;
    ALevel: TCompressLevel = clDefault): Boolean;

  { BOUNDED. AMaxOut is the ceiling: output past it is an error, not a
    truncation, and not an OOM. ANActual is how much the input WOULD produce
    when it exceeds the cap, so the message can name the limit. }
  function Inflate(const AIn: PByte; AInLen: PtrUInt;
    AOut: PByte; AMaxOut: PtrUInt; out AOutLen: PtrUInt;
    out AError: string): Boolean;

  { RFC 1952 container: a gzip header, the deflate body, a CRC32 and an ISIZE
    trailer. GzipEncode writes the container; GzipDecode reads one. }
  function GzipEncode(const AIn: PByte; AInLen: PtrUInt;
    AOut: PByte; AOutCap: PtrUInt; out AOutLen: PtrUInt;
    ALevel: TCompressLevel = clDefault): Boolean;
  function GzipDecode(const AIn: PByte; AInLen: PtrUInt;
    AOut: PByte; AMaxOut: PtrUInt; out AOutLen: PtrUInt;
    out AError: string): Boolean;

  { The whole-buffer cap for the convenience helpers, the StorageMaxReadBytes
    rule generalised: a config-sized blob, not a download. }
  const CompressMaxOutputBytes = 8 * 1024 * 1024;

  { THE STREAM PAIR, for data too large to hold. A pull-based reader over a
    compressed stream - Produce, not a TStream subclass, so it composes with
    TBlobProduce and the HTTP body without an adapter. }
  TInflateReader = class
  public
    constructor Create(AIn: PByte; AInLen: PtrUInt; AMaxOut: PtrUInt);
    destructor Destroy; override;
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBlobState;   { or the local state enum - see below }
    procedure Close;
  end;

  { A push-based writer: deflate a chunk at a time into a sink callback, so the
    compressed output never accumulates. }
  TDeflateWriter = class
  public
    constructor Create(const ASink: TCompressSink; ALevel: TCompressLevel);
    function Write(const ABuf: PByte; ALen: PtrUInt;
      out AError: string): Boolean;
    function Finish(out AError: string): Boolean;
    procedure Abort;
  end;
```

**A note on the state enum.** `TInflateReader.Produce` needs a three-state
result. `src/support` (index 1) cannot use `src/storage` (12), so it cannot use
`TBlobState`; and `src/support` cannot use `src/http` (17) either. So the
library declares **its own** `TCompressState = (csMore, csDone, csError)`, and a
caller adapts at its boundary. That is the same shape as Storage's decision 8
and for the same reason.

## Architecture

- **Owns:** the two wire formats, the bounded inflate, the stream pair.
- **Needs:** `paszlib` (FPC, pure Pascal, static) and `sysutils`/`classes`. No
  unit of ours — it is index 1 and a leaf.
- **Side effects:** none beyond the caller's buffers. No file, no socket, no
  thread, no global.

## Validation rules

- `AMaxOut` is authoritative: an input that would produce more is refused with a
  message naming the ceiling.
- A truncated or corrupt stream is `False` + a reason; no partial output is
  claimed as success.
- `AOutCap` on the compressor side is a capacity, not a limit on the input; a
  buffer too small for the output is `False` (the caller retries with a larger
  one, or uses the stream writer).

## Error handling

| Situation | Answer |
| --- | --- |
| Corrupt deflate stream | `False`, `AError` names the bad block |
| Output past `AMaxOut` | `False`, `AError='inflate would exceed <N> bytes'` |
| Truncated input | `False`, `AError='truncated compressed stream'` |
| Output buffer too small | `False` (compressing) — the caller grows it |
| Not a gzip container | `GzipDecode` refuses with a reason, says which magic was seen |

No exception for bad data. An `ECompressError` exists for a **programming**
error only (a nil buffer with a non-zero length).

## Testing requirements

Colocated `src/support/Wirthy.Compress.Test.pas`, registered in
`tests/WirthyTests.pas`.

- [ ] `DeflateInflateRoundTrips` — a buffer of varied data, and an empty buffer.
- [ ] `GzipRoundTrips` — and a real gzip file produced by `gzip` decodes.
- [ ] `InflateRefusesPastTheCeiling` — a 10× compression bomb is refused naming
      the ceiling, not OOMed.
- [ ] `ACorruptStreamIsAValueNotAnException` — flip a byte; `False` + reason.
- [ ] `ACompressorTooSmallBufferFailsCleanly` — `AOutCap` too small is `False`.
- [ ] `TheStreamReaderMatchesTheBufferApi` — the same bytes via `Produce`.
- [ ] `TheStreamWriterMatchesTheBufferApi` — the same bytes via the sink.
- [ ] `TheBinaryHasNoDynamicZlib` — `ldd` on the test binary shows no `libz.so`
      (the static promise, asserted rather than assumed).
- [ ] `make test-leak` clean — no stream object survives.

## Performance targets

- No allocation per `Produce` call (a stream's internal buffers are fixed at
  construction).
- A round-trip of a 1 MiB buffer is measured and recorded, so a regression is
  visible; no ratio target.

## Security considerations

- **A decompression bomb is the threat**, and decision 3 is the answer: output is
  bounded and the ceiling is an argument, not a constant the caller cannot see.
- **Untrusted input** is the normal case for `Inflate`/`GzipDecode` — a corrupt
  stream is a value, never an exception, never a partial success.
- No secret material is involved; encryption is explicitly not this library.

## Success criteria

- [ ] Every contract implemented; every named test exists and passes.
- [ ] `make check` green.
- [ ] `src/support/Wirthy.Compress.pas` uses nothing of ours (the leaf rule).
- [ ] A binary linking it has no `libz.so` dependency.

## Future considerations

- **WebSocket `permessage-deflate`** — RFC 7692 wraps this library; the 216
  Autobahn compression cases are waiting.
- **Storage `scCompression`** — the SQLite driver's flag column and the S3
  `Content-Encoding` label both need this.
- **A zstd/lz4 path** if a benchmark ever justifies a vendored C library — a
  decision, not a deviation from the static promise.
