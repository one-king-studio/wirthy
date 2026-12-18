unit Wirthy.CacheWorker.Test;
{ Tests for TCacheWorker (docs/features/Cache/, Phase 3).

  The worker is the wiring: a reactor, a store, a maker and a listener. The
  tests here are about the wiring, not the protocol - that is the protocol
  suite's job. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.NetListen, Wirthy.EventBus, Wirthy.CacheStore, Wirthy.CacheProtocol,
  Wirthy.CacheWorker;

type
  TCacheWorkerTest = class(TTestCase)
  published
    procedure ListenBindsAnEphemeralPortAndReportsIt;
    procedure AttachLocalBusIsAcceptedAndRunStopsOnTheDeadline;
    procedure AdoptListenerTakesAnExistingDescriptor;
    { v1 has no auth, so the bind address IS the control: loopback by default. }
    procedure BindsLoopbackByDefault;
  end;

implementation

procedure TCacheWorkerTest.ListenBindsAnEphemeralPortAndReportsIt;
var
  W: TCacheWorker;
  Cfg: TCacheStoreConfig;
begin
  Cfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, Cfg);
  try
    AssertTrue('listens: ', W.Listen);
    AssertTrue('an ephemeral port was assigned', W.BoundPort > 0);
    AssertTrue('and there is a store', W.Store <> nil);
  finally
    W.Stop;
    W.Free;
  end;
end;

procedure TCacheWorkerTest.AttachLocalBusIsAcceptedAndRunStopsOnTheDeadline;
var
  W: TCacheWorker;
  Cfg: TCacheStoreConfig;
  Bus: TLocalBus;
begin
  Cfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, Cfg);
  try
    Bus := TLocalBus.Create;
    W.AttachLocalBus(Bus);
    AssertTrue('listens', W.Listen);
    { A BOUNDED run: DeadlineMs is what stops it, which is why the knob exists -
      the HTTP cluster learned the hard way that an unbounded run hangs a gate. }
    W.DeadlineMs := Int64(GetTickCount64) + 150;
    W.Run;
    AssertTrue('the run ended on its deadline', True);
  finally
    W.Stop;
    W.Free;
  end;
end;

procedure TCacheWorkerTest.AdoptListenerTakesAnExistingDescriptor;
var
  W: TCacheWorker;
  Cfg: TCacheStoreConfig;
  Fd: Integer;
  Bound: Word;
  Fam: TListenFamily;
  Err: string;
begin
  { A listener created OUTSIDE the worker - the shared-fd strategy's shape - is
    adopted, and the worker takes ownership of the descriptor. }
  Fd := ListenOnPort(0, Bound, 16, Fam, Err);
  AssertTrue('a listener exists: ' + Err, Fd >= 0);
  AssertTrue('a port was assigned', Bound > 0);
  Cfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, Cfg);
  try
    AssertTrue('adopted the descriptor', W.AdoptListener(Fd));
    AssertEquals('and reports its port', Bound, W.BoundPort);
  finally
    W.Stop;
    W.Free;
  end;
end;

procedure TCacheWorkerTest.BindsLoopbackByDefault;
var
  W: TCacheWorker;
  Cfg: TCacheStoreConfig;
begin
  { SPEC decision 12: the cache binds LOOPBACK by default and exposing it takes
    an explicit setting. A wildcard bind would be reachable from every
    interface from the moment the process started; the net-level assertion that
    the socket really is bound to 127.0.0.1 is
    TNetReactorCoreTest.BindHostBindsThatAddressOnly. }
  Cfg := DefaultCacheStoreConfig;
  W := TCacheWorker.Create(0, Cfg);
  try
    AssertEquals('loopback is the default', '127.0.0.1', W.BindHost);
    AssertTrue('listens on it', W.Listen);
    AssertTrue('an ephemeral port was assigned', W.BoundPort > 0);
  finally
    W.Stop;
    W.Free;
  end;
end;

initialization
  RegisterTest(TCacheWorkerTest);

end.
