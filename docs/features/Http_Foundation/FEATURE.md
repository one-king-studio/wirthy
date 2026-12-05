# Http Foundation

## Overview

The HTTP/1.1 message layer: a **POD request**, a **POD response**, and the
zero-copy parser that fills the request from a connection buffer. This is the
type surface every other HTTP-adjacent feature sits on — routing, middleware,
validation, sessions and views all take a `TRequest` by reference.

## Problem Statement

A web framework's per-request CPU cost is dominated by (a) allocation and (b)
copying bytes. Both are avoidable, and both are decided here, in the message
types, before anything else is built on them.

**Why not use FPC's `fcl-web`?** Verified, not assumed:

1. **Its types are not POD.** `httpdefs.TRequest` is a class over `TStrings`
   (`GetCustomHeaders: TStringList`, `ProcessQueryString(...: TStrings)`).
   `TStrings` is managed and refcounted, so it cannot be handed to a worker
   thread and allocates per header. Marshalling it to POD means parsing twice.
2. **Its server is thread-per-request.** Measured on a live `TFPHTTPServer`
   with `Threaded := True`: idle **1** thread, 10 concurrent in-flight requests
   **11** threads, drained **1**. At the 10,000-connection-per-thread target
   that is 10,000 OS threads. It also has no readiness-multiplexing path, so it
   cannot sit on our reactor.
3. Therefore the request type must be ours. Given that, the parser that fills it
   is ours too — a parsed-into-POD type has no useful life without its parser.

Ponytail is satisfied by *reuse where reuse is sound*: TLS uses FPC's `openssl`
units (or the vendored mbedTLS pattern), status codes are a hand-owned constant
table, and `httpdefs` is read as a **reference for header grammar**, never
linked. What we write is the part whose *shape* the concurrency model dictates.

## Goals

- A `TRequest` that is a plain record: trivially copyable, no refcount traffic,
  safe to hand to another thread.
- Zero-copy: every request component is a slice into the connection buffer.
  No allocation per header, per token, or per request line.
- Bounded: header count, header bytes, body bytes and total parse work all have
  hard caps that fail closed with the right status code.
- Fail closed on anything ambiguous. Request smuggling and header injection are
  malformed-input bugs, and this feature owns them.
- A response that is equally POD, serialised once into a single `writev`.

## User Stories

- As a route handler, I want `R.Header('host')` to return a view, so that reading
  a header costs a length compare and a case-fold, not an allocation.
- As the reactor, I want to hand a parsed `TRequest` to a worker thread by value,
  so that background work needs no marshalling.
- As the framework author, I want an unambiguous parse result — accepted,
  rejected with a status, or incomplete-need-more-bytes — so that the reactor
  never has to guess.

## Acceptance Criteria

### Functional

- [ ] `TRequest` and `TResponse` are plain records: **no** `string`, dynamic
      array, or interface field. A test asserts this structurally.
- [ ] Every request component is a `TSlice` into the request's buffer: method,
      target, path, query, header names, header values, body.
- [ ] Parsing reports one of exactly three outcomes: `asAccepted`,
      `asRejected` (with a status code), or `asIncomplete` (need more bytes).
- [ ] `asIncomplete` is resumable: re-parsing the same buffer with more bytes
      appended yields the same result as parsing it in one pass.
- [ ] Methods GET, HEAD, POST, PUT, DELETE, OPTIONS, PATCH parse; CONNECT and
      TRACE are rejected `501`; anything else `501`.
- [ ] `Content-Length` bodies parse up to a configured cap; over the cap is `413`.
- [ ] `Transfer-Encoding: chunked` is rejected `501` in v1 (see Out of Scope).
- [ ] A request carrying **both** `Content-Length` and `Transfer-Encoding` is
      rejected `400` — the smuggling case, refused rather than resolved.
- [ ] Keep-alive is honoured: HTTP/1.1 defaults to persistent,
      `Connection: close` closes, HTTP/1.0 defaults to close.
- [ ] Header lookup is case-insensitive per RFC 9110 and returns a slice.
- [ ] The response serialises to one byte sequence with a correct
      `Content-Length`, suitable for a single `writev`.

### Non-Functional

- [ ] Zero allocation in the parse path. The only allocation is the request
      arena, taken once per request.
- [ ] Caps fail closed **before** consuming unbounded memory: header count,
      header bytes, body bytes, and line length each have a cap and a status.
- [ ] No leaks under `make test-leak`.
- [ ] Adversarial inputs produce a status code, never a crash, hang, or overrun.

## Success Metrics

### Quantitative

- A representative GET (method, path, ~10 headers, no body) parses within a
  per-request CPU budget recorded in the benchmark, with **0 allocator calls**
  after the arena is taken.
- Header lookup is O(headers) with a length pre-check — no allocation, no hashing.

### Qualitative

- A reader can tell from the types that nothing here owns a string.

## Constraints

- FPC 3.3.1, `{$mode delphi}`, `-Sew` (warnings are errors).
- Lives in `src/http`; may use `src/support` and `src/async` only.
- No blocking I/O in this feature: the parser consumes a buffer the reactor
  fills, and never calls `recv` itself.
- The request arena is **fixed-size and never grows** during a request. Growth
  would relocate the buffer and invalidate every slice; bounding it instead
  turns exhaustion into a clean `431`/`413`.

## Dependencies

- Internal: `src/support` (the slice primitive), `src/async` (nothing directly).
- External: none. No `fcl-web` linkage.

## Risks

- **Request smuggling.** Conflicting length indicators, obs-fold, bare-LF
  terminators, and duplicate headers are the classic vectors. Mitigation: refuse
  ambiguity rather than resolve it; the adversarial test phase is an acceptance
  criterion, not optional.
- **Header injection on the response side.** A slice echoed into a header must
  be validated for CR/LF. Mitigation: response header setters reject CR/LF.
- **Scope creep into HTTP/2 or chunked.** Mitigation: explicit `501` and an
  Out-of-Scope list.
- **Slice lifetime.** A slice outliving its buffer is a use-after-free. Note the
  rule: a request handed to a worker must carry its buffer's ownership.

## Out of Scope

- **HTTP/2, HTTP/3** — a different framing layer; later feature.
- **Chunked transfer decoding** — `501` in v1. Real but separable, and worth its
  own adversarial test pass.
- **Multipart/form-data parsing** — a separate parser over the body slice.
- **TLS termination** — a separate concern around the socket, not the parser.
- **Compression negotiation** — response middleware territory.
- **`100-continue`** — `Expect` is ignored in v1 (body is read anyway); noted.
- **Absolute-form request targets** (proxy style) — rejected `400` in v1.

## Future Considerations

- Chunked decoding as its own feature with its own fuzz corpus.
- A pipelined-request queue (parse N requests from one buffer).
- A streaming response body (a chain of slices, or a file descriptor) for large
  payloads; v1 caps the body into the arena.
- Reusing a warm pool of request arenas across requests.

## Notes

ICE score: **Impact 10** (everything sits on it), **Confidence 8** (the design
is settled; the parser is well-trodden but security-sensitive), **Ease 5** (one
feature, but the widest security surface in the project).
