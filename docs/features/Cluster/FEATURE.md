# Feature: Cluster (the process supervisor)

**Status:** shipped — `src/cluster/Wirthy.ClusterSupervisor.pas` (index 8,
`uses: net, events, log`). Written retrospectively from the unit and its tests.
**See:** [Cluster_v1.SPEC.md](Cluster_v1.SPEC.md) — the design.

## Overview

The **protocol-agnostic** half of running several worker processes: fork N
workers, give each one a bus, hand each a listener, reap and restart. What a
worker *does* with a connection is not this library's business — the deployment
supplies it through `IClusterWorker`.

The HTTP server is one such deployment (`THttpClusterWorker` in
`src/server/Wirthy.ServerCluster.pas`); a cache or a queue is another. Before
this lived in `src/server` wrapped around `TReactor`, the cluster could only
host an HTTP server — the blocker `docs/design/batteries-and-drivers.md` names
first.

## Problem Statement

A process supervisor that knows HTTP cannot be used by anything that is not an
HTTP server. The supervisor was extracted so that "cluster for multiple
deployments" is a property of the runtime, not of the web server.

## Goals

- Fork, reap, restart and signal — and nothing else. The supervisor never
  accepts and never parses: load balancing is the kernel's job.
- One worker seam (`IClusterWorker`) that a cache, a queue or an HTTP server can
  implement without depending on `src/http`.
- The same application code at `--workers 1` and `--workers N`.
- A bounded run (`DeadlineMs`), so a cluster is testable at all.
- No request byte ever crosses a process boundary.

## Non-Goals

- A delegating master that accepts and hands requests to children — it costs the
  work twice and defeats the zero-copy slices.
- Cross-host clustering, leader election, distributed state.

## Acceptance Criteria

### Functional

- [ ] `IClusterWorker` is the seam: `AttachWorkerBus` / `AttachLocalBus`,
      `Listen` / `AdoptListener`, `Run`.
- [ ] `CreateWorker` is the one abstract method a deployment implements.
- [ ] Two transport shapes, chosen per platform and not by a flag:
      - `csReusePort` (Linux) — each worker binds its own socket with
        `SO_REUSEPORT`; the kernel picks a socket per connection.
      - `csSharedFd` (macOS/BSD) — one listener bound before the fork, inherited.
- [ ] `csPerWorkerPort` — each worker binds `base + index`, for a sharded
      deployment whose client hashes a key to an owner (the cache uses it).
- [ ] SIGCHLD through a **self-pipe**, drained on the supervisor's reactor turn.
- [ ] A bus socketpair per worker, created **before** the fork, with the
      supervisor end watched by `TReactorCore`.
- [ ] A worker that dies is reaped and restarted; restarts are counted.
- [ ] `DeadlineMs` bounds the supervisor's run.
- [ ] `ResolveWorkerCount` clamps a request to the machine.

### Non-Functional

- [ ] No `src/http` in the closure of a non-HTTP deployment.
- [ ] No socketpair or pipe descriptor leaks; `make test-leak` clean.
- [ ] Linux and macOS.

## Success Metrics

- 495,947 req/s aggregate across 8 workers with `SO_REUSEPORT`
  (`docs/research/poc-10k-connections.md`).
- A cache deployment clusters with no HTTP in its closure.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`.
- `src/cluster` is index 8; it may use `net`, `events`, `log` and below, and
  never `src/http` or `src/server`.
- `SO_REUSEPORT` is not portable in behaviour — on BSD/macOS it does not load
  balance — which is why the strategy is per-platform rather than a knob.

## Dependencies

### Internal

| Depends on | Why |
| --- | --- |
| `src/net` | `TReactorCore` for the supervisor, `NetListen`, the multiplexer |
| `src/events` | the bus (`IBus` / `TWorkerBus`) |
| `src/log` | the supervisor logs |

## Further reading

- `docs/design/supervisor-as-reactor.md` — the supervisor as a reactor, the
  SIGCHLD self-pipe, bus-before-fork ordering, and the "no IPC" qualification.
- `docs/design/batteries-and-drivers.md` — why the cluster is a core library.
- `tests/TestBusCluster.pas` — bus-pair ownership across the fork.
- `examples/bus_cluster.pas` — two workers, one publish, both pids receive.
