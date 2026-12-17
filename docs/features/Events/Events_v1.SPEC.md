# Component Specification: Events v1

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

Three units and one constant.

- **`src/events/Wirthy.EventBus.pas` — the contract and the local implementation.**
  Event names, the listener seam, a routing index, and `TLocalBus`: one process,
  no socket, no fork. A bus test is a unit test.
- **`src/events/Wirthy.EventWire.pas` — the framing.** Pure functions: encode a frame,
  decode a frame, report how many bytes were consumed. No socket.
- **`src/events/Wirthy.EventIpc.pas` — the process transport.** The worker side (publish
  and receive over one fd) and the supervisor side (route and fan out to N
  workers).
- **`CoreMaxExternal` 8 → 256** in `src/net/Wirthy.NetReactorCore.pas`. The supervisor
  watches one fd per worker, and `ResolveWorkerCount` permits 256.

`src/events` is index 6 and may use `async`, `support`, `net`, `container`,
`config` and `log` — all of which it needs.

## Requirements

### Functional

- [ ] One registration API, `IBus`, implemented by both `TLocalBus` and
      `TIpcBus`. Application code does not branch on which it has.
- [ ] `Publish` is callable from the supervisor and from any worker.
- [ ] `Subscribe` is callable from the supervisor and from any worker.
- [ ] **Fan-out to self.** An event published by a process that also listens for
      it IS delivered back to it. Deliberate: a listener must not have to know
      whether it published.
- [ ] **Routing happens in the supervisor** against an event-name → listener
      index. A worker is written only the events it has a listener for.
- [ ] An event with no listeners anywhere is dropped without a write to any
      worker, and counted.
- [ ] The supervisor invokes its own listeners for events it is interested in.
- [ ] Both ends are drained to `EAGAIN`; nothing is left readable.
- [ ] A worker that dies while holding a bus fd does not stall delivery to the
      others.
- [ ] Bus fds are established **before fork**; each worker inherits exactly one;
      every process closes the ends it does not own.
- [ ] `TLocalBus` requires no cluster: create, subscribe, publish, dispatch.
- [ ] **At-most-once.** A publish is dropped under pressure. Counted in
      `Dropped`, never retried, never reordered.

### Non-Functional

- [ ] **Publish never blocks**, including when the outbound socket is full: the
      frame is queued in a bounded outbox, and overflow is dropped and counted.
- [ ] **Supervisor memory does not grow with backlog.** Per-worker outbox bound;
      overflow drops and counts.
- [ ] **No listener runs on the supervisor's delivery loop when it could block.**
      Supervisor listeners dispatch; they do not compute.
- [ ] Supervisor cost per event stays within the measured budget: **574 ns**
      per event read (`docs/research/bus-framing-measured.md`), against a
      required ceiling of ≥ 1,000,000 events/s.
- [ ] `make check` green, leak gate included.
- [ ] Linux and macOS. Unix domain sockets only; no new platform dependency.

## Contracts & Interfaces

> Types only; the implementer decides every body.

### The contract

```pascal
unit EventBus;

type
  { A published event. NAME is what routing keys on; PAYLOAD is opaque and
    binary-safe - the bus never interprets it.

    Both are OWNED strings. A queued event may outlive the publish call (the
    outbox holds a partial write across turns), so a slice into the caller's
    stack would dangle - the same reasoning that made TLogRecord own its text. }
  TBusEvent = record
    Name: string;
    Payload: string;
  end;

  { Invoked on the delivery path. MUST NOT block for an unbounded time: in the
    supervisor there is one delivery loop serving every worker, so a slow
    listener stalls all of them. That is why supervisor listeners dispatch
    rather than compute.}
  TBusListener = procedure(const AEvent: TBusEvent) of object;

  IBus = interface
    ['{C4F1A8E2-6D39-4B71-9C05-3E8A7D2B4F16}']
    { Register for AName. '*' means every event. Idempotent per (name, listener):
      registering the same pair twice must not double-deliver. }
    procedure Subscribe(const AName: string; AListener: TBusListener);
    procedure Unsubscribe(const AName: string; AListener: TBusListener);

    { Deliver to listeners. Returns False when the event was DROPPED (outbox
      full or no route), which is information, not an error: at-most-once is the
      contract and the caller may not care. Never blocks, never raises. }
    function Publish(const AName, APayload: string): Boolean;

    { Move pending work: local deferred delivery, and outbox retries. Called once
      per reactor turn. Returns how many events were processed. }
    function Pump: Integer;

    { Events lost to the bound or to a dead peer. Non-zero means an operator is
      missing exactly this many. }
    function Stats: TBusStats;
  end;

  TBusStats = record
    Published: Int64;
    Delivered: Int64;
    Dropped: Int64;        { outbox overflow }
    NoRoute: Int64;        { nothing listened; dropped without a write }
    Filtered: Int64;       { routed past a worker that had no listener }
    Pending: Integer;      { queued, undelivered }
  end;

  { One process, no socket. Dispatch is DEFERRED by default so a listener never
    runs on the publisher's stack - the same shape as the per-turn log drain,
    and for the same reason. Inline is for tests and one-shot tools. }
  TBusMode = (bmDeferred, bmInline);

  TLocalBus = class(TInterfacedObject, IBus)
    constructor Create(AMode: TBusMode = bmDeferred;
      ACapacity: Integer = 4096);
    ...
  end;

  { A name -> listener list index, and the '*' catch-all. Shared by both
    transports, because routing and dispatch are the same problem either way. }
  TRouteIndex = class
    procedure Add(const AName: string; AListener: TBusListener);
    procedure Remove(const AName: string; AListener: TBusListener);
    { How many listeners match AName, including '*'. Used by the supervisor to
      decide whether an event is worth writing at all. }
    function CountFor(const AName: string): Integer;
    procedure Dispatch(const AEvent: TBusEvent);
  end;
```

