unit Wirthy.LogFacade;
{ The logging SERVICE and the facade over it.

  THE SPLIT, which is the whole point of two units:
    LogCore   is mechanism. It has no container, no global, no reactor. Given a
              record it delivers it; given no sinks it does nothing.
    LogFacade is policy. It is what an APP runs: a singleton in the service
              container, configured at boot, reachable globally so `TLog.Info`
              works anywhere without threading a logger through every constructor.

  WHY THE FACADE DOES NOT LIVE IN LogCore. A facade reaches a global container,
  and a pure library that reaches a global is not pure. Keeping them in separate
  units means the purity of LogCore is a property a reviewer can check by reading
  its `uses` clause, not a convention that erodes.

  THE GLOBAL IS CONFINED HERE. `FActive` below is the only global either unit
  has, and it is a plain pointer to a dispatcher owned by a service. Nothing in
  LogCore knows it exists.

  NON-BLOCKING. The dispatcher boots in lmAsync, so `TLog.Info` on the reactor
  thread copies into a bounded queue and returns. The reactor calls `TLog.Drain`
  once per turn. No sink ever runs on the reactor's stack - see
  docs/research/blocking-io.md for what a blocking call there costs.

  SAFE BEFORE BOOT AND AFTER SHUTDOWN. `FActive` is nil in both cases and every
  call is a single nil test, so a log line in a finalization block cannot fault.
  That is an acceptance criterion, not a nicety: a crash on exit is worse than a
  missing line. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.ContainerRegistry, Wirthy.ConfigStore, Wirthy.LogCore;

const
  { The container id. A constant, because a string literal repeated at three
    call sites is a typo waiting to happen. }
  LogServiceId = 'log';

type
  TLogSinkKind = (lsConsole, lsFile, lsNull);
  TLogSinkKinds = set of TLogSinkKind;

  { What the app chooses at boot. A RECORD, so it can cross a closure and has no
    lifetime of its own. }
  TLogConfig = record
    Level: TLogLevel;
    Sinks: TLogSinkKinds;
    FilePath: string;
    { lmAsync is the default and the only mode safe on a reactor. }
    Mode: TLogMode;
    QueueCapacity: Integer;
  end;

{ warn, console, lmAsync, default capacity. Quiet by default: an unconfigured
  server should not narrate every request. }
function DefaultLogConfig: TLogConfig;

{ Translate the config store into a TLogConfig.

  An UNKNOWN level raises rather than defaulting: a logger that quietly ignores
  `--log-level wran` is worse than one that refuses to start, because the
  operator believes they configured something. Undeclared keys fall back to
  DefaultLogConfig. }
function LogConfigFromStore(const AStore: TConfigStore): TLogConfig;

type
  { The service. A singleton, so it is built once at Boot and disposed at
    Shutdown, which is what lets the facade hold a stable pointer. }
  TLogService = class(TService)
  private
    FConfig: TLogConfig;
    FDispatcher: TLogDispatcher;
  protected
    { Publishes this service's dispatcher to the facade. Called by the container
      during Boot, before any request can arrive. }
    procedure Boot; override;
    { Retracts it, but ONLY if the active dispatcher is still ours - the same
      guard TServiceContainer.Current uses, and for the same reason: shutting
      down one service must not silence another. }
    procedure Shutdown; override;
  public
    constructor Create(const AConfig: TLogConfig);
    destructor Destroy; override;
    property Dispatcher: TLogDispatcher read FDispatcher;
  end;

  { THE FACADE. Static by design: this is the one place where reaching a global
    is cheaper than threading a dependency through every call site.

    Every method is safe to call at any time - before boot, after shutdown, from
    a worker, from a finalization block. `Enabled` is the check that avoids
    building a message that will be discarded. }
  TLog = class
  public
    class function Enabled(ALevel: TLogLevel): Boolean;
    { Move queued records to the sinks. The REACTOR calls this once per turn;
      nothing else needs to. Returns how many were delivered. }
    class function Drain(AMax: Integer = DefaultMaxPerDrain): Integer;
    { Drain everything and flush the sinks. Call after the loop has stopped. }
    class procedure Flush;

    class procedure Trace(const AMessage: string); overload;
    class procedure Debug(const AMessage: string); overload;
    class procedure Info(const AMessage: string); overload;
    class procedure Warn(const AMessage: string); overload;
    class procedure Error(const AMessage: string); overload;
    class procedure Fatal(const AMessage: string); overload;

    class procedure Trace(const AMessage: string;
      const AFields: array of TLogField); overload;
    class procedure Debug(const AMessage: string;
      const AFields: array of TLogField); overload;
    class procedure Info(const AMessage: string;
      const AFields: array of TLogField); overload;
    class procedure Warn(const AMessage: string;
      const AFields: array of TLogField); overload;
    class procedure Error(const AMessage: string;
      const AFields: array of TLogField); overload;
    class procedure Fatal(const AMessage: string;
      const AFields: array of TLogField); overload;
  end;

implementation

var
  { The one global. Nil before Boot and after Shutdown, which is what makes
    every facade call safe unconditionally. }
  FActive: TLogDispatcher = nil;

function DefaultLogConfig: TLogConfig;
begin
  Result.Level := llWarn;
  Result.Sinks := [lsConsole];
  Result.FilePath := '';
  Result.Mode := lmAsync;
  Result.QueueCapacity := DefaultQueueCapacity;
end;

function LogConfigFromStore(const AStore: TConfigStore): TLogConfig;
var
  Text: string;
  Level: TLogLevel;
begin
  Result := DefaultLogConfig;
  if AStore = nil then
    Exit;

  if AStore.IsDeclared('log.level') then
  begin
    Text := Trim(AStore.AsString('log.level'));
    if Text <> '' then
    begin
      if not ParseLogLevel(Text, Level) then
        raise ELogError.CreateFmt(
          'logging: unknown level "%s"; expected trace, debug, info, warn, '
          + 'error, fatal or off', [Text]);
      Result.Level := Level;
    end;
  end;

  if AStore.IsDeclared('log.sinks') then
  begin
    { A comma-separated list, so `console,file` and `file` both work. Parsed
      here rather than in LogCore, which has no business knowing what a config
      file looks like. }
    Text := LowerCase(AStore.AsString('log.sinks'));
    Result.Sinks := [];
    if Pos('console', Text) > 0 then
      Include(Result.Sinks, lsConsole);
    if Pos('file', Text) > 0 then
      Include(Result.Sinks, lsFile);
    if Pos('null', Text) > 0 then
      Include(Result.Sinks, lsNull);
    { An explicit list that names nothing we know is a configuration error, not
      a silent silence. }
    if Result.Sinks = [] then
      raise ELogError.CreateFmt(
        'logging: unknown sink list "%s"; expected some of console, file, null',
        [Text]);
  end;

  if AStore.IsDeclared('log.file') then
    Result.FilePath := Trim(AStore.AsString('log.file'));

  if (lsFile in Result.Sinks) and (Result.FilePath = '') then
    raise ELogError.Create('logging: the file sink needs log.file to be set');

  if AStore.IsDeclared('log.mode') then
  begin
    Text := LowerCase(Trim(AStore.AsString('log.mode')));
    if Text = 'async' then
      Result.Mode := lmAsync
    else if Text = 'sync' then
      Result.Mode := lmSync
    else if Text <> '' then
      raise ELogError.CreateFmt(
        'logging: unknown mode "%s"; expected async or sync', [Text]);
  end;
end;

{ TLogService }

constructor TLogService.Create(const AConfig: TLogConfig);
var
  Sink: ILogSink;
  Capacity: Integer;
begin
  inherited Create;
  FConfig := AConfig;
  Capacity := FConfig.QueueCapacity;
  if Capacity <= 0 then
    Capacity := DefaultQueueCapacity;
  FDispatcher := TLogDispatcher.Create(FConfig.Mode, Capacity);
  FDispatcher.Level := FConfig.Level;

  { Built here, in Create, so a bad path fails at BOOT rather than at the first
    log line. A missing log.file raises from the sink's constructor. }
  if lsNull in FConfig.Sinks then
  begin
    Sink := TNullLogSink.Create(FConfig.Level);
    FDispatcher.Add(Sink);
  end;
  if lsConsole in FConfig.Sinks then
  begin
    Sink := TConsoleLogSink.Create(FConfig.Level);
    FDispatcher.Add(Sink);
  end;
  if lsFile in FConfig.Sinks then
  begin
    Sink := TFileLogSink.Create(FConfig.FilePath, FConfig.Level);
    FDispatcher.Add(Sink);
  end;

  { Sealed at construction: no sink can be added after boot, which is what makes
    Emit safe from any thread without a lock. }
  FDispatcher.Seal;
end;

destructor TLogService.Destroy;
begin
  { Unpublish first, so a log call during teardown cannot reach a dispatcher
    being freed. Shutdown normally did it already; this covers a service that
    was constructed but never Booted. }
  if FActive = FDispatcher then
    FActive := nil;
  FDispatcher.Free;
  inherited;
end;

procedure TLogService.Boot;
begin
  inherited;
  FActive := FDispatcher;
end;

procedure TLogService.Shutdown;
begin
  { Drain and flush BEFORE unpublishing: accepted records must not be lost at
    shutdown just because they were still queued. In lmSync this is a no-op
    drain plus a sink flush. }
  FDispatcher.Flush;
  if FActive = FDispatcher then
    FActive := nil;
  inherited;
end;

{ TLog }

class function TLog.Enabled(ALevel: TLogLevel): Boolean;
begin
  Result := (FActive <> nil) and FActive.Enabled(ALevel);
end;

class function TLog.Drain(AMax: Integer): Integer;
begin
  if FActive = nil then
    Exit(0);
  Result := FActive.Drain(AMax);
end;

class procedure TLog.Flush;
begin
  if FActive <> nil then
    FActive.Flush;
end;

class procedure TLog.Trace(const AMessage: string);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llTrace, AMessage, []));
end;

