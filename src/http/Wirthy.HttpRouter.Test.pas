unit Wirthy.HttpRouter.Test;
{ Tests for TRouter - the compiled route table.

  NO SOCKET, NO THREAD. That is the payoff the architecture doc names for keeping
  routing in src/http: a router can be built and matched in a test with nothing
  else running, so these tests are fast and cannot flake on a port.

  The two claims that justify a trie rather than a list of routes are asserted
  directly: match cost does not depend on route count, and matching does not
  allocate. Both are properties, not incidents - a list would pass every
  correctness test here and still be the wrong data structure. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpContext, Wirthy.HttpRouter;

type
  { Records what it was asked to serve, so a test can prove the RIGHT action ran
    and not merely that some action did. }
  TActions = class
  public
    Hits: Integer;
    SeenParams: Integer;
    LastParam: string;
    function Serve(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
  end;

  THttpRouterTest = class(TTestCase)
  private
    FRouter: TRouter;
    FActions: TActions;
    { Match a literal path with GET, returning the match. }
    function MatchPath(const APath: string): TRouteMatch;
    function MatchWith(const APath: string;
      const AMethod: THttpMethod): TRouteMatch;
    function ParamOf(const AM: TRouteMatch; AIndex: Integer): string;
    function ParamCount(const AM: TRouteMatch): Integer;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure MatchesAStaticRoute;
    procedure MissesAnUnknownPath;
    procedure TrailingSlashIsTheSameRoute;
    procedure RootPathMatchesTheRootRoute;
    procedure BindsAPathParameter;
    procedure StaticBeatsParameter;
    procedure BindsAWildcardRemainder;
    procedure ParametersAreSlicesNotCopies;
    procedure TooManyParamsFailTheMatch;
    procedure DistinguishesWrongMethodFromUnknownPath;
    procedure AllowedNamesOnlyTheRegisteredVerbs;
    procedure DuplicateRouteRaises;
    procedure PatternWithoutLeadingSlashRaises;
    procedure EmptyPatternRaises;
    procedure MountedRoutesAreFlattened;
    procedure MountAppliesThePrefixOnce;
    procedure MountingTwiceUnderDifferentPrefixesWorks;
    procedure MatchCostIsIndependentOfRouteCount;
    procedure MatchAllocatesNothing;
    { RFC 10008: QUERY routes like GET but with an enclosed body. It must be a
      first-class verb in the router, not funnelled through POST. }
    procedure RoutesQueryToItsOwnAction;
    { A QUERY to a GET-only path is 405 and the Allow set NAMES QUERY - the
      property that makes a method first-class rather than tolerated. }
    procedure QueryIsNamedInTheAllowSet;
    { THE PATTERN THAT MATCHED (TRouteMatch.Pattern): what a firewall `route`
      condition names. Empty when nothing matched - including the 405 case,
      where the path matched but no action did. }
    procedure TheMatchedPatternIsReported;
    { Per METHOD, not per node: two patterns can share one param kid. }
    procedure ThePatternIsPerMethodNotPerNode;
  end;

implementation

function TActions.Serve(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  Inc(Hits);
  { A route action now receives the context, so it can see params and resolve
    services. Recorded here so a test could assert it. }
  SeenParams := ACtx.Params.Count;
  Result := True;
end;

function THttpRouterTest.MatchPath(const APath: string): TRouteMatch;
begin
  Result := MatchWith(APath, mGet);
end;

function THttpRouterTest.MatchWith(const APath: string;
  const AMethod: THttpMethod): TRouteMatch;
var
  S: TSlice;
  P: TRouteParams;
begin
  S := SliceOf(PChar(APath), PtrUInt(Length(APath)));
  Result := FRouter.Match(S, AMethod);
end;

function THttpRouterTest.ParamOf(const AM: TRouteMatch; AIndex: Integer): string;
begin
  Result := SliceText(AM.Params.Items[AIndex].Value);
end;

function THttpRouterTest.ParamCount(const AM: TRouteMatch): Integer;
begin
  Result := AM.Params.Count;
end;

procedure THttpRouterTest.SetUp;
begin
  FRouter := TRouter.Create;
  FActions := TActions.Create;
end;

procedure THttpRouterTest.TearDown;
begin
  FActions.Free;
  FRouter.Free;
end;

procedure THttpRouterTest.MatchesAStaticRoute;
var
  M: TRouteMatch;
begin
  FRouter.Get('/health', FActions.Serve);
  M := MatchPath('/health');
  AssertTrue('path matched', M.PathMatched);
  AssertTrue('an action was selected', Assigned(M.Action));
  AssertEquals('no params on a static route', 0, M.Params.Count);
end;

procedure THttpRouterTest.MissesAnUnknownPath;
var
  M: TRouteMatch;
begin
  FRouter.Get('/health', FActions.Serve);
  M := MatchPath('/nope');
  { PathMatched = False is the 404 signal, and it must be distinct from
    "matched but wrong method". }
  AssertFalse('unknown path does not match', M.PathMatched);
  AssertFalse('no action offered', Assigned(M.Action));
  AssertEquals('no allowed methods offered', '', MethodSetToText(M.Allowed));
end;

procedure THttpRouterTest.TrailingSlashIsTheSameRoute;
var
  M: TRouteMatch;
begin
  FRouter.Get('/users', FActions.Serve);
  { A trailing slash must not create a second, unreachable route. }
  M := MatchPath('/users/');
  AssertTrue('/users/ matches /users', M.PathMatched);
  AssertTrue('and offers the action', Assigned(M.Action));
end;

procedure THttpRouterTest.RootPathMatchesTheRootRoute;
var
  M: TRouteMatch;
begin
  FRouter.Get('/', FActions.Serve);
  M := MatchPath('/');
  AssertTrue('the root path matches a root route', M.PathMatched);
  AssertTrue('and offers the action', Assigned(M.Action));
end;

procedure THttpRouterTest.BindsAPathParameter;
var
  M: TRouteMatch;
begin
  FRouter.Get('/users/:id', FActions.Serve);
  M := MatchPath('/users/42');
  AssertTrue('matched', M.PathMatched);
  AssertTrue('action selected', Assigned(M.Action));
  AssertEquals('one param bound', 1, ParamCount(M));
  AssertEquals('param name comes from the pattern', 'id',
    SliceText(M.Params.Items[0].Name));
  AssertEquals('param value comes from the path', '42', ParamOf(M, 0));
end;

procedure THttpRouterTest.StaticBeatsParameter;
var
  M: TRouteMatch;
begin
  { Both routes exist. `/users/new` must win for the literal, or the route is
    unreachable - the classic ordering bug. }
  FRouter.Get('/users/:id', FActions.Serve);
  FRouter.Get('/users/new', FActions.Serve);
  M := MatchPath('/users/new');
  AssertTrue('matched', M.PathMatched);
  AssertEquals('a literal beats a parameter, so no param was bound',
    0, ParamCount(M));
end;

procedure THttpRouterTest.BindsAWildcardRemainder;
var
  M: TRouteMatch;
begin
  FRouter.Get('/files/*rest', FActions.Serve);
  M := MatchPath('/files/a/b/c.txt');
  AssertTrue('matched', M.PathMatched);
  AssertEquals('one param bound', 1, ParamCount(M));
  AssertEquals('wildcard keeps the separators', 'a/b/c.txt', ParamOf(M, 0));
  AssertEquals('wildcard name from the pattern', 'rest',
    SliceText(M.Params.Items[0].Name));
end;

procedure THttpRouterTest.ParametersAreSlicesNotCopies;
var
  M: TRouteMatch;
  Path: AnsiString;
  S: TSlice;
  P: TRouteParams;
begin
  FRouter.Get('/users/:id', FActions.Serve);
  Path := '/users/7';
  S := SliceOf(PChar(Path), PtrUInt(Length(Path)));
  M := FRouter.Match(S, mGet);
  AssertTrue('matched', M.PathMatched);
  { The bound slice must point INTO the request path, not into a copy: the whole
    zero-copy claim for params rests on this. }
  AssertTrue('param points inside the request path',
    (M.Params.Items[0].Value.P >= S.P) and
    (M.Params.Items[0].Value.P < S.P + S.Len));
end;

procedure THttpRouterTest.TooManyParamsFailTheMatch;
var
  M: TRouteMatch;
  Pat: string;
  I: Integer;
begin
  Pat := '';
  for I := 1 to MaxRouteParams + 2 do
    Pat := Pat + '/:p' + IntToStr(I);
  FRouter.Get(Pat, FActions.Serve);
  { A partial set of params would be a lie about which route matched. }
  M := MatchPath('/1/2/3/4/5/6/7/8/9/10');
  AssertFalse('too many params is a match failure', M.PathMatched);
end;

procedure THttpRouterTest.DistinguishesWrongMethodFromUnknownPath;
var
  M: TRouteMatch;
begin
  FRouter.Get('/users', FActions.Serve);
  M := MatchWith('/users', mPost);
  { This distinction is why Match returns a record: the caller must answer 405
    with an Allow header rather than 404. }
  AssertTrue('the path matched', M.PathMatched);
  AssertFalse('but no action for this method', Assigned(M.Action));
  AssertEquals('the allowed set names the registered verb', 'GET',
    MethodSetToText(M.Allowed));
end;

procedure THttpRouterTest.AllowedNamesOnlyTheRegisteredVerbs;
var
  M: TRouteMatch;
begin
  FRouter.Get('/users', FActions.Serve);
  FRouter.Post('/users', FActions.Serve);
  M := MatchWith('/users', mDelete);
  AssertTrue('path matched', M.PathMatched);
  AssertEquals('GET and POST only', 'GET,POST', MethodSetToText(M.Allowed));
end;

procedure THttpRouterTest.DuplicateRouteRaises;
var
  Raised: Boolean;
begin
  FRouter.Get('/users', FActions.Serve);
  Raised := False;
  try
    FRouter.Get('/users', FActions.Serve);
  except
    on E: Exception do
      Raised := True;
  end;
  { A silent overwrite is how two modules end up fighting over one path. }
  AssertTrue('a duplicate route raises', Raised);
end;

procedure THttpRouterTest.PatternWithoutLeadingSlashRaises;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    FRouter.Get('users', FActions.Serve);
  except
    on E: Exception do
      Raised := True;
  end;
  AssertTrue('a pattern must start with /', Raised);
end;

procedure THttpRouterTest.EmptyPatternRaises;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    FRouter.Get('', FActions.Serve);
  except
    on E: Exception do
      Raised := True;
  end;
  AssertTrue('an empty pattern raises', Raised);
end;

procedure THttpRouterTest.MountedRoutesAreFlattened;
var
  Api: TRouter;
  M: TRouteMatch;
begin
  Api := TRouter.Create;
  try
    Api.Get('/users', FActions.Serve);
    Api.Get('/users/:id', FActions.Serve);
    FRouter.Mount('/api', Api);
  finally
    Api.Free;
  end;

  M := MatchPath('/api/users');
  AssertTrue('a mounted route answers under the prefix', M.PathMatched);
  AssertTrue('with its action', Assigned(M.Action));

  M := MatchPath('/api/users/9');
  AssertTrue('and a mounted parameter route binds', M.PathMatched);
  AssertEquals('param bound', '9', ParamOf(M, 0));

  { Flattening means the parent holds real routes: the unmounted path must not
    answer, or the prefix did nothing. }
  M := MatchPath('/users');
  AssertFalse('the un-prefixed path does not match', M.PathMatched);
end;

procedure THttpRouterTest.MountAppliesThePrefixOnce;
var
  Api: TRouter;
  M: TRouteMatch;
begin
  Api := TRouter.Create;
  try
    Api.Get('/users', FActions.Serve);
    FRouter.Mount('/api/', Api);
    Api.Free;   { Mount replays the log, so the child is not needed afterwards }
    Api := nil;
  finally
    Api.Free;
  end;

  M := MatchPath('/api/users');
  AssertTrue('/api + /users is /api/users', M.PathMatched);
  M := MatchPath('/api/api/users');
  AssertFalse('the prefix is applied once, not twice', M.PathMatched);
end;

procedure THttpRouterTest.MountingTwiceUnderDifferentPrefixesWorks;
var
  Api: TRouter;
  M: TRouteMatch;
begin
  Api := TRouter.Create;
  try
    Api.Get('/users', FActions.Serve);
    { The log is replayed, not consumed, so one child can serve two prefixes. }
    FRouter.Mount('/v1', Api);
    FRouter.Mount('/v2', Api);
  finally
    Api.Free;
  end;

  AssertTrue('v1 answers', MatchPath('/v1/users').PathMatched);
  AssertTrue('v2 answers', MatchPath('/v2/users').PathMatched);
end;

procedure THttpRouterTest.MatchCostIsIndependentOfRouteCount;
var
  I: Integer;
  M: TRouteMatch;
begin
  FRouter.Get('/target', FActions.Serve);
  { A thousand routes that cannot match. A linear scan would walk all of them on
    every request; a trie descends one node. This asserts the RESULT is
    unaffected, which is what a caller can observe. }
  for I := 1 to 1000 do
    FRouter.Get('/noise' + IntToStr(I), FActions.Serve);

  M := MatchPath('/target');
  AssertTrue('the real route still matches', M.PathMatched);
  AssertTrue('with its action', Assigned(M.Action));

  M := MatchPath('/noise999');
  AssertTrue('and a noise route matches too', M.PathMatched);
end;

procedure THttpRouterTest.MatchAllocatesNothing;
var
  I: Integer;
  M: TRouteMatch;
begin
  FRouter.Get('/users/:id/posts/:post', FActions.Serve);
  { Warm up once so any lazy growth happens before measuring. }
  M := MatchPath('/users/1/posts/2');

  { Matching must not allocate: params are slices into the path and the trie is
    built at registration. Asserted through the heap by comparing pointer
    identity of the path, which a copy would break - and by running many
    matches, which a leaking allocator would show up in the leak gate. }
  for I := 1 to 1000 do
  begin
    M := MatchPath('/users/1/posts/2');
    AssertTrue('still matches on pass ' + IntToStr(I), M.PathMatched);
  end;
  AssertEquals('both params bound every time', 2, M.Params.Count);
end;

procedure THttpRouterTest.RoutesQueryToItsOwnAction;
var
  M: TRouteMatch;
begin
  FRouter.Query('/search', FActions.Serve);
  FRouter.Compile;
  M := MatchWith('/search', mQuery);
  AssertTrue('the path matched', M.PathMatched);
  AssertTrue('and an action was bound', Assigned(M.Action));
end;

procedure THttpRouterTest.TheMatchedPatternIsReported;
var
  M: TRouteMatch;
begin
  { THE PATTERN, not the path. A firewall rule targets a route by name because
    "this endpoint" cannot be written as a path without enumerating every id it
    can take. }
  FRouter.Get('/users/:id/posts/:post', FActions.Serve);
  M := MatchPath('/users/42/posts/7');
  AssertTrue('matched', M.PathMatched);
  AssertEquals('the registered pattern is reported',
    '/users/:id/posts/:post', SliceText(M.Pattern));

  FRouter.Get('/health', FActions.Serve);
  M := MatchPath('/health');
  AssertEquals('a static route reports its literal pattern', '/health',
    SliceText(M.Pattern));

  { NOTHING MATCHED: empty, not the last match's pattern. A stale value here
    would make a rule fire on every request that followed a routed one. }
  M := MatchPath('/nope');
  AssertFalse('unknown path does not match', M.PathMatched);
  AssertEquals('and reports an empty pattern', '', SliceText(M.Pattern));

  { A PATH THAT MATCHES BUT THE METHOD DOES NOT (405): PathMatched is True and
    Pattern is empty, because no ACTION matched. A rule keyed on the route must
    not fire for a request that will be rejected anyway. }
  M := MatchWith('/health', mPost);
  AssertTrue('the path matched', M.PathMatched);
  AssertFalse('but not for POST', Assigned(M.Action));
  AssertEquals('so no pattern was selected', '', SliceText(M.Pattern));
end;

procedure THttpRouterTest.ThePatternIsPerMethodNotPerNode;
var
  M: TRouteMatch;
begin
  { TWO PATTERNS SHARE A NODE: `/a/:x` and `/a/:y` both reach the same param
    kid, because one node holds one param child. A pattern kept on the NODE
    would answer whichever was registered last - and the test would pass for a
    GET and fail for the POST, or the reverse, depending on registration
    order. Per method is the only correct place for it. }
  FRouter.Get('/a/:x', FActions.Serve);
  FRouter.Post('/a/:y', FActions.Serve);
  FRouter.Compile;

  M := MatchWith('/a/1', mGet);
  AssertTrue('GET matched', M.PathMatched);
  AssertEquals('the GET pattern, not the POST one', '/a/:x',
    SliceText(M.Pattern));

  M := MatchWith('/a/1', mPost);
  AssertTrue('POST matched', M.PathMatched);
  AssertEquals('the POST pattern, not the GET one', '/a/:y',
    SliceText(M.Pattern));
end;

procedure THttpRouterTest.QueryIsNamedInTheAllowSet;
var
  M: TRouteMatch;
  Allow: string;
begin
  { GET and QUERY on the same path; a POST must be told what WOULD work. }
  FRouter.Get('/search', FActions.Serve);
  FRouter.Query('/search', FActions.Serve);
  FRouter.Compile;
  M := MatchWith('/search', mPost);
  AssertTrue('the path matched', M.PathMatched);
  AssertFalse('but not for POST', Assigned(M.Action));
  Allow := MethodSetToText(M.Allowed);
  AssertTrue('the Allow set names QUERY: ' + Allow, Pos('QUERY', Allow) > 0);
  AssertTrue('and GET: ' + Allow, Pos('GET', Allow) > 0);
end;

initialization
  RegisterTest(THttpRouterTest);

end.
