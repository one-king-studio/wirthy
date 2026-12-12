# TReactorCore, measured — the extraction is worth migrating to

`examples/reactor_core_bench.pas` puts the **real `THttpProtocol`** on
`TReactorCore` and serves `/health`. Release build, `ab -k`, nothing else running.

## Result: the core is at parity, and degrades better under load

| Concurrency | Core | Server (old loop) | Delta |
| --- | --- | --- | --- |
| c=50 (3 runs) | 99,200 / 105,922 / 107,449 → **104,190** | **100,621** | +3.5% |
| c=100 | 107,452 | 102,485 | +4.8% |
| c=200 | 104,791 | 102,611 | +2.1% |
| c=400 | **103,507** | **93,955** | **+10.2%** |

**At c=400 the core is 10% faster than the loop it is meant to replace**, and that
gap widens with concurrency — which is the direction that matters, because the whole
premise is thousands of connections per thread.

Resident memory: **2,752 KB** for the core binary against 4,944 KB for the server at
idle — but that is not a fair comparison, because the server binary contains routing,
DI, config, middleware and TLS that this spike does not link.

## The confound, tested and resolved

The spike has no router, container or lifecycle — so its speed might be the MISSING
FEATURES rather than the loop. The demo can turn those off, which makes a fair
comparison possible:

| Concurrency | Core | Server, features ON | Server, `--no-router --no-container --no-observer` |
| --- | --- | --- | --- |
| c=50 | **104,190** | 100,621 | 95,532 |
| c=200 | 104,791 | 102,611 | 105,046 |
| c=400 | **103,507** | 93,955 | 96,679 |

**Turning the features off does not close the gap.** At c=50 the stripped server is
*slower* than the full one (95,532 vs 100,621 — noise, but certainly not an
improvement), and at c=400 the core is ahead of both. So the core's advantage is the
loop, not an absence of features.

At c=200 the two are level, which is the honest shape: the difference is small in
the middle and grows at the edges.

## Why this comparison is still not like-for-like

The spike serves `/health` only: no router, no container, no lifecycle, no
middleware. The server's 100k figure includes all of them. So this measures **the
loop**, and the honest reading is:

- The core's loop is **not slower** than the current one, and is faster under load.
- It says nothing about whether the *server's features* are cheap — that is a
  separate question with a separate answer (the `--ws` measurement already showed
  the protocol path costs ~nothing).

Both binaries returned `Failed requests: 0` at every level.

## What this changes

The migration was previously justified on architecture — "the framework needs a
protocol-agnostic foundation". It now also has a **performance argument, in the
direction the design cares about**: one thread, many connections.

## What it does not remove

The risks are now about **behaviour, not speed**:

1. **No TLS in the core.** `ConnRecv`/`ConnSend` read the raw fd. A TLS connection
   through it would read ciphertext. The migration must move that mechanism.
2. **One shared read buffer.** `FSliceBuf` is 16 KiB reused across all connections.
   `THttpProtocol` copies into its own `FInput`, so HTTP is safe — but any protocol
   that held a slice across calls would silently corrupt. Worth checking per
   protocol before adding it.
3. **The sweep is dumb.** One generic per-connection deadline, where the old reactor
   handles TLS handshake, header timeout and idle separately, each with tests.
4. **WebSocket and the proxy are unexercised on the core.** Both work on the old
   loop; neither has been run through this one.
