program routebench;
{ How long does one route match actually take?

  Measured through HTTP, routing is indistinguishable from noise at this route
  count, so end-to-end figures cannot answer "is routing fast". This calls Match
  in a tight loop instead, which is the only way to see the cost of the match
  itself and whether it stays flat as the table grows.

  Reports nanoseconds per match for tables of 7, 100, 1,000 and 10,000 routes. }

{$mode delphi}{$H+}

uses
  {$ifdef unix}cthreads, cwstring, BaseUnix,{$endif}
  SysUtils, Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpContext,
  Wirthy.HttpRouter;

type
  TNoop = class
  public
    { TRouteAction takes the request context: that is what lets a routed handler
      use DI and the matched path params. This benchmark never runs it, but the
      route table's type is the 3-argument one. }
    function Serve(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
  end;

function TNoop.Serve(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  Result := True;
end;

function TimeMatch(ARouter: TRouter; const APath: string;
  AIterations: Integer): Double;
var
  S: TSlice;
  M: TRouteMatch;
  I: Integer;
  Start, Stop_: Int64;
begin
  S := SliceOf(PChar(APath), PtrUInt(Length(APath)));
  { One match first, so first-call effects are not in the measurement. }
  M := ARouter.Match(S, mGet);
  if not M.PathMatched then
    raise Exception.Create('benchmark path does not match: ' + APath);

  Start := Int64(GetTickCount64);
  for I := 1 to AIterations do
    M := ARouter.Match(S, mGet);
  Stop_ := Int64(GetTickCount64);

  { Guard against the optimiser removing the loop entirely. }
  if not M.PathMatched then
    WriteLn('unreachable');
  Result := (Stop_ - Start) * 1000000.0 / AIterations;   { ms -> ns }
end;

procedure Run(const ALabel, APath: string; ARouteCount: Integer);
var
  R: TRouter;
  A: TNoop;
  I: Integer;
  Ns: Double;
begin
  A := TNoop.Create;
  R := TRouter.Create;
  try
    { The route under test is added FIRST, then noise, so the benchmark path is
      the same work regardless of table size - what changes is only how much
      irrelevant material the router holds. }
    R.Get(APath, A.Serve);
    for I := 1 to ARouteCount - 1 do
      R.Get('/noise' + IntToStr(I) + '/segment' + IntToStr(I), A.Serve);

    Ns := TimeMatch(R, APath, 2000000);
    WriteLn(Format('%-28s routes=%-6d %8.1f ns/match',
      [ALabel, ARouteCount, Ns]));
  finally
    R.Free;
    A.Free;
  end;
end;

procedure RunRealistic(const ALabel, APath: string; AGroups, APerGroup: Integer);
var
  R: TRouter;
  A: TNoop;
  I, J: Integer;
  Ns: Double;
begin
  A := TNoop.Create;
  R := TRouter.Create;
  try
    { A REALISTIC shape: a bounded number of top-level groups, each with several
      routes. Real apps look like /api, /admin, /users, /health - not like a
      thousand distinct first segments. This is the shape the trie is designed
      for, and it is the one that decides whether a compiled hash is worth
      building at all. }
    R.Get(APath, A.Serve);
    for I := 1 to AGroups do
      for J := 1 to APerGroup do
        R.Get('/group' + IntToStr(I) + '/route' + IntToStr(J), A.Serve);

    Ns := TimeMatch(R, APath, 2000000);
    WriteLn(Format('%-28s routes=%-6d %8.1f ns/match  (roots=%d)',
      [ALabel, R.RouteCount, Ns, AGroups]));
  finally
    R.Free;
    A.Free;
  end;
end;

begin
  WriteLn('route match cost, 2,000,000 matches each');
  WriteLn('==============================================================');
  WriteLn('WORST CASE SHAPE - every route a distinct first segment, so the');
  WriteLn('root node holds one child per route. Binary search is O(log n)');
  WriteLn('here and that is the only shape where the design shows strain:');
  Run('/health (1 segment)', '/health', 7);
  Run('/health (1 segment)', '/health', 100);
  Run('/health (1 segment)', '/health', 1000);
  Run('/health (1 segment)', '/health', 10000);
  WriteLn;
  WriteLn('REALISTIC SHAPE - a bounded number of top-level groups, each with');
  WriteLn('several routes. This is what an actual app looks like:');
  RunRealistic('grouped routes', '/group3/health', 5, 5);
  RunRealistic('grouped routes', '/group3/health', 10, 10);
  RunRealistic('grouped routes', '/group3/health', 20, 50);
  RunRealistic('grouped routes', '/group3/health', 50, 200);
  WriteLn;
  WriteLn('PARAM AND WILDCARD (1000 routes, worst-case shape):');
  Run('/users/:id/posts', '/users/42/posts', 1000);
  Run('/files/*rest', '/files/a/b/c.txt', 1000);
end.
