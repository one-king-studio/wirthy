# HTTP/1.1 conformance matrix

Every row is a server-applicable requirement of RFC 9110 or RFC 9112.
`Test` is the fpcunit method that proves it, or one of:

- `untested` — a real requirement we do not yet assert. A gap, counted.
- `out-of-scope` — a requirement we knowingly do not meet. See README.

Format: `| id | RFC | § | level | requirement | test |`

## Message framing (RFC 9112 §6, §7)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| F1 | 9112 | 2.2 | MUST NOT | A recipient MUST NOT accept a bare LF as a line terminator in the request line | `THttpParserAdversarialTest.BareLfInRequestLineIs400` |
| F2 | 9112 | 2.2 | MUST NOT | A recipient MUST NOT accept a bare LF as a line terminator in header fields | `THttpParserAdversarialTest.BareLfInHeadersIs400` |
| F3 | 9112 | 5.2 | MUST NOT | obs-fold (a line beginning with SP/HTAB) MUST be rejected or replaced with SP | `THttpParserAdversarialTest.ObsFoldContinuationIs400` |
| F4 | 9112 | 6.3 | MUST | A message with both Content-Length and Transfer-Encoding has an invalid framing and MUST be rejected | `THttpParserAdversarialTest.BothContentLengthAndTransferEncodingIs400` |
| F5 | 9112 | 6.3 | MUST | Multiple distinct Content-Length values MUST be rejected | `THttpParserAdversarialTest.DuplicateContentLengthIs400` |
| F6 | 9112 | 7.1 | MUST | A body length larger than the configured cap MUST be refused without allocating | `THttpParserAdversarialTest.HugeContentLengthIs413WithoutAllocating` |
| F7 | 9112 | 6.1 | MUST | A request line that is incomplete MUST be reported incomplete, not rejected | `THttpParserAdversarialTest.TruncatedRequestLineIsIncompleteNot400` |
| F8 | 9112 | 6.1 | MUST | An empty buffer MUST be reported incomplete, not rejected | `THttpParserTest.EmptyBufferIsIncomplete` |
| F9 | 9112 | 7.1 | — | A partial body MUST be reported incomplete until complete | `THttpParserTest.PartialBodyIsIncomplete` |
| F10 | 9112 | 7.1 | SHOULD | Chunked transfer coding in a REQUEST is not implemented and is answered 501 | `THttpParserAdversarialTest.ChunkedRequestBodyIs501` |
| F11 | 9112 | 7.1 | — | An unsupported transfer coding is answered 501 | `THttpParserAdversarialTest.UnknownTransferEncodingIs501` |
| F12 | 9112 | 7.1.2 | MAY | Chunked trailers are not parsed | `out-of-scope` |

## Request line (RFC 9112 §3)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| R1 | 9112 | 3 | MUST | A minimal well-formed request is parsed into method, target and version | `THttpParserTest.ParsesMinimalGet` |
| R2 | 9112 | 3.2 | MUST | The origin-form target is split into path and query | `THttpParserTest.ParsesTargetIntoPathAndQuery` |
| R3 | 9112 | 3.2.1 | MUST | A target with no query yields an empty query string | `THttpParserTest.ParsesTargetWithoutQuery` |
| R4 | 9112 | 3 | MUST NOT | Extra whitespace in the request line is a 400 | `THttpParserAdversarialTest.ExtraSpaceInRequestLineIs400` |
| R5 | 9112 | 3.2.1 | MUST | Only the origin-form target form is accepted (absolute-form is 400) | `THttpParserAdversarialTest.AbsoluteFormTargetIs400` |
| R6 | 9112 | 3.2.1 | MUST | A non-origin-form target is a 400 | `THttpParserAdversarialTest.NonOriginFormTargetIs400` |
| R7 | 9112 | 2.3 | MUST | An empty request line is a 400 | `THttpParserAdversarialTest.EmptyRequestLineIs400` |
| R8 | 9112 | 3 | MAY | An unrecognised method token parses as mUnknown rather than failing | `THttpParserTest.UnknownMethodParsesAsUnknown` |
| R9 | 9110 | 9.3.6 | MUST | CONNECT is answered 501 | `THttpParserAdversarialTest.ConnectIs501` |
| R10 | 9110 | 9.3.8 | MUST | TRACE is answered 501 | `THttpParserAdversarialTest.TraceIs501` |

