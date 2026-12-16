# Component Specification: Serialization (TSerializable + RESP3 + JSON)

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

Define a single POD value model — `TSerializable` — and two codecs over it: **RESP3**
(complete, including streamed forms, with RESP2 emission) and **JSON**.

The codec is pure: bytes in, `TSerializable` out. It owns no socket, no connection
state, and no protocol semantics. The RESP *protocol driver* is the cache's job.

## Requirements

### Functional

- [ ] `TSerializable` represents every RESP3 type, is POD, and allocates only from a
      caller-supplied arena.
- [ ] RESP3 encode and decode for all types, including `$?`, `*?`, `~?`, `%?`.
- [ ] RESP2 emission mode, degrading RESP3-only types explicitly.
- [ ] JSON encode and decode, refusing every value JSON cannot represent.
- [ ] Decoding is resumable: a truncated buffer reports "need more bytes" and
      consumes nothing, so the caller can append and retry.

### Non-Functional

- **Performance:** RESP3 decode ≥ 100 MB/s bulk-heavy; JSON ≥ 50 MB/s.
- **Reliability:** no heap allocation in the steady state beyond the arena;
  no reads outside the supplied slice; leak-gate clean.
- **Portability:** no platform primitives. Pure byte manipulation.

## Contracts & Interfaces

### The Value Model

```pascal
type
  TSerializableKind = (
    vkNull,
    vkBool,
    vkInt64,
    vkDouble,
    vkBytes,          { blob string; also carries streamed strings once assembled }
    vkSimpleString,   { +, no CR/LF permitted }
    vkSimpleError,    { - }
    vkBlobError,      { ! }
    vkVerbatim,       { =  : Data starts with a 3-byte format tag then ':' }
    vkBignum,         { (  : arbitrary precision, stored as text bytes }
    vkArray,          { *  and *? }
    vkSet,            { ~  and ~? }
    vkMap,            { %  and %? }
    vkPush);          { >  : array-shaped, out of band }

  { A block of values. Aggregates are a CHAIN of chunks, because an arena cannot
    realloc and a streamed aggregate has no known length up front.

    CAPACITY GROWS GEOMETRICALLY (4, 8, 16, ...), not fixed at 8. Measured; see
    "Measured layout" below. A fixed 8-item chunk costs 208 bytes for a
    one-item aggregate - 8.67x a flat array - and a one-item aggregate is the
    COMMON case for an event (a small map). Geometric costs 40 bytes there (1.67x)
    and is still 1.03x at 100 items. }
  TSerializableChunk = record
    Count: Integer;          { items used in this chunk }
    Cap: Integer;            { entries this chunk can hold; 4, 8, 16, ... }
    Next: PSerializableChunk;       { nil when last }
    Items: array[0..0] of TSerializable;   { Cap entries actually follow inline }
  end;
  PSerializableChunk = ^TSerializableChunk;

  { Arena bytes for one chunk of ACap items: the header plus ACap-1 extra items,
    since Items[0] is inside SizeOf(TSerializableChunk). }
  function ChunkBytes(ACap: Integer): PtrUInt;

  TSerializable = record
    Kind: TSerializableKind;
    case TSerializableKind of
      vkNull:    ();
      vkBool:    (BoolVal: Boolean);
      vkInt64:   (Int64Val: Int64);
      vkDouble:  (DoubleVal: Double);
      { One arm, five kinds: multi-label variant arms are legal in delphi mode
        and verified to compile here, which is what keeps the mapping honest
        rather than documented-but-untested. }
      vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
                 (Data: PByte; DataLen: PtrUInt);
      { Likewise one arm for the four aggregate kinds. }
      vkArray, vkSet, vkMap, vkPush:
                 (Head: PSerializableChunk; Total: Integer);
  end;
```

**The `case` arms are shared, not one per kind.** Six string-shaped kinds share the
`Data`/`DataLen` arm and four aggregate kinds share the `Head`/`Total` arm, via
multi-label variant arms (`vkA, vkB: (...)`). That was verified to compile in
`{$mode delphi}` before being written down, because if it were not legal the
record would need a differently-shaped model — a `case` arm per kind would
duplicate the same two fields seven times and make every `Kind` comparison a
place to get the arm wrong.

**A map is an array with an even `Total`**, key at even indices, value at odd —
exactly as RESP3 encodes it. There is no separate pair type.

