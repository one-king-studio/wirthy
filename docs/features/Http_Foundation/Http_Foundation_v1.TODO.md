# Implementation Plan: Http Foundation v1

**Related Specification:** `Http_Foundation_v1.SPEC.md`
**Related Feature:** `../FEATURE.md`

## Overview

One feature, one unit family. The message types and their parser are coupled by
design: the parser's output *is* the record, pointing into the buffer it filled.
The security-critical parser gets its own phase and its own adversarial suite
(Phase 7) so that keeping this as one feature does not mean under-testing it.

Every implementation task starts with a failing test.

## Phase 0: The slice primitive (`src/support`)

Prerequisite, and deliberately in `support`: `validation`, `routing` and
`session` all need a text view, and none of them may depend on `src/http`.

- [ ] **Add the test unit** to `uses` in `tests/WirthyTests.pas`
- [ ] **Test**: `SliceEqMatchesExactBytes` - fails (red)
- [ ] **Implement**: `TSlice`, `SliceOf`, `SliceEmpty`, `SliceIsEmpty`, `SliceEq`
- [ ] **Test**: `SliceEqNoCaseIgnoresCase`
- [ ] **Implement**: case-folding compare (ASCII only; documented)
- [ ] **Test**: `SliceSameComparesTwoSlices`
- [ ] **Test**: `SliceHasCRLFDetectsInjection`
- [ ] **Test**: `SliceTextAllocatesOnlyOnDemand`
- [ ] **Implement**: `SliceText`, `SliceSame`, `SliceSameNoCase`, `SliceHasCRLF`
- [ ] **Test**: an empty slice and a zero-length slice compare equal but a
      one-byte slice does not match empty

## Phase 1: Status table and types (`src/http`)

- [ ] **Add the test unit** to `uses`
- [ ] **Implement**: `src/http/HttpStatus.pas` - the constant table we own
- [ ] **Test**: status codes map to their reason phrases
- [ ] **Implement**: `src/http/HttpTypes.pas` - `TMethod`, `THeader`,
      `TRequest`, `TResponse`, `TParseOutcome`, `TParseResult`, `TParseLimits`,
      `DefaultParseLimits`
- [ ] **Test**: `TypesArePOD` - assert `TRequest`/`TResponse` have no managed field
- [ ] **Test**: method token maps to `TMethod`, unknown maps to `mUnknown`

## Phase 2: Request line

- [ ] **Test**: `ParsesMinimalGetRequest`
- [ ] **Implement**: scan METHOD SP TARGET SP HTTP/x.y CRLF
- [ ] **Test**: `ParsesOriginFormTargetIntoPathAndQuery`
- [ ] **Test**: `ParsesHttp10AndHttp11`
- [ ] **Test**: `TruncatedRequestLineIsIncomplete`
- [ ] **Test**: `BadVersionIs505`, `UnknownMethodIs501`, `TraceConnectIs501`

## Phase 3: Headers

- [ ] **Test**: `ParsesHeadersIntoTheProvidedStore`
- [ ] **Implement**: header scan into `AHeaderStore`, honouring `AHeaderCapacity`
- [ ] **Test**: `HeaderLookupIsCaseInsensitive`
- [ ] **Test**: `RepeatedHeadersAreCountedAndOrdered`
- [ ] **Test**: `HeaderCountOverCapIs431`, `HeaderBytesOverCapIs431`
- [ ] **Test**: `SpaceBeforeColonIs400`, `UnterminatedHeadersIsIncomplete`
- [ ] **Implement**: skip/parse the empty line ending the header section

## Phase 4: Body and completeness

- [ ] **Test**: `ContentLengthBodyIsExact`
- [ ] **Implement**: `Content-Length` parse with overflow check, then body slice
- [ ] **Test**: `BodyOverCapIs413`, `HugeContentLengthIs413WithoutAllocating`
- [ ] **Test**: `PartialBodyIsIncomplete`
- [ ] **Test**: `BothContentLengthAndTransferEncodingIs400`
- [ ] **Test**: `ConflictingContentLengthsIs400`
- [ ] **Test**: `ChunkedIs501`

## Phase 5: Keep-alive and consumption

- [ ] **Test**: `Http11DefaultsToKeepAlive`
- [ ] **Test**: `ConnectionCloseCloses`, `Http10DefaultsToClose`
- [ ] **Implement**: keep-alive resolution from version + `Connection`
- [ ] **Test**: `ConsumedIsExactlyOneRequest`
- [ ] **Test**: `PipelinedBufferAdvancesByConsumed`
- [ ] **Test**: `ByteAtATimeEqualsOnePass` - the resumability property

## Phase 6: Response

- [ ] **Test**: `ResponseSetHeaderRejectsCRLF` - the injection guard
- [ ] **Test**: `SerializeResponseEmitsCorrectContentLength`
- [ ] **Test**: `SerializeIntoTooSmallBufferReturnsZero`
- [ ] **Implement**: `ResponseInit`, `ResponseSetHeader`, `SerializeResponse`
- [ ] **Test**: `CloseAfterFollowsStatusAndConnection`

## Phase 7: Adversarial suite (security acceptance)

The reason this feature is one unit but two test phases.

- [ ] **Test**: `BareLfTerminatorsAre400`
- [ ] **Test**: `ObsFoldContinuationIs400`
- [ ] **Test**: `CRInHeaderValueIs400`, `NulInHeaderValueIs400`
- [ ] **Test**: `EmptyHeaderNameIs400`, `ColonOnlyHeaderNameIs400`
- [ ] **Test**: `AbsoluteFormTargetIs400`
- [ ] **Test**: `SmugglingVectorsAllRejected` - CL+TE, dual CL, obs-fold, bare LF
      in one table-driven test
- [ ] **Test**: every rejection path returns a status, never raises out of
      `ParseRequest`

## Phase 8: Verification

- [ ] **Verify**: zero allocator calls on the parse path (count via a hook or
      assert no `GetMem` in the unit by grep)
- [ ] **Test**: no leak under `make test-leak`
- [ ] **Verify**: `make check` green
- [ ] **Benchmark**: add the parse stage to the request benchmark harness
- [ ] Rename this file to `Http_Foundation_v1.DONE.md`
- [ ] Update `docs/features/FEATURES.md` status to `done`

## Files

```
src/support/SupportSlice.pas          the slice primitive
src/http/HttpStatus.pas               the owned status table
src/http/HttpTypes.pas                POD request/response/limits
src/http/HttpParser.pas               the zero-copy parser
src/http/HttpResponse.pas             header set + serialize
tests/TestSupportSlice.pas
tests/TestHttpTypes.pas
tests/TestHttpParser.pas
tests/TestHttpParserAdversarial.pas
tests/TestHttpResponse.pas
tests/WirthyTests.pas                 (add the five units)
```

## Notes on ordering

Phases 0–1 unblock everything; 2–5 are the parser and must land in order; Phase 6
(response) is independent of 2–5 and can be built in parallel; Phase 7 needs 2–5
complete.