### Framing

```pascal
unit EventWire;

const
  { Measured, not guessed: SOCK_STREAM with a length prefix is 574 ns/event,
    SOCK_SEQPACKET with no prefix is 1002 ns/event. The datagram allocation costs
    more than the parse it removes - see docs/research/bus-framing-measured.md. }
  BusMaxFrame = 256 * 1024;

type
  TBusFrameKind = (
    fkHello,      { worker -> supervisor, once: the worker's subscription set }
    fkPublish,    { worker -> supervisor: route this }
    fkDeliver);   { supervisor -> worker: invoke local listeners }

  { Encode into ABuf. False when the frame would exceed BusMaxFrame. }
  function FrameEncode(AKind: TBusFrameKind; const AName, APayload: string;
    ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt): Boolean;

  { Decode from ABuf. False with AConsumed = 0 means NEED MORE BYTES, not
    error - the caller appends and retries from the same offset. A true error is
    reported through AErr and is fatal to the connection: a corrupt length means
    the stream is desynchronised and cannot be resynced. }
  function FrameDecode(ABuf: PByte; ALen: PtrUInt;
    out AKind: TBusFrameKind; out AName, APayload: string;
    out AConsumed: PtrUInt; out AErr: string): Boolean;
```

### The transport

```pascal
unit EventIpc;

type
  { Supervisor side. Owns one fd per worker and the routing index. }
  TBusSupervisor = class
    { One call per worker, at boot. Takes ownership of ASupervisorEnd. }
    procedure AddWorker(AIndex: Integer; AFd: Integer);
    procedure Subscribe(const AName: string; AListener: TBusListener);
    { Dispatch for an fd that became readable. Drains to EAGAIN, routes, and
      fans out. Bounded by AMaxPerDrain so one chatty worker cannot starve the
      others. }
    function OnReadable(AIndex: Integer;
      AMaxPerDrain: Integer = 256): Integer;
    { Retry partial writes. Called once per reactor turn - this is what makes
      the outbox unnecessary to expose in the core. }
    function PumpOutboxes: Integer;
    function Stats: TBusStats;
  end;

  { Worker side: one fd to the supervisor. }
  TWorkerBus = class(TInterfacedObject, IBus)
    constructor Create(AFd: Integer; ACapacity: Integer = 4096);
    ...
  end;
```

## Architecture

### Prior Art & Reuse

| Rung | Answer |
| --- | --- |
| Need it at all? | Yes — the FEATURE's reason 2: a runtime with no IPC cannot host multi-process applications that coordinate, and there is no broker to reach for. |
| Already here? | **`TReactorCore`'s listener-less mode** (measured at 1.5M/s) and its external-fd dispatch. **`TBoundedQueue<T>`** for the outbox and the deferred queue — bounded, drop-oldest, drop-counted, already thread-safe. **`TRouteIndex` mirrors `HttpRouter`'s** measured 104 ns/match shape. `LogCore`'s facade pattern for the per-turn `Pump`. |
| Standard library? | `fpSocketPair`, `fpRead`/`fpWrite`, non-blocking — all already used by `bus_bench.pas`. |
| Platform? | Nothing new. Unix domain sockets only, already the premise. |
| One line? | No. |

### Component Boundaries

- **`EventBus`** owns the contract, the route index, and the local bus. Uses
  `support` (for `TSlice`, if it is needed internally) and `async` (the queue).
  **Must not** use `net` or `server`: a local bus has no reactor.
- **`EventWire`** is pure: bytes in, a frame out. No socket, no allocation
  policy of its own.
