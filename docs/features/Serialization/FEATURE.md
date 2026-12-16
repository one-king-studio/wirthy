# Feature: Serialization (the Value primitive)

**Status:** planned — `FEATURE.md` only. No `SPEC.md`, no code.

## What it is

Two things, and the first is the point:

1. **`TSerializable`** — a POD, arena-owned representation of a typed value covering the
   **full RESP3 type set**: null, boolean, int64, bignum, double, bytes,
   simple-string, simple-error, blob-error, verbatim, list, map, set, and
   attribute-attached values. The shape everything serializes *to* and *from*.
2. **Codecs** for it — **RESP3** (all of it, including streamed forms; with RESP2
   compatibility on the wire) and **JSON**, both producing and consuming
   `TSerializable`.

It is the serialization substrate the rest of the runtime shares. It is not a
protocol; it knows nothing about sockets, HTTP or Redis.

## Why it exists

Three consumers, each blocked without it:

- **The event bus** needs to move typed events between processes. A Pascal record
  cannot cross a `fork`; something has to turn it into bytes and back.
- **The cache (RESP server)** needs a codec anyway. RESP is the wire format, and
  writing it twice — once for the cache, once for the bus — is what this feature
  prevents.
- **HTTP** needs JSON: request bodies, API responses, config files. Today the
  framework has **no JSON at all**, so an API returning structured data is
  impossible.

The ordering matters: this is *smaller* than the event bus and unblocks it, so it
genuinely goes first. It also settles the framing question that has been open
since the events design — the codec lives in `src/support` (index 1), so `events`
(6), `cache` (7) and `http` (15) can all reach it, and nobody duplicates it.

## Why RESP3 as the primary format

Its type set maps onto `TSerializable` — and with **full RESP3 support** (see below), onto
a deliberately wider one:

| RESP3 | Prefix | `TSerializable` |
| --- | --- | --- |
| Blob string | `$` | bytes |
| Streamed string | `$?` + `;chunks` | bytes (assembled) |
| Simple string | `+` | simple-string |
| Simple error | `-` | simple-error |
| Blob error | `!` | blob-error |
| Number | `:` | int64 |
| Big number | `(` | bignum (arbitrary precision, as text) |
| Double | `,` | double |
| Boolean | `#` | bool |
| Null | `_` | null |
| Verbatim string | `=` | verbatim (format tag + bytes) |
| Array | `*` | list |
| Streamed array | `*?` + `.` | list (assembled) |
| Set | `~` | set |
| Streamed set | `~?` + `.` | set (assembled) |
| Map | `%` | map |
| Streamed map | `%?` + `.` | map (assembled) |
| Attribute | `|` | attribute (map-shaped, attached) |
| Push | `>` | push (array-shaped, out-of-band) |

Because it is **length-prefixed and binary-safe**, parsing needs no delimiter
scanning and no escaping, and bytes that are not valid UTF-8 survive round-trip —
which JSON cannot do without base64. JSON is the *interoperable* format; RESP3 is
the *efficient* one.

## Full RESP3 is supported, including streaming

This is a deliberate scope decision: implement **all** of RESP3, not a subset.
The type table above is the checklist. Three families need care beyond the
obvious:

### 1. Streamed strings — `$?`

The length is unknown until the data ends, so the string arrives as chunks:

```
$?\r\n
;4\r\nHell\r\n
;5\r\no wor\r\n
;1\r\nd\r\n
;0\r\n            ← terminator, an empty chunk
```

The `;0\r\n` is the end marker. A decoder must **accumulate** chunks until it is
seen; the final value is one `bytes` value, indistinguishable from a `$n` string
once assembled.

### 2. Streamed aggregates — `*?`, `~?`, `%?`

Length unknown until the terminator `.` (a lone dot + CRLF):

```
*?\r\n
:1\r\n
:2\r\n
:3\r\n
.\r\n
```

For `%?` the emitter must send an **even** number of elements, since each pair is
key then value — an odd count is a protocol error the decoder must catch rather
than mis-pair.

### 3. Attributes and pushes

- **Attribute** (`|`): a map-shaped block that *precedes* a reply. A decoder must
  attach it to the value that follows rather than returning it as the value.
- **Push** (`>`): array-shaped, out-of-band, may arrive **interleaved with the
  reply** to an in-flight command. A decoder must surface it separately so a
  caller is not left with a push where it expected its reply.

### The design consequence this forces

