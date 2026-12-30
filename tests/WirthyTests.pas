program WirthyTests;
{ Console test runner for the wirthy suite.

  Run all:        ./wirthy-tests --all --format=plain
  List tests:     ./wirthy-tests --list
  Run one suite:  ./wirthy-tests --suite=TVersionTest --format=plain
  JUnit for CI:   ./wirthy-tests --all --format=xml --file=results.xml

  Every tests/test_<unit>.pas must be added to the `uses` clause below: FPC
  does not auto-link test units. See docs/guidelines/testing.md. }

{$mode delphi}{$H+}

uses
  { cthreads MUST come first on Unix or threading is broken at runtime;
    cwstring immediately after it for non-ASCII text. See fpc-gotchas.md. }
  {$ifdef unix}cthreads, cwstring, BaseUnix,{$endif}
  SysUtils, fpcunit, testregistry, consoletestrunner,
  { COLOCATED unit tests: `src/<lib>/<Unit>.Test.pas` beside the unit it
    tests, with a dotted unit name. A single-library test lives here. }
  Wirthy.Version.Test, Wirthy.Arena.Test, Wirthy.Slice.Test, Wirthy.Serializable.Test,
  Wirthy.DataFrame.Test, Wirthy.Contract.Test, Wirthy.Contract.Frame.Test,
  Wirthy.Resp.Test, Wirthy.Json.Test, Wirthy.Toml.Test,
  Wirthy.Hash.Test, Wirthy.Base64.Test, Wirthy.Crypto.Test, Wirthy.Jwt.Test, Wirthy.PgProtocol.Test, Wirthy.PgAuth.Test,
  Wirthy.PgQuery.Test, Wirthy.DbPool.Test, Wirthy.PgConn.Test,
  Wirthy.MyProtocol.Test, Wirthy.MyAuth.Test, Wirthy.MyConn.Test,
  Wirthy.MyConnProtocol.Test,
  Wirthy.DbOutbound.Test,
  Wirthy.DbConnProtocol.Test, Wirthy.DbClient.Test,
  Wirthy.CacheStore.Test, Wirthy.CacheProtocol.Test, Wirthy.CacheWorker.Test,
  Wirthy.SqliteDb.Test, Wirthy.CacheDisk.Test, Wirthy.CacheHost.Test,
  Wirthy.CacheDiskJob.Test, Wirthy.CacheFill.Test,
  Wirthy.QueueStore.Test, Wirthy.QueueDriver.Test, Wirthy.QueueHost.Test,
  Wirthy.Storage.Test,
  Wirthy.HttpFirewall.Test,
  Wirthy.HttpTypes.Test, Wirthy.HttpParser.Test, Wirthy.HttpProtocol.Test,
  Wirthy.NetBufferPool.Test, Wirthy.NetAsyncBridge.Test, Wirthy.NetListen.Test,
  Wirthy.HttpResponse.Test, Wirthy.HttpRespond.Test,
  Wirthy.HttpRequestState.Test, Wirthy.HttpLifecycle.Test, Wirthy.HttpRouter.Test,
  Wirthy.ContainerRegistry.Test, Wirthy.NetTls.Test, Wirthy.NetTlsProtocol.Test,
  Wirthy.LogCore.Test, Wirthy.LogFacade.Test, Wirthy.EventWire.Test, Wirthy.EventBus.Test, Wirthy.EventIpc.Test,
  Wirthy.ServerSettings.Test, Wirthy.ConfigStore.Test, Wirthy.NetProtocol.Test,
  Wirthy.NetReactorCore.Test, Wirthy.NetWebSocketFrame.Test, Wirthy.NetWebSocketMessage.Test,
  Wirthy.WorkPool.Test,
  Wirthy.NetWebSocket.Test, Wirthy.HttpWebSocketUpgrade.Test, Wirthy.HttpUrl.Test,
  { INTEGRATION tests: they span libraries (a reactor plus a client, a fork, a
    cluster) or have no single source unit, so they stay in tests/. }
  TestHttpParserAdversarial, TestHttpReactor, TestHttpWebSocketReactor,
  TestBusCluster, TestCacheServer, TestQueueServer, TestConformance, TestTlsReactor, TestMiddleware,
  TestNetWebSocketClient, TestNetWebSocketCompliance, TestHttpInterop,
  TestTcpConnect, TestHttpClient, TestHttpExchange, TestHttpClientTls,
  TestNetTlsCert,
  { The Async Core's OWN suites, colocated beside their units (dotted names).
    They cover the 11,000 lines we depend on most, which were previously
    verified only indirectly through code that wraps them. TestAsyncParity is
    the library-wide sweep, so it stays in tests/. }
  Wirthy.AsyncScheduler.Test, Wirthy.AsyncFuture.Test, Wirthy.AsyncQueue.Test, Wirthy.AsyncTimers.Test,
  Wirthy.AsyncObservable.Test, Wirthy.AsyncSubject.Test, Wirthy.AsyncOperators.Test, Wirthy.AsyncTime.Test,
  Wirthy.AsyncContext.Test, Wirthy.AsyncConcurrency.Test,
  TestAsyncParity,
  TestPgLive, TestMyLive,
  TestArchitecture;

var
  Runner: TTestRunner;

begin
  {$ifdef unix}
  { A child that closes a pipe must not kill the suite with SIGPIPE. Turn a
    dead process into an EPIPE the writing call can report. }
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));
  {$endif}

  Runner := TTestRunner.Create(nil);
  try
    Runner.Initialize;
    Runner.Title := 'wirthy test suite';
    Runner.Run;
  finally
    Runner.Free;
  end;
end.
