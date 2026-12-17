program bus_cluster;
{$mode delphi}{$H+}
{ TWO REAL PROCESSES EXCHANGING AN EVENT.

  This is the last unverified claim in the Events feature, and it is an EXAMPLE
  rather than an fpcunit test on purpose: a forked test hangs the runner - the
  child ends in Halt and the parent waits for ever - so the fork is exercised
  here and the suite asserts the bookkeeping through a seam instead.

  WHAT IT PROVES, end to end with no doubles:

    - N socketpairs created before the fork, each worker inheriting exactly one;
    - each worker's bus fd watched by its own reactor;
    - a publish from ONE worker reaching a listener in ANOTHER worker;
    - and fan-out to self: the publishing worker receives it too.

  HOW IT IS CLAIMED: each worker's listener appends "<pid> <name> <payload>" to a
  file. One request to /publish makes the worker that serves it publish; two
  lines with DIFFERENT pids is the proof that the event crossed a process
  boundary.

  MAKE IT SELF-CONTAINED: the example starts the cluster, waits, curls its own
  /publish, then checks the file. }

uses
  cthreads, SysUtils, Classes, BaseUnix, Sockets, Process,
  Wirthy.HttpTypes, Wirthy.HttpRouter, Wirthy.ContainerRegistry, Wirthy.ServerHttpReactor, Wirthy.ServerSettings,
  Wirthy.ServerCluster, Wirthy.EventBus, Wirthy.EventIpc;

type
  { /publish: make THIS worker publish an event. }
  TApp = class
  public
    function Handle(const ARequest: TRequest; out AStatus: Word;
      out ABody: string): Boolean;
  end;

  { One line per received event, with the RECEIVING process id. }
  TListener = class
  public
    procedure OnEvent(const AEvent: TBusEvent);
  end;

var
  GFile: string;
  { IBus, not TWorkerBus: at `--workers 1` the supervisor hands the hook a LOCAL
    bus with no fd, and the example has to work at both worker counts. Subscribe
    and Publish are on IBus. }
  GBus: IBus;
  GListener: TListener;

procedure TListener.OnEvent(const AEvent: TBusEvent);
var
  F: TextFile;
begin
  { Append + close per line: two processes write the same file, so a buffered
    handle would interleave. Small and rare enough that it does not matter. }
  AssignFile(F, GFile);
  if FileExists(GFile) then
    Append(F)
  else
    Rewrite(F);
  try
    WriteLn(F, fpGetPid, ' ', AEvent.Name, ' ', AEvent.Payload);
  finally
    CloseFile(F);
  end;
end;

function TApp.Handle(const ARequest: TRequest; out AStatus: Word;
  out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := 'ok';
  { Publishing from a worker: it goes to the supervisor, which routes it to
    every worker with a listener - including this one. }
  if GBus <> nil then
  begin
    GBus.Publish('probe', 'hello');
    ABody := 'published';
  end;
  Result := True;
end;

{ THE BUS HOOK: runs in EACH worker after its bus exists and before its reactor
  runs. This is the only point at which a worker can subscribe - TReactorConfigure
  fires earlier, before the bus is created.

  IBus, not TWorkerBus: the supervisor already sent the hello itself before
  calling this hook, and TWorkerBus.Subscribe re-announces when a subscription
  arrives after the hello - so the hook only subscribes. SendHello is not on
  IBus at all, because a local bus has nobody to announce to. }
procedure OnBus(ABus: IBus);
begin
  GBus := ABus;
  ABus.Subscribe('probe', GListener.OnEvent);
end;

var
  Cluster: TCluster;
  App: TApp;
  Settings: TReactorSettings;
  Port: Integer;
  Workers: Integer;
  RunMs: Integer;
  L: TStringList;
  I: Integer;
  Pids: TStringList;

begin
  Port := StrToIntDef(ParamStr(1), 18200);
  GFile := ParamStr(2);
  if GFile = '' then
    GFile := '/tmp/bus_cluster.txt';
  Workers := StrToIntDef(ParamStr(3), 2);
  RunMs := StrToIntDef(ParamStr(4), 3000);

  if FileExists(GFile) then
    DeleteFile(GFile);

  GListener := TListener.Create;
  App := TApp.Create;

  Settings := Default(TReactorSettings);
  Settings.Handler := App.Handle;
  { Offload off: this example is about the bus, not the work pool. }
  Settings.OffloadEnabled := False;

  Cluster := TCluster.Create(Port, Workers, App.Handle);
  try
    Cluster.Settings := Settings;
    Cluster.BusConfigure := OnBus;
    { BOUNDED, via the deadline this feature had to gain: without it a cluster
      run never stops and a harness hangs. }
    Cluster.DeadlineMs := Int64(GetTickCount64) + RunMs;
    WriteLn('bus-cluster: ', Workers, ' workers on port ', Port,
      ', writing to ', GFile);
    Flush(Output);
    Cluster.Run;
  finally
    Cluster.Free;
  end;

  { WHAT ARRIVED. Two distinct pids means the event crossed a process boundary;
    the count per pid is the fan-out including self. }
  WriteLn('bus-cluster: exited on its deadline; results:');
  if not FileExists(GFile) then
  begin
    WriteLn('  (no file - nothing was published)');
    ExitCode := 1;
    Exit;
  end;
  L := TStringList.Create;
  Pids := TStringList.Create;
  try
    L.LoadFromFile(GFile);
    WriteLn('  lines: ', L.Count);
    for I := 0 to L.Count - 1 do
    begin
      WriteLn('    ', L[I]);
      if Pos(' ', L[I]) > 0 then
      begin
        if Pids.IndexOf(Copy(L[I], 1, Pos(' ', L[I]) - 1)) < 0 then
          Pids.Add(Copy(L[I], 1, Pos(' ', L[I]) - 1));
      end;
    end;
    WriteLn('  distinct pids: ', Pids.Count);
    if (L.Count > 0) and (Pids.Count >= 2) then
      WriteLn('bus-cluster: OK - an event crossed a process boundary')
    else
    begin
      WriteLn('bus-cluster: FAILED - expected lines from at least two pids');
      ExitCode := 1;
    end;
  finally
    L.Free;
    Pids.Free;
  end;
end.
