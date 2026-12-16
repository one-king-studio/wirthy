# Implementation Plan: Serialization v1

**Related Specification:** `Serialization_v1.SPEC.md`
**Related Feature:** `../FEATURE.md`

## Overview

Task breakdown for `TSerializable` and the RESP3/JSON codecs. Tasks are checkboxes;
update them in real time. Each implementation task starts with a failing test.

Units, in `src/support` (index 1 — may use `async` and itself, nothing else):

| Unit | Holds |
| --- | --- |
| `Serializable.pas` | `TSerializable`, kinds, construction, aggregate traversal |
| `Resp.pas` | RESP3 decode/encode, RESP2 emission |
| `Json.pas` | JSON decode/encode |

## Phases

- [x] **FEATURE.md** written
- [x] **SPEC.md** written, with the memory layout measured rather than asserted
- [x] **TODO.md** (this file), then code

## Phase 1: The value model

Each item is a failing test first, then the minimum that passes.

- [x] Add `TestSerializable` to `tests/WirthyTests.pas` uses clause
- [x] **Test** `SizeOfIsTwentyFour` — pins the POD size; a managed field would
      change it and this fails loudly
- [x] **Implement** `TSerializableKind`, `TSerializable`, `TSerializableChunk` in `Serializable.pas`
- [x] **Test** `FillCharLeavesAReusableValue` — the `fpc-gotchas.md` rule, checked
      rather than assumed
- [x] **Implement** constructors: `ValueNull`, `ValueBool`, `ValueInt64`,
      `ValueDouble`, `ValueBytes`, `ValueString`, `ValueVerbatim`
- [x] **Test** `BytesAreCopiedIntoTheArena` — the source buffer is mutated and the
      value is unchanged
- [x] **Test** `AppendGrowsGeometrically` — 1, 4, 5, 9 items produce chunks of
      capacity 4, then 8, then 16 with counts 1/4/1…; assert `Cap` sequence
- [x] **Implement** `ValueAppend`, `ChunkBytes`
- [x] **Test** `TraversalYieldItemsInOrder` across a chunk boundary
- [x] **Implement** `ValueNext`

## Phase 2: RESP3 decode

Ordered simplest-first so each step is a green increment.

- [x] Add `TestResp` to the runner
- [x] **Test + Implement** scalar types: `_`, `#t/#f`, `:n`, `,d` (incl. `inf`,
      `-inf`), `(` bignum, `+simple`, `-err`, `!bloberr`, `$` blob, `=` verbatim
- [x] **Test** `EmptyBulkAndNullAreDistinct`
- [x] **Test** `BlobPreservesCRLFAndNUL`
- [x] **Test + Implement** aggregates `*`, `~`, `%` with known lengths
- [x] **Test** `OddMapElementCountIsAnError` — `cekOddMapPairs`, not a mis-pair
- [x] **Test + Implement** `$?` streamed string, using the spec's own
      `Hello world` example verbatim
- [x] **Test + Implement** `*?`, `~?`, `%?` with the `.` terminator
- [x] **Test** `StreamedAndLengthPrefixedProduceIdenticalValues`
- [x] **Test + Implement** `>` push, surfaced so it is distinguishable from `*`
- [x] **Test + Implement** `|` attribute, attached to the following value
- [x] **Test** `TruncationAtEveryOffsetIsNeedMore` — for a fixed sample, every
      prefix length returns `drNeedMore`, never `drError`
- [x] **Test** `DeepNestingFailsCleanly` — 10,000-deep errors on depth, no overflow
- [x] **Test** `UnterminatedStreamedStringIsCapped`

## Phase 3: RESP3 encode and RESP2

- [x] **Test + Implement** encode for every kind; byte-exact against the spec
      examples
- [x] **Test** `RoundTripIsIdentical` — decode then encode reproduces the input
- [x] **Test + Implement** RESP2 degradation, one test per row of the SPEC table
- [x] **Test** `PushRefusesUnderResp2` — error, not an array, because emitting it
      would desynchronise a RESP2 client's reply stream

## Phase 4: JSON

