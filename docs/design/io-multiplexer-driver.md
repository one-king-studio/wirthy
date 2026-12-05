# The IO multiplexer driver seam

**Status:** design note, precedes `Io_Reactor_v1.SPEC.md`.
**Question it answers:** can a driver pattern abstract the IO multiplexer so
macOS and Linux share one reactor? **Yes, and it costs one interface.**

## What must be abstracted

Three operations, nothing more:

| Operation | epoll (Linux) | poll (portable) | kqueue (macOS, fast path) |
| --- | --- | --- | --- |
| create | `epoll_create1` | nothing | `kqueue()` |
| watch fd / update interest | `epoll_ctl(ADD/MOD)` | rebuild the array | `kevent(EV_ADD/EV_DELETE)` |
| wait for readiness | `epoll_wait` | `FpPoll` | `kevent` |

Everything else — accept, read, write, close, the state machine — is the same
POSIX calls in every driver. That is why the seam is small and why it is worth
having.

**The one real difference is interest registration.** epoll and kqueue *hold*
the watch set in the kernel; `poll` requires the caller to pass the whole array
every wait. A driver interface that assumes "add/remove a persistent watch" fits
epoll and kqueue but not poll. A driver interface that assumes "here is the whole
set" fits all three, at the cost of epoll rebuilding nothing and poll copying.

## The contract

```pascal
type
  { What the reactor is waiting for on one descriptor. A set, because a
    connection often waits for readable AND writable at once. }
  TIoInterest = set of (ioRead, ioWrite);

  { What actually happened. ioError is not an optional extra: an error on a
    purely readable watch must be visible, or the reactor spins. }
  TIoReady = set of (ioRead, ioWrite, ioError, ioHangup);

  { A driver's opaque handle for one watched descriptor. The reactor never
    interprets it; it is compared for identity only. }
  TIoWatchKey = Pointer;

  TIoWatch = record
    Fd: Integer;
    Interest: TIoInterest;
    { Caller's data, handed back on readiness untouched. Typically a connection
      index (an integer), never an object pointer - see "no pointers" below. }
    Tag: PtrUInt;
  end;

  { What one Wait call produced, for one descriptor. }
  TIoEvent = record
    Fd: Integer;
    Tag: PtrUInt;
    Ready: TIoReady;
  end;

  IIoMultiplexer = interface
    { Register Fd with the given interest. Re-registering the same Fd UPDATEs
      its interest - that is what makes the epoll MOD path reachable and stops
      callers from having to know whether they hold an add or a mod handle. }
    procedure Watch(const AWatch: TIoWatch);
    { Stop watching Fd. Safe on an already-removed Fd. }
    procedure Unwatch(AFd: Integer);
    { Block up to ATimeoutMs (-1 = forever, 0 = poll) and fill AEvents.
      Returns the number of events written. }
    function Wait(var AEvents: array of TIoEvent;
      ATimeoutMs: Integer): Integer;
    { Release kernel resources. Called once, at shutdown. }
    procedure Close;
  end;

  { Linux, edge-triggered, O(1) per ready fd. The performance path. }
  TEpollMultiplexer = class(TInterfacedObject, IIoMultiplexer) end;
  { POSIX poll, O(n) per wakeup, no descriptor ceiling. The portable path. }
  TPollMultiplexer = class(TInterfacedObject, IIoMultiplexer) end;
  { macOS fast path, added later behind the same interface. }
  TKqueueMultiplexer = class(TInterfacedObject, IIoMultiplexer) end;

{ The one place a platform decision is made. Linux -> epoll; otherwise -> poll;
  kqueue when it exists. Tests pass a driver explicitly. }
function DefaultMultiplexer: IIoMultiplexer;
```

## Why this shape and not a thinner one

- **`Watch` as an upsert, not add/mod.** Collapsing add and mod into one call
  removes a state query from the reactor: the reactor knows its own interest
  intent and does not need to know what the driver has cached. The epoll driver
  keeps a small `fd -> registered?` map to choose ADD or MOD internally.
- **`Tag` is a `PtrUInt`, not an object.** This is the runtime version of the
  architecture rule: the driver hands back a number, the reactor maps it to its
  own arena slot. An object pointer here would couple the driver to the
  connection representation and make the arena unmovable.
- **`Wait` fills a caller-provided array.** Avoids allocation per wakeup — the
  hottest path in the server. The reactor owns one event array and reuses it.
- **`ioHangup` and `ioError` in the ready set.** Both epoll and poll report these
  unconditionally; a driver that drops them makes the reactor loop forever on a
  half-closed socket. This is a bug the interface must prevent by construction.

## Edge-triggered vs level-triggered

The interface reports readiness and leaves the policy to the reactor, because the
two drivers differ:

- **epoll in edge-triggered mode** (`EPOLLET`) reports *transitions*. The reactor
  must drain the socket until `EAGAIN`, or it will never be woken again. This is
  the fast path and the one that costs a bug when forgotten.
- **poll is level-triggered by definition.** It re-reports while data remains, so
  a partial read is safe but a slow consumer burns CPU.

The reactor therefore uses a **level-triggered** contract (the safe one) and the
epoll driver adds `EPOLLET` only once the drain-to-EAGAIN discipline is tested.
Recording this now prevents the classic "works, then hangs under load" bug.

## Performance targets, per driver

| Driver | Cost per wakeup | 10k per thread | Ships |
| --- | --- | --- | --- |
| epoll (LT, then ET) | O(ready) | **yes** | Linux, first |
| poll | O(watched) | measurable overhead, likely yes | macOS, first |
| kqueue | O(ready) | yes — needed for macOS at 10k | macOS, later |

`poll`'s O(n) scan at 10k watched descriptors is the reason kqueue is not
optional forever: it is the difference between macOS "works" and macOS "meets the
floor". Both statements must be verified with the benchmark, not asserted.

## FPC bindings, verified

- `FpPoll(Fds, Count, Timeout)` — bound in `BaseUnix`, takes `var` array of
  `TPollFd`. **Verified by compiling and calling it.** `POLLIN`, `POLLOUT`
  exported.
- `epoll_create` / `epoll_ctl` / `epoll_wait` — bound in `linux`. `TEPoll_Event`
  is 12 bytes on x86-64. **Verified by calling `epoll_ctl` (`ctl=0`).**
  `EPOLLRDHUP` is **not** exported; declare it as `$2000`.
- `kqueue` / `kevent` — **not bound anywhere in the installed FPC tree.**
  Requires a hand-written binding or a C shim. This is the whole cost of the
  macOS fast path, and it is why poll ships first.

## Testing strategy for the seam

- A **fake multiplexer** implementing `IIoMultiplexer` with a scripted readiness
  queue. The reactor is tested with no kernel, no sockets and no threads — which
  is the entire point of the seam.
- **Contract tests** run against each real driver: watch one fd, make it
  readable, assert `ioRead`; unwatch, assert silence; assert a closed peer yields
  `ioHangup`.
- The same contract test suite is run once per available driver, so epoll and
  poll cannot drift in behaviour.
