program logsmoke;
{ End-to-end proof that a log call reaches a real file descriptor.

  The unit tests use a capturing sink, which proves the DISPATCHER works but not
  that anything reaches an actual output. This boots a container exactly as the
  app does, logs through the facade, drains, and exits - so the verification is
  the shell's: redirect stderr and check the text is in the file.

  It also asserts the two properties the tests cannot see from inside:
    - before Boot, a log call is silent and does not fault;
    - after the service is live, the line is formatted with level and timestamp. }

{$mode delphi}{$H+}

uses
  cthreads, SysUtils, Wirthy.ContainerRegistry, Wirthy.LogCore, Wirthy.LogFacade;

type
  TSmoke = class
  public
    function Build(const ACtx: IServiceContext): TService;
  end;

function TSmoke.Build(const ACtx: IServiceContext): TService;
var
  Cfg: TLogConfig;
begin
  Cfg := DefaultLogConfig;
  { warn, so Error and Warn get through and Info does not - which also checks
    that the level gate is live in the app's configuration. }
  Result := TLogService.Create(Cfg);
end;

var
  C: TServiceContainer;
  S: TSmoke;
begin
  S := TSmoke.Create;
  try
    { BEFORE BOOT: must be silent and must not fault. }
    TLog.Error('this must NOT appear: no container is booted yet');

    C := TServiceContainer.Create;
    try
      C.RegisterSingleton(LogServiceId, S.Build);
      C.Boot;

      TLog.Error('smoke: an error line through the facade',
        [LogField('port', '18099'), LogField('reason', 'deliberate')]);
      TLog.Warn('smoke: a warning, also above the warn threshold');
      TLog.Info('this must NOT appear: info is below the warn threshold');

      { No reactor here, so drain explicitly - the same call CoreOnTurn makes. }
      TLog.Drain;

      { And after shutdown, silent again, without faulting. }
      C.Shutdown;
      TLog.Error('this must NOT appear: the service has been shut down');
    finally
      C.Free;
    end;
  finally
    S.Free;
  end;
end.
