# Migrating `TReactor` onto `TReactorCore` — the plan, and what it cost

**Status: DONE.** All three steps are complete and gated (660 tests, leak gate
clean, behaviour verified). This document is kept because the *order of work* and
the *traps* below are what made it possible — a later migration of another
protocol, or a re-derivation of this one, should follow it rather than rediscover
them.

> **LATER (2026-12-17, `Http_As_Protocol`):** the plan below names `FTlsSessions`,
> `StartTls`, `CloseTls` and `ConnRecv`/`ConnSend`'s TLS branches — all of those
> were DELETED when TLS became a decorator around the protocol (Phase 4). Read
> this as the historical plan that got the loop extracted, not as a description of
> today's TLS wiring.

## Why it had to be all-or-nothing

`TReactor.Run` waits on `FMultiplexer`; `TReactorCore.Run` waits on its own
`FMultiplexer`. Moving the *table* without moving the *loop* gives two
multiplexers watching the same descriptors: the core would never see an event,
and every connection registered with it would hang. So the table, the listener,
the accept path and `Run` move in one change.

## What already exists in the core, and why

| Core member | Replaces in `TReactor` |
| --- | --- |
| `OnAccept(PCoreConnection)` | the accept initialisation half of `AcceptAll` |
| `OnClose(PCoreConnection)` | the release half of `ReleaseSlot` |
| `OnReadable` / `OnWritable` | the `Run` dispatch to `OnReadable`/`OnWritable` |
| `OnTurn: Boolean` | the per-turn block of `Run` (drain, deadline, bridge, sweep) |
| `Config.TcpNoDelay` | the inline `TCP_NODELAY` setsockopt |
| `Config.AcceptRetryMs` + `RaiseAccept` | the timed accept pause |
| `OnRefuse(Self, Fd)` | the EMFILE / table-full 503 |
| `OnOutboundDone` | the answer half of `DriveOutbound` |
| `AddExternal` / `OnExternal` | the offload pool's wake fd |
| `WantRead` / `WantWrite` / `Unwatch` | every `FMultiplexer.Watch`/`Unwatch` |
| `Close(ASlot)` | `CloseConnection` |
| `AdoptListener`, `ListenFdOf`, `StopAccepting` | `AdoptListener`, `Listen`, `DrainStep`'s listener close |
| `Pool` | `FPool` — **there must be only one pool** |
| `WriteDirect` on the record | the negative-`WriteCap` convention |

The core's `ReleaseSlot` already treats BOTH `WriteDirect` and a negative
`WriteCap` as a direct allocation, so the reactor's old convention is safe during
the transition. Once step 3 lands, convert the reactor to `WriteDirect` and
retire the sign entirely.

## Order of work

Each numbered step ends with `make test SUITE=THttpReactorTest` (or `make test`).

1. **Fields.** Add `FCore: TReactorCore`. Delete `FMultiplexer`, `FPool`,
   `FListenFd`, `FConns`, `FFreeNext`, `FFreeHead`, `FReserveFd`,
   `FAcceptPaused`, `FAcceptPausedAtMs`, `FOutOfFds`. Keep `FHttp`,
   `FProtocols`, `FStreamModes`, `FStreamProducers`, `FTlsSessions`,
   `FRequestLifecycles`, `FRequestScopes`, `FConnScopes`, `FConnCount`,
   `FHighWater`.
2. **Constructor.** `FCore := TReactorCore.Create(APort)`; set
   `FCore.Config.TcpNoDelay := True`, `.AcceptBacklog := 4096`,
   `.ReserveFd := True`, `.AcceptRetryMs := 250`; wire every hook; allocate
   `FHttp`/`FProtocols`/`FStreamModes`/`FStreamProducers` as today.
   **Do NOT set `FCore.ProtocolFactory`** — protocols must stay behind the TLS
   step, which the reactor owns.
3. **Destructor.** Drop `FPool.Free` and `FMultiplexer.Free`; add `FCore.Free`
   LAST, after the per-slot interface arrays are cleared.
4. **`Conn(X)`** → `FCore.ConnectionAt(X)`. Every `FConns[X]` occurrence is
   already funnelled through this one accessor, so this is a one-line change.
5. **`Listen`** → set `FCore.Config`, call `FCore.Listen`, copy `FCore.BoundPort`
   into `FBoundPort` and `FCore.ListenFamily` into `FListenFamily`.
