# Component Specification: Http Foundation v1

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

The POD message types (`TRequest`, `TResponse`), the slice primitive they are
built from, and the zero-copy HTTP/1.1 request parser that fills them. No I/O:
the parser consumes a buffer the reactor fills.

## Requirements

### Functional

- [ ] A request parses from a byte buffer into a POD record, or is rejected with
      a status, or reports that more bytes are needed.
- [ ] Request components are slices; no component is copied or allocated.
- [ ] Response serialises to one contiguous byte sequence for a single `writev`.
- [ ] Header lookup is case-insensitive and allocation-free.
- [ ] All size limits fail closed with a specific status code.

### Non-Functional

- Performance: zero allocator calls after the arena is taken; parse cost linear
  in bytes with a small constant.
- Reliability: no crash, hang or overrun on any input, including adversarial.
- Portability: pure FPC; no OS calls, no `fcl-web` linkage.

## Contracts & Interfaces

### The slice primitive

Lives in `src/support/SupportSlice.pas`, because `validation`, `routing` and
`session` all need a text view and none of them may depend on `src/http` (the
one-way rule).

```pascal
type
  { A view over bytes owned by someone else. ABSOLUTE, not base-relative:
    the request arena is fixed-size and never relocates, so a pointer is safe
    and a self-contained slice removes the entire class of base-threading bugs.

    LIFETIME RULE: the bytes must outlive the slice. A request handed to another
    thread carries its buffer's ownership with it; a slice alone is not enough. }
  TSlice = record
    P: PByte;
    Len: PtrUInt;
  end;

function SliceOf(APtr: Pointer; ALen: PtrUInt): TSlice;
function SliceEmpty: TSlice;
function SliceIsEmpty(const S: TSlice): Boolean;
{ Case-sensitive / case-insensitive equality against a Pascal string. }
function SliceEq(const S: TSlice; const AText: string): Boolean;
function SliceEqNoCase(const S: TSlice; const AText: string): Boolean;
{ Equality of two slices (same bytes). }
function SliceSame(const A, B: TSlice): Boolean;
function SliceSameNoCase(const A, B: TSlice): Boolean;
{ Allocates a string - OPT-IN, never called on the parse path. }
function SliceText(const S: TSlice): string;
{ True when the slice contains a CR or LF - the header-injection check. }
function SliceHasCRLF(const S: TSlice): Boolean;
```

### Request types

```pascal
type
  { Wire-method identity. TRACE and CONNECT parse but are refused by the
    framework with 501; they are named so the parser can reject them precisely
    rather than lumping them into mUnknown. }
  TMethod = (mUnknown, mGet, mHead, mPost, mPut, mDelete, mOptions, mPatch,
    mTrace, mConnect);

  THeader = record
    Name: TSlice;
    Value: TSlice;
  end;
  PHeader = ^THeader;

  { POD BY CONTRACT: no string, dynamic array or interface field may be added.
    A test asserts this structurally, because a single `string` field would
    silently reintroduce refcount traffic and break thread handoff. }
  TRequest = record
    Method: TMethod;
    { The method bytes verbatim, so an extension method is not lost. }
    RawMethod: TSlice;
    { request-target verbatim, plus its decomposed parts. }
    Target: TSlice;
    Path: TSlice;
    QueryString: TSlice;
    VersionMajor: Word;
    VersionMinor: Word;
    { Arena-allocated array; we own no capacity growth during a request. }
    Headers: PHeader;
    HeaderCount: Integer;
    Body: TSlice;
    { Resolved from the Connection header and the protocol version. }
    KeepAlive: Boolean;
  end;
```

Header accessors are free functions taking the request, so `TRequest` stays a
plain record with no methods doing allocation:

```pascal
{ The value slice of the first header matching AName (case-insensitive), or an
  empty slice. Allocation-free. O(HeaderCount) with a length pre-check. }
function RequestHeader(const ARequest: TRequest; const AName: string): TSlice;
function RequestHasHeader(const ARequest: TRequest; const AName: string): Boolean;
{ A repeated header (Set-Cookie, Accept) - all matching values, in order. }
function RequestHeaderCount(const ARequest: TRequest; const AName: string): Integer;
```

