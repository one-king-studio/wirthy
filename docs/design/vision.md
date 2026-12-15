# The vision — software as infrastructure, architected rather than typed

**Status:** direction. This is the origin and the destination of the project,
recorded because it is not visible in any single feature and would otherwise be
lost. It is not a specification and nothing here is committed work.

## The shape

The end state is a tool for **system architects** rather than for programmers
writing config files.

You draw the system — its components, its data contracts, its workflows, its
business rules — the way an architect draws a building, and you deploy it. The
diagram is the source of truth; the runtime is the thing that makes it run.

This is the Laravel idea taken one step further. Laravel asked you to describe
your application in configuration and code. This asks you to describe it in
**business language** — UML for structure, BPMN for processes, DMN for rules —
and the framework does the translation.

## What makes it workable

### Every resource has a good-enough default, and can be swapped

The architecture you draw has components — a database, a cache, a queue, an
event bus, a mailer. Each ships with a **built-in default implementation that is
good enough** for most systems, with no external service to install:

- **database** → embedded SQLite (planned), swapped for Postgres when you need it
- **cache** → RESP server on the reactor (planned)
- **queue** → in-process worker pool
- **event bus** → the supervisor-routed bus (built)
- **logging** → the fire-and-forget logger (built)

Swapping one is a substitution, not a rewrite — because the runtime already owns
the loop that would otherwise be somebody else's service. That is the same
"batteries included" logic the ROADMAP describes, applied at the architecture
level rather than the library level: **the default is good enough to deploy, and
the swap is one line, not a migration.**

### The runtime is the thing that makes it possible

None of this works without the reactor. A single binary that can host the HTTP
server, the cache, the queue and the bus is only possible because they all sit on
one non-blocking loop (see `runtime-not-framework.md`). Owning the loop is what
turns "infrastructure" from a set of external services into a set of libraries
in the same process.

The harness (`README` → The harness) is the other half: it is what lets a running
system be inspected and steered from outside — which is what a tool that claims to
manage an architecture needs in order to be honest about what it deployed.

## Why Pascal

The foundation was chosen deliberately, and the reason has grown stronger with
AI-driven development.

**Reviewability is the bottleneck.** AI writes more code than anyone can read.
The limiting factor is no longer producing code — it is a human being able to
review it. A language designed for human comprehension is worth more now than one
designed for cleverness.

- **Pascal was designed as a learning language** — explicit types, readable
  structure, no pointer-arithmetic surprises, understandable to someone who has
  not memorised the codebase.
- **C++ and Rust have steep learning curves.** Rust's borrow checker in
  particular makes review slow for anyone who is not fluent in it. Both languages
  are excellent; neither is optimised for a non-author reading AI-written code at
  speed.
- **A single native binary, no runtime.** FPC 3.3.1 produces a 1.49 MB stripped
  release server with no interpreter, no VM, no package manager.
- **A Delphi heritage.** A long line of production Win32 application work — and a
  language that still feels like writing software rather than fighting a compiler.

**And the test of the framework is the same test:** the difficult parts are
handled here; the application author writes **boilerplate a human can read** — a
routing table, a handler, a unit. If the answer to "what did the agent write" is
a thousand lines of framework internals, reviewability is lost and the premise
fails with it.

## What this is not

- **Not a builder for non-programmers.** It is for architects who understand
  systems and would like to describe one without writing its plumbing.
- **Not an ORM.** Structure is described in the architecture, not hidden behind an
  object model — see the README's "What we are not building".
- **Not committed.** Everything above is the direction. What exists today is the
  runtime, the batteries that are built, and the harness design.
