# Component Specification: Park-Await (the seam a cache-aside route needs) v1

**Related Feature:** [FEATURE.md](FEATURE.md) — this is the consumer half of
`Cache_Fill`: the seam through which an application can answer a request
*later*, which is what a coalesced fill needs.

**Status:** built — 1183 tests green (`make check`), 21 protocol tests + 2 reactor tests.

**Units touched:** `src/http/Wirthy.HttpContext.pas`,
`src/http/Wirthy.HttpResponse.pas`, `src/http/Wirthy.HttpDispatch.pas`,
`src/http/Wirthy.HttpProtocol.pas`, `src/server/Wirthy.ServerHttpReactor.pas`.

## Purpose

An HTTP handler today must answer before it returns. A cache-aside route
cannot: the first caller for a missing key must **produce** the value (a
database query, a file read, a slow dependency), which cannot run on the
reactor thread, and the callers that arrive while it runs must **wait** for it.

The reactor already knows how to park a connection and resume it
(`paPark` + `IResumableProtocol` + `IProtocolHost`). What it does not have is
two things:

1. a way for a handler to say **"I have not answered — park me and I will
   answer later"** (both existing park paths *submit* work to a pool the
   reactor owns; neither lets the application answer on its own schedule), and
2. a way for the application to **answer a parked slot** when it is ready, and
   to be **called once per reactor turn** (the cache's fill gate needs a sweep
   for a fill whose leader died).

This seam adds exactly those, additively, with no change to any existing route.

## Settled decisions

| # | Decision | Value |
| --- | --- | --- |
| 1 | How a handler says "not yet" | **`TResponse.Await: Boolean`.** A handler that sets it and returns True has not answered: the dispatcher does not serialise, and the protocol parks the connection. |
| 2 | How a handler learns its slot | **`TRequestContext.Slot: Integer`.** Filled by the dispatcher from the slot it is dispatching. The handler needs it to name itself back to the reactor when it resolves. |
| 3 | Who answers a parked slot | **The reactor, on the reactor thread**: `TReactor.ResolveParked(ASlot, AStatus, ABody)` stows the outcome and resumes the protocol, exactly as `DrainWork` does for a work-pool outcome (`FParkedStatus` / `FParkedBody` / `FParkedReady` + `ResumeProtocol`). The response is framed by the ONE serialiser in `THttpProtocol.OnResume`. |
| 4 | How application work lands on the reactor thread | **`TReactor.Post(const AWork: TNotify)`** — a forwarding of `TAsyncBridge.Post`, which is already the documented cross-thread hand-off (workers never touch the scheduler; the bridge swaps a queue under a lock and drains it on the reactor). |
| 5 | A per-turn hook | **`TReactor.OnTurn: TNotify`**, called once per turn from `CoreOnTurn` after the existing work. Needed by the fill gate's `Expire` and by anything else the app must sweep. Nil costs one `Assigned` test per turn. |
| 6 | Lifecycle of an awaiting request | Mirrors the offload park: `rsFollowup` on park (not `rsResponded`), and `rsResponded` + `FinishLifecycle` + `FinishScope` on resume. A request that is answered later is not a request that was answered twice. |
| 7 | A closed connection | If the slot closes while awaiting, the resume must **not** answer a recycled slot. `ResolveParked` guards on `State = csWaiting`; a slot that is not waiting is a silent no-op. |
| 8 | What an awaiting request may carry | **Nothing.** The handler must not have written any body bytes; the response is built from the resume's status and body only. An Await response with a body already set is refused (a handler bug) rather than half-sent. |

## Contracts & Interfaces

