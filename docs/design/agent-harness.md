# The agent harness — what "AI-native" actually means

**Status:** direction, not built. Captured because the differentiators are easy to
lose: they are not features on a list, they are consequences of where the agent
sits.

## The claim

An agent is not a thing you bolt onto a server from outside. It is a **module
inside the runtime**, wired to the parts of the system where it does the most
good.

That is the whole of "AI-native" here. Not an IDE assistant, not a chat panel,
not a wrapper around an API — a first-class participant in the process, held to
the same rules as every other module.

## The three differentiators

### 1. Plug-in, same as everything else

The harness is not a special case. It is a **battery**: it ships in the binary,
registers through the container as an ordinary service, and is discovered the same
way any other module is. The pluggability philosophy that the whole framework is
built on — every resource has a good-enough default, and any of them can be
swapped — applies to the agent too.

That means the harness is not a privileged core. A minimal server does not pay
for it; a server that wants it gets it from configuration, not from a rewrite.

### 2. Interchangeable — no lock-in

**No agent is bundled in a way that cannot be removed.** The harness defines the
seams and the contract; *which* agent runs — a hosted model, a local model, a
scripted policy, a test double — is a substitution, like swapping SQLite for
Postgres.

This is the same discipline the rest of the framework follows, and it is a direct
answer to how agent features usually arrive: as a vendor-shaped integration, with
the model in the critical path and no way out.

### 3. It can act **and** observe

An agent inside the framework is not only doing work. It is **monitoring**.

A harness that only issued commands would be an automation tool. A harness that
also subscribes to the runtime's own events can *see* what the system is doing —
and that is the difference between an assistant and a participant.

## Why the event bus is the hinge

This is the part that makes observation real rather than aspirational, and the bus
is already built for exactly this shape.

The event bus routes **in the supervisor**, against an event-name → listener
index; a worker is written only the events it has a listener for; and an event
with no listeners anywhere is dropped with **no write at all** (measured, 165k
events/s through the full path). Those properties are what let an agent be *one
more subscriber* — not a special case, not a firehose, not a copy of everything to
a third party.

Concretely, what the bus makes possible:

- **An agent reacts to what happened.** A listener is a first-class subscriber:
  it receives the event on the delivery path, with the payload, alongside every
  other listener.
- **An agent can act as a guard.** Subscribe to the events that matter —
  authentication failures, a spike in a route, a rejected request — and post
  back onto the bus or raise through the harness. It is a participant in the same
  loop, not a poller reading an export.
- **Nothing has to leave the process to be observed.** Today the shape is: write
  a log line, ship it to a third-party service, have some AI read it and react
  minutes or hours later. The event is already in the runtime — inside the same
  process, with the connection and the request still alive — and that is where an
  agent is most useful.

That last line is the argument. The value of wiring to the *critical parts* of
the system is that the agent is there **at the moment it matters**, not
reconstructing what happened from an artifact.

## What is not claimed

- **Not that the agent is always right, or always on.** It is a subscriber; it
  observes. Nothing here says an agent gates a request.
- **Not a framework requirement.** The runtime, the batteries and the clustering
  are complete without it — the harness is an addition, not a dependency.
- **Not built.** The seams it needs are named below; none of the harness code
  exists yet.

## What it needs (and mostly, what already exists)

| Piece | State |
| --- | --- |
| **Event bus** — subscribe, publish, route in the supervisor, drop-and-count | **built** (`src/events`) |
| **Lifecycle stages** — `received → matched → handling → responded → followup → completed`, exactly once per request | **built** (`HttpLifecycle`) |
| **Log sink seam** — `ILogSink`, open implementation | **built** (`LogCore`) |
| **Service container** — a module registers as a service, not a special case | **built** (`src/container`) |
| **Harness registry** — modules register into it | planned |
| **Control channel** — a unix socket or a route for an external agent to attach | planned |
| **Agent contract** — the seam that makes an agent interchangeable | planned |

The bus, the lifecycle and the sink seam are the three observation points the
harness would attach to. That is a large part of the plumbing already in place,
which is why the claim is worth making now rather than after the fact.
