# Architecture review

**Status:** review, 2026-12-15. Measured, not impressionistic: every claim below
carries its number and the command that produced it.

## What was measured

| Metric | Value |
| --- | --- |
| `src/` total | 33,189 lines across 17 libraries |
| `tests/` total | 21,547 lines, 47 test files, 839 tests |
| `apps/server/WirthyServer.lpr` | 1,468 lines, **untested** |
| Test-to-source ratio | 0.65 |
| Libraries with code | 9 of 17 |
| Largest unit | `ServerHttpReactor.pas` 3,146 lines |
| Largest library | `src/async` 9,102 lines (27% of all source) |

## The one-way rule holds where it is checked

`TestArchitecture` passes (5 tests). The claims it makes are true *for the
interface clauses it reads*:

- **`TReactorCore` is HTTP-free.** 0 references to `TRequest`/`TResponse`/
  `HttpTypes` in `NetReactorCore.pas` (1,320 lines). The protocol boundary is
  real, not aspirational.
- **No HTTP types leak downward.** `HttpTypes` is used by 11 files in `src/http`
  and 3 in `src/server`, and by nothing below them.
- **`Slice` is the true leaf.** 18 files depend on it — the one type the
  whole zero-copy design rests on.
- **The vendored core stays vendored.** `src/async` (9,102 lines) uses nothing
  of ours, and `make async-isolation` compiles it alone.
- **Order reflects structure.** `log` sits above `container` and `config`;
  `events` above `log`; `serialization` went into `src/support` *below* HTTP
  because the bus and the cache both need its framing.

## Finding 1 — the dependency check reads only the interface clause

`TestArchitecture.InterfaceUses` bounds its search at `implementation`. **Four
units have implementation-section `uses` clauses that are therefore unchecked:**

| Unit | Implementation uses |
| --- | --- |
| `src/http/Wirthy.HttpWebSocketUpgrade.pas` | `sha1` |
| `src/net/Wirthy.NetTls.pas` | `BaseUnix`, `Sockets`, `SyncObjs` |
| `src/net/Wirthy.NetWebSocketAccept.pas` | `sha1` |
| `src/support/Wirthy.Version.pas` | `SysUtils` |

**None violates the rule today** — they are RTL or vendored units. But an
implementation-section edge to a *higher* library would pass the gate silently,
which defeats the point of having the gate. The fix is to parse both clauses.

## Finding 2 — the monolith is smaller, not gone

`ServerHttpReactor.pas` is still **3,146 lines** — 69% of `src/server` (4,498) —
with **34 entries in its interface `uses` clause** and **11 exported types**.

`docs/design/reactor-layers.md` named this problem (the unit was 3,288 lines and
"75% of the entire `src/server` layer") and the extraction *did* happen:
`TReactorCore` exists, is 1,320 lines, and is HTTP-free. **What did not happen is
the second half** — the HTTP dispatch, keep-alive policy, response serialiser,
TLS state machine and offload coordinator still live in the one unit. So the
reactor is extractable and the layer above it is not.

That matters because 34 interface dependencies make it the integration point
every change passes through, and it is where nearly all of this session's
compile cycles were spent.

**The detailed inventory is in
[`server-http-reactor-decomposition.md`](server-http-reactor-decomposition.md)** —
the six jobs still inside the unit, the eight per-slot parallel arrays, the dead
`SetDeadline` mechanism, and what "done" would look like.

## Finding 3 — the boot seam is the least tested code in the project

`apps/server/WirthyServer.lpr` is 1,468 lines and **no test crosses it**.
Everything in `src/` is exercised through suites that build their own container,
their own reactor, their own cluster.

Both wiring bugs found this session lived exactly there, and **both passed a
green gate**:

| Bug | Why the gate missed it |
| --- | --- |
| The logging service was never registered | tests boot their own container, so `TLog.Info` worked there and was a silent no-op in the app |
| The worker's bus fd was never watched | no test runs a real cluster |

The leak gate found a third (an unfreed interface in a test fixture) and heaptrc
a fourth (a use-after-free the fast build passed). The pattern: **the units are
well covered and the assembly is not.**

## Finding 4 — a facade can go silent without anyone noticing

`TLog.*` is a no-op when `FActive = nil`. That is deliberate — a log line in a
finalization block must not fault — and it is also why "forgot to register the
service" is indistinguishable from "nothing to report". The bus has the same
shape via `NoRoute`.

This is not an argument to change it (faulting in a finalizer is worse), but it
*is* an argument for finding 3's fix: if nothing asserts the facade is live after
boot, silence is the default failure mode.

## Finding 5 — eight libraries are an intention, not a structure

`view`, `validation`, `storage`, `session`, `queue`, `database`, `cache`, `auth`
are `.gitkeep` only. The ladder is 9-of-17 realised.

The order costs little to maintain and has already paid for itself once (the
`events`/`log` ordering was corrected *before* either existed — the gate would
have rejected it). But a dependency ladder is a claim about structure, and two
thirds of its rungs are still empty.

## Finding 6 — the bus is complete and unproven end to end

`src/events` is 1,547 lines with 41 tests across four suites (framing 11, local
bus 14, IPC 8, cluster 7) — and **no two real processes have exchanged an
event**. The gap is deliberate: a forked fpcunit test hangs the runner, so it
belongs in an example binary. It is still the single largest unverified claim in
the tree.

## What this costs, ranked

1. **Integration is unguarded** (finding 3). The most productive bug source in
   the project, and nothing in the gate points at it.
2. **The dependency gate has a blind spot** (finding 1). Cheap to close.
3. **The monolith is still the integration point** (finding 2). Expensive to fix,
   and it is where every change lands.
4. **Silence is the default failure mode** (finding 4). A consequence of a good
   decision; needs a counterweight, not a change.
5. **Structure ahead of substance** (finding 5). Acceptable while the order keeps
   paying.

## Recommendations

**1. Put a boot smoke test in the gate.** `examples/logsmoke.pas` already does
this for logging — it boots a container the way the app does, logs, drains, and
the shell asserts the output. A `make check` step that *boots the app, serves one
request and exits 0* would have failed at the commit that introduced both wiring
bugs. Highest value per line of any recommendation here.

**2. Extend `TestArchitecture` to implementation-section uses.** Two clauses
instead of one; the parser already exists. Closes finding 1 completely.

**3. Finish the `ServerHttpReactor` extraction** — split HTTP dispatch from the
reactor loop. Not urgent, but it is the one structural debt that grows with
every feature.

**4. Then the fork integration test** — `TwoWorkersExchangeAnEvent` as an example
binary, like `logsmoke.pas`.

## The verdict

**The layering is sound and the enforcement is real** — the one-way rule has
produced at least three decisions that would have been worse without it
(serialization below HTTP, `events` above `log`, `log` above `container`), and
each was forced by the check rather than by taste.

**The weak seam is not the layering but the assembly**: the boundary between
"what the units do" and "whether the application was wired up" has no test at
all, and that is where every silent failure has come from. Findings 1 and 2 are
real but secondary; finding 3 is the one to act on.