- **`EventIpc`** owns the fds and the supervisor. Uses `net` for the reactor.
- **`src/net`** gains one constant change and nothing else.

### The write path, and why it needs no core change

The supervisor writes frames to workers. It must not block, and a **partial write
on `SOCK_STREAM` leaves half a frame in the stream**, which desynchronises the
reader permanently.

`AddExternal` watches **read interest only** and offers no re-arm, so a
write-readiness design would require new core surface. It is not needed:

1. `Publish` on the supervisor attempts the write **immediately**. For a small
   frame into a drained socket this completes, which is the normal case.
2. If `fpWrite` reports `EAGAIN` or a **partial** write, the *remainder* is kept
   in that worker's bounded outbox. The outbox always holds a frame suffix, never
   a whole frame, so appending the next frame is just a concat.
3. `PumpOutboxes` runs once per turn and retries each non-empty outbox.

So the only cost of having no write interest is up to one turn of latency when a
worker's buffer is full — and a worker whose buffer is full is not keeping up,
which is exactly when latency is already the least of its problems. In exchange
the core gains no new seam.

**Per-worker outbox bound:** `BusOutboxBytes` (default 64 KiB). Overflow drops the
**oldest complete frame** and counts it. A frame is never split across a drop, so
a drop cannot corrupt the stream — the reason the bound is in bytes but the unit
of eviction is a frame.

### Data flow

**Worker publishes:**

1. `TIpcBus.Publish(name, payload)` → `FrameEncode(fkPublish, ...)`.
2. Write to the supervisor fd. Success → done. EAGAIN or partial → queue the
   suffix in the outbox, counted.
3. Returns `True` (accepted) or `False` (dropped).

**Supervisor routes:**

1. `OnReadable(i)` drains fd `i` to `EAGAIN`, decoding frames from a per-worker
   reassembly buffer.
2. `fkPublish` → `TRouteIndex.CountFor(name)`.
   - Zero local listeners **and** zero interested workers → `NoRoute++`, no write.
   - Otherwise: invoke local listeners, then for each interested worker `j`,
     encode `fkDeliver` and write to `j` (or queue the suffix).
3. `fkHello` → record that worker's subscription set, so `interesting[j]` can be
   computed.

**Worker receives:**

1. It is an external fd on the worker's own reactor. On readable, drain to
   `EAGAIN`, decode `fkDeliver` frames, and dispatch to local listeners.

### Fork ordering

```
1. create N socketpairs             (pre-fork: each child inherits one end)
2. create the self-pipe             (pre-fork: SIGCHLD, per supervisor-as-reactor)
3. install signal handlers          (pre-fork: no thread exists yet)
4. fork N workers                   (each closes the ends it does not own)
5. supervisor: AddWorker per fd, build its reactor, Run
6. worker: build TWorkerBus on its own fd, send fkHello, register as external
```

Step 4 includes the parent closing its copies of the child ends and vice versa;
without that a worker never sees EOF and the supervisor leaks fds.

## Validation Rules

### Input

- Frame length above `BusMaxFrame` is a **fatal** error on that connection: the
  stream is desynchronised and cannot be resynced honestly. The supervisor closes
  that worker's fd, counts it, and delivery to the others continues.
- An empty event name is rejected at `Publish` (returns False, counted): routing
  keys on the name, and there is nothing to route.
- `Subscribe(nil)` raises: a nil listener is a programming error at boot, not a
  runtime condition.
- Duplicate `(name, listener)` registration is idempotent, not additive.

### Output guarantees

- A frame is written **whole or not at all**; a partial write is retained as a
  suffix and completed before any later frame is appended.
- `Dropped` + `NoRoute` + `Delivered` accounts for every `Publish` — an operator
  can reconcile the totals, which is what makes a loss figure trustworthy.

## Error Handling

```pascal
type
  EBusError = class(Exception);
  EBusFrameTooLarge = class(EBusError);
  EBusDesync = class(EBusError);   { corrupt length; the fd is unusable }
```

- **`Publish` never raises** and never blocks. A drop is a return value.
- **`FrameDecode` reports need-more as `False` with zero consumed**, so the
  caller's retry loop is the same shape `ParseRequest` and `DecodeResp3` use.
- **A listener raising** is caught and counted, and the remaining listeners still
  run. One bad listener must not drop an event for everybody.
- **A worker dying** closes its fd; the supervisor removes it from the index and
  writes to no other worker differently. Reaping is the supervisor-as-reactor
  design's job.
- **A full outbox** drops the oldest complete frame and counts it.

## Testing Requirements

### Unit — `tests/TestEventWire.pas`

- [ ] Round-trip every frame kind through encode/decode.
- [ ] A truncated buffer yields need-more with **zero** consumed, at every
      truncation point (a loop, not one case).
