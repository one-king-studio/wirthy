# Core libraries and drivers — the plan the structure serves

**Status:** decided (2026-12-17). This records what the *product* is now that the
goals were reassessed: a **batteries-included runtime you vendor whole**, where
depending on the application you pick libraries from it.

Read with `runtime-not-framework.md` (a runtime, not a framework) — this does not
replace that distinction, it says what to build next under it.

## The decision

Wirthy is a **runtime plus a set of core libraries that run on its reactor**,
vendored as one unit into an application (a git submodule is enough). The
**framework** is the combination: the libraries running in our reactor core.

The libraries split in two, and the split is the build order:

| | What | Which |
| --- | --- | --- |
| **Core framework libraries** | ship with us, plug into `TReactorCore`, are the batteries | **cache** (RESP server on the reactor), **queue / message queue** (reactor-pluggable), **cluster** (multiple deployments), **validation** (pure, over `TSerializable`) |
| **Drivers** | everything else — a database, another queue, another cache backend | `src/database`, `src/storage`, `src/session`, `src/auth`, `src/view` … |

So: build the core libraries first; everything after is a driver to something
external.

## Why the current structure fits — and the four things to fix

`src/<library>/` with the one-way order *is* the "pick libraries, run them on the
reactor" shape. `src/cache`, `src/queue` and `src/validation` already have slots
in the enforced order, and `TReactorCore` (`src/net`) is already protocol-agnostic
(1,234 lines, uses only async + support) — a cache or a queue driver is just
another `IConnectionProtocol` on the seam or an `IOutboundCall`.

What did **not** fit, in the order it was fixed — **all four are done**:

1. ~~**The cluster is HTTP-bound.**~~ `src/cluster/Wirthy.ClusterSupervisor.pas` now
   holds fork / bus pairs / shared listener / reap, with the worker behind
   `IClusterWorker` and an abstract `CreateWorker`. `src/server/Wirthy.ServerCluster.pas`
   is the HTTP binding only (`THttpClusterWorker` wrapping `TReactor`), so a
   cache or queue deployment clusters without `src/http`.
2. ~~**`ServerWorkPool` is protocol-agnostic at index 16.**~~ It is now
   `src/work/Wirthy.WorkPool.pas` (unit `WorkPool`), just above `container`. Verified by
   compiling it with only `async`/`support`/`net`/`container` on the `-Fu` path.
3. ~~**`validation` sits at 11, behind `storage` and `database`.**~~ Moved up
   above `storage`/`database`; still a `.gitkeep` slot. (`cache`, `queue` and
   `database` were `.gitkeep` slots too when this was written — all three now
   hold units.)
4. ~~**The documented ladder omits `src/net`.**~~ `wirthy.mk`'s `WIRTHY_LIBS` is
   now the only copy of the order. `LIBDIRS` derives from it, and
   `tests/TestArchitecture.pas` **reads** it rather than declaring its own — the
   gate fails if the table and the tree disagree (checked by removing `work` from
   the table and watching `LibOrderMatchesTheDirectories` fail).

## The order

```
async · support · net · container · work · config · log · events · cluster ·
cache · queue · validation · storage · database · session · auth · view ·
http · server
```

`WIRTHY_LIBS` in `wirthy.mk` is the source of truth; this list is a copy for
reading. `TestArchitecture` enforces it.

## The `Wirthy.` namespace and `wirthy.mk`

Vendoring as a submodule needs two consumer-facing things:

- **`Wirthy.` unit names** (`Wirthy.Arena`, `Wirthy.HttpProtocol`, …) so a
  consumer's own `Version.pas` cannot silently shadow ours (FPC resolves a
  `uses` name first-match-wins over `-Fu` paths and does not report it). **Done**:
  all 64 shipped units and their 44 colocated tests are `Wirthy.<Unit>.pas`
  (tests `Wirthy.<Unit>.Test.pas`), every `uses` clause rewritten, and the
  architecture parser's `IsWordChar` fixed to read dotted names (it stopped at
  `.`, which would have read every unit as `Wirthy` and made the one-way check
  pass vacuously — verified it still fails on an injected upward edge).

  Two notes for anyone repeating it: the trailing segment does NOT qualify
  (`Arena.Hello` no longer resolves once the unit is `Wirthy.Arena`, so genuine
  unit-qualified references were rewritten too — 10 of them, found by compiling
  and reading the compiler's `Identifier not found`), while `Arena.Init(...)`
  in the app is a local `TArena` VARIABLE and must be left alone. A regex cannot
  tell those apart, so the qualifier repair is compiler-driven.
- **`wirthy.mk`** at the repo root: **done** — `WIRTHY_DIR` (derived from the
  file's own location, so any submodule path works), `WIRTHY_LIBS`,
  `$(call wirthy-fu,http log)` for the closure, `wirthy-fu-all`, and
  `WIRTHY_TLS_LDFLAGS` (added only when `deps/mbedtls-*` exists).

A consumer writes `include $(WIRTHY_DIR)/wirthy.mk` and picks the libraries it
wants; the closure comes from the same table the gate enforces.

## Order of work

1. ~~Lift the cluster down to `src/cluster` (worker hook).~~ **Done.**
2. ~~Move `ServerWorkPool` → `src/work`; move `validation` above `storage`.~~
   **Done.**
3. ~~`wirthy.mk` + single-source library table.~~ **Done.**
4. ~~The `Wirthy.` rename.~~ **Done.**
5. **The cache** — the first non-HTTP protocol on the seam. It proves the split:
   if the cache needs anything from `http` to run, the structure is wrong.

## What does not change

- `src/<library>/` stays the vendoring unit; no directory is removed (the empty
  placeholders — `auth`, `storage`, `validation`, `session`, `view` — are slots
  the gate proves and the manifest lists; `cache`, `queue` and `database` have
  since been filled).
- Colocated `src/<lib>/*.Test.pas` stays; tests are inert to a consumer.
- `src/server`'s name: with this plan it is the **HTTP server application**
  (`ServerHttpReactor`, HTTP `ServerSettings`, the HTTP half of the cluster),
  not "the kernel". `TReactorCore` is the kernel.
