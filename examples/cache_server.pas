program cache_server;
{$mode delphi}{$H+}
{ A RUNNABLE CACHE: the v1 server, for looking at it work.

  Not a product entrypoint - the cache is a library and this is the smallest
  program that puts it on a socket, so an operator (or a benchmark) can talk to
  it. Everything it does is TCacheWorker: one reactor, one store, one maker.

  USAGE: cache_server [port] [run-ms] [bind-host]
    port      default 7399 (0 = let the kernel choose, and the port is printed)
    run-ms    default 0 (run until killed); a positive value is a BOUNDED run
    bind-host default 127.0.0.1 (v1 has no auth - the bind address IS the
              control; pass '' explicitly to expose it)

  It prints the listening line and a summary on exit, so a script can wait for
  the first and read the second. }

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, BaseUnix,
  Wirthy.CacheStore, Wirthy.CacheWorker;

var
  W: TCacheWorker;
  SCfg: TCacheStoreConfig;
  Port, RunMs: Integer;
  BindHost: string;

begin
  Port := StrToIntDef(ParamStr(1), 7399);
  RunMs := StrToIntDef(ParamStr(2), 0);
  BindHost := ParamStr(3);
  if ParamStr(3) = '' then
    BindHost := '127.0.0.1';

  SCfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(Port, SCfg);
  try
    W.BindHost := BindHost;
    if not W.Listen then
    begin
      WriteLn(StdErr, 'cache_server: could not listen on ', BindHost, ':', Port);
      Halt(1);
    end;
    if RunMs > 0 then
      W.DeadlineMs := Int64(GetTickCount64) + RunMs;

    { THE LISTENING LINE, FLUSHED: a harness waits for exactly this. }
    WriteLn('cache-server listening on ', BindHost, ':', W.BoundPort);
    Flush(Output);

    W.Run;

    WriteLn('cache-server stopped: keys=', W.Store.Count,
      ' bytes=', W.Store.BytesUsed,
      ' commands=', W.Store.Stats.CommandsProcessed,
      ' hits=', W.Store.Stats.KeyspaceHits,
      ' misses=', W.Store.Stats.KeyspaceMisses);
    Flush(Output);
  finally
    W.Stop;
    W.Free;
  end;
end.