- [x] Add `TestJson` to the runner
- [x] **Test + Implement** encode/decode scalars, arrays, objects
- [x] **Test** escaping: `"`, `\`, `\b\f\n\r\t`, `\u00XX`, surrogate pairs, lone
      surrogate rejected
- [x] **Test** `NonUtf8BytesUseTheBase64Form` and round-trip
- [x] **Refused** the kinds JSON cannot represent, with a test per kind
- [x] **Test** `RepresentableAgreesWithTheEncoder` — `IsRepresentable` matches
      the encoder for every `TSerializableKind`

## Phase 5: Cross-codec and adversarial

- [x] **Test** `RespThenJsonThenValueEqualsOriginal` over one vector per kind
- [x] **Test** `JsonThenRespThenValueEqualsOriginal` likewise
- [x] **Test** string kinds keep their `Kind` across a JSON round-trip
- [x] **Test** adversarial corpus mirroring `TestHttpParserAdversarial`
- [x] **Test** a counting allocator shows zero heap allocations per cycle once the
      arena is warm

## Phase 6: Close out

- [x] `make check` green — tests, leak gate, isolation
- [x] Measure RESP3 decode against the SPEC target (≥ 100 MB/s bulk-heavy)
- [x] Add `examples/resp_bench.pas` if the measurement needs a repeatable harness
- [x] Update `SPEC.md` where the implementation diverged
- [x] Rename this file `Serialization_v1.DONE.md` and update `FEATURES.md`

## What shipped, and what is still open

**Every phase is ticked and the code exists**: `Serializable.pas` (the POD
value model), `Resp.pas` (RESP3 with RESP2 emission), `Json.pas`, and — added
after the original plan — `Toml.pas` (decode + encode). Six test suites:
`TestSerializable`, `TestResp`, `TestJson` (33 tests), `TestToml` (24 tests),
plus the cross-codec and adversarial cases.

**THE TWO GAPS ARE CLOSED — BY REMOVING THE FEATURE RATHER THAN FIXING IT.**

Writing the cross-codec round-trip test (which had never existed — no unit
imported both codecs) found that the JSON markers were write-only: the encoder
emitted `$b64`/`$err`/`$push` and `ParseJObject` decoded every object as a
`vkMap`, so a binary blob came back as a map. The decision was **not** to add a
decoder. The markers were a second format wearing JSON's coat, and totality was
the constraint that forced them.

**So the constraint was dropped.** JSON and TOML now refuse any kind they cannot
represent (`jeNotRepresentable` / `teNotRepresentable`) instead of translating
it. Per format:

- JSON refuses `vkSet` (was an array), `vkSimpleError`/`vkBlobError` (was
  `$err`), `vkVerbatim` (was a plain string), `vkBignum` (was a quoted string),
  `vkPush` (was `$push`), non-UTF-8 `vkBytes` (was `$b64`), a non-finite
  `vkDouble` (was a string), and a map key that is not a string (was the
  literal `"?"` — a silent change to the document).
- TOML refuses `vkSet` (was an array), `vkVerbatim`, errors, bignums, pushes,
  `vkNull`, and **a TOML datetime** — which used to decode to `vkBytes` and
  re-encode as a quoted string, the same silent translation.

**Each format owns its rules.** `TJsonValue` and `TTomlValue` are view records
with an explicit cast: `if TJsonValue(V).IsRepresentable then
TJsonValue(V).Serialize(...)`. `TSerializable` stays format-blind, and a new
format is a new unit rather than an edit to the core model. `TJsonOptions`
(`StrictUtf8`, an unimplemented `Pretty`) went with the markers.

**A `vkSimpleString` still comes back as `vkBytes` from JSON** — JSON has one
string type. That is not a gap: the mapping table grants it, and the format
decides the type.

**Still open, not gaps in this version:** no date/datetime kind and no decimal
kind exist in `TSerializable`, so a TOML datetime cannot be carried at all, and
money has to go through `vkDouble`. Adding a kind costs one `case` arm per codec
(the compiler finds them all under `-Sew`) and is deferred until a caller needs
it.

**ALSO ADDED BEYOND THE ORIGINAL PLAN**: the `Support` prefix was dropped from
every unit in `src/support` (`Serializable.pas`, `Slice.pas`, `Arena.pas`,
`Json.pas`, `Resp.pas`, `Version.pas`) and `TValue` renamed `TSerializable`.

## Notes

- **Two SPEC open questions block Phase 2.** Set ordering (proposal: preserve
  insertion order) and attribute attachment (proposal: side-channel out-param)
  need a decision before the aggregate and attribute tests are written, because
  the test *is* the decision written down.
- **Do not add a `string` field to `TSerializable`.** It would make the record managed
  and break every `FillChar` and `Move` in the reactor. Phase 1's size test is
  what catches it.
- Aggregate random access is O(n) by design; if a caller needs indexing, they
  materialise into their own array. Do not add an index cache without measuring
  the need first.