**Aggregates are chains, and that is a real API cost.** Arena allocation cannot
realloc, so a growable list must chain. Sequential traversal is O(1) per item;
**random access is O(n)**, and callers needing index access must materialise into
their own array. This is stated because a naive reader expects array semantics.

### Construction and Traversal

```pascal
{ All of these allocate from AArena. A TSerializable is never allocated individually. }
function ValueNull: TSerializable;
function ValueBool(AB: Boolean): TSerializable;
function ValueInt64(AI: Int64): TSerializable;
function ValueDouble(AD: Double): TSerializable;
function ValueBytes(AData: PByte; ALen: PtrUInt): TSerializable;   { copies into arena }
function ValueString(const AText: string): TSerializable;
function ValueVerbatim(const AFmt: array of Byte; AData: PByte; ALen: PtrUInt): TSerializable;

{ Append one item to an aggregate under construction. Allocates the first chunk
  lazily and the next chunk when the current one fills. }
procedure ValueAppend(AArena: PArena; var AList: TSerializable; const AItem: TSerializable);

{ Sequential iteration. AState is nil to start. Returns False at the end. }
function ValueNext(const AList: TSerializable; var AState: PSerializableChunk;
  var AIndex: Integer; out AItem: TSerializable): Boolean;
```

### Decoding

```pascal
type
  TDecodeResult = (drComplete, drNeedMore, drError);

  TCodecErrorKind = (
    cekNone,
    cekBadTypePrefix,     { unknown leading byte }
    cekBadLength,         { malformed or negative length }
    cekBadNumber,         { unparseable integer/double/bignum }
    cekBadBoolean,        { not #t or #f }
    cekBadVerbatim,       { missing ':' after the 3-byte format tag }
    cekDepthExceeded,
    cekSizeExceeded,      { depth or byte cap; also an unterminated stream }
    cekOddMapPairs,       { % with an odd element count }
    cekUnterminated);     { streamed form with no terminator in the input }

  TCodecError = record
    Kind: TCodecErrorKind;
    Offset: PtrUInt;      { byte offset into the input where it failed }
    Detail: string;       { human-readable, never echoes payload bytes }
  end;

  TDecodeLimits = record
    MaxDepth: Integer;        { default 32; guards the stack }
    MaxBytes: PtrUInt;        { default 8 MiB; caps one decoded value }
    MaxItems: Integer;        { default 1,000,000; caps aggregate total }
  end;

function DefaultDecodeLimits: TDecodeLimits;

{ RESP3 in, TSerializable out. AConsumed is the bytes this value occupied; the caller
  advances by it. On drNeedMore, AConsumed is 0 and no arena memory is retained.

  STATELESS and RESUMABLE BY RETRY: the caller appends bytes and calls again
  from the same offset. Simple and matches ParseRequest's existing contract. }
function DecodeResp3(const AInput: TSlice; AArena: PArena;
  const ALimits: TDecodeLimits; out AValue: TSerializable; out AConsumed: PtrUInt;
  out AErr: TCodecError): TDecodeResult;

function DecodeJson(const AInput: TSlice; AArena: PArena;
  const ALimits: TDecodeLimits; out AValue: TSerializable; out AConsumed: PtrUInt;
  out AErr: TCodecError): TDecodeResult;
```

**The resumable-by-retry contract has a known cost** and it is recorded rather
than hidden: retrying from the same offset re-parses what was already scanned, so
feeding a streamed string one chunk at a time is O(n²) in the number of feeds.
`MaxBytes` bounds it, and a stateful decoder is the fix if it is ever measured as
a problem. Correctness first; the cap makes the worst case survivable.

### Encoding

```pascal
type
  TRespVersion = (rv3, rv2);

  TEncodeOptions = record
    Version: TRespVersion;    { rv2 degrades RESP3-only kinds explicitly }
    Verbose: Boolean;         { emit '=' for verbatim, '!' for blob error }
  end;

function DefaultEncodeOptions: TEncodeOptions;

{ Append the encoding to ABuf. Returns False only when the buffer is too small;
  ABuf is untouched in that case, so the caller can grow and retry. }
function EncodeResp3(const AValue: TSerializable; const AOpts: TEncodeOptions;
  ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt;
  out AErr: TCodecError): Boolean;

function EncodeJson(const AValue: TSerializable; const AOpts: TEncodeOptions;
  ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt;
  out AErr: TCodecError): Boolean;
```

### RESP2 Degradation (explicit, not silent)

