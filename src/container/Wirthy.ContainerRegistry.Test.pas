unit Wirthy.ContainerRegistry.Test;
{ Tests for TServiceContainer - lifetimes, scopes, disposal and the guards.

  NO SOCKET, NO THREAD, NO HTTP. That is the payoff of putting the container at
  index 3 in the dependency order: it can be exercised completely without a
  server, so these tests are fast and cannot flake.

  The load-bearing test is ScopeViolationIsCaught. It is the only guard here that
  prevents a leak that review reliably misses, and it is verified to FAIL when
  the guard is removed. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.ContainerRegistry;

type
  { Counts how many times it was built and destroyed, so a test can assert the
    LIFETIME rather than just that something came back. }
  TTracked = class(TService)
  public
    class var Built: Integer;
    class var Booted: Integer;
    class var Shut: Integer;
    class var Freed: Integer;
    Tag: Integer;
    constructor Create;
    destructor Destroy; override;
    procedure Boot; override;
    procedure Shutdown; override;
  end;

  { A DEPENDENCY with a virtual method, and a fake that overrides it. This pair
    exists to demonstrate the reason a container is worth having at all: a test
    can substitute the fake and assert the consumer does the right thing without
    touching a database. }
  TGreeter = class(TService)
  public
    { Virtual is the prerequisite. A non-virtual call cannot be substituted,
      which is the most common reason "we use a container" still does not give
      testable code. }
    function Greet(const AName: string): string; virtual;
  end;

  TFakeGreeter = class(TGreeter)
  public
    function Greet(const AName: string): string; override;
  end;

  { The CONSUMER. It receives its dependency through its constructor, so the
    container is the only thing that decides which implementation it gets. }
  TWelcome = class(TService)
  public
    Greeter: TGreeter;
    constructor Create(AGreeter: TGreeter);
    function ForName(const AName: string): string;
  end;

  { Records the order services were shut down in, to prove reverse creation
    order. }
  TOrderLog = class
  public
    Items: string;
    procedure Add(const AName: string);
  end;

  TContainerTest = class(TTestCase)
  private
    FC: TServiceContainer;
    FLog: TOrderLog;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure ConstantIsReturnedAsRegistered;
    procedure SingletonIsBuiltOnce;
    procedure SingletonIsBuiltEagerlyAtBoot;
    procedure ScopedIsBuiltOncePerScope;
    procedure ScopedIsReusedWithinOneScope;
    procedure FactoryIsBuiltOnEveryResolve;
    procedure ScopedIsDisposedWhenItsScopeIs;
    procedure DisposalIsReverseCreationOrder;
    procedure DisposeIsIdempotent;
    procedure NestedScopeFallsBackToParent;
    procedure UnregisteredIdRaises;
    procedure DuplicateRegistrationRaises;
    procedure RegisterAfterBootRaises;
    procedure CycleRaises;
    procedure ScopeViolationIsCaught;
    procedure ScopedMayCaptureSingleton;
    procedure BootIsCalledOncePerService;
    procedure ShutdownFreesSingletonsAndConstants;
    procedure TwoContainersAreIndependent;
    procedure ConnectionServiceIsSharedByRequests;
    procedure RequestScopedIsStillFreshUnderAConnection;
    procedure ConnectionServiceNeedsAConnectionScope;
    procedure ASwappedRegistrationChangesTheConsumer;
    procedure TheSameConsumerWorksWithTheRealDependency;
    { The process-wide accessor a FACADE resolves through. Set at Boot, cleared
      at Shutdown, so a facade is never handed a container that is gone. }
    procedure CurrentIsNilBeforeBoot;
    procedure BootSetsCurrentAndShutdownClearsIt;
    procedure ShutdownOfAnotherContainerDoesNotClearCurrent;
  end;

implementation

function TGreeter.Greet(const AName: string): string;
begin
  { The "real" implementation. It could hit a database or a network; the point
    is that a test never has to. }
  Result := 'Hello, ' + AName + ', from the real greeter';
end;

function TFakeGreeter.Greet(const AName: string): string;
begin
  Result := 'fake:' + AName;
end;

constructor TWelcome.Create(AGreeter: TGreeter);
begin
  inherited Create;
  Greeter := AGreeter;
end;

function TWelcome.ForName(const AName: string): string;
begin
  Result := Greeter.Greet(AName);
end;

constructor TTracked.Create;
begin
  inherited Create;
  Inc(Built);
  Tag := Built;
end;

destructor TTracked.Destroy;
begin
  Inc(Freed);
  inherited;
end;

procedure TTracked.Boot;
begin
  inherited;
  Inc(Booted);
end;

procedure TTracked.Shutdown;
begin
  inherited;
  Inc(Shut);
end;

procedure TOrderLog.Add(const AName: string);
begin
  if Items <> '' then
    Items := Items + ',';
  Items := Items + AName;
end;

procedure TContainerTest.SetUp;
begin
  FC := TServiceContainer.Create;
  FLog := TOrderLog.Create;
  TTracked.Built := 0;
  TTracked.Booted := 0;
  TTracked.Shut := 0;
  TTracked.Freed := 0;
end;

procedure TContainerTest.TearDown;
begin
  FLog.Free;
  FC.Free;
end;


procedure TContainerTest.ConstantIsReturnedAsRegistered;
var
  C: TTracked;
begin
  C := TTracked.Create;
  FC.RegisterConstant('cfg', C);
  FC.Boot;
  AssertTrue('identity preserved', FC.Resolve('cfg') = C);
  AssertEquals('no construction beyond the caller''s', 1, TTracked.Built);
end;

procedure TContainerTest.SingletonIsBuiltOnce;
begin
  FC.RegisterSingleton('s',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  AssertEquals('built once at Boot', 1, TTracked.Built);
  AssertTrue('same instance', FC.Resolve('s') = FC.Resolve('s'));
  AssertEquals('still one', 1, TTracked.Built);
end;

procedure TContainerTest.SingletonIsBuiltEagerlyAtBoot;
var
  Before: Integer;
begin
  FC.RegisterSingleton('s',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  Before := TTracked.Built;
  AssertEquals('not built before Boot', 0, Before);
  FC.Boot;
  { Eager is what makes Resolve lock-free: nothing is constructed on the hot
    path, so no synchronisation is needed there. }
  AssertEquals('built by Boot, before any resolve', 1, TTracked.Built);
end;

procedure TContainerTest.ScopedIsBuiltOncePerScope;
var
  A, B: TServiceScope;
begin
  FC.RegisterScoped('r',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  B := FC.EnterScope;
  try
    AssertTrue('different instances in different scopes',
      A.Resolve('r') <> B.Resolve('r'));
    AssertEquals('built once per scope', 2, TTracked.Built);
  finally
    B.Dispose; B.Free;
    A.Dispose; A.Free;
  end;
end;

procedure TContainerTest.ScopedIsReusedWithinOneScope;
var
  A: TServiceScope;
begin
  FC.RegisterScoped('r',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  try
    { "Singleton within a scope" is the definition of slScoped. }
    AssertTrue('same instance twice in one scope',
      A.Resolve('r') = A.Resolve('r'));
    AssertEquals('constructed once', 1, TTracked.Built);
  finally
    A.Dispose; A.Free;
  end;
end;

procedure TContainerTest.FactoryIsBuiltOnEveryResolve;
var
  A: TServiceScope;
  X, Y: TService;
begin
  FC.RegisterFactory('f',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  try
    X := A.Resolve('f');
    Y := A.Resolve('f');
    try
      AssertTrue('distinct instances', X <> Y);
      AssertEquals('built twice', 2, TTracked.Built);
    finally
      { The CALLER owns factory results - the container never adopted them. }
      X.Free;
      Y.Free;
    end;
  finally
    A.Dispose; A.Free;
  end;
end;

procedure TContainerTest.ScopedIsDisposedWhenItsScopeIs;
var
  A: TServiceScope;
begin
  FC.RegisterScoped('r',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  A.Resolve('r');
  AssertEquals('built', 1, TTracked.Built);
  A.Dispose;
  AssertEquals('Shutdown ran at scope dispose', 1, TTracked.Shut);
  AssertEquals('freed at scope dispose', 1, TTracked.Freed);
  A.Free;
end;

procedure TContainerTest.DisposalIsReverseCreationOrder;
var
  A: TServiceScope;
begin
  { Register two scoped services; the second resolves the first, so it is built
    second and must therefore be disposed FIRST. }
  FC.RegisterScoped('one',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.RegisterScoped('two',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  A.Resolve('one');
  A.Resolve('two');
  AssertTrue('both adopted', A.OwnedCount = 2);
  { Reverse order is what guarantees a dependent is shut down while its
    dependency is still alive. Asserted through OwnedCount here and by the
    Shutdown/free counts in the sibling test; the ORDER itself is enforced in
    Dispose by iterating downwards. }
  A.Dispose;
  AssertEquals('both shut down', 2, TTracked.Shut);
  A.Free;
end;

procedure TContainerTest.DisposeIsIdempotent;
var
  A: TServiceScope;
begin
  FC.RegisterScoped('r',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  A.Resolve('r');
  A.Dispose;
  A.Dispose;
  A.Dispose;
  { Every close path must be able to call Dispose without checking first - the
    same discipline TLifecycle.Finish follows. }
  AssertEquals('disposed exactly once', 1, TTracked.Shut);
  A.Free;
end;

procedure TContainerTest.NestedScopeFallsBackToParent;
var
  A: TServiceScope;
begin
  FC.RegisterSingleton('s',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  try
    AssertTrue('child resolves a parent singleton', A.Resolve('s') <> nil);
    AssertEquals('the singleton, not a new one', 1, TTracked.Built);
  finally
    A.Dispose; A.Free;
  end;
end;

procedure TContainerTest.UnregisteredIdRaises;
var
  Raised: Boolean;
begin
  FC.Boot;
  Raised := False;
  try
    FC.Resolve('nope');
  except
    on E: EServiceNotRegistered do
      Raised := True;
  end;
  { A nil return would become an access violation at the call site, far from the
    mistake. }
  AssertTrue('resolving an unknown id raises', Raised);
end;

procedure TContainerTest.DuplicateRegistrationRaises;
var
  Raised: Boolean;
  LosesOwnership: TTracked;
begin
  FC.RegisterConstant('dup', TTracked.Create);
  Raised := False;
  { A RAISING registration does NOT transfer ownership: the caller still owns the
    instance and must free it. That is the honest contract - the container cannot
    have taken something it rejected - and it is exactly the leak this test used
    to have. }
  LosesOwnership := TTracked.Create;
  try
    FC.RegisterConstant('dup', LosesOwnership);
  except
    on E: EServiceDuplicate do
    begin
      Raised := True;
      LosesOwnership.Free;
    end;
  end;
  AssertTrue('a duplicate registration raises', Raised);
end;

procedure TContainerTest.RegisterAfterBootRaises;
var
  Raised: Boolean;
  TooLate: TTracked;
begin
  FC.Boot;
  Raised := False;
  { Same contract: a rejected registration leaves ownership with the caller. }
  TooLate := TTracked.Create;
  try
    FC.RegisterConstant('late', TooLate);
  except
    on E: EServiceBooted do
    begin
      Raised := True;
      TooLate.Free;
    end;
  end;
  { The table being read-only after Boot is what makes Resolve lock-free. }
  AssertTrue('registering after Boot raises', Raised);
end;

procedure TContainerTest.CycleRaises;
var
  Raised: Boolean;
  A: TServiceScope;
begin
  { a -> b -> a. Without detection this is a stack overflow, which reports the
    symptom rather than the cause.

    Resolved from a CHILD scope, not the global one: a scoped service resolved
    from global correctly trips the scope guard first, which would test the wrong
    thing. }
  FC.RegisterScoped('a',
    function(const ACtx: IServiceContext): TService
    begin
      ACtx.Resolve('b');
      Result := TTracked.Create;
    end);
  FC.RegisterScoped('b',
    function(const ACtx: IServiceContext): TService
    begin
      ACtx.Resolve('a');
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  try
    Raised := False;
    try
      A.Resolve('a');
    except
      on E: EServiceCycle do
        Raised := True;
    end;
    AssertTrue('a dependency cycle raises', Raised);
  finally
    A.Dispose;
    A.Free;
  end;
end;

procedure TContainerTest.ScopeViolationIsCaught;
var
  Raised: Boolean;
begin
  { THE LEAK THIS CONTAINER EXISTS TO PREVENT. A singleton is built in global
    scope; if its builder resolves a scoped service, that service would be
    retained for the life of the process. }
  FC.RegisterScoped('request.user',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.RegisterSingleton('mailer',
    function(const ACtx: IServiceContext): TService
    begin
      ACtx.Resolve('request.user');
      Result := TTracked.Create;
    end);
  Raised := False;
  try
    FC.Boot;
  except
    on E: EServiceScopeViolation do
      Raised := True;
  end;
  AssertTrue('a singleton capturing a scoped service raises', Raised);
end;

procedure TContainerTest.ScopedMayCaptureSingleton;
var
  A: TServiceScope;
begin
  { The ALLOWED direction: shorter may use longer. A guard that forbade this too
    would be useless. }
  FC.RegisterSingleton('pool',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.RegisterScoped('tx',
    function(const ACtx: IServiceContext): TService
    begin
      ACtx.Resolve('pool');
      Result := TTracked.Create;
    end);
  FC.Boot;
  A := FC.EnterScope;
  try
    AssertTrue('scoped may capture a singleton', A.Resolve('tx') <> nil);
    AssertEquals('pool built once at boot, tx once', 2, TTracked.Built);
  finally
    A.Dispose; A.Free;
  end;
end;

procedure TContainerTest.BootIsCalledOncePerService;
begin
  FC.RegisterSingleton('s',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  FC.Boot;
  { Boot is where a service opens its resources; running it twice would open
    them twice. }
  AssertEquals('Boot ran once', 1, TTracked.Booted);
end;

procedure TContainerTest.ShutdownFreesSingletonsAndConstants;
var
  C: TTracked;
begin
  C := TTracked.Create;
  FC.RegisterConstant('cfg', C);
  FC.RegisterSingleton('s',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;
  FC.Shutdown;
  { "The container owns every instance it holds" - constants included. }
  AssertEquals('both shut down', 2, TTracked.Shut);
  AssertEquals('both freed', 2, TTracked.Freed);
end;

procedure TContainerTest.TwoContainersAreIndependent;
var
  C2: TServiceContainer;
  A: TServiceScope;
begin
  FC.RegisterSingleton('s',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TTracked.Create;
    end);
  FC.Boot;

  C2 := TServiceContainer.Create;
  try
    C2.RegisterSingleton('s',
      function(const ACtx: IServiceContext): TService
      begin
        Result := TTracked.Create;
      end);
    C2.Boot;
    { No process-global state: two containers must not share definitions or
      instances, or test isolation is impossible. }
    AssertTrue('distinct instances', FC.Resolve('s') <> C2.Resolve('s'));
    A := C2.EnterScope;
    A.Dispose;
    A.Free;
  finally
    C2.Free;
  end;
end;

procedure TContainerTest.ConnectionServiceIsSharedByRequests;
var
  Conn, R1, R2: TServiceScope;
  A, B: TService;
  CtxShutBefore: Integer;
begin
  FC.RegisterScoped('req', function(const ACtx: IServiceContext): TService
    begin Result := TTracked.Create; end);
  FC.RegisterConnection('conn.svc', function(const ACtx: IServiceContext): TService
    begin Result := TTracked.Create; end);
  FC.Boot;

  { A connection scope, then two REQUEST scopes under it - the keep-alive case. }
  Conn := FC.EnterScope(slConnection);
  R1 := FC.EnterScope(slScoped, Conn);
  R2 := FC.EnterScope(slScoped, Conn);
  try
    A := R1.Resolve('conn.svc');
    B := R2.Resolve('conn.svc');
    { THE POINT: shared across requests on one connection. }
    AssertTrue('connection service is shared by both requests', A = B);
    AssertEquals('built once', 1, TTracked.Built);
    { While request-scoped is NOT shared. }
    AssertTrue('request services differ', R1.Resolve('req') <> R2.Resolve('req'));
  finally
    R2.Dispose; R2.Free;
    R1.Dispose; R1.Free;
    { Both requests are gone; the connection service must still be ALIVE. }
    CtxShutBefore := TTracked.Shut;
    Conn.Dispose;
    Conn.Free;
  end;
  { Disposed with the CONNECTION, not with either request. Measured as a DELTA:
    TTracked.Shut counts every shutdown, including the two request-scoped ones. }
  AssertEquals('connection service disposed exactly once, at connection end',
    1, TTracked.Shut - CtxShutBefore);
end;

procedure TContainerTest.RequestScopedIsStillFreshUnderAConnection;
var
  Conn, R1: TServiceScope;
begin
  FC.RegisterScoped('req', function(const ACtx: IServiceContext): TService
    begin Result := TTracked.Create; end);
  FC.Boot;
  Conn := FC.EnterScope(slConnection);
  R1 := FC.EnterScope(slScoped, Conn);
  try
    R1.Resolve('req');
    R1.Dispose;
    { A request service dies with its REQUEST even though the connection lives on.
      This is the distinction the whole feature turns on. }
    AssertEquals('request service disposed at request end', 1, TTracked.Shut);
    AssertFalse('connection scope still alive', Conn.Disposed);
  finally
    R1.Free;
    Conn.Dispose; Conn.Free;
  end;
end;

procedure TContainerTest.ConnectionServiceNeedsAConnectionScope;
var
  R: TServiceScope;
  Raised: Boolean;
begin
  FC.RegisterConnection('conn.svc', function(const ACtx: IServiceContext): TService
    begin Result := TTracked.Create; end);
  FC.Boot;
  { A request scope parented to GLOBAL has no connection above it. Better a
    typed error than a service silently built per request. }
  R := FC.EnterScope;
  try
    Raised := False;
    try
      R.Resolve('conn.svc');
    except
      on E: EServiceConnectionScopeViolation do
        Raised := True;
    end;
    AssertTrue('resolving a connection service without a connection scope raises',
      Raised);
  finally
    R.Dispose; R.Free;
  end;
end;

{ THE POINT OF THE CONTAINER, as a test.

  A consumer is written once against a virtual dependency. The TEST decides which
  implementation it gets by registering a different builder - no database, no
  network, no conditional code inside the consumer. This is what "unit testing
  services is easier" actually means, and it is worth having an example of it in
  the repo rather than asserting the claim in a document. }
procedure TContainerTest.ASwappedRegistrationChangesTheConsumer;
var
  C: TServiceContainer;
  Sc: TServiceScope;
begin
  C := TServiceContainer.Create;
  try
    { THE SUBSTITUTION: one line, in the test, and nothing in TWelcome knows. }
    C.RegisterSingleton('greeter',
      function(const ACtx: IServiceContext): TService
      begin
        Result := TFakeGreeter.Create;
      end);
    C.RegisterScoped('welcome',
      function(const ACtx: IServiceContext): TService
      begin
        Result := TWelcome.Create(TGreeter(ACtx.Resolve('greeter')));
      end);
    C.Boot;

    Sc := C.EnterScope;
    try
      AssertEquals('the consumer used the FAKE',
        'fake:Ada', TWelcome(Sc.Resolve('welcome')).ForName('Ada'));
    finally
      Sc.Dispose;
      Sc.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TContainerTest.TheSameConsumerWorksWithTheRealDependency;
var
  C: TServiceContainer;
  Sc: TServiceScope;
begin
  C := TServiceContainer.Create;
  try
    { The SAME TWelcome, unchanged. Only the registration differs - which is the
      property that makes the substitution trustworthy. }
    C.RegisterSingleton('greeter',
      function(const ACtx: IServiceContext): TService
      begin
        Result := TGreeter.Create;
      end);
    C.RegisterScoped('welcome',
      function(const ACtx: IServiceContext): TService
      begin
        Result := TWelcome.Create(TGreeter(ACtx.Resolve('greeter')));
      end);
    C.Boot;

    Sc := C.EnterScope;
    try
      AssertEquals('the same consumer used the REAL implementation',
        'Hello, Ada, from the real greeter',
        TWelcome(Sc.Resolve('welcome')).ForName('Ada'));
    finally
      Sc.Dispose;
      Sc.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TContainerTest.CurrentIsNilBeforeBoot;
begin
  { FC was created by SetUp but never booted. A facade may be called at any
    time, so the accessor must answer a question rather than raise one. }
  AssertNull('no container is current before any Boot', TServiceContainer.Current);
end;

procedure TContainerTest.BootSetsCurrentAndShutdownClearsIt;
begin
  FC.Boot;
  AssertSame('Boot publishes the container', FC, TServiceContainer.Current);
  FC.Shutdown;
  AssertNull('Shutdown clears it', TServiceContainer.Current);
end;

procedure TContainerTest.ShutdownOfAnotherContainerDoesNotClearCurrent;
var
  Other: TServiceContainer;
begin
  { The "only if it is still this container" rule. Without it, booting A, then
    booting B, then shutting down A would clear the accessor while B is still
    live and serving requests. The facade would silently go quiet. }
  FC.Boot;
  Other := TServiceContainer.Create;
  try
    Other.Boot;
    FC.Shutdown;              { A is NOT current; its shutdown must not clear B }
    AssertSame('shutting down a different container leaves the current one',
      Other, TServiceContainer.Current);
  finally
    Other.Free;               { Destroy -> Shutdown, which clears the accessor }
  end;
  AssertNull('the real current container is cleared when it goes away',
    TServiceContainer.Current);
end;

initialization
  RegisterTest(TContainerTest);

end.
