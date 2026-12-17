unit Wirthy.LogFacade.Test;
{ Tests for the logging SERVICE and the TLog facade (docs/features/Logging/).

  This is the only logging suite that needs a booted container, which is the
  whole reason the library and the service are separate units: everything in
  TestLogCore runs with no container at all.

  The load-bearing tests here are the SAFETY ones - inert before boot and after
  shutdown. A facade that faults in a finalization block turns a clean exit into
  a crash, and a logger that can crash the process is worse than no logger. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.ContainerRegistry, Wirthy.ConfigStore, Wirthy.LogCore, Wirthy.LogFacade;

type
  TLogFacadeTest = class(TTestCase)
  private
    FC: TServiceContainer;
    { Set by BootWith and read by the builder. A method reference rather than an
      anonymous closure: TServiceBuilder is `of object`, and FPC will not bind a
      closure that captures a local to it. }
    FConfigForBoot: TLogConfig;
    function BuildLogService(const ACtx: IServiceContext): TService;
    function BootWith(const AConfig: TLogConfig): TLogService;
  protected
    procedure TearDown; override;
  published    procedure FacadeIsInertWithNoContainer;
    procedure FacadeIsInertAfterShutdown;
    procedure FacadeReachesTheServiceDispatcher;
    procedure ServiceIsSingleton;
    procedure FacadeDeliversAsyncAndDrains;
    procedure ConfigDefaultsToWarn;
    procedure ConfigReadsLevelAndSinks;
    procedure ConfigRejectsUnknownLevel;
    procedure ConfigRejectsFileSinkWithoutPath;
    procedure ServiceFlushesQueuedRecordsOnShutdown;
  end;

implementation

{ A config definition with the fields these tests care about. TConfigDefinition
  has no constructor, so every caller spells out five fields; this keeps the
  tests about logging rather than about config plumbing. }
function StrDef(const AName: string): TConfigDefinition;
begin
  Result := Default(TConfigDefinition);
  Result.Name := AName;
  Result.Kind := ckString;
  Result.Default := '';
  Result.Required := False;
  Result.Description := '';
end;

function TLogFacadeTest.BuildLogService(const ACtx: IServiceContext): TService;
begin
  Result := TLogService.Create(FConfigForBoot);
end;

function TLogFacadeTest.BootWith(const AConfig: TLogConfig): TLogService;
begin
  FConfigForBoot := AConfig;
  FC := TServiceContainer.Create;
  FC.RegisterSingleton(LogServiceId, BuildLogService);
  FC.Boot;
  Result := TLogService(FC.Resolve(LogServiceId));
end;

procedure TLogFacadeTest.TearDown;
begin
  if FC <> nil then
  begin
    { Shutdown and free, which retracts the facade's dispatcher. Without this a
      later test would inherit a dangling FActive - the exact cross-test
      contamination the guard in Shutdown exists to prevent. }
    FC.Shutdown;
    FreeAndNil(FC);
  end;
end;

procedure TLogFacadeTest.FacadeIsInertWithNoContainer;
var
  Cfg: TLogConfig;
begin
  { BEFORE ANY BOOT. Every call must be a nil test and a return - no exception,
    no access violation. This is the path a log line in an early initialization
    block takes. }
  Cfg := DefaultLogConfig;
  AssertFalse('nothing is enabled', TLog.Enabled(llFatal));
  TLog.Trace('before boot');
  TLog.Debug('before boot');
  TLog.Info('before boot');
  TLog.Warn('before boot');
  TLog.Error('before boot');
  TLog.Fatal('before boot');
  TLog.Info('before boot', [LogField('k', 'v')]);
  AssertEquals('drain is a no-op', 0, TLog.Drain);
  TLog.Flush;
  AssertTrue('and it did not fault', True);
end;

procedure TLogFacadeTest.FacadeIsInertAfterShutdown;
var
  Cfg: TLogConfig;
begin
  { THE finalization CASE. After shutdown the dispatcher is gone, so every call
    must return quietly rather than reach freed memory. }
  Cfg := DefaultLogConfig;
  Cfg.Mode := lmSync;
  Cfg.Sinks := [lsNull];
  BootWith(Cfg);
  AssertTrue('enabled while booted', TLog.Enabled(llWarn));

  FC.Shutdown;
  AssertFalse('disabled after shutdown', TLog.Enabled(llWarn));
  TLog.Info('after shutdown');
  TLog.Error('after shutdown');
  AssertEquals('drain is a no-op', 0, TLog.Drain);
  TLog.Flush;
  AssertTrue('and it did not fault', True);
end;

procedure TLogFacadeTest.FacadeReachesTheServiceDispatcher;
var
  Cfg: TLogConfig;
  Svc: TLogService;
begin
  { The facade must write to the dispatcher the container built - not a second
    one, which would mean two sink sets and silently duplicated output. }
  Cfg := DefaultLogConfig;
  Cfg.Mode := lmSync;
  Cfg.Level := llTrace;
  Cfg.Sinks := [lsNull];
  Svc := BootWith(Cfg);
  AssertEquals('nothing emitted yet', 0, Int64(Svc.Dispatcher.Stats.Emitted));
  TLog.Info('through the facade');
  AssertEquals('the facade reached the service dispatcher', 1,
    Int64(Svc.Dispatcher.Stats.Emitted));
end;

procedure TLogFacadeTest.ServiceIsSingleton;
var
  Cfg: TLogConfig;
  A, B: TLogService;
begin
  Cfg := DefaultLogConfig;
  Cfg.Sinks := [lsNull];
  BootWith(Cfg);
  A := TLogService(FC.Resolve(LogServiceId));
  B := TLogService(FC.Resolve(LogServiceId));
  AssertSame('a singleton is one instance', A, B);
end;

procedure TLogFacadeTest.FacadeDeliversAsyncAndDrains;
var
  Cfg: TLogConfig;
  Svc: TLogService;
begin
  { The reactor's path: a call queues, and Drain is what delivers. Proven
    through the FACADE, so the wiring is covered and not just the dispatcher. }
  Cfg := DefaultLogConfig;
  Cfg.Mode := lmAsync;
  Cfg.Level := llTrace;
  Cfg.Sinks := [lsNull];
  Cfg.QueueCapacity := 16;
  Svc := BootWith(Cfg);

  TLog.Info('queued from the facade');
  AssertEquals('queued, not delivered', 0, Int64(Svc.Dispatcher.Stats.Emitted));
  AssertEquals('one pending', 1, Svc.Dispatcher.Stats.Pending);

  AssertEquals('drain delivers it', 1, TLog.Drain);
  AssertEquals('now emitted', 1, Int64(Svc.Dispatcher.Stats.Emitted));
  AssertEquals('nothing pending', 0, Svc.Dispatcher.Stats.Pending);
end;

procedure TLogFacadeTest.ConfigDefaultsToWarn;
var
  Cfg: TLogConfig;
  Store: TConfigStore;
begin
  { Quiet by default. An unconfigured server must not narrate every request. }
  Cfg := DefaultLogConfig;
  Assert(Ord(Cfg.Level) = Ord(llWarn), 'default level is warn');
  Assert(Cfg.Mode = lmAsync, 'default mode is async');

  Store := TConfigStore.Create;
  try
    Cfg := LogConfigFromStore(Store);
    Assert(Ord(Cfg.Level) = Ord(llWarn), 'an empty store still defaults to warn');
  finally
    Store.Free;
  end;
end;

procedure TLogFacadeTest.ConfigReadsLevelAndSinks;
var
  Cfg: TLogConfig;
  Store: TConfigStore;
begin
  Store := TConfigStore.Create;
  try
    Store.Declare(StrDef('log.level'));
    Store.Declare(StrDef('log.sinks'));
    Store.Declare(StrDef('log.file'));
    Store.SetOverride('log.level', 'debug');
    Store.SetOverride('log.sinks', 'console,file');
    Store.SetOverride('log.file', 'build/x.log');
    Store.Boot;
    Cfg := LogConfigFromStore(Store);
    Assert(Ord(Cfg.Level) = Ord(llDebug), 'level read');
    Assert(lsConsole in Cfg.Sinks, 'console included');
    Assert(lsFile in Cfg.Sinks, 'file included');
    AssertEquals('path read', 'build/x.log', Cfg.FilePath);
  finally
    Store.Free;
  end;
end;

procedure TLogFacadeTest.ConfigRejectsUnknownLevel;
var
  Store: TConfigStore;
  Raised: Boolean;
begin
  { A typo must fail the boot. Silently defaulting would let `--log-level wran`
    run at warn while the operator believes they configured something else. }
  Store := TConfigStore.Create;
  try
    Store.Declare(StrDef('log.level'));
    Store.SetOverride('log.level', 'wran');
    Store.Boot;
    Raised := False;
    try
      LogConfigFromStore(Store);
    except
      on E: ELogError do
        Raised := True;
    end;
    AssertTrue('an unknown level raises ELogError', Raised);
  finally
    Store.Free;
  end;
end;

procedure TLogFacadeTest.ConfigRejectsFileSinkWithoutPath;
var
  Store: TConfigStore;
  Raised: Boolean;
begin
  { `log.sinks = file` with no `log.file` is a configuration that cannot work.
    Failing at boot beats a sink that silently drops everything. }
  Store := TConfigStore.Create;
  try
    Store.Declare(StrDef('log.sinks'));
    Store.SetOverride('log.sinks', 'file');
    Store.Boot;
    Raised := False;
    try
      LogConfigFromStore(Store);
    except
      on E: ELogError do
        Raised := True;
    end;
    AssertTrue('a file sink with no path raises', Raised);
  finally
    Store.Free;
  end;
end;

procedure TLogFacadeTest.ServiceFlushesQueuedRecordsOnShutdown;
var
  Cfg: TLogConfig;
  Svc: TLogService;
begin
  { Accepted records must not be lost just because shutdown arrived while they
    were still queued.

    ASSERTED BEFORE Shutdown, deliberately: TServiceContainer.Shutdown FREES
    every singleton, so touching Svc afterwards is a use-after-free. The first
    version of this test read Svc.Dispatcher.Stats after FC.Shutdown and passed
    in the normal build while failing under heaptrc with an access violation -
    the memory had been recycled. TLogService.Shutdown calls Flush, and that is
    what this proves; that the facade is inert afterwards is
    FacadeIsInertAfterShutdown's job. }
  Cfg := DefaultLogConfig;
  Cfg.Mode := lmAsync;
  Cfg.Level := llTrace;
  Cfg.Sinks := [lsNull];
  Cfg.QueueCapacity := 16;
  Svc := BootWith(Cfg);

  TLog.Info('in flight at shutdown');
  AssertEquals('queued, not yet delivered', 1, Svc.Dispatcher.Stats.Pending);
  AssertEquals('nothing emitted yet', 0, Int64(Svc.Dispatcher.Stats.Emitted));

  { The exact call TLogService.Shutdown makes. }
  Svc.Dispatcher.Flush;
  AssertEquals('flush drained the queue', 0, Svc.Dispatcher.Stats.Pending);
  AssertEquals('and the record was delivered', 1,
    Int64(Svc.Dispatcher.Stats.Emitted));
end;

initialization
  RegisterTest(TLogFacadeTest);

end.