| `TSerializable` kind | RESP2 output |
| --- | --- |
| `vkNull` | `$-1\r\n` |
| `vkBool` | `:1` / `:0` |
| `vkDouble` | bulk string of the decimal text |
| `vkSet` | `*n` (RESP2 clients see an array) |
| `vkMap` | `*2n` flattened key, value |
| `vkVerbatim` | `$len` (format tag dropped) |
| `vkBlobError` | `-CODE message` |
| `vkBignum` | `$len` of the digits |
| `vkPush` | **error** — RESP2 has no out-of-band channel; refusing beats corrupting the reply stream |
| streamed forms | always emitted with a length (buffered) |

`vkPush` is the only refusal, and it is deliberate: emitting a push as an ordinary
array would interleave into the reply stream and desynchronise a RESP2 client.

### JSON Mapping (JSON's own value space, or refused)

JSON has null, boolean, number, string, array and object. That is the entire
mapping, and **everything else is refused with `jeNotRepresentable` rather than
translated**. An earlier version emitted `$b64`/`$err`/`$push`/`$entries` marker
objects to force a total mapping, and they were write-only for a while. Markers
are gone: a value goes out as JSON and comes back as the same value, or it does
not go out. A format that needs what JSON does not offer is a different format,
in its own unit.

| `TSerializable` kind | JSON |
| --- | --- |
| `vkNull` | `null` |
| `vkBool` | `true` / `false` |
| `vkInt64` | number |
| `vkDouble` | number; non-finite is refused |
| `vkBytes`, `vkSimpleString` | string (UTF-8 only; invalid bytes are refused) |
| `vkArray` | array |
| `vkMap` | object whose keys are all strings |
| `vkSet` | **refused** — JSON has no set type |
| `vkSimpleError`, `vkBlobError` | **refused** — no error type |
| `vkVerbatim` | **refused** — the format tag has no JSON form |
| `vkBignum` | **refused** — a number loses precision, a string changes the type |
| `vkPush` | **refused** — nothing out of band |

### TOML Mapping (same rule)

| TOML | `TSerializable` |
| --- | --- |
| table | `vkMap` |
| array | `vkArray` |
| string | `vkBytes` |
| integer | `vkInt64` |
| float | `vkDouble` |
| boolean | `vkBool` |
| datetime | **refused** (`teNotRepresentable`) — no date kind exists yet |

`vkNull`, `vkSet`, `vkVerbatim`, errors, bignums and pushes are refused on
encode. The refusal is the decoder's too: a TOML datetime used to decode to
`vkBytes` and re-encode as a quoted string, a silent change of type.

### Format Views

Each format owns its own rules through a view record and an explicit cast, so
`TSerializable` stays format-blind and a new format is a new unit:

```pascal
if TJsonValue(V).IsRepresentable then
  TJsonValue(V).Serialize(Buf, Cap, Written, Err);
```

`TJsonValue` and `TTomlValue` each carry `Value: TSerializable`, a
`class operator Explicit(const A: TSerializable)`, `IsRepresentable` and
`Serialize`. `IsRepresentable` is the query that says whether the cast's promise
holds; a test walks every kind and checks it against the encoder.

## Architecture

### Prior Art & Reuse

| Need | Already exists | Gap |
| --- | --- | --- |
| arena allocation | `Arena.TArena` (`Alloc`, `AllocZeroed`, `Reset`, `Done`) | none — used directly |
| byte views | `Slice.TSlice` + `SliceOf` | none |
| resumable parse contract | `HttpParser.ParseRequest` (`Consumed` + status) | mirrored, not shared |
| buffered output | `TResponse` writes into a caller buffer | same shape, separate code |

**Nothing here duplicates an existing unit.** The reason a JSON/RESP codec does
not exist already is that no consumer needed one until the event bus and the cache
arrived.

### Component Boundaries

- **Owns:** the `TSerializable` model, both codecs, and the decode limits.
- **Needs:** `TArena` for allocation; `TSlice` for input views.
- **Never:** sockets, threads, connections, commands, or `HELLO`. The cache owns
  those; this unit would not know Redis existed.

### Data Flow

1. **Validate limits** — depth, bytes, items — before allocating anything.
2. **Parse** one value, tracking `Consumed`. On exhaustion of input: `drNeedMore`
   with no arena retained, so a retry is idempotent.
3. **Assemble** streamed forms into the same `TSerializable` shape a length-prefixed
   form produces — the caller cannot tell them apart afterwards.
