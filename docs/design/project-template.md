# The project template — agent batteries for someone starting out

**Status:** direction, not built. This is a *feature* decision about what a new
project ships with, not part of the runtime or the harness.

## The thought

Being "AI-native" has two halves. The first is the harness — an agent inside a
running server (`agent-harness.md`). The second is about **who writes the
application code**: we expect that to be an agent.

Which means a person starting a Wirthy project should not begin with an empty
directory and a README. They should begin with a project that **already knows
how to explain itself to a coding agent** — the coding guidelines, the
architecture, the traps, the conventions — so any LLM or agent they happen to use
can read it and start writing correct Wirthy code immediately.

Laravel does this now: a new Laravel project ships with the agent-facing material
already inside it, so the framework's own conventions are in the repo the agent
is working in, not in documentation the developer has to go and find.

## What a new project would carry

| Artifact | What it is for |
| --- | --- |
| **`AGENTS.md`** | the entry point: rules that apply to every change, where to look before working in an area |
| **The framework's guidelines** | the one-way dependency rule, testing conventions, FPC traps, the Ponytail ladder, spec-driven workflow |
| **The artifact chain templates** | `FEATURE.md` → `SPEC.md` → `TODO.md` → `DONE.md`, so a feature starts spec-first |
| **A worked example** | a small handler, a route table, a unit — the boilerplate a human can read |
| **The gate** | `make check`, so "done" is machine-checkable from day one |
| **Architecture notes** | the layering, the dependency order, what is deliberate and what is not |

The point is not to ship documentation. It is to ship **the material an agent
needs in order to be productive in this framework**, the same way the runtime
ships the batteries an application needs in order to run.

## Why it matters

Without it, every project re-derives the same conventions by trial and error — or
worse, imports the norms of a different ecosystem and writes Pascal that looks
like something else. With it, the framework's own discipline travels with the
project: a fresh repo is governed by the same rules the framework's own tree is.

It is also the same "batteries included" logic, applied to **authoring** rather
than to **running**: the project ships with its own instructions, because —
exactly as the framework ships no package manager — there is nothing else for the
agent to consult.

## No lock-in on the authoring side either

**Any LLM, any agent, any harness the author already uses.** No vendor-specific
configuration, no proprietary manifest, no file only one product can read.
Everything above is Markdown and a Makefile; the tests are fpcunit, which any
editor and any agent can run with `make test`.

Just as the runtime's harness lets you swap the agent *inside* the server, the
project template lets you bring whatever agent you use *outside* it.

## Human-friendly is not a concession

The framework should be enjoyable for a human to use too. That is not a soft
extra — it is the same property as reviewability (see `vision.md`). An
architecture an agent can navigate is one a person can read; a routing table a
human can understand is one an agent can change safely. The two audiences want
the same thing: **simplicity**.

## How it would be delivered

A `make` target / CLI command that scaffolds a new application from a template —
the CLI itself already fits the roadmap's view of a CLI over the runtime rather
than a code generator: the useful part is the *starting point* and the project's
lifecycle, not generating framework internals.

The template lives in this repository (a `templates/` dir or a
`docs/features/Project_Template/` artifact chain) so it is versioned with the
framework and cannot drift from it.

## Open questions

- **Waited for the framework to stabilise.** A template that ships conventions
  which then change is worse than none — so this is a late-stage deliverable,
  after the batteries and the CLI exist.
- **How much is in the template** — the same guideline documents verbatim, or a
  condensed version written for a fresh project?
- **Does the scaffold also create the first feature chain** (a `FEATURE.md` for
  the app itself) or leave the new project empty of process?