- [ ] A buffer holding two frames decodes the first and consumes exactly its
      length.
- [ ] A corrupt length is reported as an error and consumes nothing.
- [ ] A frame over `BusMaxFrame` is refused at encode, not truncated.
- [ ] An empty payload round-trips (name-only events are legitimate).
- [ ] A payload with embedded NUL and binary bytes round-trips unchanged.

### Unit — `tests/TestEventBus.pas`

- [ ] `TLocalBus` delivers to a subscriber; an unrelated name does not.
- [ ] `bmDeferred` does **not** invoke a listener until `Pump` — the same
      absence-of-work assertion the log suite uses.
- [ ] `bmInline` delivers immediately.
- [ ] `'*'` receives every event.
- [ ] Duplicate subscribe is idempotent; `Unsubscribe` stops delivery.
- [ ] A raising listener is counted and does not stop the next one.
- [ ] `NoRoute` counts an event with no listener; nothing is queued.
- [ ] Overflow drops the oldest and counts it.
- [ ] Stats reconcile: `Published = Delivered + NoRoute + Dropped` across a
      mixed workload.

### Unit — `tests/TestEventIpc.pas` (socketpair, no fork, no cluster)

- [ ] A worker publishing reaches a supervisor listener over a real socketpair.
- [ ] **Fan-out to self:** a worker that publishes an event it subscribes to gets
      it back.
- [ ] Routing: a worker with no listener for a name is written **zero** bytes for
      it — asserted by checking the peer fd stays unreadable.
- [ ] The supervisor's own listener fires for a worker's publish.
- [ ] An event with no listeners anywhere writes nothing and counts `NoRoute`.
- [ ] **A partial write is retained and completed:** shrink the socket buffer,
      publish a frame larger than it, assert the worker receives the whole frame
      intact after `PumpOutboxes`.
- [ ] **Outbox overflow drops whole frames:** the receiver's next frame is
      still well-formed, proving no drop split a frame.
- [ ] A corrupt frame closes only that worker; another worker still receives.
- [ ] Draining stops at `EAGAIN` with nothing left readable.

### Integration — `tests/TestBusCluster.pas` (real fork)

- [ ] Two workers: a publish in one reaches a listener in the other.
- [ ] Killing a worker does not stall delivery to the survivor.
- [ ] Fork ordering: each worker holds exactly one bus fd; the parent closed the
      child ends (assert by fd count).
- [ ] `make test-leak` exit 0.

### Performance

- [ ] `make bus-bench` still ≥ 1.0M events/s after `CoreMaxExternal` changes.
- [ ] A bus benchmark for the **full** path (publish → route → deliver) is added,
      because the existing one measures the read side only.

## Performance Targets

| Case | Target |
| --- | --- |
| Supervisor read + route + count (no listener) | ≤ 675 ns/event (measured floor) |
| Supervisor dispatch ceiling | ≥ 1,000,000 events/s |
| Worker publish, outbox has room | ≤ 1 µs, never blocks |
| Worker publish, outbox full | ≤ 10 µs at p99, drops and counts |
| Supervisor memory with a stalled worker | bounded by `BusOutboxBytes` × workers |

## Security Considerations

- **The bus is trusted-peer only.** It is a local unix socket between processes
  of the same binary the operator started. There is no authentication and there
  must be none — but the frame parser still bounds length and rejects a desync
  rather than trusting it, because a bug in one worker must not corrupt another.
- **`BusMaxFrame` bounds memory:** a peer cannot make the supervisor allocate
  without limit by claiming a huge frame.
- **Payloads are opaque and never interpreted by the bus**, so there is no
  injection surface here — but a listener that logs a payload must escape it,
  which `LogCore` already does.
- **No cross-machine fan-out**, so there is no peer trust problem to solve.

## Success Criteria

### Functional

- [ ] All contracts implemented; every acceptance criterion in `FEATURE.md` met.
- [ ] The same application code works at `--workers 1` and `--workers N`.
- [ ] `make check` green, leak gate included.

### Quality

- [ ] `EventBus` has no `uses` of `net` or `server`.
- [ ] Framing is pure and tested without a socket.
- [ ] Stats reconcile, so loss is auditable rather than merely counted.
- [ ] Supervisor cost within the measured budget.

## Future Considerations

- **Cross-server fan-out** once P2P exists. The `IBus` registration API is
  designed not to change: only the transport is added.
- **A log sink over the bus**, once both exist — a record is an event, and the
  `ILogSink` seam already allows it without touching `LogCore`.
- **Write interest in `AddExternal`**, if one-turn latency ever matters. The
  outbox design makes it an optimisation, not a prerequisite, which is the right
  order to discover it in.
- **Backpressure signalling** instead of pure drop, if drop counters prove too
  blunt.