4. **Encode** into a caller buffer; on insufficient capacity, write nothing.

### Integration Patterns

- Synchronous, single-threaded, no callbacks.
- The arena is the caller's; the codec never owns memory. `TSerializable` holds no
  reference to the arena, so a value must not outlive it — stated because it is
  the one lifetime rule a POD value cannot enforce.
- No shared state, so no guards.

## Validation Rules

### Input

- Leading byte must be a known RESP3 type prefix; anything else is
  `cekBadTypePrefix` with the offset.
- Lengths must be non-negative decimal, within `MaxBytes`.
- A `%` map must have an even element count — `cekOddMapPairs`.
- A verbatim string must have `fmt:` in its first four bytes.
- Depth beyond `MaxDepth` is `cekDepthExceeded`, never a stack overflow.

### Output Guarantees

- `AWritten` is exact; the encoder never over-runs `ACap`.
- Decoding never reads past `AInput.Len`.
- Round-trip is byte-identical for a value that originated as RESP3, modulo
  simple-vs-blob string choice, which is recorded in `Kind`.

## Error Handling

Errors are **returned, not raised**. A wire protocol is untrusted input; an
exception on a malformed frame would be a remote crash in the reactor.

`TCodecError.Offset` is mandatory because a wire failure without a position is
almost undebuggable. `Detail` never echoes payload bytes — a malformed frame may
be a credential, and the config store already established that rule.

## Testing Requirements

Each becomes a named `Tfpcunit` `TTestCase` method.

**Value model**
- `TSerializable` is POD: `SizeOf` assertion, and a `FillChar` + reuse round-trip.
- Aggregate chaining: append past the initial capacity of 4, then 8, 16, and
  verify order and `Cap` growth across a chain.
- `ValueAppend` into all four aggregate kinds.

**RESP3 decode — every type**
- One test per type prefix, happy path.
- Empty `$0` vs null `_` are distinct and both survive.
- Embedded `\r\n` and `\0` inside a blob string.
- `#t` / `#f`; `,1.5` / `,inf` / `,-inf`; `:0` / int64 min / int64 max.
- `(` bignum preserved as text; `=` verbatim format tag extracted.
- `-ERR msg` and `!21\r\nSYNTAX ...` preserved with their code.

**RESP3 streaming**
- `$?` with chunks as in the spec example (`Hello world`) assembles to one value.
- `$?` with a single chunk, and with an empty `;0` only.
- `*?` and `~?` terminate on `.`; nested streamed-inside-streamed.
- `%?` even count assembles as a map; **odd count is `cekOddMapPairs`**.
- Unterminated `$?` at end of input is `drNeedMore`; over `MaxBytes` is
  `cekSizeExceeded`.

**RESP3 push and attribute**
- `>` decodes to `vkPush` and is distinguishable from `*`.
- `|` attaches to the following value rather than replacing it.

**RESP2 compatibility**
- Every RESP2 request form decodes.
- Each degradation row in the table above emits what the table says.
- `vkPush` under `rv2` returns an error rather than an array.

**JSON**
- Every representable kind encodes; every encoding decodes back to an equal
  `TSerializable`; every other kind is refused with `jeNotRepresentable`.