### Parse result

```pascal
type
  { Exactly three outcomes. The reactor must never have to guess, and
    `poIncomplete` must be distinguishable from `poRejected` or a truncated
    request would be answered with a 400. }
  TParseOutcome = (poAccepted, poRejected, poIncomplete);

  TParseResult = record
    Outcome: TParseOutcome;
    { Meaningful when poRejected. 0 otherwise. }
    Status: Word;
    { Bytes consumed by ONE request when poAccepted, so a pipelined buffer can
      be advanced. 0 when incomplete. }
    Consumed: PtrUInt;
    { Optional diagnostic; points into the input buffer, never allocated. }
    Detail: TSlice;
  end;

  { Every bound exists to fail closed before unbounded memory is consumed. }
  TParseLimits = record
    MaxHeaderCount: Integer;
    MaxHeaderBytes: Integer;
    MaxLineBytes: Integer;
    MaxRequestTargetBytes: Integer;
    MaxBodyBytes: Int64;
  end;

function DefaultParseLimits: TParseLimits;
```

The parser contract:

```pascal
{ Parse one request from ABuf. On poAccepted, ARequest is filled and points into
  ABuf - ABuf must outlive ARequest. On poIncomplete, ARequest is unspecified and
  the caller appends more bytes and retries; re-parsing a prefix plus more bytes
  gives the same result as one pass. On poRejected, AResult.Status carries the
  response code to send.

  ZERO ALLOCATION: no arena is taken here. Header storage is carved from
  AHeaderStore, which the caller supplies (typically a slice of the request
  arena). }
function ParseRequest(const ABuf: TSlice; const ALimits: TParseLimits;
  AHeaderStore: PHeader; AHeaderCapacity: Integer;
  var ARequest: TRequest): TParseResult;
```

### Response types

```pascal
type
  { POD by the same contract as TRequest. }
  TResponse = record
    Status: Word;
    Headers: PHeader;
    HeaderCount: Integer;
    HeaderCapacity: Integer;
    Body: TSlice;
    { The arena new header names/values are copied into. Owned by the caller,
      outliving the response. }
    Arena: PArena;
    { Set by SerializeResponse from Status + headers + Connection handling. }
    CloseAfter: Boolean;
  end;

procedure ResponseInit(out AResponse: TResponse; AArena: PArena;
  AHeaderCapacity: Integer; AStatus: Word = 200);
{ Rejects a name or value containing CR or LF with EArgumentException - the
  header-injection guard, enforced at the only place headers enter. }
procedure ResponseSetHeader(var AResponse: TResponse;
  const AName, AValue: string);
{ Appends to the body slice; v1 concatenates into the arena. }
procedure ResponseSetBody(var AResponse: TResponse; const AData: TSlice);
procedure ResponseSetBodyText(var AResponse: TResponse; const AText: string);

{ Bytes the serialised form needs, so the caller can size one buffer. }
function ResponseBytesNeeded(const AResponse: TResponse): PtrUInt;
{ Write the status line, headers and body into ADest. Returns bytes written, or
  0 if ADest is too small. Sets Content-Length and Date-omitted explicitly. }
function SerializeResponse(const AResponse: TResponse;
  ADest: PByte; ACapacity: PtrUInt): PtrUInt;
```

### Status codes

A hand-owned constant table in `src/http/HttpStatus.pas`. Not taken from
`fcl-web`: the linkage is not worth one table, and we must own the mapping we
send.

```pascal
const
  Status200OK = 200;  Status400BadRequest = 400;
  Status413PayloadTooLarge = 413; Status431RequestHeaderFieldsTooLarge = 431;
  Status501NotImplemented = 501;  Status505HTTPVersionNotSupported = 505;
```

## Architecture

### Prior Art & Reuse

- **`fcl-web`'s `httpdefs`** — read as a *reference for header grammar and edge
  cases*, never linked. Its `TRequest` is a class over `TStrings`, which is
  incompatible with POD and with thread handoff (verified).
- **`fcl-web`'s `fphttpserver`** — rejected as a server: measured thread-per-
  request (idle 1 → 10 concurrent → 11 threads). See the FEATURE.