Streamed strings and streamed aggregates mean the decoder **cannot be a pure
"parse one value from a complete buffer" function**. It needs an incremental state
machine that can suspend mid-value. That affects `TSerializable`'s construction (a list
built up in chunks is not a single allocation) and it is why the incremental
contract in the acceptance criteria is not optional.

For an **event bus** that is easy to sidestep — events are small and complete — but
for a **cache protocol** it is unavoidable: `redis-cli` and real clients will send
streamed forms, and a decoder that silently rejects `$?` is not RESP3.


## The trap that shapes the whole design

A first attempt at this existed and never completed. It is worth recording why,
because the natural shape is the wrong one for this codebase.

```pascal
PJsonEntries = ^TJsonEntries;
TJsonEntries = Array of TJsonEntry;

function JsonObject(const Entries: TJsonEntries): TJsonObject;
begin
  JsonObject.ObjectValue := PJsonEntries(Entries);   { borrowed pointer }
end;
```

`Entries` is a `const` dynamic array. Casting it stores the raw pointer but never
increments the reference count, so the array dies at return and **every result is
a dangling pointer**. Three further defects in the same unit:

- `FreeValue` frees items but never releases the array header (`SetLength(..., 0)`
  missing) — every object and array leaks its header.
- `FreeValue` recurses with no depth limit — hostile input blows the stack.
- `StrNew`/`StrDispose` per key and per string fights the arena the codebase
  already has.

`fpc-gotchas.md` states the rule this violates:

> a record that implements management operators is a **MANAGED** type. Do not put
> one in a flat array, `FillChar` it, `Move` it, or store it in a buffer pool.

**Therefore: `TSerializable` is POD and arena-owned.** Every node is allocated from a
caller-supplied `TArena`; the arena is reset to free everything in O(1); nothing
is reference-counted, so there are no cycles to break and no hidden lifecycle.
This is also why an explicit `Count` + pointer pair replaces the array header —
nothing depends on a refcount surviving a `Move`.

That property is what lets a `TSerializable` be built, encoded, and dropped inside a
request without a single heap allocation in the steady state.

## Goals

- One `TSerializable` that both codecs share, so a value read from RESP can be written
  as JSON and vice versa.
- **POD**: `FillChar`-safe, `Move`-safe, no managed fields, no refcounting.
- **Complete RESP3**: every type, including streamed strings, streamed
  aggregates, push, attributes, sets, verbatim strings, errors and bignums.
- **RESP2 compatibility** both ways, with RESP3-only types degraded explicitly
  rather than emitted as invalid RESP2.
- JSON in and out, good enough for HTTP bodies today, with a **total** mapping
  from `TSerializable` — including the types JSON has no native form for.
- Pure: bytes in, `TSerializable` out. No sockets, no threads, no protocol state.
- **Incremental**: the decoder is a resumable state machine, because streamed
  forms cannot be parsed from a single complete buffer.
- Bounded: every parse is limited by caller-supplied caps and depth, so hostile
  input cannot exhaust memory or stack.

## User stories

- As an application developer, I want to return JSON from a handler, so that an
  API can serve structured data.
- As an event-bus author, I want to encode a typed event and decode it in another
  process, so that events can cross a `fork`.
- As a cache author, I want one RESP codec I can reuse, so that the bus and the
  cache do not each implement framing.
- As a test author, I want to encode and decode with byte arrays only, so that
  codec tests need no socket and no loop.

## Acceptance Criteria

### Functional Requirements

- [ ] `TSerializable` supports every RESP3 type: null, bool, int64, bignum, double,
      bytes, simple-string, simple-error, blob-error, verbatim (with format tag),
      list, map, **set**, and attribute-attached values.
- [ ] Constructors/destructors are arena-scoped: `Done`/`Reset` on the arena
      frees every node in O(1).
- [ ] RESP3 encode for every supported type.
- [ ] RESP3 decode for every supported type, including `%` map, `~` set,
      `,` double, `#` boolean, `_` null, `(` bignum, `=` verbatim, `-`/`!` errors,
      and `|` attributes.
- [ ] **Streamed strings** (`$?`): decode assembles `;chunk` sequences until
      `;0`, producing one bytes value. Encode can emit a streamed string when the
      caller supplies chunks.
- [ ] **Streamed aggregates** (`*?`, `~?`, `%?`): decode assembles until the `.`
      terminator. For `%?`, an odd element count is a protocol error, not a
      mis-paired map.
- [ ] **Push** (`>`): decoded and surfaced separately from the in-flight reply, so
      a caller is never handed a push where it expected a reply.
