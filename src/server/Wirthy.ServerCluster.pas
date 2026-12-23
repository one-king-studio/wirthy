unit Wirthy.ServerCluster;
{ The HTTP binding of the cluster supervisor.

  EVERYTHING THAT FORKS, WIRES A BUS, SHARES A LISTENER, REAPS AND RESTARTS
  lives in src/cluster (`ClusterSupervisor`) and knows nothing about HTTP. This
  unit is what a wirthy SERVER deployment supplies through the seam: a `TReactor`
  worker, configured from `TReactorSettings`, carrying the router and the TLS
  material across the fork.

  WHY THE SPLIT. This whole unit used to be the cluster, wrapped around `TReactor`
  and `TReactorSettings` (`TReactor.Create(FPort, FSettings.Handler)`), which made
  the cluster - one of the four core framework libraries - unusable by anything
  that was not an HTTP server. A cache or a queue deployment could not cluster
  without depending on `src/http`. The topology is now in src/cluster (index 8,
  BELOW `http`); a cache deployment derives from `TClusterSupervisor` and never
  includes this unit. See docs/design/batteries-and-drivers.md, fix 1.

  The fork/bus/reap half's header (why no delegating master, why the strategy is
  per-platform, fork safety) is unchanged and lives with the code that does it. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.HttpTypes, Wirthy.HttpContext, Wirthy.ClusterSupervisor, Wirthy.ServerHttpReactor,
  Wirthy.ServerSettings, Wirthy.EventBus, Wirthy.EventIpc;

type
  { Called on a worker's reactor after the built-in propagation and before Run,
    so an app can apply settings the cluster does not model.

    OF OBJECT, so an application can hand over one of its own methods - which is
    what it needs in order to KEEP the reactor (the cache-aside route calls
    ResolveParked on it). A plain procedure type could only carry a unit-level
    function, so an app object could not capture itself. }
  TReactorConfigure = procedure(AReactor: TReactor) of object;

  { ONE HTTP WORKER, as the supervisor sees it. It owns the reactor; freeing the
    interface frees the reactor, which is what releases the bus it was handed. }
  THttpClusterWorker = class(TInterfacedObject, IClusterWorker)
  private
    FReactor: TReactor;
  public
    constructor Create(AReactor: TReactor);
    destructor Destroy; override;
    procedure AttachWorkerBus(ABus: TWorkerBus);
    procedure AttachLocalBus(ABus: IBus);
    function Listen: Boolean;
    function AdoptListener(AFd: Integer): Boolean;
    procedure Run;
    property Reactor: TReactor read FReactor;
  end;

  TCluster = class(TClusterSupervisor)
  private
    { EVERY setting a worker reactor needs, as ONE record. This used to be a set
      of hand-assigned fields, and each addition could be forgotten: the router
      was, silently reverting `--workers N` to string dispatch, and then TLS was,
      which made `--workers N --tls-cert ... --tls-key ...` start PLAINTEXT
      servers that printed "listening" with no hint of it.

      One record applied by one procedure (TReactorSettings.ApplyTo, the same one
      the single-process path uses) means a new setting cannot be forgotten here
      - it is a field of the record, and the record is what crosses the fork. }
    FSettings: TReactorSettings;
    { App-supplied hook, called on every worker reactor AFTER the settings are
      applied, so an app can override anything the record does not model. }
    FConfigure: TReactorConfigure;
  protected
    { THE SEAM, filled in for HTTP: the worker is a TReactor. }
    function CreateWorker: IClusterWorker; override;
  public
    constructor Create(APort, AWorkers: Integer; AHandler: TRequestHandler);
    { Build and configure a worker's reactor WITHOUT forking or listening.

      Extracted from RunWorker so the propagation is ASSERTABLE. It is the part
      that kept being wrong - the router, then TLS - and while it lived inline in
      a procedure that ends in Halt(0) after a fork, no test could reach it, so
      each omission was found in production. The caller owns the result. }
    function BuildWorkerReactor: TReactor;
    { The settings every worker reactor is built with. Written as a WHOLE
      record, because a record read from a property cannot have its fields
      assigned individually and that limitation is the point: there is exactly
      one way to configure a worker, and it is the same way the single-process
      reactor is configured. }
    property Settings: TReactorSettings read FSettings write FSettings;
    { Called on each worker reactor before Run, after the built-in propagation.
      Use for anything not modelled above; it cannot be forgotten because it is
      invoked unconditionally. }
    property Configure: TReactorConfigure read FConfigure write FConfigure;
  end;

