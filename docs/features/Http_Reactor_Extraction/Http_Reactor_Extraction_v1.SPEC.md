# Specification: HTTP Reactor Extraction v1

**Related Feature:** `FEATURE.md`
**Related Plan:** `docs/design/server-http-reactor-extraction-plan.md`
**Related Design:** `docs/design/server-http-reactor-decomposition.md`,
`docs/design/reactor-layers.md`

## 1. Scope

The *how* of moving HTTP out of `src/server/Wirthy.ServerHttpReactor.pas` into
`src/http`. The **order** is the plan's; this specification states the contracts
each step must preserve and the seams it may introduce. It does not restate the
plan.

## 2. The target shape

```
src/http/Wirthy.HttpRespond.pas     <- NEW: HTTP response serialisation, no reactor state
src/http/HttpKernel.pas      <- step 3: HTTP dispatch, owned by the reactor
src/server/Wirthy.ServerHttpReactor.pas  <- thin: reactor + wiring only
```

`HttpRespond` is the only new unit step 0/1 may add. It depends on `Slice`,
`HttpTypes` and `HttpResponse` — all in `src/http` — and on nothing in
`src/server`.

## 3. Contracts that must not change

### 3.1 The response wire format

`BuildResponse` produces, today and after:

```
HTTP/1.1 <status> <reason>\r\n
Date: <HttpDateNow>\r\n
Content-Length: <n>\r\n
Content-Type: text/plain\r\n
Connection: <keep-alive|close>\r\n
\r\n
<body>
```

`ServeFromFile` takes a `Content-Type` parameter; `BuildResponse` does not. The
moved code keeps that difference. **Byte-identical output** is the acceptance
criterion: a test asserts the exact bytes before and after.

### 3.2 The `MaxResponseBytes` policy

Checked BEFORE building, failing closed with `False`:
`BuildResponse` for `BodyLen > MaxResponseBytes`; `BuildResponseFrom` for
`HeadLen + Body.Len > MaxResponseBytes`. A response over the cap must not
allocate its buffer.

**The constant must move with the code.** `MaxResponseBytes` is declared in
`ServerHttpReactor.pas` (line 67, `64 * 1024 * 1024`), and a unit in `src/http`
cannot `uses` a unit in `src/server` — the one-way rule. So step 1 moves
`MaxResponseBytes` to `src/http/Wirthy.HttpResponse.pas` (which already owns the
response-shape constants) and `ServerHttpReactor` uses it from there. A single
definition, not two.

### 3.3 The write-buffer capacity convention

