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
  Version.Test, Arena.Test, Slice.Test, Serializable.Test,
  Resp.Test, Json.Test, Toml.Test,
  HttpTypes.Test, HttpParser.Test, HttpProtocol.Test,
  NetBufferPool.Test, NetAsyncBridge.Test, HttpResponse.Test, HttpRespond.Test,
  HttpRequestState.Test, HttpLifecycle.Test, HttpRouter.Test,
  ContainerRegistry.Test, NetTls.Test, NetTlsProtocol.Test,
  LogCore.Test, LogFacade.Test, EventWire.Test, EventBus.Test, EventIpc.Test,
  ServerSettings.Test, ConfigStore.Test, NetProtocol.Test,
  NetReactorCore.Test, NetWebSocketFrame.Test, NetWebSocketMessage.Test,
  NetWebSocket.Test, HttpWebSocketUpgrade.Test, HttpUrl.Test,
  { INTEGRATION tests: they span libraries (a reactor plus a client, a fork, a
    cluster) or have no single source unit, so they stay in tests/. }
  TestHttpParserAdversarial, TestHttpReactor, TestHttpWebSocketReactor,
  TestBusCluster, TestConformance, TestTlsReactor, TestMiddleware,
  TestNetWebSocketClient, TestNetWebSocketCompliance, TestHttpInterop,
  TestTcpConnect, TestHttpClient, TestHttpExchange, TestHttpClientTls,
  TestNetTlsCert,
  { The Async Core's OWN suites, colocated beside their units (dotted names).
    They cover the 11,000 lines we depend on most, which were previously
    verified only indirectly through code that wraps them. TestAsyncParity is
    the library-wide sweep, so it stays in tests/. }
  AsyncScheduler.Test, AsyncFuture.Test, AsyncQueue.Test, AsyncTimers.Test,
  AsyncObservable.Test, AsyncSubject.Test, AsyncOperators.Test, AsyncTime.Test,
  AsyncContext.Test, AsyncConcurrency.Test,
  TestAsyncParity,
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