- **`fphttpstatus`** — not used; the constants are retyped and owned.
- **`SupportArena`** — the request arena; already built and measured.
- **`AsyncQueue`** — for handing a parsed request to a worker (later feature).

### Component Boundaries

- **Responsibilities:** the wire format in both directions, and the POD types.
- **Dependencies:** `src/support` (`TSlice`, `TArena`). Nothing else.
- **Side effects:** none. No sockets, no clock, no logging. `Date` header
  generation is deliberately the caller's job so this unit stays pure and
  deterministic in tests.

### Data Flow

1. The reactor fills a connection buffer, then calls `ParseRequest`.
2. `poIncomplete` → the reactor reads more.
3. `poRejected` → the reactor writes the status and closes.
4. `poAccepted` → routing consumes `TRequest`; a handler fills `TResponse`.
5. `SerializeResponse` writes into the connection's write buffer, and the
   reactor issues one `writev`.

### Integration Patterns

- **Synchronous and pure.** No threads, no I/O. Fully testable with a byte
  array literal.
- **Ownership:** the caller owns the buffer and the arena; the request and
  response are views. Handing a request to a worker transfers the buffer's
  ownership, not just the record.

## Validation Rules

### Input

- Method: token characters only; unknown → `501`. CONNECT/TRACE → `501`.
- Request-target: origin-form (`/path?query`). Absolute-form and authority-form
  → `400` in v1.
- Version: `HTTP/1.0` and `HTTP/1.1` accepted; anything else → `505`.
- Header name: RFC 9110 token; a space before the colon → `400`.
- Header value: no CR, no NUL (a bare CR is the injection vector).
- Line terminators: `CRLF` required. A bare `LF` → `400` (ambiguity refused).
- Obs-fold (a continuation line starting with SP/HTAB) → `400` (deprecated, and
  a smuggling vector).
- Caps: header count, header bytes, line length, target length, body bytes —
  each with its own status (`431` for header-side, `413` for the body).

### Output Guarantees

- `poAccepted` implies: a well-formed request line, all headers terminated by an
  empty line, and a complete body per `Content-Length`.
- `Consumed` is exactly the bytes of that one request, so a pipelined buffer can
  be advanced without re-scanning.
- No slice in the result points outside the input buffer.

## Error Handling

| Condition | Status |
| --- | --- |
| Malformed request line, bad token, bare LF, obs-fold | `400` |
| Both `Content-Length` and `Transfer-Encoding` | `400` (smuggling) |
| Two different `Content-Length` values | `400` |
| Header count/bytes/name over cap | `431` |
| Body over cap | `413` |
| Unknown or CONNECT/TRACE method | `501` |
| `Transfer-Encoding: chunked` (v1) | `501` |
| Version other than 1.0/1.1 | `505` |

`poIncomplete` is **not** an error: it is "read more".

## Testing Requirements

### Unit Tests (happy path)

- [ ] Minimal GET: method, path, version, no headers, no body.
- [ ] Full GET with ~10 headers; each retrievable, case-insensitively.
- [ ] POST with `Content-Length` and a body; body slice is exact.
- [ ] Query string decomposed from the target; missing query → empty slice.
- [ ] Keep-alive resolution: 1.1 default, `Connection: close`, 1.0 default.
- [ ] Pipelined buffer: two requests, `Consumed` advances exactly.
- [ ] Incremental: the same request fed one byte at a time yields the same
      result as one pass, and is `poIncomplete` until the last byte.

### Unit Tests (adversarial — an acceptance criterion, not optional)

- [ ] `Content-Length` + `Transfer-Encoding` together → `400`.
- [ ] Two conflicting `Content-Length` values → `400`.
- [ ] Bare `LF` line endings → `400`.
- [ ] Obs-fold header continuation → `400`.
- [ ] Space before the colon in a header name → `400`.
- [ ] CR or NUL inside a header value → `400`.
- [ ] Header count over cap → `431`; header bytes over cap → `431`.
- [ ] Body over cap → `413`.
- [ ] Absurd `Content-Length` (e.g. 2^62) → `413`, without allocating.
- [ ] Unknown method and CONNECT/TRACE → `501`.
- [ ] `HTTP/2.0`, `HTTP/0.9`, garbage version → `505`.
- [ ] Absolute-form target → `400`.
- [ ] Truncated in the request line / mid-header / mid-body → `poIncomplete`.
- [ ] A header name that is only a colon; an empty header name → `400`.

