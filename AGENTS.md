# Wirthy

An **AI-native runtime and framework for Free Pascal** — a non-blocking reactor
with a framework built on top of it for any non-blocking application: a web
server, a cache, a database, an event bus. Not "Laravel for Pascal": the reactor
is the product, HTTP is its first application, and the batteries exist because
there is no package manager to supply them.

That distinction is load-bearing and has already cost real time. Two framings
have been coexisting in this repo, and the structural one is the true one:

- **The runtime.** `TReactorCore` (`src/net`) is the foundation: accept, slot
  table, multiplexer, protocol dispatch, the loop. Anything that speaks a
  protocol sits on it — a web server, a cache (Redis clone), an event bus — with
  no dependency on HTTP. This is what four sessions of reactor extraction were
  for, and it is meaningless under the Laravel framing.
- **The batteries.** Wirthy ships no package manager, no installer, one binary.
  So validation, database, sessions, auth, views, queues, storage are the
  framework's job rather than npm's. That is *why* the Laravel-shaped tier list
  exists — not because Laravel is the target.

When the two disagree, the runtime wins: order work by what the reactor makes
possible, not by what a web framework conventionally provides. A Redis clone
needs logging, IPC and observability; it does not need views or sessions.

**`docs/design/runtime-not-framework.md` is the durable statement of this.** It
carries the evidence that the code has already taken the runtime path (a
listener-less core, a supervisor that is a reactor, serialization below HTTP, a
per-turn log drain), why the batteries nevertheless look like a web framework's,
and three questions that classify new work as runtime infrastructure, application
library, or battery. Read it before ordering anything.

Development is spec-first and test-driven throughout. The artifact chain lives
under `docs/features/<Feature>/` and no feature starts without its `FEATURE.md`.

The goal is a small, portable, dependency-free framework: one compiled binary
with no runtime, no package manager, no installer. A modular core of extractable
libraries, with a thin "server" application as the entrypoint, and a
multi-threaded I/O server that turns the Async Core into a reactor
capable of handling thousands of concurrent connections per thread.

**This file is the entry point.** It states the rules that apply to every
change, and points at the guideline that holds the detail. Read the guideline
before working in its area, not after.

## Where to look

| You are about to... | Read |
| --- | --- |
| Understand the module layout and its dependency rule | `docs/guidelines/architecture.md` |
| Add or change a feature | `docs/guidelines/spec-driven-development.md` |
| Write or run tests | `docs/guidelines/testing.md` |
| Hit an FPC/unicode/unit trap | `docs/guidelines/fpc-gotchas.md` |
| Decide whether to build something at all | `docs/guidelines/ponytail.md` |
| Know what is planned and in what order | `ROADMAP.md` |

Beyond the guidelines, `docs/` is the source of truth for what exists, what is
specified, and what was tried and rejected:

- `docs/features/FEATURES.md` — the feature index, with a status per feature.
  Start here.
- `docs/features/<Feature>/` — the artifact chain: `FEATURE.md` → `SPEC.md` →
  `TODO.md` → `DONE.md`.
- `docs/research/` — investigations, including why a thing was rejected.

## Engineering Ethos: Ponytail

Be a lazy senior developer — lazy means efficient, not careless. Before writing
code, stop at the first rung of the ladder that holds:

1. Does this need to be built at all? (YAGNI)
2. Does it already exist in this codebase? Reuse it.
3. Does the standard library already do this?
4. Does a native platform feature cover it?
5. Does an already-installed dependency solve it?
6. Can this be one line?

Then write the minimum that works. Read the task and trace the real flow
*before* climbing. Fix bugs at the root cause. Deletion over addition; boring
over clever; fewest files. Question complex requests. Mark deliberate shortcuts
with a `ponytail:` comment naming the ceiling and the upgrade path. Not lazy
about: understanding the problem, validation at trust boundaries, error handling
that prevents data loss, security, and real-platform calibration.

Full pattern: `docs/guidelines/ponytail.md`.

## Project Structure

- `src/` — the library units, one subdirectory per library, PascalCase files
  (`Version.pas`) in `Version`-style names. The subdirectories are
  listed, in dependency order, in `docs/guidelines/architecture.md`.
