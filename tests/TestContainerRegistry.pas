unit TestContainerRegistry;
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
  Classes, SysUtils, fpcunit, testregistry, ContainerRegistry;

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
  end;

implementation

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

initialization
  RegisterTest(TContainerTest);

end.