### Response Tests

- [ ] `SerializeResponse` emits a correct `Content-Length`.
- [ ] A header value containing CRLF is rejected at `ResponseSetHeader`.
- [ ] Insufficient destination capacity returns 0, never a partial write that
      looks successful.
- [ ] `CloseAfter` is set from status + `Connection` handling.

### Structural Tests

- [ ] `TRequest` and `TResponse` contain no managed field (assert by inspecting
      field types via RTTI or a compile-time size/`Managed` check).

## Performance Targets

- Zero allocator calls in `ParseRequest` when the caller supplies the header
  store.
- A ~500-byte GET parses in a handful of microseconds; the exact budget is
  recorded by the benchmark rather than asserted here.
- Header lookup: length pre-check then case-fold compare; no hashing, no
  allocation.

## Security Considerations

This is the project's largest attack surface, and the reason the feature is one
unit with an explicit adversarial phase.

- **Request smuggling** (CL+TE, duplicate CL, bare LF, obs-fold): refused, never
  resolved.
- **Header injection**: CR/LF rejected on parse and again on response header
  construction.
- **Memory exhaustion**: every dimension capped, failing closed with the correct
  status before allocating.
- **Integer overflow**: `Content-Length` parsed with an overflow check; a value
  that cannot fit `Int64` is a `400`, not a wrap.
- No `strcpy`-style assumptions: every scan is bounded by the slice length.

## Success Criteria

- [ ] All contracts implemented.
- [ ] Every adversarial test passes.
- [ ] Zero allocation on the parse path (asserted, not assumed).
- [ ] `make check` green, no leaks.
- [ ] `FEATURES.md` row updated, `TODO.md` renamed `DONE.md`.

## Future Considerations

- Chunked decoding, with its own fuzz corpus.
- Multipart parsing over the body slice.
- A streaming response body (slice chain or fd).
- Header lookup acceleration (a small perfect hash) only if a benchmark shows
  linear scanning matters at realistic header counts.

---

# Amendment 1 — client symmetry and framing completeness

**Supersedes:** the two-function codec, the `501` on chunked, and the
"Out of Scope" entries it names.
**Reason:** the libraries must serve **both** directions independently
(`docs/design/design-gap-analysis.md`, G-01…G-12). As written, this spec defines
only the server half and cannot produce a client.

## A1.1 The codec is four functions, not two

The message types stay exactly as specced — they are already sender-agnostic. The
*codec* gains the other two directions:

```pascal
{ Client: write a request. Body framing chosen by TBodyMode. }
function SerializeRequest(const ARequest: TRequest;
  ADest: PByte; ACapacity: PtrUInt): PtrUInt;

{ Client: parse a response. Uses ITS OWN limits: a client must protect itself
  from a hostile server just as a server protects itself from a hostile client.
  A shared limits record would let a server-side cap silently weaken the client. }
function ParseResponse(const ABuf: TSlice; const ALimits: TParseLimits;
  AHeaderStore: PHeader; AHeaderCapacity: Integer;
  var AResponse: TResponse): TParseResult;
```

`TParseLimits` gains `MaxStatusLineBytes`; `DefaultClientParseLimits` and
`DefaultServerParseLimits` are separate functions so the two policies cannot be
conflated by accident.

## A1.2 Body framing is resolved once, for both directions (G-03/06/07)

Three framing rules were missing, and one of them is a hang rather than an error:

```pascal
type
  { How the end of this message's body is determined. Resolved from status +
    method + headers, identically for both directions - which is the point. }
  TBodyFraming = (
    bfNone,        { no body: 204, 304, any response to HEAD, 1xx }
    bfLength,      { Content-Length present }
    bfChunked,     { Transfer-Encoding: chunked }
    bfUntilClose   { neither present: the body ends at FIN }
  );

{ The single resolver. A client that trusts Content-Length on a 304 hangs
  forever; a client that ignores close-delimited bodies truncates every HTTP/1.0
  response. This function is how both are prevented in one place. }
function ResolveBodyFraming(AStatus: Word; AMethod: TMethod;
  const AHeaders: PHeader; AHeaderCount: Integer): TBodyFraming;
```