## Versions (RFC 9112 §2.3, §9)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| V1 | 9112 | 2.3 | MUST | HTTP/1.1 is recognised | `THttpParserTest.ParsesHttp11` |
| V2 | 9112 | 2.3 | MUST | HTTP/1.0 is recognised | `THttpParserTest.ParsesHttp10` |
| V3 | 9112 | 2.3 | MUST | An unsupported major/minor version is 505 | `THttpParserAdversarialTest.BadVersionIs505` |
| V4 | 9112 | 2.3 | MUST | HTTP/2 over a plaintext HTTP/1 connection is 505, not a parse attempt | `THttpParserAdversarialTest.Http2Is505` |
| V5 | 9112 | 2.3 | MUST | HTTP/0.9 is 505 | `THttpParserAdversarialTest.Http09Is505` |
| V6 | 9112 | 2.3 | MUST | A garbage version token is 400 | `THttpParserAdversarialTest.GarbageVersionTokenIs400` |

## Header fields (RFC 9110 §5, RFC 9112 §5)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| H1 | 9112 | 5.1 | MUST | Header fields are parsed into the caller's store in order | `THttpParserTest.ParsesHeadersIntoTheStore` |
| H2 | 9112 | 5.1 | MUST | Optional whitespace around a field value is stripped | `THttpParserTest.ParsesHeaderValueTrimmedOfWhitespace` |
| H3 | 9112 | 5.1 | MUST NOT | No whitespace is permitted between field name and colon | `THttpParserAdversarialTest.SpaceBeforeColonIs400` |
| H4 | 9112 | 5.1 | MUST NOT | A field line with no colon is a 400 | `THttpParserAdversarialTest.HeaderWithoutColonIs400` |
| H5 | 9112 | 5.1 | MUST | A leading space before a field name is a 400 | `THttpParserAdversarialTest.LeadingSpaceHeaderIs400` |
| H6 | 9110 | 5.1 | MUST | An empty field name is a 400 | `THttpParserAdversarialTest.EmptyHeaderNameIs400` |
| H7 | 9110 | 5.5 | MUST NOT | NUL in a field value is a 400 | `THttpParserAdversarialTest.NulInHeaderValueIs400` |
| H8 | 9110 | 5.1 | MUST | A field name outside the token grammar is a 400 | `THttpParserAdversarialTest.BadHeaderNameTokenIs400` |
| H9 | 9110 | 5.3 | MUST | More field lines than the configured cap is a 431 | `THttpParserAdversarialTest.HeaderCountOverCapIs431` |
| H10 | 9110 | 5.3 | MUST | More header bytes than the configured cap is a 431 | `THttpParserAdversarialTest.HeaderBytesOverCapIs431` |

## Host and authority (RFC 9112 §3.2, RFC 9110 §7.2)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| A1 | 9112 | 3.2 | MUST | An HTTP/1.1 request with no Host is a 400 | `THttpParserTest.MissingHostIs400` |
| A2 | 9112 | 3.2 | MUST | More than one Host is a 400 | `THttpParserTest.DuplicateHostIs400` |
| A3 | 9112 | 3.2 | — | HTTP/1.0 does not require Host | `THttpParserTest.Http10DoesNotRequireHost` |
| A4 | 9112 | 3.2 | MUST | Host is checked AFTER framing, so a chunked body reports 501 not 400 | `THttpParserAdversarialTest.ChunkedRequestBodyIs501` |

## Connections and persistence (RFC 9112 §9)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| P1 | 9112 | 9.3 | MUST | HTTP/1.1 defaults to persistent | `THttpParserTest.Http11DefaultsToKeepAlive` |
| P2 | 9112 | 9.3 | MUST | `Connection: close` disables persistence | `THttpParserTest.ConnectionCloseDisablesKeepAlive` |
| P3 | 9112 | 9.3 | MUST | An explicit `Connection: keep-alive` keeps it open | `THttpParserTest.Http11ExplicitKeepAliveStaysOpen` |
| P4 | 9112 | 9.3 | MUST | HTTP/1.0 defaults to close | `THttpParserTest.Http10DefaultsToClose` |
| P5 | 9112 | 9.3 | MUST | HTTP/1.0 with `Connection: keep-alive` stays open | `THttpParserTest.Http10KeepAliveKeepsOpen` |
| P6 | 9112 | 9.3 | MUST | A pipelined second request advances by exactly the consumed bytes | `THttpParserTest.PipelinedSecondRequestAdvancesByConsumed` |
| P7 | 9112 | 9.3 | MUST | Consumption is exactly one request | `THttpParserTest.ConsumedIsExactlyOneRequest` |

