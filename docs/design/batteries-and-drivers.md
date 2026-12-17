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

What does **not** fit yet, in the order it must be fixed:

1. **The cluster is HTTP-bound.** `src/server/Wirthy.ServerCluster.pas` (759 lines) is
   generic topology wrapped around `TReactor` / `TReactorSettings`; its worker is
   built with `TReactor.Create(FPort, FSettings.Handler)`. A cache or queue
   deployment cannot use it without depending on `http`. **Lift the fork / bus /
   shared-listener / reap half into its own library below `http`** (`src/cluster`),
   with the worker supplied by a hook — the same decorator move `TTlsProtocol`
   made.
2. **`ServerWorkPool` is protocol-agnostic at index 16.** It uses only `Async*` and
   `ContainerRegistry`, but lives in `src/server`. A database or queue driver
   cannot reach it. **Move it to `src/work`** just above `container` (its real
   dependency band).
3. **`validation` sits at 11, behind `storage` and `database`.** "Pure, over the
   serializer" means `support` is its only dependency. **Move it up**, immediately
   above `support`, so the order cannot tempt it into a database dependency.
4. **The documented ladder omits `src/net`.** `AGENTS.md` and
   `docs/guidelines/architecture.md` both list 16 libraries; the enforced
   `LibOrder` and the Makefile list 17. A reader following the doc adds
   `-Fu …/src/http` and hits `NetProtocol` at once. Make the table
   **single-source** (`wirthy.mk`, below) so there is one list, not three.

## Target order

```
async · support · net · container · work(NEW) · config · log · events ·
cluster(NEW) · cache · queue · validation(MOVED UP) · storage · database ·
session · auth · view · http · server
```

Enforced automatically by `TestArchitecture` once the `LibOrder` array and the
Makefile's `LIBDIRS` change together.

## The `Wirthy.` namespace and `wirthy.mk`

Vendoring as a submodule needs two consumer-facing things that do not exist yet:

- **`Wirthy.` unit names** (`Wirthy.Arena`, `Wirthy.HttpProtocol`, …) so a
  consumer's own `Version.pas` cannot silently shadow ours (FPC resolves a
  `uses` name first-match-wins over `-Fu` paths and does not report it). Dotted
  unit names are already proven in this tree (colocated `*.Test.pas`).
- **`wirthy.mk`** at the repo root: `WIRTHY_DIR`, a `wirthy-fu` closure over the
  one-way table, and `WIRTHY_TLS_LDFLAGS` (mbedTLS lives in gitignored `deps/`).

A consumer writes `include $(WIRTHY_DIR)/wirthy.mk` and picks the libraries it
wants; the closure comes from the same table the gate enforces.

## Order of work

1. Lift the cluster down to `src/cluster` (worker hook) — the only blocker.
2. Move `ServerWorkPool` → `src/work`; move `validation` above `support`.
3. `wirthy.mk` + single-source library table (fixes the missing `net` in the docs).
4. The `Wirthy.` rename.
5. **The cache** — the first non-HTTP protocol on the seam. It proves the split:
   if the cache needs anything from `http` to run, the structure is wrong.

## What does not change

- `src/<library>/` stays the vendoring unit; no directory is removed (the empty
  placeholders — `auth`, `cache`, `queue`, `storage`, `database`, `validation`,
  `session`, `view` — are slots the gate proves and the manifest lists).
- Colocated `src/<lib>/*.Test.pas` stays; tests are inert to a consumer.
- `src/server`'s name: with this plan it is the **HTTP server application**
  (`ServerHttpReactor`, HTTP `ServerSettings`, the HTTP half of the cluster),
  not "the kernel". `TReactorCore` is the kernel.