`TCoreConnection.WriteCap` holds a **negative** value for a direct (`GetMem`)
allocation, positive for a pool class, and `WriteDirect` is the explicit flag
the core added. The extracted serialiser may not change the convention; it may
use `WriteDirect` instead of the sign, but must keep tolerating a negative
`WriteCap` (the core's `ReleaseSlot` does).

`WriteCapacity` is the one place that normalises the sign:

```pascal
function WriteCapacity(P: PCoreConnection): PtrUInt;
```

It reads only its parameter — no `F` field — so it moves to `HttpRespond`
unchanged, taking `P` explicitly.

### 3.4 The response-splitting guards

They live in `TResponse` (`HttpResponse.pas`) and are NOT moved by this
extraction. The serialiser must not bypass them: it consumes
`AResponse.WriteHead`, which is what enforces them.

## 4. Step 0 — the pure helpers (what is actually left)

Verified in the tree on 2026-12-16:

| Helper | State |
| --- | --- |
| `ReasonPhrase` | already `src/http/Wirthy.HttpTypes.pas` |
| `HttpDateNow` | already `src/http/Wirthy.HttpResponse.pas` |
| `EncodeChunkWire`, `EncodeLastChunkWire` | already `src/http/Wirthy.HttpResponse.pas` |
| unit-level pure functions in `ServerHttpReactor.pas` | **none** |
| `WriteCapacity` | a method that reads only `P` — the one pure helper left |
| `CoreOnReadable`, `CoreOnWritable`, `CoreOnRefuse` | one-line forwarders; they stay (they are the seam, not helpers) |

So step 0 becomes: **move `WriteCapacity` out of `TReactor`** into a unit-level
function taking `P: PCoreConnection`. It stays in `ServerHttpReactor` for now
(step 1 needs it next to the serialiser) or moves to `HttpRespond` in step 1 —
the plan's step 0 is satisfied either way, because the invariant is *no
reactor field read*, and `WriteCapacity` has none.

**Gate:** `make check`.

## 5. Step 1 — the response serialiser (the contract)

Three routines leave `TReactor`:

```pascal
{ Serialise a fixed-body response. Returns False when the body exceeds
  MaxResponseBytes or the write buffer cannot be allocated. }
function BuildResponse(P: PCoreConnection; AStatus: Word; const ABody: string;
  AKeepAlive: Boolean; out ACloseAfterWrite: Boolean): Boolean;

{ Serialise an arbitrary TResponse: bmFixed in one buffer, or headers only
  when AResponse.Produces is assigned (the producer is pulled by the write
  path). }
function BuildResponseFrom(P: PCoreConnection; var AResponse: TResponse;
  AKeepAlive: Boolean; out ACloseAfterWrite, AStreamBody: Boolean;
  out AStreamMode: TBodyMode; out AProducer: TBodyProduce): Boolean;

{ Clear every field describing a pending response. Buffers are untouched. }
procedure ResetResponseState(P: PCoreConnection; AHttp: PConnHttp);
```

**Why out-parameters and not `TReactor` fields:** the serialiser must not reach
through `Conn(ASlot)` or `FStreamModes[ASlot]`. Passing the connection and
receiving the dispositions keeps the routine a pure function of
(connection, request) and makes it testable with no reactor, no socket and no
thread. The *caller* — still `TReactor` at step 1 — keeps the arrays.

`ResetResponseState` takes `AHttp` because the per-response fields it clears
live in `TConnHttpState` (moved to `HttpTypes` in `d51dfc3`); the producer array
stays the caller's, so the routine returns whether it cleared the producer.

**Gate:** `make check`; `/big` and `/stream` re-verified against the release
binary; `TestHttpResponse`'s adversarial cases still pass unmodified.

## 6. Steps 2–5 — contracts at a level of detail this version does not need

They are specified by the plan, and each gets its own detail when it starts; a
SPEC written three steps ahead of the code is a SPEC nobody has tested. The two
load-bearing invariants, stated now so the tests for them are written when the
step opens:

- **Step 2:** `rsCompleted` fires exactly once per request (14 tests in
  `TestHttpLifecycle`).
- **Step 5:** one deadline mechanism. Either register HTTP's header and TLS's
  handshake deadlines through `TReactorCore.SetDeadline`, or delete the core's
  unused deadline path. `OnDeadlineExpired` gaining a registrar is the
  deliverable either way.

## 7. Testing Requirements

- `TestHttpResponse` — unchanged; the adversarial cases are the guards' proof.
- A new `TestHttpRespond` (step 1) for the serialiser **without a reactor**:
  - exact status line and header bytes for a fixed response;
  - `Content-Length` equals the body length; empty body still has zero;
  - over `MaxResponseBytes` returns False and allocates nothing;
  - a `TResponse` with `Produces` set produces headers only and reports
    `StreamBody`;
  - `ResetResponseState` clears exactly the fields it claims and leaves
    `FileFd` alone.
- `TestHttpReactor`'s socket tests — unchanged, and the proof the reactor still
  serves.

## 8. Risks the specification fixes in advance

- **No `Self` in the extracted routines.** A routine that needs reactor state
  keeps taking it as a parameter; that is what makes step 3's `THttpKernel`
  possible rather than another god-object.
- **One source for the status line.** `BuildResponse` and `ServeFromFile` both
  write `'HTTP/1.1 ' + IntToStr(AStatus) + ' ' + ReasonPhrase(AStatus)`. After
  extraction they share one helper so a change cannot land on one and not the
  other.
- **The `WriteCap` sign is read in one place only** (`WriteCapacity`), so the
  extraction does not multiply the convention.
