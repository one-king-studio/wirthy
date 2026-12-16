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
  TestVersion, TestArena, TestSlice, TestSerializable,
  TestResp, TestJson, TestToml,
  TestHttpTypes, TestHttpParser, TestHttpParserAdversarial,
  TestNetBufferPool, TestHttpReactor, TestNetAsyncBridge, TestHttpResponse, TestHttpRespond, TestHttpRequestState,
  TestHttpLifecycle, TestHttpRouter, TestContainerRegistry, TestNetTls,
  TestLogCore, TestLogFacade, TestEventWire, TestEventBus, TestEventIpc,
  TestBusCluster,
  TestConformance, TestServerSettings, TestTlsReactor, TestConfigStore, TestMiddleware, TestNetProtocol, TestHttpProtocol, TestNetWebSocketFrame, TestNetWebSocketMessage, TestNetWebSocket, TestHttpWebSocketUpgrade, TestHttpWebSocketReactor, TestNetWebSocketClient, TestNetWebSocketCompliance, TestNetTlsProtocol, TestHttpInterop, TestNetReactorCore, TestHttpUrl, TestTcpConnect, TestHttpClient, TestHttpExchange, TestHttpClientTls, TestNetTlsCert,
  { The Async Core's OWN suites, vendored with the library. These cover the
    11,000 lines we depend on most, which were previously verified only
    indirectly through code that wraps them. }
  TestAsyncScheduler, TestAsyncFuture, TestAsyncQueue, TestAsyncTimers,
  TestAsyncObservable, TestAsyncSubject, TestAsyncOperators, TestAsyncTime,
  TestAsyncContext, TestAsyncConcurrency, TestAsyncParity,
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
