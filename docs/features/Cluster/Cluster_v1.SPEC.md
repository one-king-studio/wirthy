# Component Specification: Cluster v1

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** shipped — `src/cluster/Wirthy.ClusterSupervisor.pas` (index 8).
**Unit:** `src/cluster/Wirthy.ClusterSupervisor.pas`, `uses: net, events, log`.

## Purpose

The **protocol-agnostic** half of running several worker processes: fork N
workers, give each a bus, hand each a listener, reap and restart. What a worker
does with a connection is not this library's business — the deployment supplies
it through `IClusterWorker`.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **The supervisor never accepts and never parses** | Load balancing is the kernel's job. A delegating master pays for the request twice and defeats zero-copy slices |
| 2 | **`IClusterWorker` is the seam** | A cache or a queue deployment clusters without `src/http` in its closure |
| 3 | **Two transports, chosen per platform, not by a flag** | `csReusePort` (Linux): each worker binds its own socket, the kernel distributes. `csSharedFd` (BSD/macOS): one listener bound before the fork and inherited. `SO_REUSEPORT` does not load-balance on BSD, so picking wrong is a silent performance cliff |
| 4 | **`csPerWorkerPort` for a sharded deployment** | Each worker binds `base + index`; the client hashes a key to an owner. The cache uses it |
| 5 | **Bus socketpairs are created BEFORE the fork** | Each child must inherit exactly one end; a pair made after the fork is invisible to the child |
| 6 | **The supervisor drops its copies of the worker ends after the first fork** | Holding them means holding a writer on its own reader, so it could never see EOF when a worker dies (9 fds → 5 at `--workers 4`) |
| 7 | **A restart re-pairs the bus and re-registers at the SAME external index** | The supervisor's copies are gone, so a restarted child needs a fresh pair; dispatch is by index, and a new index would deliver this worker's readiness to another worker's slot |
| 8 | **SIGCHLD reaches the loop through a self-pipe** | A signal handler may only call async-signal-safe things: `write(2)` to a non-blocking fd is; `waitpid` is not. Reap happens on the reactor thread, in a loop, because standard signals coalesce |
| 9 | **SIGTERM sets both the supervisor's flag and the worker's, via `ClusterWorkerStopHook`** | A worker never runs the supervisor loop, so a handler that sets only one flag hangs half the processes |
| 10 | **`DeadlineMs` bounds the run** | Without it `--workers 2 --once-ms 2000` never stops and a harness hangs |
| 11 | **Single-worker mode (`--workers 1`) forks nothing** | Same application code at `--workers 1` and `--workers N`; the single-worker path is the zero-risk default |
| 12 | **Each descriptor has one owner** | `Destroy` closes the shared listener, the bus pairs and the reap pipe; the child closes the reap pipe's BOTH ends (see the review, below) |

## Contracts

```pascal
unit Wirthy.ClusterSupervisor;

type
  IClusterWorker = interface
    ['{7A1C5E90-3B4D-4F62-9C88-1E2D6A4B7F35}']
    procedure AttachWorkerBus(ABus: TWorkerBus);
    procedure AttachLocalBus(ABus: IBus);
    function Listen: Boolean;
    function AdoptListener(AFd: Integer): Boolean;
    procedure Run;
  end;

  TBusConfigure = procedure(ABus: IBus);

  TClusterStrategy = (csReusePort, csSharedFd, csPerWorkerPort);

  TClusterSupervisor = class
  public
    constructor Create(APort, AWorkers: Integer);
    destructor Destroy; override;
    function Run: Integer;
    property Strategy: TClusterStrategy read FStrategy;
    property Restarts: Integer read FRestarts;
    property DeadlineMs: Int64 read FDeadlineMs write FDeadlineMs;
    property BusConfigure: TBusConfigure read FBusConfigure write FBusConfigure;
    { the fork-free seams a test asserts through }
    procedure PrepareBusPairs;
    procedure CloseChildEnds(AIndex: Integer);
    procedure CloseSupervisorEnds;
    function RebuildBusPair(AIndex: Integer): Boolean;
    procedure PrepareReapPipe;
    function SimulateChildDied: Boolean;
    function ReapPipeReadable: Boolean;
    function ReapPipeWriteFd: Integer;
    procedure DrainReapPipe;
  protected
    function ChooseStrategy: TClusterStrategy; virtual;
    function CreateWorker: IClusterWorker; virtual; abstract;
  end;

function DefaultClusterStrategy: TClusterStrategy;
function ResolveWorkerCount(ARequested: Integer): Integer;
function OnlineCpus: Integer;
```

## Architecture

- **Owns:** the fork/reap/restart lifecycle, the bus pairs, the self-pipe, the
  per-platform listener strategy.
- **Needs:** `net` (`TReactorCore`, `ListenOnPort`), `events` (`TBusSupervisor`),
  `log`. Never `src/http` or `src/server`.
- **Fork order:** signal handlers → shared listener (csSharedFd) → reap pipe →
  bus pairs → `SpawnWorker` × N → `CloseSupervisorEnds` → `RunSupervisor`.
- **The supervisor is a reactor:** one external fd per worker bus plus the
  self-pipe, registered LAST so its index is not a worker's.

## Error Handling

- A fork failure logs and leaves `FChildren[I] <= 0` (no restart loop on it).
- A failed `listen` in a worker `Halt(1)`s; the supervisor restarts it.
- Restart backoff: `Sleep(200)` once `Restarts > 5`, so a crash-looping worker
  is not a fork bomb.
- `Destroy` closes every descriptor this instance owns.

## Testing Requirements

`tests/TestBusCluster.pas` — no fork, deliberately (a forked fpcunit test is a
hanging test), so the assertion surface is the fork-free seams.

- [x] pair count, distinctness, which ends a child keeps, close idempotence
- [x] the self-pipe carries a death, drains to empty, is non-blocking
- [x] the supervisor drops its worker ends after the fork; a restart re-pairs
- [x] `Destroy` closes the bus-pair descriptors (review finding)
- [x] `Destroy` closes only its own reap pipe, not another instance's (review
      finding)
- [x] `examples/bus_cluster.pas` — two workers, one publish, both pids receive

## Success Criteria

- [x] `make check` green, leak gate included.
- [x] A cache deployment clusters with no `src/http` in its closure.

## Review findings (2026-12-29)

| # | Defect | Fix |
| --- | --- | --- |
| 1 | `Destroy` closed the shared listener and the reap pipe but **not the bus pairs** — a supervisor created and freed leaked 2 fds per worker | close both `FBusSuperEnd` and `FBusWorkerEnd` |
| 2 | The child's comment said "close both ends" but only the **read** end was closed — every worker inherited an open writer on the supervisor's pipe | close `FReapPipeWrite` in the child |
| 3 | `GReapPipeWrite` was a process global that **any** instance's `Destroy` closed, so with two supervisors alive the first free closed the second's pipe | a per-instance `FReapPipeWrite`; the global is disarmed only if it still points at the descriptor being closed |
| 4 | `OnlineCpus` counted `processor` lines in `/proc/cpuinfo` — the file does not exist on macOS, so `--workers auto` silently became **one worker** there | use the RTL's `GetCPUCount`, which is already per-platform (sysconf / sysctl); `OnlineCpus` and `ResolveWorkerCount` now have tests |

## Future Considerations

- `Restarts` is cumulative and never decays; a long-lived cluster that restarted
  early stays in the `Sleep(200)` backoff.
- A worker crash-loop cap (stop restarting after N failures) — v1 restarts
  forever, deliberately.
