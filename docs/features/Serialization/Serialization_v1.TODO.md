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
- [ ] **TODO.md** (this file), then code

## Phase 1: The value model

Each item is a failing test first, then the minimum that passes.

- [ ] Add `TestSerializable` to `tests/WirthyTests.pas` uses clause
- [ ] **Test** `SizeOfIsTwentyFour` — pins the POD size; a managed field would
      change it and this fails loudly
- [ ] **Implement** `TSerializableKind`, `TSerializable`, `TSerializableChunk` in `Serializable.pas`
- [ ] **Test** `FillCharLeavesAReusableValue` — the `fpc-gotchas.md` rule, checked
      rather than assumed
- [ ] **Implement** constructors: `ValueNull`, `ValueBool`, `ValueInt64`,
      `ValueDouble`, `ValueBytes`, `ValueString`, `ValueVerbatim`
- [ ] **Test** `BytesAreCopiedIntoTheArena` — the source buffer is mutated and the
      value is unchanged
- [ ] **Test** `AppendGrowsGeometrically` — 1, 4, 5, 9 items produce chunks of
      capacity 4, then 8, then 16 with counts 1/4/1…; assert `Cap` sequence
- [ ] **Implement** `ValueAppend`, `ChunkBytes`
- [ ] **Test** `TraversalYieldItemsInOrder` across a chunk boundary
- [ ] **Implement** `ValueNext`

## Phase 2: RESP3 decode

Ordered simplest-first so each step is a green increment.

- [ ] Add `TestResp` to the runner
- [ ] **Test + Implement** scalar types: `_`, `#t/#f`, `:n`, `,d` (incl. `inf`,
      `-inf`), `(` bignum, `+simple`, `-err`, `!bloberr`, `$` blob, `=` verbatim
- [ ] **Test** `EmptyBulkAndNullAreDistinct`
- [ ] **Test** `BlobPreservesCRLFAndNUL`
- [ ] **Test + Implement** aggregates `*`, `~`, `%` with known lengths
- [ ] **Test** `OddMapElementCountIsAnError` — `cekOddMapPairs`, not a mis-pair
- [ ] **Test + Implement** `$?` streamed string, using the spec's own
      `Hello world` example verbatim
- [ ] **Test + Implement** `*?`, `~?`, `%?` with the `.` terminator
- [ ] **Test** `StreamedAndLengthPrefixedProduceIdenticalValues`
- [ ] **Test + Implement** `>` push, surfaced so it is distinguishable from `*`
- [ ] **Test + Implement** `|` attribute, attached to the following value
- [ ] **Test** `TruncationAtEveryOffsetIsNeedMore` — for a fixed sample, every
      prefix length returns `drNeedMore`, never `drError`
- [ ] **Test** `DeepNestingFailsCleanly` — 10,000-deep errors on depth, no overflow
- [ ] **Test** `UnterminatedStreamedStringIsCapped`

## Phase 3: RESP3 encode and RESP2

- [ ] **Test + Implement** encode for every kind; byte-exact against the spec
      examples
- [ ] **Test** `RoundTripIsIdentical` — decode then encode reproduces the input
- [ ] **Test + Implement** RESP2 degradation, one test per row of the SPEC table
- [ ] **Test** `PushRefusesUnderResp2` — error, not an array, because emitting it
      would desynchronise a RESP2 client's reply stream

## Phase 4: JSON

- [ ] Add `TestJson` to the runner
- [ ] **Test + Implement** encode/decode scalars, arrays, objects
- [ ] **Test** escaping: `"`, `\`, `\b\f\n\r\t`, `\u00XX`, surrogate pairs, lone
      surrogate rejected
- [ ] **Test** `NonUtf8BytesUseTheBase64Form` and round-trip
- [ ] **Test + Implement** the `$err`, `$b64`, `$entries`, `$push` markers
- [ ] **Test** `JsonMappingIsTotal` — every `TSerializableKind` has a rendering

## Phase 5: Cross-codec and adversarial

- [ ] **Test** `RespThenJsonThenValueEqualsOriginal` over one vector per kind
- [ ] **Test** `JsonThenRespThenValueEqualsOriginal` likewise
- [ ] **Test** string kinds keep their `Kind` across a JSON round-trip
- [ ] **Test** adversarial corpus mirroring `TestHttpParserAdversarial`
- [ ] **Test** a counting allocator shows zero heap allocations per cycle once the
      arena is warm

## Phase 6: Close out

- [ ] `make check` green — tests, leak gate, isolation
- [ ] Measure RESP3 decode against the SPEC target (≥ 100 MB/s bulk-heavy)
- [ ] Add `examples/resp_bench.pas` if the measurement needs a repeatable harness
- [ ] Update `SPEC.md` where the implementation diverged
- [ ] Rename this file `Serialization_v1.DONE.md` and update `FEATURES.md`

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