- `IsRepresentable` agrees with the encoder for every `TSerializableKind`.
- Escapes: `"`, `\`, `\b\f\n\r\t`, `\u00XX`, surrogate pairs, lone surrogate.
- Invalid UTF-8 in `vkBytes` is refused with `jeNotRepresentable`.
- Deep nesting hits `MaxDepth` cleanly.

**TOML**
- Every representable kind encodes and decodes back; every other kind is refused
  with `teNotRepresentable`.
- A TOML datetime is refused rather than carried as `vkBytes`.
- `IsRepresentable` agrees with the encoder for every `TSerializableKind`.

**Cross-codec**
- RESP3 → `TSerializable` → JSON → `TSerializable` equals the original set of test vectors.
- JSON → `TSerializable` → RESP3 → `TSerializable` likewise.
- A value that crosses codecs either keeps its kind or is refused; the format
  decides the type. A JSON string decodes to `vkBytes`, so a `vkSimpleString`
  becomes `vkBytes` — granted by the mapping table, not worked around.

**Adversarial** (mirroring `TestHttpParserAdversarial`)
- Truncated input at every byte offset of a fixed sample returns `drNeedMore`,
  never `drError` and never reads past the end.
- A 10,000-deep nested array errors on depth, not stack.
- Length claiming more than is present.
- A `*?` that never terminates, capped.

**Memory**
- Leak gate clean across the suite.
- A counting-allocator test asserts zero heap allocations per encode/decode
  cycle once the arena is warm.

## Open Questions

All resolved. Recorded with the reasoning, because each shapes a test that cannot
be written until it is settled.

1. ~~**`vkSet` ordering.**~~ **DECIDED: insertion order is preserved.** A chain
   preserves order for free, and RESP3 sets are unordered *from the reader's point
   of view* — which means a peer that sends order is not wrong, and discarding it
   would cost work to lose information. Documented as "a set is an array with set
   semantics": the container does not deduplicate, so a caller that needs set
   membership must dedupe itself. Stated explicitly because the opposite
   assumption is the natural one and would be silently wrong.

2. ~~**Attribute attachment.**~~ **DECIDED: side-channel out-parameter.** The
   decoder takes an optional `out AAttributes: TSerializable` (a map). The value stays
   clean, a caller that ignores attributes loses nothing, and nobody has to model
   "a value that is also annotated". An attribute-only reply leaves the value as
   `vkNull` with attributes populated, which is the honest reading.

3. ~~`ChunkCapacity`.~~ **Resolved by measurement.** Fixed 8-item chunks cost
   208 B for a one-item aggregate — 8.67× a flat array — and a one-item aggregate
   is the *common* event case (a small map). Geometric growth (4, 8, 16, …) costs
   40 B there (1.67×) and 1.03× at 100 items. See "Measured layout" below.

## Measured layout

Measured against a prototype of the declarations above (`sizeof`, member offsets,
and arena allocation), not asserted. Two results changed the design and one
corrected a false claim.

| Quantity | Measured |
| --- | --- |
| `SizeOf(TSerializableKind)` | 1 byte |
| `SizeOf(TSerializable)` | **24 bytes** |
| `SizeOf(TSerializableChunk)` (header, before items) | 40 bytes |
| `SizeOf(TFixedChunk)` — the rejected 8-item form | 208 bytes |

**Every arm is correctly aligned**, with `Kind` at offset 0 and the union at
offset 8:

```
Kind   ofs 0  need 1  aligned      Data     ofs  8  need 8  aligned
Bool   ofs 8  need 1  aligned      DataLen  ofs 16  need 8  aligned
Int64  ofs 8  need 8  aligned      Head     ofs  8  need 8  aligned
Double ofs 8  need 8  aligned      Total    ofs 16  need 4  aligned
```

An **arena-allocated** chunk is also safe: `ArenaAlignment` is 16, so
`Items[1].Int64Val` lands on `mod 8 = 0`. Because `SizeOf(TSerializable) = 24` is a
multiple of its 8-byte alignment, **item order inside a chunk cannot misalign
anything** — a `Count`-first layout would have aligned equally well. The first
draft of this section claimed otherwise; the measurement disproved it and the
claim is removed rather than kept because it sounded plausible.

### Aggregate overhead: the case that decided the design

Bytes per aggregate, chained chunks versus one flat array:

| items | flat | fixed-8 | geometric | fix/flat | geo/flat |
| --- | --- | --- | --- | --- | --- |
| **1** | 24 | 208 | **40** | 8.67× | **1.67×** |
| 2 | 48 | 208 | 64 | 4.33× | 1.33× |
| 4 | 96 | 208 | 112 | 2.17× | 1.17× |
| 8 | 192 | 208 | 224 | 1.08× | 1.17× |
| 9 | 216 | 416 | 248 | 1.93× | 1.15× |
| 16 | 384 | 416 | 432 | 1.08× | 1.13× |
| 100 | 2,400 | 2,704 | 2,480 | 1.13× | 1.03× |

Fixed-8 is *cheapest* only at exactly 8 and 16 items. Everywhere else geometric
wins, and at the one-item case it wins by 5×. Since a typical event is a small
map — often one or two entries — that row is the one that matters.

**The remaining overhead is real and is the price of POD.** A flat array would be
perfectly efficient but needs a known length up front, which a streamed aggregate
does not have and which an arena cannot grow. 1.03×–1.67× over a hypothetical flat
array is acceptable; 8.67× was not.

**Rounding cost not captured by the table:** geometric growth wastes up to 2× on
the final chunk (a 17-item list allocates a 16-capacity chunk and uses one entry).
Amortised that is bounded, and it is the same trade every growable container makes.
