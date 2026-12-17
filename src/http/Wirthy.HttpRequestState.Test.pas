unit Wirthy.HttpRequestState.Test;
{ Tests for HttpRequestState — the lifecycle stage machine and the two scope
  factories, with no reactor, no socket and no thread.

  EXTRACTION STEP 2. The load-bearing claims:
  - NO OBSERVER means NO LIFECYCLE. A TLifecycle owns a TSubject with a critical
    section, so the hot path must not build one to serve nobody.
  - rsCompleted fires EXACTLY ONCE per request: FinishLifecycle is idempotent,
    and the destructor is a backstop for a slot that never closed.
  - NO CONTAINER means NO SCOPE, and with one, the request scope is parented to
    the CONNECTION scope (global -> connection -> request), which is what makes a
    connection-lifetime service shareable across the requests on one socket. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.HttpLifecycle, Wirthy.ContainerRegistry, Wirthy.HttpRequestState;

type
  TObs = class
  private
    FCompletions: Integer;
    FLast: TRequestStage;
    FSawStages: Integer;
  public
    procedure Note(const AStage: TRequestStage);
    property Completions: Integer read FCompletions;
    property Last: TRequestStage read FLast;
    property SawStages: Integer read FSawStages;
  end;

  TDummyService = class(TService)
  end;

  THttpRequestStateTest = class(TTestCase)
  private
    FState: TRequestState;
    FObs: TObs;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure NoObserverMeansNoLifecycle;
    procedure AnObserverGetsTheStagesInOrder;
    procedure FinishIsIdempotentAndCompletesOnce;
    procedure NoContainerMeansNoScope;
    procedure TheRequestScopeIsParentedToTheConnectionScope;
    procedure FinishScopeClearsAndDisposes;
    procedure TheDestructorCompletesWhatTheOwnerForgot;
  end;

implementation

procedure TObs.Note(const AStage: TRequestStage);
begin
  Inc(FSawStages);
  FLast := AStage;
  if AStage = rsCompleted then
    Inc(FCompletions);
end;

procedure THttpRequestStateTest.SetUp;
begin
  FState := TRequestState.Create(8);
  FObs := TObs.Create;
end;

procedure THttpRequestStateTest.TearDown;
begin
  FState.Free;
  FObs.Free;
end;

procedure THttpRequestStateTest.NoObserverMeansNoLifecycle;
begin
  { Observer is nil: the hot path allocates nothing. }
  AssertTrue('no lifecycle', FState.EnsureLifecycle(0) = nil);
  AssertTrue('and still none on the second call', FState.EnsureLifecycle(0) = nil);

  { AdvanceStage and FinishLifecycle must be harmless with no lifecycle. }
  FState.AdvanceStage(0, rsReceived);
  FState.FinishLifecycle(0);
  AssertEquals('and nothing was broadcast', 0, FObs.SawStages);
end;

procedure THttpRequestStateTest.AnObserverGetsTheStagesInOrder;
var
  L: TLifecycle;
begin
  FState.Observer := FObs.Note;
  L := FState.EnsureLifecycle(0);
  AssertTrue('a lifecycle was created', L <> nil);
  AssertTrue('and it is the slot\u2019s', FState.EnsureLifecycle(0) = L);

  FState.AdvanceStage(0, rsReceived);
  FState.AdvanceStage(0, rsMatched);
  FState.AdvanceStage(0, rsHandling);
  AssertEquals('three stages seen', 3, FObs.SawStages);
  AssertEquals('the last is rsHandling', Ord(rsHandling), Ord(FObs.Last));
  AssertEquals('and not completed yet', 0, FObs.Completions);
end;

procedure THttpRequestStateTest.FinishIsIdempotentAndCompletesOnce;
begin
  FState.Observer := FObs.Note;
  FState.EnsureLifecycle(0);
  FState.AdvanceStage(0, rsReceived);

  FState.FinishLifecycle(0);
  AssertEquals('completed once', 1, FObs.Completions);

  { A second call - an error path running after a success path - must not
    complete again; the subject is one-shot and finishing twice would leak. }
  FState.FinishLifecycle(0);
  AssertEquals('still exactly once', 1, FObs.Completions);

  { A new request on the same slot gets a NEW lifecycle, not the finished one. }
  FState.EnsureLifecycle(0);
  FState.FinishLifecycle(0);
  AssertEquals('a fresh lifecycle completed too', 2, FObs.Completions);
end;

procedure THttpRequestStateTest.NoContainerMeansNoScope;
begin
  AssertTrue('no connection scope', FState.EnsureConnScope(0) = nil);
  AssertTrue('no request scope', FState.EnsureScope(0) = nil);
  AssertTrue('ScopeAt is nil', FState.ScopeAt(0) = nil);
  FState.FinishScope(0);
  FState.FinishConnScope(0);
end;

procedure THttpRequestStateTest.TheRequestScopeIsParentedToTheConnectionScope;
var
  C: TServiceContainer;
  Conn, Req: TServiceScope;
begin
  C := TServiceContainer.Create;
  try
    C.RegisterConstant('svc', TDummyService.Create);
    C.Boot;
    FState.Container := C;

    Conn := FState.EnsureConnScope(0);
    AssertTrue('a connection scope exists', Conn <> nil);
    AssertEquals('and it is a connection scope',
      Ord(slConnection), Ord(Conn.Kind));

    Req := FState.EnsureScope(0);
    AssertTrue('a request scope exists', Req <> nil);
    AssertTrue('and it is NOT the connection scope', Req <> Conn);
    AssertEquals('it is a scoped (request) scope', Ord(slScoped), Ord(Req.Kind));
    AssertTrue('whose parent is the connection scope', Req.Parent = Conn);
    AssertTrue('ScopeAt returns it', FState.ScopeAt(0) = Req);

    { Both are cached: a second ensure returns the same object. }
    AssertTrue('connection scope cached', FState.EnsureConnScope(0) = Conn);
    AssertTrue('request scope cached', FState.EnsureScope(0) = Req);
  finally
    FState.Container := nil;
    C.Free;
  end;
end;

procedure THttpRequestStateTest.FinishScopeClearsAndDisposes;
var
  C: TServiceContainer;
  Req: TServiceScope;
begin
  C := TServiceContainer.Create;
  try
    C.RegisterConstant('svc', TDummyService.Create);
    C.Boot;
    FState.Container := C;

    Req := FState.EnsureScope(0);
    AssertTrue('created', Req <> nil);
    FState.FinishScope(0);
    AssertTrue('cleared', FState.ScopeAt(0) = nil);
    { A second finish is a safe no-op. }
    FState.FinishScope(0);
    FState.FinishConnScope(0);
    AssertTrue('connection scope gone too', FState.EnsureConnScope(0) <> nil);
    FState.FinishConnScope(0);
  finally
    FState.Container := nil;
    C.Free;
  end;
end;

procedure THttpRequestStateTest.TheDestructorCompletesWhatTheOwnerForgot;
var
  S: TRequestState;
begin
  { A slot that never closed: the destructor is the backstop, and rsCompleted
    must still fire - an uncompleted subject leaks its subscribers. }
  S := TRequestState.Create(4);
  S.Observer := FObs.Note;
  S.EnsureLifecycle(1);
  S.AdvanceStage(1, rsReceived);
  S.Free;
  AssertEquals('completed by the destructor', 1, FObs.Completions);
end;

initialization
  RegisterTest(THttpRequestStateTest);
end.
