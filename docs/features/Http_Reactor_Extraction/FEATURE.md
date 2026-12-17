# HTTP Reactor Extraction

## Overview

Move the HTTP half out of `src/server/Wirthy.ServerHttpReactor.pas` and back into
`src/http`, so `src/server` is a thin kernel and `IConnectionProtocol` covers
HTTP the way it already covers WebSocket.

This is the second half of the migration `docs/design/reactor-layers.md` calls
*"protocols become plugins"*. The first half — extracting `TReactorCore`, the
HTTP-free loop — shipped. The HTTP tenant is still welded to the loop's
registration surface.

**The ordered plan is `docs/design/server-http-reactor-extraction-plan.md`.**
That document is the design; this feature is its execution under the project's
artifact chain.

## Problem Statement

`ServerHttpReactor.pas` is **3,161 lines**, 69% of `src/server`, with 57 private
fields and 34 interface `uses` entries. Three costs, measured rather than
asserted:

1. **It is the integration point every change passes through.** The architecture
   review found it is where nearly all of one session's compile failures came
   from. A 3.1k-line unit that every feature must touch is a coordination cost
   paid on every change.
2. **HTTP is not a plugin on the seam.** `IConnectionProtocol` exists and
   WebSocket uses it; HTTP does not. So a second HTTP-shaped protocol (a cache
   protocol on the same loop, an SSE endpoint) cannot reuse the dispatch, and
   step 4 of the plan — TLS behind the seam — has nothing to attach to.
3. **`src/http` is missing pieces that are HTTP's, not the server's.** The
   response serialiser (`BuildResponse`, `BuildResponseFrom`) and the
   per-response reset live in the server, so a caller that wants to build an
   HTTP response — the client half already exists, `HttpClient` — cannot reach
   the same code.

## Goals

- `ServerHttpReactor.pas` at **~900–1,400 lines**; private fields 57 → ~25;
  interface `uses` 34 → ~18; per-slot parallel arrays 8 → 2–3.
- Every step is `make check` green and committed on its own, per the plan's
  gate table.
- No behaviour change: the 10,000-connection memory shape, the `/big` and
  `/stream` responses, the response-splitting guards, and the timeout policies
  are all preserved and still covered by their existing tests.

## Non-Functional Requirements

- **Performance:** no measurable throughput change. The plan's step 3 gate is a
  benchmark re-measure, not an assertion.
- **Reliability:** the leak gate stays clean; the `rsCompleted`-fires-exactly-once
  invariant and the one-deadline-mechanism goal are the two that could regress.
- **Security:** the response-splitting guards (CR/LF/NUL in header name or
  value) move *with* the code that has them, and `TestHttpResponse`'s adversarial
  cases must still cover them after the move.

## Timeline / Phases

The plan's six steps, each its own commit: 0 pure helpers → 1 response serialiser
→ 2 lifecycle stage machine → 3 HTTP dispatch (`THttpKernel`) → 4 TLS behind the
seam → 5 one deadline mechanism.

**Step 0 is already largely done** (verified in the tree 2026-12-16):
`ReasonPhrase` is in `src/http/Wirthy.HttpTypes.pas`, and `HttpDateNow`,
`EncodeChunkWire` and `EncodeLastChunkWire` are in `src/http/Wirthy.HttpResponse.pas`.
No unit-level pure helper remains in `ServerHttpReactor.pas`. What is left of
step 0 is the small pure *method* `WriteCapacity` (it reads only its `P`
parameter) and the three one-line forwarders `CoreOnReadable`,
`CoreOnWritable`, `CoreOnRefuse`.

## Dependencies

- `src/http`: `HttpTypes`, `HttpResponse`, `HttpRouter`, `HttpLifecycle`,
  `HttpContext`, `HttpMiddleware` — all already exist and are above `src/net`.
- `src/net`: `NetReactorCore`, `IConnectionProtocol`, `NetProtocol` — the seam
  the extraction targets.
- **Nothing new.** The one-way rule is what makes this possible: `http` is index
  15 and `net` is index 2, so `src/http` may use the core's types without the
  core learning HTTP.

## Out of Scope

- Changing any HTTP behaviour, response format, or timeout value.
- Extracting `ServerCluster`, `ServerWorkPool`, or `ServerSettings`.
- The cache protocol — that lands on the seam *after* this, not during it.

## Risks

| Risk | Why it matters | Mitigation |
| --- | --- | --- |
| A splice drops a declaration | The previous migration's `head`/`tail` splice dropped the `Conn` accessor body | After every splice, grep for every symbol the replaced range defined |
| A half-moved table does not compile | No useful intermediate gate inside a step | Keep steps small; green only at the end of each |
| Response-splitting guard lost in the move | Security regression | The adversarial cases in `TestHttpResponse` must still pass, unmodified |
| Timeout regression | Two deadline mechanisms; three policies tested | Step 5 alone, nothing else in that commit |
| Two edits to one file lost | Observed in this repo | Sequential edits, never parallel |
