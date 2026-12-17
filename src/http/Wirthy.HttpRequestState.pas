unit Wirthy.HttpRequestState;
{ Per-request lifecycle and service scopes, keyed by connection slot.

  EXTRACTION STEP 2 of docs/design/server-http-reactor-extraction-plan.md: the
  lifecycle stage machine and the two scope factories move out of TReactor. They
  owned three parallel per-slot arrays plus two configuration fields; all five
  live here now, so the reactor holds ONE object instead of five members.

  WHAT MOVES AND WHAT DOES NOT. The *orchestration* moves: who gets a lifecycle,
  when a stage is broadcast, when a scope is created and disposed. The container
  itself stays in src/container and knows nothing about HTTP - this unit only
  calls EnterScope/Dispose. The reactor still decides WHEN to call, which is what
  keeps this testable without a socket.

  THE INVARIANT IT EXISTS TO PROTECT: rsCompleted fires exactly once per
  request, on every path. FinishLifecycle is idempotent and the destructor is a
  backstop, so the invariant does not depend on every close path remembering.

  NIL IS THE COMMON CASE, ON PURPOSE. No observer means no TLifecycle is ever
  created (a TSubject owns a critical section, and the hot path should not pay
  for one to serve nobody). No container means no scope is ever created. Both
  paths cost one pointer per slot and nothing else. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.HttpLifecycle, Wirthy.ContainerRegistry;

type
  TRequestState = class
  private
    FLifecycles: array of TLifecycle;
    FRequestScopes: array of TServiceScope;
    FConnScopes: array of TServiceScope;
  public
    { Optional observer. NIL on the default path, which costs one Assigned test
      per transition and nothing else: the lifecycle is observability, never a
      participant in deciding what goes on the wire.

      MUST be set BEFORE Run: an observer attached mid-flight would miss stages
      for requests whose lifecycle was never created. }
    Observer: TStageObserver;
    { Optional container. When assigned, each request gets a scope and handlers
      may resolve services through TRequestContext. Nil keeps the no-DI path. }
    Container: TServiceContainer;

    constructor Create(ACount: Integer);
    destructor Destroy; override;

    { Create the slot's lifecycle if it has none. Per REQUEST, not per
      connection: TSubject is one-shot, so a lifecycle cannot serve two
      keep-alive requests and is freed at Finish instead of being reset. }
    function EnsureLifecycle(ASlot: Integer): TLifecycle;
    { Broadcast a stage if the slot still has a lifecycle. Null-safe so the
      default path costs one branch and a lifecycle is never a precondition for
      serving a request. }
    procedure AdvanceStage(ASlot: Integer; const AStage: TRequestStage);
    { Finish and release. Idempotent, so every close path can call it without
      checking first - which is what makes the completion invariant real. }
    procedure FinishLifecycle(ASlot: Integer);

    { The request scope for a slot, or nil. What a handler sees in its context. }
    function ScopeAt(ASlot: Integer): TServiceScope;
    { Create/dispose the request's service scope. Both null-safe and idempotent. }
    function EnsureScope(ASlot: Integer): TServiceScope;
    procedure FinishScope(ASlot: Integer);
    { The connection scope above the request's. Lazily created. }
    function EnsureConnScope(ASlot: Integer): TServiceScope;
    procedure FinishConnScope(ASlot: Integer);
  end;

implementation

constructor TRequestState.Create(ACount: Integer);
var
  I: Integer;
begin
  inherited Create;
  { One nil pointer per slot: 80 KB at 10,000 connections, and no objects at
    all until a request actually arrives. }
  SetLength(FLifecycles, ACount);
  SetLength(FRequestScopes, ACount);
  SetLength(FConnScopes, ACount);
  for I := 0 to ACount - 1 do
  begin
    FLifecycles[I] := nil;
    FRequestScopes[I] := nil;
    FConnScopes[I] := nil;
  end;
  Observer := nil;
  Container := nil;
end;

destructor TRequestState.Destroy;
var
  I: Integer;
begin
  { Last resort: a lifecycle still here means its slot never closed. Finishing
    and freeing it is the difference between a clean shutdown and a leak that the
    leak check blames on whatever test runs next. }
  for I := 0 to High(FLifecycles) do
    if FLifecycles[I] <> nil then
    begin
      FLifecycles[I].Finish;
      FLifecycles[I].Free;
      FLifecycles[I] := nil;
    end;
  { Same backstop for scopes: an undisposed scope leaks every service it adopted.
    Dispose is idempotent, so a scope already disposed at request completion is
    harmless here. }
  for I := 0 to High(FRequestScopes) do
    if FRequestScopes[I] <> nil then
    begin
      FRequestScopes[I].Dispose;
      FRequestScopes[I].Free;
      FRequestScopes[I] := nil;
    end;
  for I := 0 to High(FConnScopes) do
    if FConnScopes[I] <> nil then
    begin
      FConnScopes[I].Dispose;
      FConnScopes[I].Free;
      FConnScopes[I] := nil;
    end;
  inherited;
end;

function TRequestState.EnsureLifecycle(ASlot: Integer): TLifecycle;
begin
  Result := FLifecycles[ASlot];
  if Result <> nil then
    Exit;
  { NO OBSERVER, NO LIFECYCLE. A TLifecycle owns a TSubject, which owns a
    critical section, so creating one per request would put a mutex init and two
    allocations on the hot path to serve nobody. The completion invariant exists
    because an uncompleted subject leaks its subscribers; with no subscriber
    there is nothing to leak, so no object is the correct representation. }
  if not Assigned(Observer) then
    Exit(nil);

  Result := TLifecycle.Create;
  { Attach, not Subscribe: the lifecycle anchors the subscription so it lives
    exactly as long as the lifecycle does. }
  Result.Attach(Observer);
  FLifecycles[ASlot] := Result;
end;

procedure TRequestState.AdvanceStage(ASlot: Integer; const AStage: TRequestStage);
var
  L: TLifecycle;
begin
  L := FLifecycles[ASlot];
  if L = nil then
    Exit;
  L.Advance(AStage);
end;

procedure TRequestState.FinishLifecycle(ASlot: Integer);
var
  L: TLifecycle;
begin
  L := FLifecycles[ASlot];
  if L = nil then
    Exit;
  { Clear the slot BEFORE freeing: the terminal hook runs inside Finish, and a
    re-entrant call from it must not find a half-freed object. }
  FLifecycles[ASlot] := nil;
  L.Finish;
  L.Free;
end;

function TRequestState.ScopeAt(ASlot: Integer): TServiceScope;
begin
  Result := FRequestScopes[ASlot];
end;

function TRequestState.EnsureConnScope(ASlot: Integer): TServiceScope;
begin
  Result := FConnScopes[ASlot];
  if Result <> nil then
    Exit;
  if Container = nil then
    Exit(nil);
  { slConnection, parented to global. This is the middle of the chain. }
  Result := Container.EnterScope(slConnection);
  FConnScopes[ASlot] := Result;
end;

procedure TRequestState.FinishConnScope(ASlot: Integer);
var
  Sc: TServiceScope;
begin
  Sc := FConnScopes[ASlot];
  if Sc = nil then
    Exit;
  FConnScopes[ASlot] := nil;
  Sc.Dispose;
  Sc.Free;
end;

function TRequestState.EnsureScope(ASlot: Integer): TServiceScope;
var
  Conn: TServiceScope;
begin
  Result := FRequestScopes[ASlot];
  if Result <> nil then
    Exit;
  if Container = nil then
    Exit(nil);
  { THE CHAIN: global -> connection -> request. A request scope is parented to
    the CONNECTION scope, which is what lets a connection-lifetime service be
    resolved from a handler and shared by every request on this socket. Without
    this parent, resolving one would raise - by design, since a connection
    service with no connection above it has no correct lifetime. }
  Conn := EnsureConnScope(ASlot);
  Result := Container.EnterScope(slScoped, Conn);
  FRequestScopes[ASlot] := Result;
end;

procedure TRequestState.FinishScope(ASlot: Integer);
var
  Sc: TServiceScope;
begin
  Sc := FRequestScopes[ASlot];
  if Sc = nil then
    Exit;
  { Clear before disposing: a service Shutdown that resolves through the scope
    must not find a half-disposed one. }
  FRequestScopes[ASlot] := nil;
  Sc.Dispose;
  Sc.Free;
end;

end.