- [ ] **Incremental decode**: the parser is a state machine that suspends
      mid-value and reports "need more bytes", so `$?`/`*?` and any truncated
      buffer are handled without losing position.
- [ ] **RESP2 compatibility both ways**: decode treats RESP2 replies as valid
      input, and an encoder flag emits RESP2 (`*` for maps, no `,`/`#`/`_`/
      streamed forms) for clients that never sent `HELLO 3`. RESP2 has no set,
      push, attribute, double or boolean — the encoder must degrade them
      explicitly rather than silently emitting invalid RESP2.
- [ ] JSON encode for every supported type, with correct string escaping
      (`"`, `\`, control chars) and UTF-8 passthrough.
- [ ] JSON decode for every supported type, with correct escape handling and
      surrogate pairs.
- [ ] **JSON refuses what JSON cannot hold**: every kind either encodes natively
      or is refused with `jeNotRepresentable` — never translated into a
      look-alike. `vkSet`, errors, verbatim, bignums, pushes, non-UTF-8 bytes,
      non-finite doubles and non-string map keys are refused. The same rule
      applies to TOML, and each format owns its mapping through its own view
      record (`TJsonValue`, `TTomlValue`) with an explicit cast.
- [ ] Round-trip is exact for: null, bool, int64 (including min/max), double
      (including inf/-inf/nan policy), empty bytes, embedded NUL in bytes, empty
      list, empty map, empty set, nested structures to the depth limit.
- [ ] A value decoded from RESP3 encodes to equivalent JSON, and vice versa —
      the cross-codec property is tested, not assumed.
- [ ] Empty bulk string and null are **distinct** and both survive round-trip.
      (RESP2 conflates them; the conflation must be explicit.)

### Non-Functional Requirements

- [ ] **POD verified by construction**: a test asserts `TSerializable` contains no
      managed field (compile-time `SizeOf` check plus a `FillChar` round-trip
      test), because the reactor's connection state depends on this discipline.
- [ ] **Bounded**: max depth and max total bytes are caller-supplied; exceeding
      either fails cleanly. A test feeds a 10,000-deep nested array and asserts
      a clean failure, not a stack overflow.
- [ ] **No allocation in the steady state** for a value built and consumed within
      one arena: a test asserts zero `GetMem` after arena warm-up.
- [ ] Decoder never reads past the supplied length (fuzzed with truncated and
      adversarial inputs mirroring `TestHttpParserAdversarial`).
- [ ] `make check` green, including the leak gate.
- [ ] Portability: no platform-specific primitives.

## Success Metrics

### Quantitative

- RESP3 decode: **≥ 100 MB/s** for bulk-string-heavy input (the format's main
  advantage is that it should be trivially fast).
- JSON decode: **≥ 50 MB/s**.
- Zero heap allocations per encode/decode cycle in the steady state, verified by
  a counting allocator rather than asserted.

### Qualitative

- A reader can tell from the unit which format is canonical (RESP3) and why.
- Adding a third codec later touches no `TSerializable` code.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- `src/support` is index 1: it may use `src/async` and itself, and **nothing
  else**. No dependency on `net`, `http` or `cache` — that is what makes it
  shareable by all of them.
- `TSerializable` must be safe to `FillChar` and `Move`, because callers will do both.
- Existing support units are the precedent for API shape: `Slice.pas`
  (POD slice helpers) and `Arena.pas` (`Alloc`/`AllocZeroed`/`Reset`/`Done`).

### Business / Time

None. This is a prerequisite; the event bus and the cache both wait on it.

## Dependencies

### Internal

| Depends on | Why |
| --- | --- |
| `src/support` (self) | `TArena` for node allocation, `TSlice` for byte views |

**No dependency on `src/net`.** The RESP *protocol driver* (a `IConnectionProtocol`
implementation) belongs in `src/cache`; only the *codec* lives here. That split is
what lets the bus use the codec without importing cache semantics.

### External

None. No third-party JSON or serialization library — that is the entire point of
the feature.

## Risks

| Risk | Mitigation |
| --- | --- |
| **Lifetime bugs, exactly as in the earlier attempt** — borrowed pointers to temporary arrays | Arena ownership; no refcounted pointers; a round-trip test plus the leak gate |
| **`TSerializable` accidentally becomes managed** — someone adds a `string` field | A compile-time size/shape assertion plus a `FillChar` test; documented in the spec |
| **Deep or large hostile input** — stack overflow or OOM | Caller-supplied depth and byte caps; adversarial tests mirroring the HTTP parser suite |
| **RESP2/RESP3 divergence** — a value round-trips in one and not the other | Cross-codec and cross-version round-trip matrix in the test plan |
| **Two codecs drift** — JSON grows behaviour RESP lacks | Both encode the same `TSerializable`; the cross-codec test is the guard |
| **Scope creep into a protocol** — someone adds socket handling here | Stated in "What it is not": this is a codec, `src/cache` owns the protocol |
| **Incremental decode is harder than it looks** — a resumable state machine, not a function | Explicitly designed as a state machine from the start; "need more bytes" is an acceptance criterion, not a refactor later |
| **Streamed forms break a naive parser** — `$?`/`*?`/`%?` are not parseable from one buffer | Chunk assembly and `.`-terminator tests are acceptance criteria; an odd `%?` element count must error rather than mis-pair |
| **Push interleaved with a reply** — a caller receives a push where it expected its reply | Push is surfaced out-of-band and separately tested; the decoder must never substitute one for the other |
| **Unbounded streamed input** — a `$?` with no `;0` is an infinite stream | The same caller-supplied byte cap applies to assembled streamed values, so an unterminated stream fails cleanly |
| **JSON cannot represent bignum/set/push natively** | Each format **refuses** what it cannot represent (`jeNotRepresentable` / `teNotRepresentable`) instead of translating it; the cross-codec test asserts the refusal and the mapping tables are the contract |

## Out of Scope

- **The RESP protocol driver** (connection state, `HELLO`, command dispatch) —
  that is the cache feature. This is the codec.
- **Schema/type mapping** from Pascal records to `TSerializable` — reflection over
  published properties is a much larger feature. Typed events use explicit
  encode/decode written by the caller; see Notes.
- **Compression** and any transport concerns.

**Nothing else in RESP3 is out of scope.** Push, streamed strings, streamed
aggregates, attributes, sets, verbatim strings, errors, bignums and doubles are
all in — see the type table above. An earlier draft of this document deferred
push and streaming; that was wrong for a stated reason worth keeping: a decoder
that silently rejects `$?` or `*?` is not RESP3, and real clients send them.

The one **deliberate degradation** is RESP2 output, where the protocol has no
representations for sets, pushes, attributes, doubles, booleans, or streaming.
Those must be explicitly mapped or refused rather than emitted as invalid RESP2.

## Future Considerations

- A **typed-event ergonomics layer**: now that `TSerializable` exists, a `TEvent` base
  with `Encode`/`Decode` gives typed events without reflection. That is the
  events feature's design space, not this one's.
- **Set and streamed types** if RESP3 push or integer-set use cases appear.
- **A counting/metering allocator** to prove the zero-allocation claim in CI
  rather than in a one-off benchmark.
- **Columnar or packed encodings** for high-volume internal events, if the bus
  ever needs to beat 675 ns/event at the supervisor.

## Notes

**ICE:** Impact 9, Confidence 7, Ease 5.

Impact 9 because three separate features are blocked on it and it removes a
duplicated codec. Confidence 7 because the format is fully specified and the
failure mode of the earlier attempt is understood precisely rather than vaguely —
but **full RESP3 including streamed forms is materially more work than the subset
this document first described**, and the incremental decoder has not been
prototyped. Ease 5: the simple types are straightforward; the care is in lifetime,
bounds, the RESP2/RESP3 matrix, and a resumable parser that can suspend mid-value.

The scope was widened deliberately. A decoder that rejects `$?` or `*?` is not
RESP3, and real clients send them, so a partial implementation would have been a
claim the code could not back.

**Typed events, given a `TSerializable`, mean this:**

```pascal
TCacheInvalidated = class(TEvent)
  Key: string;
  procedure Encode(A: TSerializable; AArena: TArena); override;
  procedure Decode(const V: TSerializable); override;
end;
```

Explicit `Encode`/`Decode`, not reflection. Verbose, but it keeps the serializer
free of RTTI, keeps the wire format deterministic, and means the cost of an event
is visible in its own source rather than hidden in a marshaller. The alternative —
published-property reflection — is a bigger feature and a slower one; it can be
added on top of this without changing `TSerializable`.

**Cross-codec round-trip is an acceptance criterion, not a nicety.** The whole
reason for one `TSerializable` rather than two independent parse trees is that a value
read from a RESP client can be written as JSON, and vice versa. If that property
is not tested, the two codecs will drift and the abstraction was not worth buying.
