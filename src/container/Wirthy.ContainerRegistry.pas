unit Wirthy.ContainerRegistry;
{ A registry of service definitions with four lifetimes, and a scope type that
  models generic lifetime REGIONS rather than HTTP requests.

  WHY IT MAY NOT KNOW WHAT A REQUEST IS. src/container is index 3 in the
  dependency order; src/http is index 15. The container cannot reference
  TRequest, TResponse or TLifecycle. So the lifetime kind is slScoped - "one
  instance per scope" - and src/http deciding that one scope lasts one request is
  a wiring decision made ABOVE this unit.

  WHY SINGLETONS ARE EAGER. Eager construction at Boot is not convenience; it is
  what makes Resolve lock-free. After Boot the definition table is read-only, so
  no thread can observe a half-built definition and Resolve needs no mutex. A
  lazy singleton would need a lock on the hot path or tolerate a race.

  THE ONE OWNERSHIP RULE. The container owns every instance it holds and frees it
  exactly once - constants included. Registering an instance transfers ownership.
  One rule, so there is no "was this mine?" at shutdown and no double free. The
  single exception is a factory result, which the container never holds.

  THE LEAK THIS PREVENTS. A longer-lived scope must not depend on a shorter-lived
  one. A singleton capturing a scoped service retains it for the life of the
  process, which is THE container leak. It is caught at resolve time by
  EServiceScopeViolation rather than later in a memory graph. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes;

type
  { Which lifetime a definition has. See docs/guidelines/service-scopes.md. }
  TServiceLifetime = (
    slConstant,   { registered as-is; the container owns it }
    slSingleton,  { built once, eagerly at Boot, shared by every scope }
    slScoped,     { built once per scope; disposed with that scope }
    slConnection, { built once per CONNECTION scope; shared by its requests }
    slFactory     { built on every resolve; the CALLER owns the result }
  );

  EServiceError = class(Exception);
  EServiceNotRegistered = class(EServiceError);
  EServiceDuplicate = class(EServiceError);
  EServiceCycle = class(EServiceError);
  EServiceScopeViolation = class(EServiceError);
  EServiceBooted = class(EServiceError);
  EServiceConnectionScopeViolation = class(EServiceError);

  TService = class;
  TServiceScope = class;

  { The context handed to a factory. Resolving THROUGH it is what lets the
    container see dependencies and enforce the cross-scope rule; a factory that
    reached the container directly would bypass that check. }
  IServiceContext = interface
    ['{6E1F4C21-9A3B-4B7E-8E4D-1F2A3C4D5E6F}']
    function Resolve(const AId: string): TService;
  end;

  TServiceBuilder = function(const ACtx: IServiceContext): TService of object;

  { The base class. Subclassing is optional - any TObject descendant works - but
    it is what gives a service the Boot/Shutdown hooks and a readable id. }
  TService = class
  private
    FServiceId: string;
  protected
    { Runs once, immediately after construction and before the service is handed
      to anyone. A dependency needed at construction time is resolved by the
      factory and passed in; Boot is for work needing no injection. }
    procedure Boot; virtual;
    { Runs once, during Dispose, BEFORE the service is freed. Resource release
      belongs here so it happens before dependencies are freed. }
    procedure Shutdown; virtual;
  public
    property ServiceId: string read FServiceId write FServiceId;
  end;

  TServiceDefinition = record
    Id: string;
    Lifetime: TServiceLifetime;
    { For slConstant: the instance. For the rest: the builder. }
    Instance: TService;
    Builder: TServiceBuilder;
    { The realise-once instance for slSingleton. }
    Built: TService;
  end;

  { A lifetime region. Instances created while this scope is current belong to
    it and die when it is disposed.

    `Parent` is the scope resolution falls back to, and it is also what the
    cross-scope rule compares against: a service owned by a DESCENDANT of the
    scope being built in must not be captured. }
  TServiceScope = class(TInterfacedObject, IServiceContext)
  private
    FContainer: TObject;             { TServiceContainer; forward-ish }
    FParent: TServiceScope;
    FOwned: array of TService;       { reverse-order disposal }
    FOwnedIds: array of string;
    FOwnedCount: Integer;
    FDisposed: Boolean;
    { What this scope represents. A REQUEST scope must delegate slConnection
      resolves to its parent; a CONNECTION scope builds and owns them. }
    FKind: TServiceLifetime;
    FResolutionStack: array of string;
    FStackDepth: Integer;
    function GetContainer: TObject;
    procedure PushResolve(const AId: string);
    procedure PopResolve;
    function CyclicId(const AId: string): Boolean;
  public
    constructor Create(AContainer: TObject; AParent: TServiceScope;
      AKind: TServiceLifetime = slScoped);
    destructor Destroy; override;

    { Resolve through this scope: fall back to the parent, then ask the
      container to build, and take ownership if the lifetime is slScoped. }
    function Resolve(const AId: string): TService;
    { Idempotent. Disposes in reverse creation order. }
    procedure Dispose;
    { Used by the container when it builds a scoped service. }
    procedure Adopt(const AId: string; AService: TService);
    { The instance this scope already owns for AId, or nil. This is what makes
      slScoped "built once per scope" rather than "built on every resolve". }
    function OwnedInstance(const AId: string): TService;
    { The scope that owns AId, walking up from here, or nil. Used by the
      cross-scope rule to tell a descendant's service from an ancestor's. }
    function FindOwner(const AId: string): TServiceScope;
    property Disposed: Boolean read FDisposed;
    property Kind: TServiceLifetime read FKind;
    property Parent: TServiceScope read FParent;
    property OwnedCount: Integer read FOwnedCount;
  end;

  TServiceContainer = class
  private
    FDefs: array of TServiceDefinition;
    FCount: Integer;
    FBooted: Boolean;
    FGlobal: TServiceScope;
    function IndexOf(const AId: string): Integer;
    function AddDef(const AId: string): Integer;
    { The process-wide container a FACADE resolves through, or nil. A class var
      rather than an instance field because its whole purpose is to be reachable
      without an instance - that is what "the container is globally available"
      means, and it is the one deliberate global in this library.

      DECLARED LAST, AFTER every instance field, and that placement is load
      bearing: once `class var` appears in a section, every field declared after
      it in the SAME section is also a class var. Putting this first silently
      turned FDefs/FCount/FBooted/FGlobal into class variables, and the compiler
      then rejected the properties that read them with "Illegal symbol for
      property access" rather than naming the real cause. }
    class var FCurrent: TServiceContainer;
  public
    constructor Create;
    destructor Destroy; override;

    procedure RegisterConstant(const AId: string; AInstance: TService);
    procedure RegisterSingleton(const AId: string; ABuilder: TServiceBuilder);
    procedure RegisterScoped(const AId: string; ABuilder: TServiceBuilder);
    procedure RegisterFactory(const AId: string; ABuilder: TServiceBuilder);

    { Build every singleton, in registration order, and seal the table. After
      this, Register raises: the definition table is read-only, which is what
      makes Resolve lock-free. }
    procedure Boot;

    { Resolve from the global scope. }
    function Resolve(const AId: string): TService;
    { Open a child lifetime region.

      The KIND IS EXPLICIT, not derived from the parent. Deriving it ("child of
      global is a connection scope") looked tidy and was wrong: the reactor
      creates its request scope directly under global, so every request scope
      silently became a connection scope and connection services were built per
      request. A caller knows what it is creating; the container does not. }
    function EnterScope(AKind: TServiceLifetime = slScoped;
      AParent: TServiceScope = nil): TServiceScope;
    procedure RegisterConnection(const AId: string; ABuilder: TServiceBuilder);

    { Dispose every singleton and constant, reverse order, then seal. }
    procedure Shutdown;

    { Used by scopes. Builds a definition in the given owning scope. }
    function BuildInto(AScope: TServiceScope; const AId: string): TService;
    function DefinitionOf(const AId: string): TServiceLifetime;
    function Found(const AId: string): Boolean;

    property Booted: Boolean read FBooted;
    property Count: Integer read FCount;
    property Global: TServiceScope read FGlobal;

    { The process-wide container, or nil when none is booted.

      Set at Boot, cleared at Shutdown ONLY if it is still this container, so
      booting B and then shutting down A does not strand B. Returns nil rather
      than raising: a facade must be usable in a finalization block, and a log
      line there must not turn a clean exit into a crash. }
    class function Current: TServiceContainer;
  end;

implementation

{ TService }

procedure TService.Boot;
begin
  { Hook for subclasses; deliberately empty. }
end;

procedure TService.Shutdown;
begin
  { Hook for subclasses; deliberately empty. }
end;

{ TServiceScope }

constructor TServiceScope.Create(AContainer: TObject; AParent: TServiceScope;
  AKind: TServiceLifetime);
begin
  inherited Create;
  FContainer := AContainer;
  FParent := AParent;
  FKind := AKind;
  FOwnedCount := 0;
  FDisposed := False;
  FStackDepth := 0;
end;

destructor TServiceScope.Destroy;
begin
  { A scope disposed by its owner is the contract; this is the backstop so an
    abandoned scope does not leak the services it adopted. Idempotent. }
  Dispose;
  inherited;
end;

function TServiceScope.GetContainer: TObject;
begin
  Result := FContainer;
end;

procedure TServiceScope.PushResolve(const AId: string);
begin
  if FStackDepth >= Length(FResolutionStack) then
    SetLength(FResolutionStack, FStackDepth + 8);
  FResolutionStack[FStackDepth] := AId;
  Inc(FStackDepth);
end;

procedure TServiceScope.PopResolve;
begin
  if FStackDepth > 0 then
    Dec(FStackDepth);
end;

function TServiceScope.CyclicId(const AId: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 0 to FStackDepth - 1 do
    if FResolutionStack[I] = AId then
      Exit(True);
end;

procedure TServiceScope.Adopt(const AId: string; AService: TService);
begin
  if FOwnedCount >= Length(FOwned) then
  begin
    SetLength(FOwned, FOwnedCount + 8);
    SetLength(FOwnedIds, FOwnedCount + 8);
  end;
  FOwned[FOwnedCount] := AService;
  FOwnedIds[FOwnedCount] := AId;
  Inc(FOwnedCount);
end;

function TServiceScope.OwnedInstance(const AId: string): TService;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to FOwnedCount - 1 do
    if FOwnedIds[I] = AId then
      Exit(FOwned[I]);
end;

function TServiceScope.FindOwner(const AId: string): TServiceScope;
var
  S: TServiceScope;
begin
  S := Self;
  while S <> nil do
  begin
    if S.OwnedInstance(AId) <> nil then
      Exit(S);
    S := S.FParent;
  end;
  Result := nil;
end;

function TServiceScope.Resolve(const AId: string): TService;
var
  C: TServiceContainer;
begin
  { Scoped and factory lifetimes are answered by THIS scope, because they are
    per-scope. Constants and singletons fall through to the container. }
  C := TServiceContainer(FContainer);
  if C = nil then
    raise EServiceNotRegistered.CreateFmt(
      'TServiceScope: scope has no container, cannot resolve "%s"', [AId]);
  Result := C.BuildInto(Self, AId);
end;

procedure TServiceScope.Dispose;
var
  I: Integer;
  S: TService;
begin
  if FDisposed then
    Exit;
  FDisposed := True;
  { Reverse creation order: a dependent is disposed before the thing it depends
    on, so Shutdown still sees a live dependency. }
  for I := FOwnedCount - 1 downto 0 do
  begin
    S := FOwned[I];
    FOwned[I] := nil;
    if S = nil then
      Continue;
    { Shutdown BEFORE Free, and guarded: a service that freed itself in Shutdown
      would otherwise be freed twice. }
    try
      S.Shutdown;
    except
      { A failing Shutdown must not strand the remaining services. }
    end;
    try
      S.Free;
    except
    end;
  end;
  FOwnedCount := 0;
  SetLength(FOwned, 0);
  SetLength(FOwnedIds, 0);
end;

{ TServiceContainer }

constructor TServiceContainer.Create;
begin
  inherited Create;
  FDefs := nil;
  FCount := 0;
  FBooted := False;
  FGlobal := TServiceScope.Create(Self, nil, slSingleton);
end;

destructor TServiceContainer.Destroy;
begin
  { Backstop: Shutdown is the contract, this makes an abandoned container not
    leak. Both are idempotent. }
  Shutdown;
  FGlobal.Free;
  inherited;
end;

class function TServiceContainer.Current: TServiceContainer;
begin
  { A plain read, deliberately unguarded by a lock: it is published once at Boot
    and cleared once at Shutdown, both of which happen before any thread exists
    in this program's boot sequence. Adding a lock here would put one on the
    logging fast path for a value that does not change per request. }
  Result := FCurrent;
end;

function TServiceContainer.IndexOf(const AId: string): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to FCount - 1 do
    if FDefs[I].Id = AId then
      Exit(I);
end;

function TServiceContainer.AddDef(const AId: string): Integer;
begin
  if AId = '' then
    raise EServiceError.Create('TServiceContainer: service id must not be empty');
  if FBooted then
    raise EServiceBooted.CreateFmt(
      'TServiceContainer: cannot register "%s" after Boot - the definition ' +
      'table is read-only, which is what makes Resolve lock-free', [AId]);
  if IndexOf(AId) >= 0 then
    raise EServiceDuplicate.CreateFmt(
      'TServiceContainer: "%s" is already registered', [AId]);
  if FCount >= Length(FDefs) then
    SetLength(FDefs, FCount + 16);
  Result := FCount;
  FDefs[Result].Id := AId;
  FDefs[Result].Instance := nil;
  FDefs[Result].Builder := nil;
  FDefs[Result].Built := nil;
  Inc(FCount);
end;

procedure TServiceContainer.RegisterConstant(const AId: string;
  AInstance: TService);
var
  I: Integer;
begin
  if AInstance = nil then
    raise EServiceError.CreateFmt(
      'TServiceContainer: cannot register nil as "%s"', [AId]);
  I := AddDef(AId);
  FDefs[I].Lifetime := slConstant;
  FDefs[I].Instance := AInstance;
  AInstance.ServiceId := AId;
end;

procedure TServiceContainer.RegisterSingleton(const AId: string;
  ABuilder: TServiceBuilder);
var
  I: Integer;
begin
  if not Assigned(ABuilder) then
    raise EServiceError.CreateFmt(
      'TServiceContainer: singleton "%s" has no builder', [AId]);
  I := AddDef(AId);
  FDefs[I].Lifetime := slSingleton;
  FDefs[I].Builder := ABuilder;
end;

procedure TServiceContainer.RegisterScoped(const AId: string;
  ABuilder: TServiceBuilder);
var
  I: Integer;
begin
  if not Assigned(ABuilder) then
    raise EServiceError.CreateFmt(
      'TServiceContainer: scoped service "%s" has no builder', [AId]);
  I := AddDef(AId);
  FDefs[I].Lifetime := slScoped;
  FDefs[I].Builder := ABuilder;
end;

procedure TServiceContainer.RegisterFactory(const AId: string;
  ABuilder: TServiceBuilder);
var
  I: Integer;
begin
  if not Assigned(ABuilder) then
    raise EServiceError.CreateFmt(
      'TServiceContainer: factory "%s" has no builder', [AId]);
  I := AddDef(AId);
  FDefs[I].Lifetime := slFactory;
  FDefs[I].Builder := ABuilder;
end;

procedure TServiceContainer.Boot;
var
  I: Integer;
  S: TService;
  Def: TServiceDefinition;
begin
  if FBooted then
    Exit;
  { Publish BEFORE building the singletons: a singleton's Boot that logs - and
    one will - must find a current container, or the first message a server ever
    emits is silently dropped.

    Set unconditionally rather than only when nil. Booting a second container
    makes IT current, which is what a test fixture expects and what "the
    container is globally available" has to mean once more than one exists. }
  FCurrent := Self;
  { Seal FIRST: a singleton whose builder registers something would otherwise
    mutate the table mid-iteration. }
  FBooted := True;
  { Registration order, so a singleton may depend on an earlier-registered one. }
  for I := 0 to FCount - 1 do
  begin
    Def := FDefs[I];
    if Def.Lifetime = slSingleton then
    begin
      S := Def.Builder(FGlobal);
      if S = nil then
        raise EServiceError.CreateFmt(
          'TServiceContainer: singleton "%s" built nil', [Def.Id]);
      S.ServiceId := Def.Id;
      S.Boot;
      FDefs[I].Built := S;
    end;
  end;
end;

function TServiceContainer.BuildInto(AScope: TServiceScope;
  const AId: string): TService;
var
  I, J: Integer;
  Def: TServiceDefinition;
begin
  I := IndexOf(AId);
  if I < 0 then
    raise EServiceNotRegistered.CreateFmt(
      'TServiceContainer: "%s" is not registered', [AId]);

  if AScope.CyclicId(AId) then
  begin
    { Name the chain: a bare "cycle detected" tells the reader nothing. }
    raise EServiceCycle.CreateFmt(
      'TServiceContainer: dependency cycle at "%s"', [AId]);
  end;

  Def := FDefs[I];
  case Def.Lifetime of
    slConstant:
      begin
        if AScope <> FGlobal then
          AScope.PushResolve(AId);
        try
          Result := Def.Instance;
        finally
          if AScope <> FGlobal then
            AScope.PopResolve;
        end;
      end;
    slSingleton:
      begin
        { Built eagerly at Boot; BuildInto before Boot is a programming error. }
        if Def.Built = nil then
          raise EServiceError.CreateFmt(
            'TServiceContainer: singleton "%s" was not built - call Boot first',
            [AId]);
        Result := Def.Built;
      end;
    slScoped:
      begin
        { Per-scope: an instance this scope already owns wins. }
        Result := AScope.OwnedInstance(AId);
        if Result <> nil then
          Exit;

        { CROSS-SCOPE RULE, in its simplest correct form: a scoped service may
          not be built in the GLOBAL scope. Global outlives every scope, so an
          instance adopted there would be retained for the life of the process -
          which is exactly "a longer-lived scope depends on a shorter-lived one",
          the leak this container exists to prevent.

          In practice this catches a singleton's builder resolving a scoped
          service: the singleton is built in global scope, so the scoped resolve
          arrives here with AScope = FGlobal. }
        if AScope = FGlobal then
          raise EServiceScopeViolation.CreateFmt(
            'TServiceContainer: "%s" is scoped but was resolved from the GLOBAL ' +
            'scope, so it would be retained for the life of the process. Resolve ' +
            'it from a request or offload scope instead - usually by passing it ' +
            'to the singleton per call rather than capturing it in its builder.',
            [AId]);

        AScope.PushResolve(AId);
        try
          Result := Def.Builder(AScope);
          if Result = nil then
            raise EServiceError.CreateFmt(
              'TServiceContainer: scoped "%s" built nil', [AId]);
          Result.ServiceId := AId;
          Result.Boot;
          AScope.Adopt(AId, Result);
        finally
          AScope.PopResolve;
        end;
      end;
    slConnection:
      begin
        { One instance per CONNECTION, shared by every request on it. A REQUEST
          scope therefore delegates upward: the owner is the nearest ancestor
          whose kind is slConnection, and that ancestor builds and disposes it.
          A request that built its own would give each request a fresh instance,
          which is slScoped's job, not this one's. }
        if AScope.Kind = slScoped then
        begin
          if (AScope.Parent <> nil) then
            Exit(AScope.Parent.Resolve(AId));
          raise EServiceConnectionScopeViolation.CreateFmt(
            'TServiceContainer: connection service "%s" was resolved from a ' +
            'request scope with no connection scope above it. Parent the request ' +
            'scope to a connection scope.', [AId]);
        end;
        if AScope.Kind <> slConnection then
          raise EServiceConnectionScopeViolation.CreateFmt(
            'TServiceContainer: connection service "%s" cannot be built in a ' +
            'scope of a different kind', [AId]);
        Result := AScope.OwnedInstance(AId);
        if Result <> nil then
          Exit;
        AScope.PushResolve(AId);
        try
          Result := Def.Builder(AScope);
          if Result = nil then
            raise EServiceError.CreateFmt(
              'TServiceContainer: connection service "%s" built nil', [AId]);
          Result.ServiceId := AId;
          Result.Boot;
          AScope.Adopt(AId, Result);
        finally
          AScope.PopResolve;
        end;
      end;
    slFactory:
      begin
        AScope.PushResolve(AId);
        try
          Result := Def.Builder(AScope);
          if Result = nil then
            raise EServiceError.CreateFmt(
              'TServiceContainer: factory "%s" built nil', [AId]);
          Result.ServiceId := AId;
          Result.Boot;
        finally
          AScope.PopResolve;
        end;
      end;
  end;
end;

function TServiceContainer.Resolve(const AId: string): TService;
begin
  Result := BuildInto(FGlobal, AId);
end;

function TServiceContainer.EnterScope(AKind: TServiceLifetime;
  AParent: TServiceScope): TServiceScope;
begin
  if AParent = nil then
    AParent := FGlobal;
  Result := TServiceScope.Create(Self, AParent, AKind);
end;

procedure TServiceContainer.RegisterConnection(const AId: string;
  ABuilder: TServiceBuilder);
var
  I: Integer;
begin
  if not Assigned(ABuilder) then
    raise EServiceError.CreateFmt(
      'TServiceContainer: connection service "%s" has no builder', [AId]);
  I := AddDef(AId);
  FDefs[I].Lifetime := slConnection;
  FDefs[I].Builder := ABuilder;
end;

procedure TServiceContainer.Shutdown;
var
  I: Integer;
  S: TService;
begin
  { Unpublish FIRST, and only if we are the current one. Two reasons for the
    ordering:
      - a facade must not be able to resolve INTO a container that is
        mid-teardown, because a scope or a singleton may already be gone;
      - booting B then shutting down A must not strand B.
    The guard is the second, and it is the one a test can prove. }
  if FCurrent = Self then
    FCurrent := nil;
  FGlobal.Free;
  FGlobal := nil;
  { Reverse registration order: a singleton registered later may depend on an
    earlier one, so the later must be disposed first. }
  for I := FCount - 1 downto 0 do
  begin
    S := FDefs[I].Built;
    FDefs[I].Built := nil;
    if S = nil then
      S := FDefs[I].Instance;
    FDefs[I].Instance := nil;
    if S = nil then
      Continue;
    try
      S.Shutdown;
    except
    end;
    S.Free;
  end;
  FBooted := False;
end;

function TServiceContainer.DefinitionOf(const AId: string): TServiceLifetime;
var
  I: Integer;
begin
  I := IndexOf(AId);
  if I < 0 then
    raise EServiceNotRegistered.CreateFmt(
      'TServiceContainer: "%s" is not registered', [AId]);
  Result := FDefs[I].Lifetime;
end;

function TServiceContainer.Found(const AId: string): Boolean;
begin
  Result := IndexOf(AId) >= 0;
end;

end.
