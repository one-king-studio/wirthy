# Feature: Serialization (the Value primitive)

**Status:** planned — `FEATURE.md` only. No `SPEC.md`, no code.

## What it is

Two things, and the first is the point:

1. **`TValue`** — a POD, arena-owned representation of a typed value: null,
   boolean, integer, double, string/bytes, list, map. The shape everything
   serializes *to* and *from*.
2. **Codecs** for it — **RESP3** (with RESP2 compatibility on the wire) and
   **JSON**, both producing and consuming `TValue`.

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

Its type set maps almost 1:1 onto `TValue`:

| RESP3 | `TValue` | Prefix |
| --- | --- | --- |
| Null | null | `_` |
| Boolean | bool | `#t` / `#f` |
| Integer | int64 | `:123` |
| Double | double | `,1.5` |
| Bulk string / Blob | bytes | `$len` / `=` |
| Array | list | `*n` |
| Map | map | `%n` |
| Set | set | `~n` |

Because it is **length-prefixed and binary-safe**, parsing needs no delimiter
scanning and no escaping, and bytes that are not valid UTF-8 survive round-trip —
which JSON cannot do without base64. For a bus and a cache protocol that is
decisive. JSON is the *interoperable* format; RESP3 is the *efficient* one.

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

**Therefore: `TValue` is POD and arena-owned.** Every node is allocated from a
caller-supplied `TArena`; the arena is reset to free everything in O(1); nothing
is reference-counted, so there are no cycles to break and no hidden lifecycle.
This is also why an explicit `Count` + pointer pair replaces the array header —
nothing depends on a refcount surviving a `Move`.

That property is what lets a `TValue` be built, encoded, and dropped inside a
request without a single heap allocation in the steady state.

## Goals

- One `TValue` that both codecs share, so a value read from RESP can be written
  as JSON and vice versa.
- **POD**: `FillChar`-safe, `Move`-safe, no managed fields, no refcounting.
- RESP3 in and out, with **RESP2 compatibility** so a RESP2 client works.
- JSON in and out, good enough for HTTP bodies today.
- Pure: bytes in, `TValue` out. No sockets, no threads, no protocol state.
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

- [ ] `TValue` supports: null, boolean, int64, double, bytes, list, map.
      (Set is mapped onto list or map; see "What it is not".)
- [ ] Constructors/destructors are arena-scoped: `Done`/`Reset` on the arena
      frees every node in O(1).
- [ ] RESP3 encode for every supported type.
- [ ] RESP3 decode for every supported type, including `%` map, `,` double, `#`
      boolean and `_` null.
- [ ] **RESP2 compatibility both ways**: decode treats RESP2 replies as valid
      input, and an encoder flag emits RESP2 (`*` for maps, no `,`/`#`/`_`) for
      clients that never sent `HELLO 3`.
- [ ] JSON encode for every supported type, with correct string escaping
      (`"`, `\`, control chars) and UTF-8 passthrough.
- [ ] JSON decode for every supported type, with correct escape handling and
      surrogate pairs.
- [ ] Round-trip is exact for: null, bool, int64 (including min/max), double
      (including inf/nan policy), empty bytes, embedded NUL in bytes, empty list,
      empty map, nested structures to the depth limit.
- [ ] A value decoded from RESP3 encodes to equivalent JSON, and vice versa —
      the cross-codec property is tested, not assumed.
- [ ] Empty bulk string and null bulk string are **distinct** and both survive
      round-trip. (RESP2 conflates these; the conflation must be explicit.)
- [ ] Parsers are incremental-safe: a truncated buffer reports "need more" rather
      than corrupting state.

### Non-Functional Requirements

- [ ] **POD verified by construction**: a test asserts `TValue` contains no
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
- Adding a third codec later touches no `TValue` code.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- `src/support` is index 1: it may use `src/async` and itself, and **nothing
  else**. No dependency on `net`, `http` or `cache` — that is what makes it
  shareable by all of them.
- `TValue` must be safe to `FillChar` and `Move`, because callers will do both.
- Existing support units are the precedent for API shape: `SupportSlice.pas`
  (POD slice helpers) and `SupportArena.pas` (`Alloc`/`AllocZeroed`/`Reset`/`Done`).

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
| **`TValue` accidentally becomes managed** — someone adds a `string` field | A compile-time size/shape assertion plus a `FillChar` test; documented in the spec |
| **Deep or large hostile input** — stack overflow or OOM | Caller-supplied depth and byte caps; adversarial tests mirroring the HTTP parser suite |
| **RESP2/RESP3 divergence** — a value round-trips in one and not the other | Cross-codec and cross-version round-trip matrix in the test plan |
| **Two codecs drift** — JSON grows behaviour RESP lacks | Both encode the same `TValue`; the cross-codec test is the guard |
| **Scope creep into a protocol** — someone adds socket handling here | Stated in "What it is not": this is a codec, `src/cache` owns the protocol |

## Out of Scope

- **The RESP protocol driver** (connection state, `HELLO`, command dispatch) —
  that is the cache feature.
- **RESP3 push types** (`>`) and **streamed aggregates** (`?`) — neither is needed
  to move an event or answer a cache command; both are additive later.
- **Sets** (`~`) as a distinct `TValue` type. Map onto a list for v1; a set type
  can be added when something needs set semantics rather than list semantics.
- **Verbatim strings** (`=`), **big numbers** (`(`), **attributes** (`|`) —
  deferred. Recorded so their absence is a decision, not an oversight.
- **Schema/type mapping** from Pascal records to `TValue` — reflection over
  published properties is a much larger feature. Typed events use explicit
  encode/decode written by the caller; see Notes.
- **Compression** and any transport concerns.

## Future Considerations

- A **typed-event ergonomics layer**: now that `TValue` exists, a `TEvent` base
  with `Encode`/`Decode` gives typed events without reflection. That is the
  events feature's design space, not this one's.
- **Set and streamed types** if RESP3 push or integer-set use cases appear.
- **A counting/metering allocator** to prove the zero-allocation claim in CI
  rather than in a one-off benchmark.
- **Columnar or packed encodings** for high-volume internal events, if the bus
  ever needs to beat 675 ns/event at the supervisor.

## Notes

**ICE:** Impact 9, Confidence 8, Ease 6.

Impact 9 because three separate features are blocked on it and it removes a
duplicated codec. Confidence 8 because the format is fully specified, the type set
is settled, and the failure mode of the earlier attempt is understood precisely
rather than vaguely. Ease 6: the codecs are straightforward; the care is all in
lifetime, bounds and the RESP2/RESP3 matrix.

**Typed events, given a `TValue`, mean this:**

```pascal
TCacheInvalidated = class(TEvent)
  Key: string;
  procedure Encode(A: TValue; AArena: TArena); override;
  procedure Decode(const V: TValue); override;
end;
```

Explicit `Encode`/`Decode`, not reflection. Verbose, but it keeps the serializer
free of RTTI, keeps the wire format deterministic, and means the cost of an event
is visible in its own source rather than hidden in a marshaller. The alternative —
published-property reflection — is a bigger feature and a slower one; it can be
added on top of this without changing `TValue`.

**Cross-codec round-trip is an acceptance criterion, not a nicety.** The whole
reason for one `TValue` rather than two independent parse trees is that a value
read from a RESP client can be written as JSON, and vice versa. If that property
is not tested, the two codecs will drift and the abstraction was not worth buying.