class procedure TLog.Debug(const AMessage: string);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llDebug, AMessage, []));
end;

class procedure TLog.Info(const AMessage: string);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llInfo, AMessage, []));
end;

class procedure TLog.Warn(const AMessage: string);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llWarn, AMessage, []));
end;

class procedure TLog.Error(const AMessage: string);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llError, AMessage, []));
end;

class procedure TLog.Fatal(const AMessage: string);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llFatal, AMessage, []));
end;

class procedure TLog.Trace(const AMessage: string;
  const AFields: array of TLogField);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llTrace, AMessage, AFields));
end;

class procedure TLog.Debug(const AMessage: string;
  const AFields: array of TLogField);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llDebug, AMessage, AFields));
end;

class procedure TLog.Info(const AMessage: string;
  const AFields: array of TLogField);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llInfo, AMessage, AFields));
end;

class procedure TLog.Warn(const AMessage: string;
  const AFields: array of TLogField);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llWarn, AMessage, AFields));
end;

class procedure TLog.Error(const AMessage: string;
  const AFields: array of TLogField);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llError, AMessage, AFields));
end;

class procedure TLog.Fatal(const AMessage: string;
  const AFields: array of TLogField);
begin
  if FActive = nil then Exit;
  FActive.Emit(MakeLogRecord(llFatal, AMessage, AFields));
end;

end.