Rules encoded:

- `bfNone` **wins over `Content-Length`.** A `204`/`304`/`HEAD` response carries
  no body even when the header says otherwise. This is the hang bug.
- `bfUntilClose` is the fallback for a response with neither header.
- A **request** may never be `bfUntilClose`; that is `400`.
- Both `Content-Length` and `Transfer-Encoding` present → `400` (unchanged).
- Chunked on a **request** may remain `501` in v1; chunked on a **response** is
  **required**, because nginx, gzip streaming and CGI all use it.

## A1.3 Chunked decoding is required on the response path

Moves out of Out-of-Scope as a *client* requirement only.

```pascal
type
  { Incremental: a chunked body may span many reads, and a chunk may be split. }
  TChunkedPhase = (cpSize, cpData, cpDataCRLF, cpTrailer, cpDone);

function DecodeChunked(const ABuf: TSlice; var APhase: TChunkedPhase;
  var ABody: TSlice; var AConsumed: PtrUInt): TParseResult;
```

It carries the same fuzz-corpus obligation the rest of the parser has: an
oversized chunk size, a chunk size that overflows, a missing trailing CRLF, and
a truncated chunk boundary are all `400`.

## A1.4 Two new pure types the client cannot be written without

```pascal
{ G-08: nothing parses URLs today. Origin-form requests carry only a path, so the
  client is the first consumer that needs scheme/host/port/userinfo. }
type
  TUrl = record
    Scheme: TSlice;      { "http" / "https" }
    UserInfo: TSlice;    { may be empty }
    Host: TSlice;        { may be a reg-name or a literal }
    Port: Word;          { 0 = scheme default }
    Path: TSlice;        { empty means "/" }
    Query: TSlice;       { without the '?' }
    Fragment: TSlice;    { without the '#'; never sent on the wire }
  end;

function ParseUrl(const AText: string; out AUrl: TUrl;
  out ADetail: string): Boolean;
{ The Host header value, including a non-default port. G-09: HTTP/1.1 requires
  Host on every request, and deriving it is the client's job. }
function UrlHostHeader(const AUrl: TUrl; AStorage: PByte;
  ACapacity: PtrUInt; out AHeader: TSlice): Boolean;

{ G-12: IMF-fixdate. Needed by Retry-After (client retry), Expires and
  If-Modified-Since (caching), and cookie expiry. }
function FormatHttpDate(AUnixSeconds: Int64; AStorage: PByte;
  ACapacity: PtrUInt; out AText: TSlice): Boolean;
function ParseHttpDate(const AText: TSlice; out AUnixSeconds: Int64): Boolean;
```

Both formatters write into caller storage and return a slice: the parse and
serialise paths stay allocation-free, consistent with the rest of the design.

## A1.5 Acceptance criteria added

- [ ] `SerializeRequest` then `ParseRequest` round-trips every field.
- [ ] `SerializeResponse` then `ParseResponse` round-trips every field.
- [ ] `ResolveBodyFraming` returns `bfNone` for 204, 304 and HEAD-with-CL.
- [ ] A close-delimited response body parses correctly to FIN.
- [ ] Chunked response bodies decode incrementally across split reads.
- [ ] Client limits are independent of server limits (a hostile 64 KiB header
      block is rejected by the client too).
- [ ] `ParseUrl` handles scheme-relative, absolute, default-port omission and
      an IPv6 literal in brackets.

## A1.6 What this means for the feature boundary

`Http_Foundation` remains **one feature** (the operator's call, and still
correct — the parsers share the tokeniser and the limits). It is now larger than
the original estimate: four codec functions, the framing resolver, chunked
decoding, URL and date handling. The adversarial phase grows with it, and that
phase is still an acceptance criterion rather than an optional extra.

The server-only pieces — admission limits, backpressure, accept strategy — stay
out of this feature, in `Tcp_Server` and `Net_Core`.