```pascal
{ --- src/http/Wirthy.HttpResponse.pas ------------------------------------ }

type
  TResponse = record
    ...
    { NOT YET. A handler that sets this and returns True has not answered: the
      dispatcher does not serialise, and the protocol parks the connection until
      the reactor is given the answer through TReactor.ResolveParked.

      The handler must NOT have set a body: the answer is the resume's status
      and body, and a response with bytes already in it would be a half-send
      (decision 8). }
    property Await: Boolean read FAwait write FAwait;
  end;

{ --- src/http/Wirthy.HttpContext.pas ------------------------------------- }

type
  TRequestContext = record
    ...
    { THE CONNECTION SLOT this request is being served on. A handler that
      answers LATER (TResponse.Await) needs it to name itself back to the
      reactor: ResolveParked takes a slot. 0..ConnectionCount-1 for a real
      request; -1 when a handler is driven outside a reactor (unit tests). }
    Slot: Integer;
  end;

{ --- src/http/Wirthy.HttpDispatch.pas ------------------------------------ }

type
  THttpDispatcher = class
    ...
    { THE RESPONSE ASKED TO BE PARKED. Read after Run, exactly like StreamBody:
      reported rather than pushed through a callback, because one dispatcher
      serves every connection. False for every ordinary response. }
    property Awaiting: Boolean read FAwaiting;
  end;

{ --- src/server/Wirthy.ServerHttpReactor.pas ---------------------------- }

type
  TReactor = class
    ...
    { ANSWER A PARKED SLOT. The application's half of TResponse.Await: stow the
      outcome and resume the protocol, which serialises it through its own
      encoder. MUST be called on the reactor thread - Post it there from a
      worker (see Post).

      A slot that is not waiting (closed, or already answered) is a silent
      no-op: answering a recycled slot would reply to a connection that never
      asked (decision 7). }
    procedure ResolveParked(ASlot: Integer; AStatus: Word;
      const ABody: string);

    { RUN THIS ON THE REACTOR THREAD. The bridge's Post, exposed: safe from ANY
      thread, runs on the next turn, in order. This is how a producer that runs
      on a work-pool thread reports back. }
    procedure Post(const AWork: TNotify);

    { ONCE PER TURN, after the reactor's own work. For an application sweep -
      the cache's fill gate expires its overdue fills here. Nil costs one
      Assigned test per turn. }
    property OnTurn: TNotify read FOnTurn write FOnTurn;
  end;
```

## The mechanism

| Piece | How |
| --- | --- |
| the handler says "not yet" | `AResponse.Await := True`, return True |
| the dispatcher notices | `FResp.Await` → no serialise, `FAwaiting := True`, `Run` returns True |
| the protocol parks | after `Run`: `Delete(FInput, 1, Res.Consumed)`, `Inc(FRequestsServed)`, `CountRequest`, `rsFollowup`, return `paPark` — the same arm the offload hook uses, which sets `csWaiting` and unwatches the fd |
| the app answers | `ResolveParked(slot, 200, body)` on the reactor thread → `FParkedStatus`/`FParkedBody`/`FParkedReady`, then `ResumeProtocol` |
| the resume | `THttpProtocol.OnResume` → `FHost.TakeParked` → `BuildErrorResponse` → `rsResponded`, `FinishLifecycle`, `FinishScope` |
| a worker reports back | `TReactor.Post` → `TAsyncBridge.Post` → next turn, on the reactor |
| the per-turn sweep | `TReactor.OnTurn` from `CoreOnTurn` |

**Nothing new is invented for the resume.** `OnResume`, `TakeParked`,
`BuildErrorResponse` and the `paPark` arm all exist and are tested. The seam's
whole job is to let a handler reach them.

## Prior art (Ponytail, rung by rung)

- **Rung 1 — build it at all?** Yes: `Cache_Fill` is built and measured, and the
  HTTP route is its consumer. Without the seam the gate has no HTTP caller.
- **Rung 2 — reuse:** `paPark`/`IResumableProtocol` (`src/net`), the
  `TAsyncBridge` (already a cross-thread hand-off onto the reactor), the
  reactor's `FParked*` arrays and `ResumeProtocol`, and the offload hook's
  park arm as the template. `TReactor.OnTurn` mirrors `TCacheWorker.OnTurn`.
- **Rung 3–6 — RTL/platform/deps/one-liner:** nothing.

## Validation rules

- `Slot` in `TRequestContext` is the dispatching slot; a handler driven outside
  a reactor gets -1, and `ResolveParked(-1, …)` is a no-op.
- `Await` with a body already set is refused: the dispatcher does not park a
  response that has bytes in it. It serialises what was set, so the bug is a
  visible wrong answer rather than a truncated one.
- `ResolveParked` for a slot whose state is not `csWaiting` is a silent no-op.

## Testing requirements

- `TResponse.Await` is reset by `Init` (a reused response record must not carry
  a previous request's await into the next one).
- A route action that sets `Await` and returns: the connection parks, the
  client gets no bytes, and after `ResolveParked` the client gets exactly the
  status and body given, framed by the protocol.
- `TRequestContext.Slot` is the slot the dispatcher was given.
- `ResolveParked` on a slot that is not waiting is a no-op (no crash, no reply
  to a recycled connection).
- The lifecycle of an awaited request: `rsFollowup` on park, `rsResponded` on
  resume, `rsCompleted` exactly once.
- `OnTurn` fires on the reactor thread, once per turn, and a nil hook costs
  nothing.
- `Post` from a worker thread runs the closure on the reactor thread.
- An ordinary route still answers inline (no Await ⇒ no park), and the whole
  existing suite stays green.

## Out of scope

- A general async/await for handlers (futures, coroutines). This is one flag
  and two calls, sized for the cache-aside route.
- Await with a streaming body.
- Any change to the RESP cache surface.