6. **`AdoptListener(AFd)`** → `FCore.AdoptListener(AFd)` plus the same copies.
7. **`AcceptAll`** → delete. Its body becomes `CoreOnAccept(AConn)`: the HTTP
   per-slot initialisation only (`FHttp[Slot]` reset, `FProtocols[Slot] :=
   FProtocolFactory`, `StartTls`, `FConnCount`/`FHighWater`, `FOnConn(True)`).
   The core already did: accept, `SetNonBlocking`, `TCP_NODELAY`, slot
   assignment, `P^.Slot`, and the initial `Watch`. Anything the hook closes must
   leave `P^.State = ccFree` for the core to notice.
8. **`ReleaseSlot`** → `CoreOnClose(P)`: the per-slot cleanup only (`FHttp`
   fields, `FStreamProducers`/`FStreamModes`, `FinishLifecycle`, `FinishScope`,
   `FinishConnScope`, `CloseTls`, `FProtocols[Slot].OnClosed`, `FConnCount`).
   Remove the buffer release and the free-list push — the core does both.
   `ReleaseSlot` itself becomes `FCore.Close(ASlot)`.
9. **`CloseConnection(ASlot)`** → `FCore.Close(ASlot)` plus `FOnConn(False)`
   bookkeeping (or move that into `CoreOnClose`).
10. **`TryOutbound`** → delete the slot-claiming and socket-watching code; call
    `FCore.SubmitOutbound(ASlot, Call)`. Keep the read-buffer consume and
    `RequestStartMs := 0` **before** the call, because the core un-watches the fd
    and the next read must not re-parse this request.
11. **`DriveOutbound`** → `CoreOnOutboundDone(ASlot, AState, ATakeResultOk,
    AStatus, ABody)`: build the 502 or the response, `AdvanceStage`, then
    `FCore.WantWrite(Conn(ASlot))` (or `Send` + `QueueProtocolOutput`).
12. **`DriveProtocol` / `DriveProtocolWritable` / `SwapProtocol`** → delete.
    The core's own versions run whenever `FProtocols[Slot] <> nil`, because the
    core takes ownership of the array it keeps in `FProtocols`.
    **This is the subtle part:** the core has its OWN `FProtocols`. Either the
    reactor stops keeping one and relies on the core's (then `StartTls` ordering
    matters), or the core must not drive protocols for HTTP and the reactor
    drives them from `OnReadable`/`OnWritable`. The second is safer and keeps
    TLS correct: leave `FCore.ProtocolFactory` nil, keep the reactor's
    `FProtocols`, and let `CoreOnReadable` call `OnReadable`, whose first branch
    already dispatches to `DriveProtocol`.
13. **`Run`** → `FCore.Run` with `OnTurn` doing, in the current order: the
    shutdown phase (`DrainStep`), the `FDeadlineMs` check returning False,
    `GStopRequested → Stop`, `FBridge.DrainOnce`, and `SweepTimeouts` on its own
    interval. `DrainStep` calls `FCore.StopAccepting` instead of closing
    `FListenFd` itself.
14. **`DrainWork`** → `CoreOnExternal(Index)`: map the index back to the work
    pool's wake fd and call `DrainWork`.
15. **Sweep.** `SweepTimeouts` keeps all three policies, walking
    `FCore.ConnectionAt(i)` for `i in 0..ConnectionCount-1`. It must skip
    `ccFree` and must not reap mid-write, exactly as today.

## Verification, in order

1. `make test` — 659.
2. `make test-leak` — exit 0.
3. `make check` — all gates.
4. Release build, then: `/health` 200, unknown 404, chunked `/stream` **40,960 B**,
   `--tls-self-signed` gives 200 and 40,960 B, `--proxy` works, `wss://` echoes.
5. **Then** the benchmark in `docs/research/benchmarks.md`, on the
   migrated loop rather than the spike. Note the doc's method: release build,
   `ab -k`, nothing else running, and check `ps -o pcpu` is saturated or you are
   measuring the client.

## Traps that have already cost time

- **Never** do a file-wide regex rename on this unit. `perl -0pi -e
  's/@FConns\[...\]/.../g'` treats `@FConns` as an interpolating sigil, never
  matches, and the follow-on patterns rewrite every `Name[...]` in 3,300 lines —
  including `array[0..16383] of Byte` and `Head[1]`. Do one symbol at a time with
  `sed`, count the references to zero, compile.
- `-Sew` rejects an `else` after an exhaustive enum `case`: list every member.
- A `{` inside a `{ }` comment opens a nested level and kills the unit.
- The buffer pool must be the core's. A buffer released to a different pool than
  it was acquired from corrupts both, silently.
- `TCoreConnection` is `FillChar`'d on accept: nothing managed may ever be added
  to it.
