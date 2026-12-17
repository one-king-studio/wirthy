# Implementation Plan: Cache v1

**Related Specification:** `Cache_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Four units in dependency order, each fully testable before the next: the store
(pure data, a clock it is handed), the protocol driver (bytes, no socket), the
worker (a reactor and a store), then the gate (a closure with no HTTP in it). The
order is deliberate — a failure in the store cannot be confused with a framing
bug, and a framing bug cannot be confused with a deployment bug.

**Phase 0 comes first and is not optional.** It is four small changes in
`src/support` and `src/net`, each in a library the cache already uses. The
driver's design assumes all four; without P1 `QUIT` never closes, without P2 a
pipeline stalls at command 65, without P3 the cache can only listen on every
interface, and without P4 every `GET` hit copies its value. Each has a failing
test named in the SPEC and a precedent already in the tree.

**Not this feature's to edit:** `Makefile` (the `cache-isolation` target),
`docs/features/FEATURES.md` (the status row), `wirthy.mk` (`cache` is already
slotted). Those tasks are listed as *for the owner* and flagged, not claimed.

## Implementation Tasks

### Phase 0: Prerequisites — `src/support` and `src/net`

Each task is a test in the owning library's own colocated suite, written first.

- [ ] **Create branch**: `feature/cache/cache`
- [x] **P1 — `paClose` with queued output.** Test (red):
      `Wirthy.NetReactorCore.Test.ReplyThenCloseIsHonoured` — a protocol that
      writes `+OK\r\n` and returns `paClose`; assert the client reads the bytes
      **and then** sees EOF. It fails today because `DriveProtocol`
      (`src/net/Wirthy.NetReactorCore.pas` ~860-877) returns at the non-empty
      `TakeOutput` and never reaches `case Action of paClose`.
      Implement: record a pending close when `Action = paClose` and output was
      queued; honour it in `DriveProtocolWritable` once `WriteLen` reaches 0;
      clear it in `ReleaseSlot`. This is what the seam already documents
      (`Wirthy.NetProtocol.pas:40`) and what `src/server` duplicates in
      `CloseAfterWrite` — so its own test `ClosesAfterConnectionClose`
      (tests/TestHttpReactor.pas:1353) is the regression check that the fix
      does not double-close. **Do not** edit `src/server` here; noting that its
      workaround becomes deletable is a separate change for its owner.
- [x] **P2 — the empty-slice drain.** Test (red):
      `Wirthy.NetReactorCore.Test.AProtocolIsDrainedAfterItsOutputFlushes` — a
      protocol that buffers two commands and answers one per call; assert both
      replies arrive from a single client send. Fails today: after the flush the
      core returns to `ccReading` and no readable event will come for bytes
      already read.
      Implement: one `OnData(SliceEmpty)` after the write drains, with the
      returned action handled exactly as the read path handles it — the shape
      `Wirthy.ServerHttpReactor.pas:~974` already uses.
- [x] **P3 — loopback bind.** Test (red):
      `Wirthy.NetListen.Test.LoopbackBindIsNotReachableFromAnotherInterface` —
      bind with host `127.0.0.1`, connect from the loopback address, succeed;
      assert `BoundPortOf` still resolves. Implement `ListenOnHost` as declared
      in the SPEC, with `ListenOnPort` delegating to it with `''`; add a
      `BindHost: string` to `TCoreConfig` (empty = today's behaviour) and use it
      in `TReactorCore.Listen`. `tests/TestTcpConnect.pas:422,441` asserts the
      `TListenFamily` set — keep it passing.
- [x] **P4 — non-copying bytes view.** Test (red):
      `Wirthy.Serializable.Test.ValueBytesViewDoesNotAllocate` — assert
      `FArena.Used` is unchanged across the call and that the encoder round-trips
      the bytes. Implement `ValueBytesView(AData, ALen)` as declared in the
      SPEC, with the lifetime rule in its comment (the value must not outlive
      `AData`; the encoder only reads).
- [ ] **Run** `make check` — the four changes alone must leave every gate green
      and every existing suite passing. If `TestHttpReactor` or
      `TestArchitecture` moves, find out why before proceeding.

### Phase 1: The store — `Wirthy.CacheStore`, no socket, no RESP

Colocated tests in `src/cache/Wirthy.CacheStore.Test.pas`; add the unit name to
the `uses` clause of `tests/WirthyTests.pas` (**portal for every test unit below**
— FPC does not auto-link them).

- [x] **Register the test unit** in `tests/WirthyTests.pas`
- [x] **Define the types** from the SPEC's store contract, interface section only
- [x] **Test**: `SetThenGetReturnsTheSameBytes` — red
- [x] **Implement**: the entry block and the bucket array, a fixed initial size
- [x] **Test**: `BinaryKeysAndValuesRoundTrip` — NUL, high bytes, CRLF key, empty
      key, empty value
- [x] **Test**: `OverwriteReplacesValueAndCountIsUnchanged`,
      `OverwriteWithASmallerValueShrinksBytesUsed`
- [x] **Test**: `DelRemovesAndShrinksBytesUsed`, `DelOfAMissingKeyIsFalse`
- [ ] **Test**: `GrowthKeepsEveryKeyRetrievable` — 10 000 keys, past
      `CacheMinBuckets`; assert `Rehashes > 0` and every key reads back
- [ ] **Implement**: growth at `Count > Buckets * 3 div 4`, doubling and
      rehashing
      **The one thing to get right:** the entry is ONE `GetMem` block — record,
      then key bytes, then value bytes — so a rehash moves pointers and never
      copies bytes, and a delete is one `FreeMem`. An overwrite that fits
      updates in place with no allocation and no `FreeMem`.
- [x] **Test**: `TtlOfAMissingKeyIsMinusTwo`,
      `TtlOfAKeyWithNoDeadlineIsMinusOne`,
      `SetDeadlineThenTtlReportsRemaining`, and that `TTL` never reports 0
- [x] **Test**: `AnExpiredKeyIsMissingOnEveryPath` — an injected clock advanced
      past the deadline; assert `Get`/`Exists`/`TtlMs`/`Del` all agree. **No
      sleep in this test.**
- [x] **Test**: `SetDeadlineWithNowOrEarlierDeletesTheKey`
- [x] **Test**: `PersistClearsTheDeadline`, `PersistOnAKeyWithoutATtlIsFalse`
- [x] **Implement**: absolute monotonic deadlines and the lazy check on every
      read path
- [x] **Test**: `IncrOnAMissingKeyStartsAtOne`, `DecrFromZeroIsMinusOne`,
      `IncrByNegativeDeltaDecrements`
- [x] **Test**: `IncrRefusesANonIntegerValueAndLeavesItUnchanged`,
      `IncrRefusesOverflowAndLeavesTheKeyUnchanged`,
      `IncrPreservesTheTtl`
- [x] **Implement**: `IncrBy`, parsing in place and range-checking before the
      write
- [x] **Test**: `AWritePastMaxBytesIsRefusedAndTheStoreIsUnchanged` — assert
      `BytesUsed`, `Count` and that `Get` still returns the old value
- [x] **Test**: `AnInPlaceOverwriteThatFitsIsAllowedAtTheBound` — the delta rule
- [x] **Test**: `ADeleteFollowedByAWriteIsAllowedAgain`
- [x] **Test**: `OverMaxValueBytesIsRefused`, `OverMaxKeyBytesIsRefused`
- [x] **Implement**: the bound on the projected delta, and the atomic refusal
- [ ] **Test**: `SweepReclaimsExpiredKeys`, `SweepReturnsZeroWhenNothingExpired`
- [ ] **Test**: `SweepIsBoundedPerCall`, `SweepCursorWrapsAndReachesEveryBucket`
- [ ] **Implement**: the rotating cursor, `SweepBucketsPerTurn` buckets per call
- [ ] **Test**: `FlushAllEmptiesKeysAndBytesButKeepsTheStats`
- [ ] **Test**: `BytesUsedIsExactAfterACycleOfWritesAndDeletes`
- [ ] **Test**: `DestroyFreesEveryBlock` — a store left with live keys when it is
      freed; `make test-leak` is the assertion
- [ ] **Refactor** while green; `make check` before moving on

### Phase 2: The driver — `Wirthy.CacheProtocol`, bytes in, bytes out

Colocated tests in `src/cache/Wirthy.CacheProtocol.Test.pas`. The fixture is a
store, a config, and an `AnsiString`: **no reactor, no socket, no thread.**

- [ ] **Register the test unit** in `tests/WirthyTests.pas`
- [ ] **Test**: `PingAnswersPong` — red
- [ ] **Implement**: `OnData` that copies into `FInput`, decodes with
      `DecodeResp3`, dispatches, encodes with `RespEncode`, and `TakeOutput`
- [ ] **Test**: `SetThenGetRoundTrips`
- [ ] **Test**: `EveryTruncationOfACommandNeedsMore` — a loop over **every**
      offset. This is the property that lets a partial frame be resumed with no
      stored parser state; if it passes at only some offsets, the driver is
      keeping state it should not.
- [ ] **Test**: `TwoPipelinedCommandsGetTwoRepliesInOrder`
- [ ] **Test**: `ABadCommandDoesNotDesynchroniseTheNext`
- [ ] **Test**: `AGetMissIsNullInResp2AndResp3`
- [ ] **Test**: `HelloThreeSwitchesToResp3MapsAndHelloTwoSwitchesBack`,
      `HelloWithAnUnknownVersionIsNoProto`
- [ ] **Implement**: the command table — verb, arity range, handler — with
      `SliceEqNoCase` for the verb and the arity check before any store call
- [ ] **Test**: `AnUnknownCommandIsCaseFoldedInItsError`
- [ ] **Test**: `AnUnknownCommandNameIsTruncatedAndSanitised` — a verb containing
      CRLF yields **one** `-ERR` line. This is the reply-injection defence; do
      not let it be "simplified" later.
- [ ] **Test**: `WrongArityNamesTheCommandAndStaysOpen`
- [ ] **Implement**: the error replies and the sanitiser (truncate to 32 bytes,
      map anything outside `$20..$7E` to `?`; the arity message quotes the
      table's canonical verb, never the client's bytes)
- [ ] **Test**: `SetOptionClashesAreSyntaxErrors`,
      `SetExZeroIsInvalidExpireTime`, `SetExOverflowIsInvalidExpireTime`
- [ ] **Test**: `SetNxOnAnExistingKeyRepliesNullAndChangesNothing`
- [ ] **Implement**: `SET`'s option walk, in any order, with EX/PX and NX/XX
- [ ] **Test**: `IncrOnANonIntegerIsAnErrorAndTheConnectionStaysOpen`
- [ ] **Test**: `QuitRepliesOkAndReportsClose` — `+OK\r\n` **and** `paClose`
      (P1 is what makes the reply arrive)
- [ ] **Test**: `AMalformedFrameRepliesAndCloses`,
      `AnOversizedInputRepliesAndCloses`,
      `ANonStringArgumentRepliesAndCloses`,
      `AnEmptyCommandRepliesAndCloses`,
      `AnArenaExhaustionRepliesAndCloses`
- [ ] **Test**: `AnUnexpectedExceptionBecomesAnInternalErrorAndAClose` — a
      raising store stub; assert the reply, `paClose`, and the counter
- [ ] **Implement**: the `try/except` around decode/dispatch/encode, with
      `EArenaExhausted` caught before the catch-all
- [ ] **Test**: `APipelineIsBoundedAtSixtyFourPerTurn` — 65 pings; the first call
      answers 64, `OnData(SliceEmpty)` answers the last (needs P2)
- [ ] **Test**: `OutputIsCappedAndTheRestStaysBuffered`
- [ ] **Implement**: the per-turn caps — 64 commands, `MaxOutputBytes` of reply
- [ ] **Test**: `CommandsPerTurnIsResetBetweenCalls`
- [ ] **Test**: `BuffersShrinkBackAfterUse` — after a large command the pending
      sizes are 0 and the retained capacity is at or below `RetainBytes`
- [ ] **Implement**: `Reset` the arena per command; shrink both buffers above
      `RetainBytes` when empty
- [ ] **Test**: `AGetHitDoesNotGrowTheArena` — with P4, `Arena.Used` is unchanged
      across a hit. If this fails, the value is being copied somewhere.
- [ ] **Test**: `IsLongLivedIsTrue`, `TakeUpgradeIsNil`,
      `TheStoreIsOutlivedByNoProtocol`
- [ ] **Implement**: `TCacheMaker` (`of object`, so the factory can be a method)
- [ ] **Refactor** while green; `make check`

### Phase 3: The worker — `Wirthy.CacheWorker`

- [ ] **Register the test unit** in `tests/WirthyTests.pas`
- [ ] **Test**: `ListenBindsAnEphemeralPortAndReportsIt` — red
- [ ] **Implement**: `TCacheWorker` — reactor, store, maker, `OnTurn` sweeping
      and draining the log
- [ ] **Test**: `AttachLocalBusIsAcceptedAndRunStopsOnTheDeadline` — a bounded
      run through `DeadlineMs`, which is why that knob exists (the HTTP cluster
      learned it the hard way)
- [ ] **Test**: `AdoptListenerTakesAnExistingDescriptor`
- [ ] **Implement**: `TCacheClusterSupervisor.CreateWorker` — the whole of a
      cache deployment's clustering
- [ ] **Test**: `NoHttpUnitIsReferenced` — compile the unit with only the
      `cache` closure on the search path (see Phase 4); the compile is the check
- [ ] **Implement**: `AttachWorkerBus` / `AttachLocalBus` — store the bus and
      publish nothing in v1
- [ ] **Refactor** while green; `make check`

### Phase 4: The gate and the socket test

- [ ] **Test** (`tests/TestCacheServer.pas`, the ONE socket-level file):
      `ServesSetAndGetOverATcpSocket` — red
- [ ] **Implement**: nothing new; the test wires a `TReactorCore` with
      `ProtocolFactory := Maker.MakeOne` on port 0 and a client socket
- [ ] **Test**: `QuitClosesTheConnectionAfterItsReply` — `+OK\r\n`, then `recv`
      returns 0. **This is the criterion P1 exists for.**
- [ ] **Test**: `TwoClientsHaveIndependentState` — A `HELLO 3`, B not; one shared
      store
- [ ] **Test**: `APartialCommandArrivesInTwoWritesAndIsAnsweredOnce`
- [ ] **Test**: `StopEndsTheLoopAndTheStoreIsFreed`
- [ ] **Create** `examples/cache_standalone.pas` — builds a store, a protocol
      and a reactor, serves one command through the protocol seam (no socket),
      exits 0
- [ ] **Compile it with the closure only**, exactly as `async-isolation` does:
      `-Fu` over `$(call wirthy-fu,cache)` and nothing else. It must compile and
      run. *(The `cache-isolation` Makefile target is the Makefile owner's; do
      not edit `Makefile` from this feature.)*
- [ ] **Prove the gate can fail**: add `uses Wirthy.HttpTypes;` to a cache unit
      temporarily, watch the target fail to compile, then revert. Record the
      result — a gate that cannot fail is not a gate, and this project has been
      bitten twice by exactly that.
- [ ] **Manual, not in the gate**: check with a stock client (`redis-cli -p
      <port> SET a b`, `GET a`, `HELLO 3`, `QUIT`) and record the transcript in
      the DONE. No external binary becomes a test dependency.

### Phase 5: Validation and close-out

- [ ] **Run**: `make test` — the whole suite, not only the new units
- [ ] **Run**: `make test-leak` — the store owns raw blocks; this is where a
      missed `FreeMem` shows
- [ ] **Run**: `make async-isolation` and the new `cache-isolation`
- [ ] **Run**: `make check` — all gates
- [ ] **Measure** and record in the DONE: unpipelined and pipelined command
      rates on loopback, and the p99 of a `GET` hit on 1 KiB, with the harness
      that produced them
- [ ] **Update the SPEC** if the implemented behaviour diverged — a divergence
      that is not recorded is a spec that has become a lie
- [ ] **Rename** `Cache_v1.TODO.md` → `Cache_v1.DONE.md`
- [ ] **Ask the owner** to update the `Cache` row in `docs/features/FEATURES.md`
      and to add the `cache-isolation` target to `Makefile`'s `check:`. Neither
      is this feature's to edit.

## Dependencies & Ordering

### Must Complete Before Starting

- **P1** and **P2** in `src/net` before Phase 2's pipeline and `QUIT` tests —
  those tests are the failing tests for P1 and P2, which is why they are
  listed there as well as here.
- **P4** before `AGetHitDoesNotGrowTheArena`.
- **P3** before `TCacheWorker.Listen` can default to loopback.
- Phase 1 (the store) before Phase 2 (the driver): the driver calls the store's
  contract and owns no data.
- Phase 2 before Phase 3: the worker constructs the maker.
- The `uses` entry in `tests/WirthyTests.pas` before any new test unit runs at
  all — FPC does not auto-link test units, and a suite that is not listed
  silently does not run.

### Can Be Done in Parallel

- P1–P4 are independent of each other and of the store; they touch different
  files. Two people could do one each.
- The store (Phase 1) and the prerequisites (Phase 0).
- Phase 4's `examples/cache_standalone.pas` alongside Phase 3.
- The store's TTL/expiry tests and its bound tests are independent.

### Critical Path

1. P1 and P2 (the seam behaves as documented)
2. The store: entry block, buckets, growth
3. The store: TTL, the bound, the sweep
4. The driver: decode → dispatch → encode, one command
5. The driver: errors, caps, per-turn limits
6. The worker, then the socket test, then the gate

## Files to Create/Modify

### New Files

```
src/cache/Wirthy.CacheStore.pas
src/cache/Wirthy.CacheStore.Test.pas
src/cache/Wirthy.CacheProtocol.pas
src/cache/Wirthy.CacheProtocol.Test.pas
src/cache/Wirthy.CacheWorker.pas
src/cache/Wirthy.CacheWorker.Test.pas
tests/TestCacheServer.pas
examples/cache_standalone.pas
```

`src/cache/.gitkeep` is left alone until the directory has real content; the
`.gitkeep` then goes, as it did in the other libraries.

### Modified Files

```
tests/WirthyTests.pas                  (six uses entries: three colocated, one integration)
src/net/Wirthy.NetReactorCore.pas      (P1 pending close, P2 empty-slice drain, P3 BindHost)
src/net/Wirthy.NetListen.pas           (P3 ListenOnHost)
src/net/Wirthy.NetReactorCore.Test.pas (P1, P2 failing-first tests)
src/support/Wirthy.Serializable.pas    (P4 ValueBytesView)
src/support/Wirthy.Serializable.Test.pas (P4)
```

### Not Modified — Requested of the Owner

```
Makefile                  (a `cache-isolation` target, and `check:` gaining it)
docs/features/FEATURES.md (the Cache row's status)
src/server/Wirthy.ServerHttpReactor.pas  (its CloseAfterWrite workaround becomes
                           redundant once P1 lands — a SEPARATE change, not here,
                           and not without its own test run)
```

## Success Criteria

- [ ] All tasks above checked
- [ ] Every acceptance criterion in `FEATURE.md` maps to a passing named test
- [ ] `make check` passes, leak gate included
- [ ] The isolation gate compiles and runs with the `cache` closure only, and is
      proven able to fail
- [ ] No lock and no thread in `src/cache`
- [ ] The performance targets in the SPEC are measured and recorded in the DONE
- [ ] Implementation matches the specification, or the SPEC says why not

## Notes & Considerations

Record deviations from the specification here, with the reason.

- **The one design decision most likely to be got wrong:** the store's entry is
  a single `GetMem` block, and the protocol's value is a VIEW (`ValueBytesView`)
  into it. Both exist to keep a `GET` hit allocation-free. If an implementer
  "tidies" either into a copied `AnsiString`, the no-allocation criterion dies
  quietly — `AGetHitDoesNotGrowTheArena` and
  `OverwriteWithASmallerValueShrinksBytesUsed` are the two tests that catch it.
- **The second:** the arena is fixed, reset per command. A growable arena
  relocates its block and dangles every pointer already stored in the argv
  (`Wirthy.Arena`'s own header says so). Growing it to "fix" an exhaustion is a
  use-after-free, not a fix; the correct answer is the error reply and a close.
- **The third:** the sanitiser is security, not tidiness. `RespEncode` writes a
  simple error as `-` + bytes + CRLF. A verb with CRLF in it that reaches the
  error string is a forged reply.
- **Threading:** the store is mutated on the reactor thread only. If a profile
  ever justifies a second thread (an offload pool for a slow command), that is a
  new SPEC version with a lock and a measurement — not a lock added to this one.
- **The prerequisites are the scope risk.** P1 and P2 touch the reactor, which
  every protocol depends on. If either grows beyond the shape described (a
  pending-close flag, one drain call), stop and reconsider rather than widening
  the seam — the cruise is that the seam is already right and the core is
  merely not honouring it.