implementation

{ ---- THttpClusterWorker ------------------------------------------------- }

constructor THttpClusterWorker.Create(AReactor: TReactor);
begin
  inherited Create;
  FReactor := AReactor;
end;

destructor THttpClusterWorker.Destroy;
begin
  FReactor.Free;
  inherited;
end;

procedure THttpClusterWorker.AttachWorkerBus(ABus: TWorkerBus);
begin
  { Registered with the CORE, so a delivered event is a readiness event on this
    thread rather than something polled. }
  FReactor.AttachBus(ABus);
end;

procedure THttpClusterWorker.AttachLocalBus(ABus: IBus);
begin
  FReactor.AttachLocalBus(ABus);
end;

function THttpClusterWorker.Listen: Boolean;
begin
  Result := FReactor.Listen;
end;

function THttpClusterWorker.AdoptListener(AFd: Integer): Boolean;
begin
  Result := FReactor.AdoptListener(AFd);
end;

procedure THttpClusterWorker.Run;
begin
  FReactor.Run;
end;

{ ---- the stop hook ------------------------------------------------------ }

{ The supervisor's signal handler lives in src/cluster, which sits below
  src/http and cannot name RequestStop. Installing the hook here (unit
  initialization, before any fork) means the child inherits it: a SIGTERM sets
  the supervisor's flag AND the reactor's, so both halves stop. Only one of them
  stopping is the bug the old comment existed to prevent. }
procedure RequestWorkerStop;
begin
  RequestStop;
end;

{ ---- TCluster ----------------------------------------------------------- }

constructor TCluster.Create(APort, AWorkers: Integer; AHandler: TRequestHandler);
begin
  inherited Create(APort, AWorkers);
  FSettings := Default(TReactorSettings);
  FSettings.Handler := AHandler;
  FSettings.OffloadThreads := 4;
  FConfigure := nil;
end;

function TCluster.BuildWorkerReactor: TReactor;
begin
  Result := TReactor.Create(FPort, FSettings.Handler);
  { CARRY EVERYTHING ACROSS THE FORK, through the SAME procedure the
    single-process path uses. Each worker builds its own reactor after fork, so
    anything not applied here is simply absent in the child - and an absent
    setting does not fail, it silently changes behaviour. That is how the router
    was lost, and then TLS: a worker that never receives TlsCredentials accepts
    plaintext on a port the operator configured for HTTPS.

    ApplyTo validates first, so a worker refuses to start on a half-TLS
    configuration rather than serving something it cannot encrypt. }
  try
    FSettings.ApplyTo(Result);
    { App hook last, so it can override anything the record does not model. }
    if Assigned(FConfigure) then
      FConfigure(Result);
  except
    { A refused configuration must not leak the reactor it was refused for. The
      reactor is a large object - a 64 KiB request arena, the per-slot arrays, a
      buffer pool, an async bridge - and the refusal is the path an operator is
      most likely to take while setting TLS up. Caught here rather than relying
      on the child process exiting, because the same function is called by a test
      and by anything else that wants a configured reactor. }
    FreeAndNil(Result);
    raise;
  end;
end;

function TCluster.CreateWorker: IClusterWorker;
begin
  Result := THttpClusterWorker.Create(BuildWorkerReactor);
end;

initialization
  ClusterWorkerStopHook := @RequestWorkerStop;

end.