## Message body (RFC 9112 §6)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| B1 | 9112 | 6.3 | MUST | A Content-Length body is delivered exactly | `THttpParserTest.ParsesPostWithContentLengthBody` |
| B2 | 9112 | 6.3 | MUST | A POST with no Content-Length has no body | `THttpParserTest.PostWithoutContentLengthHasNoBody` |
| B3 | 9110 | 8.6 | MUST | A body over the configured cap is a 413 | `THttpParserAdversarialTest.BodyOverCapIs413` |
| B4 | 9112 | 6 | MUST | A truncated body is incomplete, not rejected | `THttpParserTest.PartialBodyIsIncomplete` |

## Incremental parsing (RFC 9112 §6.1)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| I1 | 9112 | 6.1 | MUST | A request delivered one byte at a time parses identically | `THttpParserTest.ByteAtATimeIsIncompleteUntilTheEnd` |
| I2 | 9112 | 6.1 | MUST | Headers with no terminating empty line are incomplete | `THttpParserTest.HeadersWithoutBodyTerminatorIsIncomplete` |
| I3 | 9112 | 6.1 | MUST | A request line with no CRLF yet is incomplete | `THttpParserTest.RequestLineOnlyIsIncomplete` |

## Responses (RFC 9112 §4, RFC 9110 §15)

| id | RFC | § | level | requirement | test |
| --- | --- | --- | --- | --- | --- |
| S1 | 9112 | 4 | MUST | The status line is written as HTTP/1.1 SP code SP reason | `THttpResponseTest.WritesStatusLineAndHeaders` |
| S2 | 9112 | 6.2 | MUST | A fixed body emits Content-Length | `THttpResponseTest.FixedBodyEmitsContentLength` |
| S3 | 9112 | 6.2 | MUST | An empty body emits no Content-Length | `THttpResponseTest.EmptyBodyEmitsNoContentLength` |
| S4 | 9112 | 7.1 | MUST | A streaming body is framed with Transfer-Encoding: chunked | `THttpResponseTest.StreamingEmitsChunked` |
| S5 | 9110 | 6.6.1 | SHOULD | A Date header is emitted, in GMT | `THttpResponseTest.EmitsADateHeaderInUtc` |
| S6 | 9110 | 6.6.1 | MUST NOT | An app-supplied Date is not duplicated | `THttpResponseTest.AnExplicitDateIsNotDuplicated` |
| S7 | 9110 | 5.5 | MUST NOT | A header VALUE containing CR/LF is refused (response splitting) | `THttpResponseTest.CrLfInHeaderValueRaises` |
| S8 | 9110 | 5.5 | MUST NOT | A header NAME containing CR/LF is refused | `THttpResponseTest.CrLfInHeaderNameRaises` |
| S9 | 9110 | 5.5 | MUST NOT | A header value containing NUL is refused (truncation attack) | `THttpResponseTest.NulInHeaderValueRaises` |
| S10 | 9110 | 5.5 | MUST NOT | AppendHeader is guarded too — it is the Set-Cookie path | `THttpResponseTest.AppendHeaderAlsoRefusesSplitting` |

## Rows formerly marked untested — now closed

**A4 (Host-after-framing order)** is asserted by
`ChunkedRequestBodyIs501`: if the Host check ran before framing, that request would
report 400 instead of 501. The test proves the ordering by its status code.

**S7–S10 (response splitting)** were the highest-value gap in this matrix: a CR,
LF or NUL in a header name or value lets an attacker who controls any header —
a query parameter echoed into `Location`, a filename in `Content-Disposition` —
inject a second response into the stream. The guard existed in `HeaderTextIsSafe`
since it was written; nothing asserted it.

Four tests now do, covering value, name, NUL, and `AppendHeader` (the Set-Cookie
path, which if unguarded would be the most attacker-influenced header of all).
**Verified they fail when the guard is removed** — all four report their assertion
message, so this is a real check rather than a test that cannot fail.