- `src/async/` — the Async Core (see `docs/features/Async_Core/`). **First-party**:
  designed here and maintained here. Extractable: nothing here may `uses` a
  wirthy unit.
- `apps/` — the entrypoint applications. `apps/server/` is the "server" the
  framework is built around.
- `tests/` — fpcunit test suites.
- `examples/` — runnable example programs, including the isolation gates.
- `scripts/` — developer tooling (watch loop).
- `docs/` — source of truth for what was, is, and should be built.
- `deps/` — vendored third-party sources, pinned and checksummed.
- `build/` — generated output; never committed.

## Commands

All artifacts land under `build/`. The gate is `make check`; nothing is done
until it passes.

| Command | What it does |
| --- | --- |
| `make` | build the server (debug) |
| `make test` | build & run the whole fpcunit suite |
| `make test SUITE=<name>` | one suite or a single test method |
| `make test-leak` | the suite under heaptrc; fails (exit 203) on leaks |
| `make async-isolation` | the Async Core extraction gate |
| `make check` | **all gates**: tests + leak check + isolation |
| `make release` | optimized, stripped server |
| `make watch [TARGET=test]` | auto-rerun on source changes |
| `make clean` | remove build artifacts |

## Development Workflow

Spec-driven: **no implementation without a specification.** The artifact chain
and its templates are in `docs/guidelines/spec-driven-development.md`; the short
version is `FEATURE.md` → `SPEC.md` → `TODO.md` → `DONE.md` under
`docs/features/<Feature_Name>/`.

TDD loop: add a failing test, watch it fail, implement the minimum, refactor,
then `make check`. Each `test_*.pas` unit must be added to the `uses` clause of
`tests/WirthyTests.pas` — FPC does not auto-link test units.

Commit with Conventional Commits and a Gitmoji, one logical change each, and
**only when asked**.

## Architecture: The One-Way Rule

The framework is a set of libraries, not one pile of units. The rule that keeps
them extractable:

> A library may use the libraries **above it** in the list below, and nothing
> below it.

```
    src/async      (first-party, leaf-most — uses nothing of ours)
    src/support    leaf helpers
    src/net        the reactor core (TReactorCore, IConnectionProtocol)
    src/container  dependency injection
    src/config
    src/log        → depends on async, container, config
    src/events     → depends on support, log
    src/cache
    src/queue      → depends on events, log
    src/storage
    src/database   → depends on log
    src/validation
    src/session
    src/auth
    src/view
    src/http       → request/response/routing; depends on support, net, container
    src/server     → the HTTP server app; depends on http, container, log, config
```

**The plan this order serves** is `docs/design/batteries-and-drivers.md`: the
**core framework libraries** are cache, queue, cluster and validation (they plug
into the reactor); everything else is a **driver**. That plan adds `src/work`
and `src/cluster` to this ladder and moves `validation` up above `support` — the
table here is updated when those land, and `LibOrder` in
`tests/TestArchitecture.pas` is the source of truth.

This is enforced by the build: each is a separate `-Fu` root, and
`docs/guidelines/architecture.md` names the allowed edges. It is checked by a
test (`TestArchitecture`) rather than only by convention, because a convention
without a check erodes. The immediate payoff is that `src/http` can be lifted
into its own package without untangling the world, and a test can build the
router with no server, no threads, and no sockets.

## FPC notes that will bite you

The full list is `docs/guidelines/fpc-gotchas.md`. The four that cost the most:

- **`cthreads` must be the first unit** in any Unix program, or threading and
  synchronization are broken at runtime. Not slow — broken.
- **`cwstring` immediately after it** for non-ASCII text, and **`UTF8Encode` at
  every encode boundary** — the implicit `UnicodeString`→`string` conversion is
  lossy in this build.
- **`TDictionary`'s `D[key] := value` setter raises `EListError` on an absent
  key.** Use `AddOrSetValue`.
- **Tests compile with `-Sew`**: warnings are errors. Handle every `case`
  branch explicitly; no bare `else` to silence an unhandled enum.
