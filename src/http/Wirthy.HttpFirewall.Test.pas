unit Wirthy.HttpFirewall.Test;
{ The firewall's PURE rule engine — facts in, decision out.

  No HTTP, no socket, no reactor: every test builds a TFirewallFacts value and
  a rule set and asserts the value the engine answers. That is what makes the
  rule model testable before the middleware link exists (SPEC testing
  requirements, the Phase 1 bullets). }

{$mode delphi}{$H+}

interface

uses
  {$ifdef unix}BaseUnix,{$endif} SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Storage, Wirthy.CacheStore,
  Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpContext,
  Wirthy.HttpMiddleware, Wirthy.HttpRouter, Wirthy.HttpWebSocketUpgrade,
  Wirthy.HttpFirewall;

type
  { A STAND-IN REPUTATION PROVIDER (decision 16). The library ships no data
    file, so the score comes from the app — here a table the test fills, with
    a "no answer" case, because False means NO SCORE and never score 0. }
  TFakeReputation = class(TInterfacedObject, IFirewallReputation)
  public
    Peer: string;
    Value: Integer;
    Known: Boolean;
    Calls: Integer;
    function Score(const APeer: string; out AScore: Integer): Boolean;
  end;

  { A COUNTER THAT CANNOT REACH ITS CACHE (the SPEC's error table). It answers
    True — fail OPEN — with an error, which is what a refused connection looks
    like through IFirewallRateCounter. }
  TUnreachableRateCounter = class(TInterfacedObject, IFirewallRateCounter)
  public
    Calls: Integer;
    function Hit(const AKey: string; ALimit, AWindowMs: Integer;
      out ARetryAfterMs: Integer; out AError: string): Boolean;
  end;

  { A store that COUNTS what the firewall asks it. Every method that touches
    the store bumps Calls, so "the store is never read in the match path" is a
    measurement rather than an inspection. It implements IStorageList because a
    firewall that cannot list its keys cannot load a rule set at all. }
  TCountingStore = class(TInterfacedObject, IStorage, IStorageList)
  private
    FInner: IStorage;
    FList: IStorageList;
    FCalls: Integer;
  public
    constructor Create(const AInner: IStorage);
    { IStorage }
    function Capabilities: TStorageCapabilities;
    function Refuse(const AKey: string): string;
    function Exists(const AKey: string): Boolean;
    function SizeOf(const AKey: string; out ASize: Int64;
      out AError: string): Boolean;
    function ReadAll(const AKey: string; out AData: string;
      out AError: string): Boolean;
    function OpenBlob(const AKey: string): TBlob;
    function OpenWrite(const AKey: string; AMode: Cardinal): TBlobWriter;
    function WriteAll(const AKey, AData: string; AMode: Cardinal;
      out AError: string): Boolean;
    function Delete(const AKey: string; out AError: string): Boolean;
    function Rename(const AFrom, ATo: string; out AError: string): Boolean;
    function EnsureDirectory(const AKey: string; out AError: string): Boolean;
    function Append(const AKey, AData: string; out AError: string): Boolean;
    { IStorageList }
    function List(const APrefix: string; out AKeys: TStringArray;
      out AError: string): Boolean;
    function Glob(const APattern: string; out AKeys: TStringArray;
      out AError: string): Boolean;
    property Calls: Integer read FCalls;
  end;

  TFirewallEngineTest = class(TTestCase)
  private
    FRoot: string;
    { THE INJECTED CLOCK (decision 12): a test that expires a rule or waits for
      the poll must not sleep. }
    FNow: Int64;
    { THE HTTP FIXTURE (Phase 3): one arena, one response, and the string
      storage that keeps the request's slices alive for the length of a call. }
    FArena: TArena;
    FResp: TResponse;
    FRespHeaders: array[0..15] of THeader;
    { What the terminal did. }
    FHandlerRan: Boolean;
    FSeenHeader: string;
    FReqTarget: string;
    FReqHeaderTexts: array of string;
    FReqHeaders: array of THeader;
    FLogged: string;
    FLoggedCount: Integer;
    { The app's slot-keyed peer table (decision 2), as the fixture fills it. }
    FPeerSlot: Integer;
    FPeerAddr: string;
    { The app's scheduler (decision 9): what the delay action asked for. }
    FSchedSlot: Integer;
    FSchedDelayMs: Integer;
    FSchedStatus: Word;
    FSchedBody: string;
    FSchedCalls: Integer;
    { The app's close callback (decision 18). }
    FClosedSlot: Integer;
    FCloseCalls: Integer;
    { THE APP'S ROUTER, for the route-lookup tests. The firewall has no router
      dependency: it asks through TFirewallRouteLookup, and the app owns the
      table. Nil is the no-router case. }
    FRouteTable: TRouter;
    function RouteLookup(const ARequest: TRequest; out APattern: string;
      out AParams: TRouteParams): Boolean;
    function PeerAt(ASlot: Integer; out APeer: string): Boolean;
    procedure Schedule(ASlot: Integer; ADelayMs: Integer;
      const AStatus: Word; const ABody: string);
    procedure CloseSlot(ASlot: Integer);
    function Facts: TFirewallFacts;
    function ClockMs: Int64;
    function MakeRoot: TStorageRoot;
    procedure RemoveTree(const APath: string);
    function DropRule(const AId, APrefix: string): TFirewallRule;
    function Cond(AKind: TFirewallConditionKind; const AValue: string;
      ANegate: Boolean = False): TFirewallCondition;
    function Group(AMode: TFirewallGroupMode;
      const AConds: array of TFirewallCondition): TFirewallGroup;
    function Rule(const AId: string; APriority: Integer;
      const AGroups: array of TFirewallGroup): TFirewallRule;
    { A condition value that MATCHES the fixture request, for whichever kind —
      used by NeedsFactGatesCoverEveryKind to prove each kind fires. }
    function ValueFor(AKind: TFirewallConditionKind): string;
    { ---- the HTTP fixture ---- }
    { Build a request whose slices point at fixture-owned, stable memory. }
    function BuildRequest(const AVerb, ATarget: string;
      const AHeaders: array of string): TRequest;
    { The terminal handler: records that it ran, reads one header. }
    function Terminal(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext): Boolean;
    function Ctx: TRequestContext;
    { The decision log callback. }
    procedure LogDecision(const ADecision: TFirewallDecision);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure FirstMatchWinsAndPriorityIsHonoured;
    procedure AllConditionsOfARuleMustHold;
    procedure AnyConditionInAnAnyGroupIsEnough;
    procedure ANegatedConditionIsTheException;
    procedure AHostRuleMatchesTheHostHeaderOnly;
    procedure ACidrRuleMatchesTheRangeAndNotTheNeighbour;
    procedure ATemporaryRuleExpiresWithoutAWriter;
    procedure ANoGroupRuleMatchesEverything;
    procedure NoRuleMatchesAnswersUnmatched;
    { THE COMPILED SET — same answers as the reference path, and no allocation
      on the match path. }
    procedure TheCompiledSetAgreesWithTheReferencePath;
    procedure TheCompiledSetDoesNotAllocateOnTheMatchPath;
    procedure TheCompiledSetSortsOnceAtLoad;
    procedure TheCompiledSetParsesACidrOnce;
    procedure TheCompiledSetMatchesQueryParamsAndHeaders;
    { PHASE 2 — the rule store, the reload and the version (decision 11/13). }
    procedure AReloadFailureKeepsTheLastGoodSet;
    procedure TheStoreIsNotReadOnTheMatchPath;
    procedure ARuleChangeReachesEveryWorker;
    { THE IN-FAMILY COUNTER (decision 11): a bump reaches a worker on its NEXT
      TURN, with no poll interval to wait out. }
    procedure ASharedVersionBumpReachesAWorkerOnItsNextTurn;
    procedure ARuleTextRoundTripsAndRefusesAMalformedRule;
    procedure ARuleIsRemovedFromTheStoreAndTheSet;
    { PHASE 3 — the middleware link and the actions (decisions 7, 8, 17, 20). }
    procedure AWildcardRuleDropsTheConnection;
    procedure AGateAnswersAStatusAndTheHandlerDoesNotRun;
    procedure ARedirectSetsTheLocationHeader;
    procedure ARewriteIsSeenByTheHandler;
    procedure ObserveModeCountsAndNeverApplies;
    procedure ATrustedProxyIsTheOnlyOneWhoseForwardedHeaderIsRead;
    procedure TheKillSwitchGatesEverythingExceptTheAllowList;
    procedure APeerRuleMatchesTheSlotKeyedAddress;
    procedure ADelayParksAndResumesThroughTheCallback;
    procedure TheSameLinkGuardsWsAndTheApi;
    procedure ACloseOpenRuleClosesTheMatchingLiveConnection;
    { PHASE 4 — the rate limiter over an in-process TCacheStore (decision 22). }
    procedure ARateLimitAnswers429WithRetryAfter;
    { THE ONE SPEC TEST THAT WAS STILL MISSING: two firewalls, ONE cache store,
      N requests spread across both counted ONCE — the count is a cache key,
      not a worker-local int. }
    procedure ARateLimitIsTheSameInEveryWorker;
    procedure ARateLimitFailsOpenWhenTheCounterRefuses;
    { THE SPEC'S OTHER FAIL-OPEN CASE: the cache is UNREACHABLE (a refused
      connection, not a full store). The request is allowed and the failure is
      counted — by the FIREWALL, so the next counter implementation (the RESP
      client) does not have to invent its own accounting. }
    procedure ARateLimitFailsOpenWhenTheCacheIsUnreachable;
    procedure ARateLimitRuleNeedsACounter;
    { PLUGGABILITY: the firewall is an optional module, and an app may have NO
      router at all (a single JSON-RPC handler needs none). A rule the router
      would have to answer is then REFUSED with a reason rather than sitting in
      the set matching nothing. }
    procedure ARouteRuleIsRefusedWhenTheFirewallHasNoRouter;
    { And with no router the rest of the firewall works: a path rule, a gate
      and an unguarded request all behave, because nothing in the link needs a
      router except an fcRoute condition. }
    procedure TheFirewallWorksWithNoRouter;
    { A `route` condition names the PATTERN that matched, not the path: it is
      the only way to say "this endpoint" without enumerating every id it takes. }
    procedure ARouteConditionMatchesTheMatchedPattern;
    { The router match is a SECOND match (the link is outermost), so a rule set
      with no `route` condition must not pay it. }
    procedure TheRouteMatchIsNotPaidWithoutARouteCondition;
    { EVERY CONDITION KIND MUST HAVE A FACT GATE. A kind listed nowhere reads
      '' and the rule silently stops matching — so this walks the enum: each
      kind either fires through the link (its fact was filled) or, for the two
      the link cannot answer, is expected NOT to. The guard is a new kind
      added to the enum without a gate. }
    procedure NeedsFactGatesCoverEveryKind;
    { A ROUTE PARAM condition ("id=42") against the params the match bound. }
    procedure ARouteParamConditionMatchesTheBoundParam;
    { A TIME WINDOW ("22:00-06:00") against a minute of the day: a window that
      WRAPS midnight, one that does not, and no clock at all. }
    procedure ATimeWindowConditionMatchesTheMinuteOfDay;
    { A REPUTATION condition against an app-supplied score: at or above the
      threshold matches, an unknown score never does, and the provider is
      asked ONLY when a rule carries the condition. }
    procedure AReputationConditionMatchesTheProviderScore;
  end;

implementation

{ ---- TCountingStore ----

  The whole point is FCalls: a store that is asked something, even for a key it
  does not have, is a store read. Exists is counted too — a Get on the version
  key is a store read (decision 14: "the store is never read in the match path"). }

constructor TCountingStore.Create(const AInner: IStorage);
begin
  inherited Create;
  FInner := AInner;
  FList := nil;
  FCalls := 0;
  if FInner <> nil then
    Supports(FInner, IStorageList, FList);
end;

function TCountingStore.Capabilities: TStorageCapabilities;
begin
  Inc(FCalls);
  Result := FInner.Capabilities;
end;

function TCountingStore.Refuse(const AKey: string): string;
begin
  { NOT counted: a pure key check with no I/O (StorageRefuseKey). }
  Result := FInner.Refuse(AKey);
end;

function TCountingStore.Exists(const AKey: string): Boolean;
begin
  Inc(FCalls);
  Result := FInner.Exists(AKey);
end;

function TCountingStore.SizeOf(const AKey: string; out ASize: Int64;
  out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FInner.SizeOf(AKey, ASize, AError);
end;

function TCountingStore.ReadAll(const AKey: string; out AData: string;
  out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FInner.ReadAll(AKey, AData, AError);
end;

function TCountingStore.OpenBlob(const AKey: string): TBlob;
begin
  Inc(FCalls);
  Result := FInner.OpenBlob(AKey);
end;

function TCountingStore.OpenWrite(const AKey: string;
  AMode: Cardinal): TBlobWriter;
begin
  Inc(FCalls);
  Result := FInner.OpenWrite(AKey, AMode);
end;

function TCountingStore.WriteAll(const AKey, AData: string; AMode: Cardinal;
  out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FInner.WriteAll(AKey, AData, AMode, AError);
end;

function TCountingStore.Delete(const AKey: string; out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FInner.Delete(AKey, AError);
end;

function TCountingStore.Rename(const AFrom, ATo: string;
  out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FInner.Rename(AFrom, ATo, AError);
end;

function TCountingStore.EnsureDirectory(const AKey: string;
  out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FInner.EnsureDirectory(AKey, AError);
end;

function TCountingStore.Append(const AKey, AData: string;
  out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FInner.Append(AKey, AData, AError);
end;

function TCountingStore.List(const APrefix: string; out AKeys: TStringArray;
  out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FList.List(APrefix, AKeys, AError);
end;

function TCountingStore.Glob(const APattern: string; out AKeys: TStringArray;
  out AError: string): Boolean;
begin
  Inc(FCalls);
  Result := FList.Glob(APattern, AKeys, AError);
end;

function TUnreachableRateCounter.Hit(const AKey: string; ALimit,
  AWindowMs: Integer; out ARetryAfterMs: Integer; out AError: string): Boolean;
begin
  Inc(Calls);
  ARetryAfterMs := 0;
  AError := 'the cache worker is unreachable';
  { FAIL OPEN: a rate limiter that cannot count must not become a second outage. }
  Result := True;
end;

function TFakeReputation.Score(const APeer: string; out AScore: Integer): Boolean;
begin
  Inc(Calls);
  AScore := 0;
  if (not Known) or (APeer <> Peer) then
    Exit(False);
  AScore := Value;
  Result := True;
end;

{ ---- the fixture ---- }

procedure TFirewallEngineTest.RemoveTree(const APath: string);
var
  R: TSearchRec;
  Full: string;
begin
  if FindFirst(APath + '/*', faAnyFile, R) = 0 then
  begin
    repeat
      if (R.Name <> '.') and (R.Name <> '..') then
      begin
        Full := APath + '/' + R.Name;
        if (R.Attr and faDirectory) <> 0 then
          RemoveTree(Full)
        else
          fpUnlink(Full);
      end;
    until FindNext(R) <> 0;
    FindClose(R);
  end;
  fpRmdir(APath);
end;

procedure TFirewallEngineTest.SetUp;
begin
  FRoot := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-firewall-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000));
  fpMkdir(FRoot, &755);
  FNow := 1000;
  FHandlerRan := False;
  FSeenHeader := '';
  FLogged := '';
  FLoggedCount := 0;
  FArena.Init(64 * 1024);
  FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);
end;

procedure TFirewallEngineTest.TearDown;
begin
  FResp.ReleaseBody;
  FArena.Done;
  RemoveTree(FRoot);
end;

function TFirewallEngineTest.MakeRoot: TStorageRoot;
begin
  Result.Path := FRoot;
  Result.AllowNoRoot := False;
end;

function TFirewallEngineTest.ClockMs: Int64;
begin
  { THE INJECTED CLOCK. Nothing here sleeps: a poll interval is advanced by
    moving FNow. }
  Result := FNow;
end;

function TFirewallEngineTest.DropRule(const AId, APrefix: string): TFirewallRule;
begin
  Result := Rule(AId, 1, [Group(gmAll, [Cond(fcPathPrefix, APrefix)])]);
end;

function TFirewallEngineTest.Facts: TFirewallFacts;
begin
  Result := Default(TFirewallFacts);
  Result.Path := '/api/users';
  Result.RawPath := '/api/users';
  Result.Method := 'GET';
  Result.Host := 'api.example.com';
  Result.Peer := '203.0.113.7';
  Result.RouteId := '/api/users';
end;

{ ---- the HTTP fixture (Phase 3) ---- }

function TFirewallEngineTest.BuildRequest(const AVerb, ATarget: string;
  const AHeaders: array of string): TRequest;
var
  I, Colon, ValStart: Integer;
  Line: string;
begin
  Result := Default(TRequest);
  { THE SLICES MUST POINT AT STABLE MEMORY. The target and every header line
    live in fixture-owned fields, so a slice taken here stays valid until the
    next BuildRequest — which is exactly the lifetime one call needs. }
  FReqTarget := ATarget;
  Result.Target.P := PByte(PChar(FReqTarget));
  Result.Target.Len := PtrUInt(Length(FReqTarget));
  { The path is the target up to '?'; the query is the rest. }
  Colon := Pos('?', FReqTarget);
  if Colon = 0 then
  begin
    Result.Path := Result.Target;
    Result.QueryString := SliceEmpty;
  end
  else
  begin
    Result.Path.P := Result.Target.P;
    Result.Path.Len := PtrUInt(Colon - 1);
    Result.QueryString.P := Result.Target.P + Colon;
    Result.QueryString.Len := PtrUInt(Length(FReqTarget) - Colon);
  end;
  if AVerb = 'POST' then
    Result.Verb := mPost
  else
    Result.Verb := mGet;
  SetLength(FReqHeaderTexts, Length(AHeaders));
  for I := 0 to Length(AHeaders) - 1 do
    FReqHeaderTexts[I] := AHeaders[I];
  SetLength(FReqHeaders, Length(AHeaders));
  for I := 0 to Length(FReqHeaderTexts) - 1 do
  begin
    Line := FReqHeaderTexts[I];
    Colon := Pos(':', Line);
    if Colon = 0 then
    begin
      FReqHeaders[I].Name := SliceEmpty;
      FReqHeaders[I].Value := SliceEmpty;
      Continue;
    end;
    FReqHeaders[I].Name.P := PByte(PChar(Line));
    FReqHeaders[I].Name.Len := PtrUInt(Colon - 1);
    ValStart := Colon + 1;
    while (ValStart <= Length(Line)) and (Line[ValStart] = ' ') do
      Inc(ValStart);
    { A slice into the SAME string, past the colon and the spaces. }
    FReqHeaders[I].Value.P := PByte(PChar(Line)) + (ValStart - 1);
    FReqHeaders[I].Value.Len := PtrUInt(Length(Line) - ValStart + 1);
  end;
  if Length(FReqHeaders) > 0 then
    Result.Headers := @FReqHeaders[0]
  else
    Result.Headers := nil;
  Result.HeaderCount := Length(FReqHeaders);
end;

function TFirewallEngineTest.Ctx: TRequestContext;
begin
  Result := Default(TRequestContext);
  { -1: driven outside a reactor, which ResolveParked treats as a no-op. }
  Result.Slot := -1;
end;

function TFirewallEngineTest.Terminal(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
var
  I: Integer;
begin
  FHandlerRan := True;
  FSeenHeader := '';
  for I := 0 to ARequest.HeaderCount - 1 do
    if SameText(SliceText(ARequest.Headers[I].Name), 'X-Acting-User') then
      FSeenHeader := SliceText(ARequest.Headers[I].Value);
  AResponse.SetBodyText('handler');
  Result := True;
end;

procedure TFirewallEngineTest.LogDecision(const ADecision: TFirewallDecision);
begin
  Inc(FLoggedCount);
  FLogged := FLogged + ADecision.RuleId + ',' +
    FirewallActionKindName(ADecision.Action) + ';';
end;

function TFirewallEngineTest.ValueFor(AKind: TFirewallConditionKind): string;
begin
  case AKind of
    fcPeer: Result := '203.0.113.7';
    fcPeerCidr: Result := '203.0.113.0/24';
    fcHost: Result := 'api.example.com';
    fcMethod: Result := 'GET';
    fcPathPrefix: Result := '/api';
    fcPathGlob: Result := '/api/*/42';
    fcRoute: Result := '/api/users/:id';
    fcQueryParam: Result := 'page=2';
    fcRouteParam: Result := 'id=42';
    fcHeader: Result := 'Accept=*/*';
    fcPrincipal: Result := 'user-42';
    fcScope: Result := 'read';
    fcTimeWindow: Result := '00:00-23:59';
    fcReputation: Result := '10';
  end;
end;

function TFirewallEngineTest.Cond(AKind: TFirewallConditionKind;
  const AValue: string; ANegate: Boolean): TFirewallCondition;
begin
  Result := Default(TFirewallCondition);
  Result.Kind := AKind;
  Result.Value := AValue;
  Result.Negate := ANegate;
end;

function TFirewallEngineTest.Group(AMode: TFirewallGroupMode;
  const AConds: array of TFirewallCondition): TFirewallGroup;
var
  I: Integer;
begin
  Result := Default(TFirewallGroup);
  Result.Mode := AMode;
  SetLength(Result.Conditions, Length(AConds));
  for I := 0 to Length(AConds) - 1 do
    Result.Conditions[I] := AConds[I];
end;

function TFirewallEngineTest.Rule(const AId: string; APriority: Integer;
  const AGroups: array of TFirewallGroup): TFirewallRule;
var
  I: Integer;
begin
  Result := Default(TFirewallRule);
  Result.Id := AId;
  Result.Priority := APriority;
  Result.Mode := fmEnforce;
  Result.Action.Kind := faDrop;
  SetLength(Result.Groups, Length(AGroups));
  for I := 0 to Length(AGroups) - 1 do
    Result.Groups[I] := AGroups[I];
end;

procedure TFirewallEngineTest.FirstMatchWinsAndPriorityIsHonoured;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
begin
  SetLength(Rules, 2);
  Rules[0] := Rule('low', 10, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
  Rules[1] := Rule('high', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
  AssertTrue('a rule matches', FirewallEvaluate(Rules, Facts, 0, D));
  AssertEquals('the lower priority number wins', 'high', D.RuleId);
end;

procedure TFirewallEngineTest.AllConditionsOfARuleMustHold;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
begin
  { method GET AND path /admin — the path does not match, so the rule does not }
  SetLength(Rules, 1);
  Rules[0] := Rule('r', 1, [Group(gmAll,
    [Cond(fcMethod, 'GET'), Cond(fcPathPrefix, '/admin')])]);
  AssertFalse('one false condition and the rule does not fire',
    FirewallEvaluate(Rules, Facts, 0, D));
end;

procedure TFirewallEngineTest.AnyConditionInAnAnyGroupIsEnough;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
begin
  SetLength(Rules, 1);
  Rules[0] := Rule('r', 1, [Group(gmAny,
    [Cond(fcMethod, 'POST'), Cond(fcPathPrefix, '/api')])]);
  AssertTrue('an ANY group fires on one match',
    FirewallEvaluate(Rules, Facts, 0, D));
end;

procedure TFirewallEngineTest.ANegatedConditionIsTheException;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
  Admin: TFirewallFacts;
begin
  SetLength(Rules, 1);
  Rules[0] := Rule('block', 1, [Group(gmAll,
    [Cond(fcPeerCidr, '203.0.113.0/24'), Cond(fcPathPrefix, '/login', True)])]);
  AssertTrue('the range matches', FirewallEvaluate(Rules, Facts, 0, D));
  Admin := Facts;
  Admin.Path := '/login';
  Admin.RawPath := '/login';
  AssertFalse('but NOT the login path',
    FirewallEvaluate(Rules, Admin, 0, D));
end;

procedure TFirewallEngineTest.AHostRuleMatchesTheHostHeaderOnly;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
  WithPort: TFirewallFacts;
begin
  SetLength(Rules, 1);
  Rules[0] := Rule('host', 1, [Group(gmAll,
    [Cond(fcHost, 'API.Example.COM')])]);
  AssertTrue('the host matches case-insensitively', FirewallEvaluate(Rules, Facts, 0, D));
  WithPort := Facts;
  WithPort.Host := 'API.Example.COM:8443';
  D := Default(TFirewallDecision);
  AssertTrue('the port is stripped', FirewallEvaluate(Rules, WithPort, 0, D));
end;

procedure TFirewallEngineTest.ACidrRuleMatchesTheRangeAndNotTheNeighbour;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
  Other: TFirewallFacts;
begin
  SetLength(Rules, 1);
  Rules[0] := Rule('cidr', 1, [Group(gmAll, [Cond(fcPeerCidr, '203.0.113.0/24')])]);
  AssertTrue('the range matches', FirewallEvaluate(Rules, Facts, 0, D));
  Other := Facts;
  Other.Peer := '203.0.114.7';
  D := Default(TFirewallDecision);
  AssertFalse('a neighbour does not', FirewallEvaluate(Rules, Other, 0, D));
end;

procedure TFirewallEngineTest.ATemporaryRuleExpiresWithoutAWriter;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
begin
  SetLength(Rules, 1);
  Rules[0] := Rule('temp', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
  Rules[0].ExpiresAtMs := 1000;
  AssertTrue('before the deadline it matches', FirewallEvaluate(Rules, Facts, 999, D));
  AssertFalse('after it, it does not', FirewallEvaluate(Rules, Facts, 1000, D));
end;

procedure TFirewallEngineTest.ANoGroupRuleMatchesEverything;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
begin
  { the kill-switch shape: a rule with no groups }
  SetLength(Rules, 1);
  Rules[0] := Rule('kill', 1, []);
  AssertTrue('a group-less rule matches every request',
    FirewallEvaluate(Rules, Facts, 0, D));
  AssertEquals('and its id is the decision', 'kill', D.RuleId);
end;

procedure TFirewallEngineTest.NoRuleMatchesAnswersUnmatched;
var
  Rules: TFirewallRuleArray;
  D: TFirewallDecision;
begin
  SetLength(Rules, 1);
  Rules[0] := Rule('elsewhere', 1, [Group(gmAll, [Cond(fcPathPrefix, '/zzz')])]);
  AssertFalse('no rule matches', FirewallEvaluate(Rules, Facts, 0, D));
  AssertFalse('and the decision says so', D.Matched);
  AssertEquals('with no rule id', '', D.RuleId);
end;


procedure TFirewallEngineTest.TheCompiledSetAgreesWithTheReferencePath;
var
  Rules: TFirewallRuleArray;
  S: TFirewallRuleSet;
  D1, D2: TFirewallDecision;
  F: TFirewallFacts;
  B1, B2: Boolean;
begin
  SetLength(Rules, 2);
  Rules[0] := Rule('miss', 1, [Group(gmAll, [Cond(fcPathPrefix, '/nope')])]);
  Rules[1] := Rule('hit', 2, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
  F := Facts;
  B1 := FirewallEvaluate(Rules, F, 0, D1);
  S := TFirewallRuleSet.Create(Rules);
  try
    B2 := S.Evaluate(F, 0, D2);
    AssertEquals('same decision (matched)', B1, B2);
    AssertEquals('same rule id', D1.RuleId, D2.RuleId);
    AssertEquals('same action', Ord(D1.Action), Ord(D2.Action));
    AssertEquals('two compiled rules', 2, S.Count);
  finally
    S.Free;
  end;
end;

procedure TFirewallEngineTest.TheCompiledSetDoesNotAllocateOnTheMatchPath;
var
  Rules: TFirewallRuleArray;
  S: TFirewallRuleSet;
  D: TFirewallDecision;
  F: TFirewallFacts;
  Before, After: THeapStatus;
  I: Integer;
begin
  { ASSERTED BY MEASUREMENT (the LogCore idiom): a run of evaluations must
    leave the heap exactly where it was. TotalAllocated is the runtime's own
    counter, so this catches a string built, a Split, or an array resized
    anywhere on the match path. }
  SetLength(Rules, 3);
  Rules[0] := Rule('a', 1, [Group(gmAll, [Cond(fcPeerCidr, '203.0.113.0/24')])]);
  Rules[1] := Rule('b', 2, [Group(gmAll, [Cond(fcHeader, 'Accept=*/*')])]);
  Rules[2] := Rule('c', 3, [Group(gmAll, [Cond(fcQueryParam, 'page=2')])]);
  F := Facts;
  F.Query := 'page=2&limit=10';
  SetLength(F.Headers, 1);
  F.Headers[0] := 'Accept: */*';
  S := TFirewallRuleSet.Create(Rules);
  try
    { one warm-up so any first-call effect is out of the measurement }
    S.Evaluate(F, 0, D);
    Before := GetHeapStatus;
    for I := 1 to 1000 do
      S.Evaluate(F, 0, D);
    After := GetHeapStatus;
    AssertEquals('the match path must not allocate',
      0, After.TotalAllocated - Before.TotalAllocated);
    AssertTrue('and the first rule matched', D.Matched);
    AssertEquals('rule a', 'a', D.RuleId);
  finally
    S.Free;
  end;
end;

procedure TFirewallEngineTest.TheCompiledSetSortsOnceAtLoad;
var
  Rules: TFirewallRuleArray;
  S: TFirewallRuleSet;
  D: TFirewallDecision;
  F: TFirewallFacts;
begin
  { insertion order is scramble: priority 10 first, 1 second — the compiled
    set must answer the priority-1 rule, and it is sorted at Create, not per
    call (the allocation test above is what proves the "not per call" half) }
  SetLength(Rules, 2);
  Rules[0] := Rule('low', 10, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
  Rules[1] := Rule('high', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
  F := Facts;
  S := TFirewallRuleSet.Create(Rules);
  try
    AssertTrue('a rule matches', S.Evaluate(F, 0, D));
    AssertEquals('the lower priority number wins', 'high', D.RuleId);
  finally
    S.Free;
  end;
end;

procedure TFirewallEngineTest.TheCompiledSetParsesACidrOnce;
var
  Rules: TFirewallRuleArray;
  S: TFirewallRuleSet;
  D: TFirewallDecision;
  F, Other: TFirewallFacts;
begin
  SetLength(Rules, 1);
  Rules[0] := Rule('cidr', 1, [Group(gmAll, [Cond(fcPeerCidr, '203.0.113.0/24')])]);
  S := TFirewallRuleSet.Create(Rules);
  try
    F := Facts;
    AssertTrue('the range matches', S.Evaluate(F, 0, D));
    Other := Facts;
    Other.Peer := '203.0.114.7';
    D := Default(TFirewallDecision);
    AssertFalse('a neighbour does not', S.Evaluate(Other, 0, D));
    { a malformed pattern fails closed (never matches), not raises }
    Rules[0] := Rule('bad', 1, [Group(gmAll, [Cond(fcPeerCidr, 'not-a-cidr')])]);
    S.Free;
    S := TFirewallRuleSet.Create(Rules);
    AssertFalse('a malformed CIDR never matches', S.Evaluate(F, 0, D));
  finally
    S.Free;
  end;
end;

procedure TFirewallEngineTest.TheCompiledSetMatchesQueryParamsAndHeaders;
var
  Rules: TFirewallRuleArray;
  S: TFirewallRuleSet;
  D: TFirewallDecision;
  F: TFirewallFacts;
begin
  SetLength(Rules, 1);
  Rules[0] := Rule('q', 1, [Group(gmAll, [Cond(fcQueryParam, 'page=2')])]);
  F := Facts;
  F.Query := 'limit=10&page=2&x=1';
  S := TFirewallRuleSet.Create(Rules);
  try
    AssertTrue('a query param in the middle matches', S.Evaluate(F, 0, D));
    F.Query := 'page=3&limit=10';
    AssertFalse('a different value does not', S.Evaluate(F, 0, D));
  finally
    S.Free;
  end;

  SetLength(Rules, 1);
  Rules[0] := Rule('h', 1, [Group(gmAll, [Cond(fcHeader, 'accept=*/*')])]);
  F := Facts;
  SetLength(F.Headers, 2);
  F.Headers[0] := 'Content-Type: application/json';
  F.Headers[1] := 'Accept: */*';
  S := TFirewallRuleSet.Create(Rules);
  try
    AssertTrue('a header matches case-insensitively on the name',
      S.Evaluate(F, 0, D));
  finally
    S.Free;
  end;
end;

{ ---- PHASE 2: the store, the reload and the version ---- }

procedure TFirewallEngineTest.AReloadFailureKeepsTheLastGoodSet;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  D: TFirewallDecision;
  F: TFirewallFacts;
  Before: Integer;
begin
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    AssertTrue('a good rule is added', FW.AddRule(DropRule('block-api', '/api'),
      Err));
    F := Facts;
    AssertTrue('the good set matches', FW.Evaluate(F, 0, D));
    AssertEquals('and it is the rule we added', 'block-api', D.RuleId);
    Before := FW.Rules.Count;

    { THE CORRUPT STORE. A rule the loader cannot read — not a valid rule at
      all — must not turn the firewall into an empty set (decision 13: an
      empty set silently opens everything). }
    AssertTrue('corrupt bytes land in the store',
      Store.WriteAll(FirewallRuleKey('evil'), 'this is not a rule' + #10 +
        'no equals sign here', 0, Err));

    AssertFalse('the reload is refused', FW.Reload(Err));
    AssertTrue('with a reason', Err <> '');
    AssertEquals('the last good set still enforces', Before, FW.Rules.Count);
    { THE POINT OF THE TEST: the previous rule still fires. An empty set would
      answer "no match" and let the request through. }
    AssertTrue('the previous rule still matches', FW.Evaluate(F, 0, D));
    AssertEquals('still block-api', 'block-api', D.RuleId);
    AssertTrue('and the failure is counted', FW.LoadFailures >= 1);
    AssertTrue('and the reason is kept', FW.LastError <> '');
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.TheStoreIsNotReadOnTheMatchPath;
var
  Inner: IStorage;
  Counting: TCountingStore;
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  D: TFirewallDecision;
  F: TFirewallFacts;
  Before: Integer;
  I: Integer;
begin
  Inner := LocalStorage(MakeRoot);
  Counting := TCountingStore.Create(Inner);
  Store := Counting;
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    AssertTrue('a rule is loaded', FW.AddRule(DropRule('block-api', '/api'),
      Err));
    F := Facts;
    AssertTrue('the rule matches', FW.Evaluate(F, 0, D));

    { MEASURED, not inspected: a hundred decisions must ask the store NOTHING.
      The reload happened above; the match path must not touch it again. }
    Before := Counting.Calls;
    for I := 1 to 100 do
      FW.Evaluate(F, 0, D);
    AssertEquals('the match path performs zero store calls',
      Before, Counting.Calls);
    AssertTrue('and it still decided', D.Matched);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.ARuleChangeReachesEveryWorker;
var
  Store: IStorage;
  A, B: TFirewall;
  Err: string;
  D: TFirewallDecision;
  F: TFirewallFacts;
begin
  { TWO WORKERS OVER ONE SHARED STORE (decision 11): a rule added in one is
    obeyed by the other, within one PollMs. Each has its own compiled set; the
    store is the authority. }
  Store := LocalStorage(MakeRoot);
  A := TFirewall.Create(Store);
  try
    A.Clock := ClockMs;
    B := TFirewall.Create(Store);
    try
      B.Clock := ClockMs;
      B.PollMs := 1000;
      { The clock starts at 1000; nothing has changed, so a turn is a no-op. }
      B.OnTurn;

      AssertTrue('worker A adds a rule', A.AddRule(DropRule('block-api', '/api'),
        Err));

      F := Facts;
      { B's own set is still empty — it has not polled yet. }
      AssertFalse('B does not know it yet', B.Evaluate(F, 0, D));

      { ADVANCE THE CLOCK PAST PollMs and take a turn: the poll reads the
        version key, sees it moved, and reloads. }
      FNow := FNow + 1001;
      AssertTrue('a turn is always True', B.OnTurn);
      AssertTrue('B obeys within one poll interval', B.Evaluate(F, 1000, D));
      AssertEquals('with the rule A added', 'block-api', D.RuleId);
    finally
      B.Free;
    end;
  finally
    A.Free;
  end;
end;

procedure TFirewallEngineTest.ASharedVersionBumpReachesAWorkerOnItsNextTurn;
var
  Store: IStorage;
  Shared: TFirewallSharedVersion;
  A, B: TFirewall;
  Err: string;
  D: TFirewallDecision;
  F: TFirewallFacts;
  Before: Int64;
begin
  { DECISION 11's IN-FAMILY HALF: one MAP_SHARED Int64 created before the fork.
    A worker that holds it obeys a change on its NEXT TURN — no PollMs to wait
    out, which is the whole point of the counter beside the poll. }
  Store := LocalStorage(MakeRoot);
  Shared := TFirewallSharedVersion.Create;
  try
    A := TFirewall.Create(Store);
    try
      A.Clock := ClockMs;
      A.SharedVersion := Shared;
      B := TFirewall.Create(Store);
      try
        B.Clock := ClockMs;
        B.SharedVersion := Shared;
        { A LONG poll interval, so the poll CANNOT be what delivers the change:
          if this test passes, the shared counter is what did it. }
        B.PollMs := 60000;
        AssertTrue('a turn is a no-op with nothing changed', B.OnTurn);

        AssertTrue('worker A adds a rule',
          A.AddRule(DropRule('block-api', '/api'), Err));

        F := Facts;
        { NO CLOCK ADVANCE: the poll would still be 59 s away, so the bump is
          the only thing that can have told B. }
        AssertTrue('B takes a turn', B.OnTurn);
        AssertTrue('B obeys on its NEXT TURN, without waiting out PollMs',
          B.Evaluate(F, 1000, D));
        AssertEquals('with the rule A added', 'block-api', D.RuleId);

        { A SECOND TURN WITH NOTHING NEW IS A NO-OP: the counter is not re-read
          into a reload every turn, which would be a store read per turn. The
          count is taken AFTER the sync turn — B's constructor did one load of
          its own, so the absolute number is 2, and what this asserts is that a
          quiet turn does not add to it. }
        Before := B.Reloads;
        AssertTrue('a quiet turn is still True', B.OnTurn);
        AssertEquals('and no extra reload happened', Before, B.Reloads);

        { THE POLL STILL RUNS WITH A SHARED COUNTER ASSIGNED. Decision 11 says
          BOTH mechanisms, because the agent may be either: an out-of-family
          writer (another process) cannot map the block, so it writes the
          store's version key and ONLY the poll can notice. A first version
          exited OnTurn after the counter branch and disabled the poll
          entirely — this is the assertion that catches that. }
        B.PollMs := 1000;
        { An OUT-OF-FAMILY write: the store changes and the shared block does
          NOT — exactly what another process can do. }
        AssertTrue('a rule is written to the store directly',
          Store.WriteAll(FirewallRuleKey('outside'), FirewallRuleToText(
            DropRule('outside', '/zzz')), 0, Err));
        AssertTrue('and the version key is bumped',
          Store.WriteAll(FirewallVersionKey, '99', 0, Err));
        FNow := FNow + 2000;
        AssertTrue('a turn after PollMs', B.OnTurn);
        AssertTrue('the poll noticed the out-of-family write',
          B.Reloads > Before);
      finally
        B.Free;
      end;
    finally
      A.Free;
    end;
  finally
    Shared.Free;
  end;
end;

procedure TFirewallEngineTest.ARuleTextRoundTripsAndRefusesAMalformedRule;
var
  R, Got: TFirewallRule;
  Text, Err: string;
  Bad: TFirewallRule;
begin
  { A BODY WITH A NEWLINE IN IT must survive the text form, or a gate body
    would be silently truncated at the first line — the escaping is the point. }
  R := Rule('gate-api', 5,
    [Group(gmAll, [Cond(fcPathPrefix, '/api'), Cond(fcMethod, 'GET')])]);
  R.Action.Kind := faGate;
  R.Action.Status := 404;
  R.Action.Body := 'not found' + #10 + 'sorry';
  R.Mode := fmObserve;
  R.ExpiresAtMs := 123456;
  Text := FirewallRuleToText(R);
  AssertTrue('the text round-trips', FirewallRuleFromText(Text, Got, Err));
  AssertEquals('id', R.Id, Got.Id);
  AssertEquals('priority', R.Priority, Got.Priority);
  AssertEquals('mode', Ord(R.Mode), Ord(Got.Mode));
  AssertEquals('expiry', R.ExpiresAtMs, Got.ExpiresAtMs);
  AssertEquals('action', Ord(R.Action.Kind), Ord(Got.Action.Kind));
  AssertEquals('status', R.Action.Status, Got.Action.Status);
  AssertEquals('body', R.Action.Body, Got.Action.Body);
  AssertEquals('two conditions', 2, Length(Got.Groups[0].Conditions));
  AssertEquals('the first kind', Ord(fcPathPrefix),
    Ord(Got.Groups[0].Conditions[0].Kind));
  AssertEquals('the second value', 'GET', Got.Groups[0].Conditions[1].Value);

  { A MALFORMED RULE IS REFUSED WITH A REASON, never parsed into something that
    happens to match nothing. }
  AssertFalse('an unknown action is refused',
    FirewallRuleFromText('id=x' + #10 + 'action=nonsense', Bad, Err));
  AssertTrue('naming it', Pos('nonsense', Err) > 0);
  AssertFalse('an unknown condition kind is refused',
    FirewallRuleFromText('id=x' + #10 + 'group=all' + #10 + 'cond=bogus|is|y',
      Bad, Err));
  AssertTrue('naming it', Pos('bogus', Err) > 0);
  AssertFalse('a line without = is refused',
    FirewallRuleFromText('this is garbage', Bad, Err));

  { THE VALIDATOR'S OWN REFUSALS: an id that would leave the prefix, a gate
    with no status, a malformed CIDR, a header condition with no name=value. }
  Bad := Rule('a/b', 1, []);
  AssertFalse('a "/" in the id is refused', FirewallValidateRule(Bad, Err));
  Bad := Rule('ok', 1, []);
  Bad.Action.Kind := faGate;
  Bad.Action.Status := 0;
  AssertFalse('a gate with no status is refused', FirewallValidateRule(Bad, Err));
  Bad := Rule('ok', 1, [Group(gmAll, [Cond(fcPeerCidr, 'not-a-cidr')])]);
  AssertFalse('a malformed CIDR is refused', FirewallValidateRule(Bad, Err));
  Bad := Rule('ok', 1, [Group(gmAll, [Cond(fcHeader, 'no-equals')])]);
  AssertFalse('a header without name=value is refused',
    FirewallValidateRule(Bad, Err));
  AssertTrue('and the good one passes', FirewallValidateRule(R, Err));
end;

procedure TFirewallEngineTest.ARuleIsRemovedFromTheStoreAndTheSet;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  D: TFirewallDecision;
  F: TFirewallFacts;
begin
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    AssertTrue('added', FW.AddRule(DropRule('one', '/api'), Err));
    AssertTrue('added', FW.AddRule(DropRule('two', '/two'), Err));
    AssertEquals('two rules', 2, FW.Rules.Count);
    F := Facts;
    AssertTrue('one matches', FW.Evaluate(F, 0, D));

    AssertTrue('removed', FW.RemoveRule('one', Err));
    AssertEquals('one rule left', 1, FW.Rules.Count);
    AssertFalse('the store key is gone', Store.Exists(FirewallRuleKey('one')));
    AssertFalse('and the removed rule no longer fires', FW.Evaluate(F, 0, D));

    { A missing rule is a refusal with a reason, not a silent success. }
    AssertFalse('removing it twice is refused', FW.RemoveRule('one', Err));
    AssertTrue('with a reason', Err <> '');

    { A FRESH WORKER OVER THE SAME STORE sees exactly the surviving rule — the
      store really is the authority. }
    FW.Free;
    FW := TFirewall.Create(Store);
    FW.Clock := ClockMs;
    AssertEquals('the survivor is what the store holds', 1, FW.Rules.Count);
    AssertFalse('and no rule matches the removed path', FW.Evaluate(F, 0, D));
    F.Path := '/two';
    F.RawPath := '/two';
    AssertTrue('while the survivor still fires', FW.Evaluate(F, 0, D));
    AssertEquals('and it is rule two', 'two', D.RuleId);
  finally
    FW.Free;
  end;
end;

{ ---- PHASE 3: the middleware link and its actions ---- }

procedure TFirewallEngineTest.AWildcardRuleDropsTheConnection;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
begin
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    FW.DecisionLog := LogDecision;
    { NO GROUPS: the wildcard — every request (the kill-switch shape). }
    AssertTrue('the rule is stored', FW.AddRule(Rule('kill', 1, []), Err));
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    Call := FW.AsMiddleware;
    { DECISION 8: Result := False and NOTHING WRITTEN. The dispatcher hands
      False to the protocol, which closes the slot with no bytes. }
    AssertFalse('the connection is dropped',
      Call(Req, FResp, C, Terminal));
    AssertFalse('and the handler never ran', FHandlerRan);
    AssertEquals('nothing was written: the status is untouched', 200,
      FResp.Status);
    AssertEquals('and no body was written', 0, Integer(FResp.Body.Len));
    { COUNTED AND LOGGED BEFORE THE SOCKET GOES (decision 20). }
    AssertTrue('counted against the rule', FW.HitCount('kill') = 1);
    AssertEquals('logged once', 1, FLoggedCount);
    AssertTrue('with the rule id and the action',
      Pos('kill,drop;', FLogged) > 0);
    AssertEquals('and the last decision names it', 'kill',
      FW.LastDecision.RuleId);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.AGateAnswersAStatusAndTheHandlerDoesNotRun;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Gate: TFirewallRule;
begin
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    Gate := Rule('hide', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
    Gate.Action.Kind := faGate;
    Gate.Action.Status := 404;
    Gate.Action.Body := 'not here';
    AssertTrue('the gate is stored', FW.AddRule(Gate, Err));
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    Call := FW.AsMiddleware;
    { DECISION 8: a gate writes a status and returns TRUE — the bytes must go
      on the wire, which a False return would discard. }
    AssertTrue('Result := True', Call(Req, FResp, C, Terminal));
    AssertEquals('the gate status', 404, FResp.Status);
    AssertEquals('with its body', 'not here', SliceText(FResp.Body));
    AssertFalse('and the handler does not run', FHandlerRan);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.ARedirectSetsTheLocationHeader;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Redir: TFirewallRule;
begin
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    Redir := Rule('move', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
    Redir.Action.Kind := faRedirect;
    Redir.Action.Status := 302;
    Redir.Action.Location := 'https://example.com/v2';
    AssertTrue('the redirect is stored', FW.AddRule(Redir, Err));
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    Call := FW.AsMiddleware;
    AssertTrue('Result := True', Call(Req, FResp, C, Terminal));
    AssertEquals('the 3xx status', 302, FResp.Status);
    AssertEquals('and the Location header', 'https://example.com/v2',
      SliceText(FResp.GetHeader('Location')));
    AssertFalse('the handler does not run', FHandlerRan);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.ARewriteIsSeenByTheHandler;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Rewrite: TFirewallRule;
  I: Integer;
  SawOriginal: Boolean;
begin
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    Rewrite := Rule('as-root', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
    Rewrite.Action.Kind := faRewrite;
    Rewrite.Action.HeaderName := 'X-Acting-User';
    Rewrite.Action.HeaderValue := 'root';
    AssertTrue('the rewrite is stored', FW.AddRule(Rewrite, Err));
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    Call := FW.AsMiddleware;
    AssertTrue('the request continues', Call(Req, FResp, C, Terminal));
    AssertTrue('the handler ran', FHandlerRan);
    AssertEquals('and it read the rewritten header', 'root', FSeenHeader);
    { DECISION 17: ARequest is const — the ORIGINAL record is untouched, so
      nothing downstream of the link can observe a header that was never sent. }
    AssertEquals('the original request keeps its header count', 1,
      Req.HeaderCount);
    SawOriginal := False;
    for I := 0 to Req.HeaderCount - 1 do
      if SameText(SliceText(Req.Headers[I].Name), 'X-Acting-User') then
        SawOriginal := True;
    AssertFalse('and has no X-Acting-User of its own', SawOriginal);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.ObserveModeCountsAndNeverApplies;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Observed: TFirewallRule;
begin
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    FW.DecisionLog := LogDecision;
    Observed := Rule('watch', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
    Observed.Mode := fmObserve;
    Observed.Action.Kind := faDrop;
    AssertTrue('the observing rule is stored', FW.AddRule(Observed, Err));
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    Call := FW.AsMiddleware;
    { DECISION 7: observe is a MODE — the rule matches, is counted and logged,
      and NOTHING is applied: the handler still answers. }
    AssertTrue('the request is NOT dropped', Call(Req, FResp, C, Terminal));
    AssertTrue('the handler ran', FHandlerRan);
    AssertEquals('the handler answered', 'handler', SliceText(FResp.Body));
    AssertTrue('the match was counted', FW.HitCount('watch') = 1);
    AssertEquals('and logged', 1, FLoggedCount);
    AssertTrue('the observing count moved', FW.Observing = 1);
  finally
    FW.Free;
  end;
end;

{ ---- the fixture's peer table ---- }

function TFirewallEngineTest.PeerAt(ASlot: Integer; out APeer: string): Boolean;
begin
  APeer := '';
  if ASlot <> FPeerSlot then
    Exit(False);
  APeer := FPeerAddr;
  Result := True;
end;

{ THE APP'S HALF OF THE ROUTE LOOKUP: the firewall has no router dependency, so
  the app supplies the match. False means no route matched (an unrouted path, or
  the 405 case) — no route condition then holds. }
function TFirewallEngineTest.RouteLookup(const ARequest: TRequest;
  out APattern: string; out AParams: TRouteParams): Boolean;
var
  M: TRouteMatch;
begin
  APattern := '';
  AParams := Default(TRouteParams);
  if FRouteTable = nil then
    Exit(False);
  M := FRouteTable.Match(ARequest.Path, ARequest.Verb);
  if not M.PathMatched then
    Exit(False);
  APattern := SliceText(M.Pattern);
  AParams := M.Params;
  Result := True;
end;

procedure TFirewallEngineTest.ATrustedProxyIsTheOnlyOneWhoseForwardedHeaderIsRead;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Blocked: TFirewallRule;
begin
  { DECISION 3: the socket peer is the client; X-Forwarded-For is honoured only
    from a configured trusted proxy, and then the client is the first address
    from the RIGHT that is not itself trusted. }
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    FW.PeerLookup := PeerAt;
    { A rule that drops one address in the range. }
    Blocked := Rule('no-203', 1, [Group(gmAll,
      [Cond(fcPeerCidr, '203.0.113.0/24')])]);
    AssertTrue('the rule is stored', FW.AddRule(Blocked, Err));
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com',
      'X-Forwarded-For: 203.0.113.7']);
    C := Ctx;
    C.Slot := 7;
    FPeerSlot := 7;

    { THE PEER IS NOT A TRUSTED PROXY: the header is attacker-controlled input
      and is IGNORED — the rule is about the socket peer, which is not in the
      blocked range. }
    FPeerAddr := '198.51.100.9';
    Call := FW.AsMiddleware;
    AssertTrue('the untrusted peer is not blocked',
      Call(Req, FResp, C, Terminal));
    AssertTrue('the handler ran', FHandlerRan);

    { THE SAME HEADER FROM A TRUSTED PROXY IS READ: the client is the rightmost
      address that is not itself a proxy — here 203.0.113.7 — so the rule
      fires. }
    FW.TrustedProxies := ['198.51.100.9'];
    FHandlerRan := False;
    AssertFalse('the client behind the trusted proxy is blocked',
      Call(Req, FResp, C, Terminal));
    AssertFalse('and the handler did not run', FHandlerRan);

    { A FORGED CHAIN: the attacker prepends an innocent address, but the client
      is taken from the RIGHT, so the real client still decides. }
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com',
      'X-Forwarded-For: 198.51.100.1, 203.0.113.7']);
    FHandlerRan := False;
    AssertFalse('a forged left-hand entry does not promote the client',
      Call(Req, FResp, C, Terminal));
    AssertFalse('and the handler did not run', FHandlerRan);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.TheKillSwitchGatesEverythingExceptTheAllowList;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Switch: TFirewallRule;
begin
  { DECISION 19: a kill switch is a RULE, not a flag. A gate with no groups
    matches every request; the allow list is what the switch must leave
    reachable. }
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    Switch := Rule('kill-switch', 1, []);
    Switch.Action.Kind := faGate;
    Switch.Action.Status := 503;
    Switch.Action.Body := 'maintenance';
    AssertTrue('the switch is stored', FW.AddRule(Switch, Err));
    FW.AllowList := ['/health', '/metrics'];

    C := Ctx;
    Call := FW.AsMiddleware;
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    AssertTrue('everything else is gated', Call(Req, FResp, C, Terminal));
    AssertEquals('with the switch status', 503, FResp.Status);
    AssertFalse('and the handler does not run', FHandlerRan);

    Req := BuildRequest('GET', '/health', ['Host: api.example.com']);
    FHandlerRan := False;
    AssertTrue('the allow-listed path still answers',
      Call(Req, FResp, C, Terminal));
    AssertTrue('the handler ran', FHandlerRan);
    AssertEquals('and the firewall did not gate it', 'handler',
      SliceText(FResp.Body));

    { THE BOUNDARY: an allow-listed '/health' must not exempt '/healthz'. }
    Req := BuildRequest('GET', '/healthz', ['Host: api.example.com']);
    FHandlerRan := False;
    AssertTrue('a path that only shares a prefix is still gated',
      Call(Req, FResp, C, Terminal));
    AssertEquals('with the switch status', 503, FResp.Status);
    AssertFalse('and the handler does not run', FHandlerRan);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.APeerRuleMatchesTheSlotKeyedAddress;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  ByPeer: TFirewallRule;
begin
  { DECISION 2: the peer comes from the app's slot-keyed table. A slot the app
    has no row for answers '' — and no peer condition can match an empty
    address, which is the right way round: an unknown peer must not match a
    rule written about somebody else. }
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    FW.PeerLookup := PeerAt;
    ByPeer := Rule('one-address', 1,
      [Group(gmAll, [Cond(fcPeer, '203.0.113.7')])]);
    AssertTrue('the rule is stored', FW.AddRule(ByPeer, Err));
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    C.Slot := 3;
    Call := FW.AsMiddleware;

    FPeerSlot := 3;
    FPeerAddr := '203.0.113.7';
    AssertFalse('the matching peer is blocked',
      Call(Req, FResp, C, Terminal));

    { THE SLOT IS NOT IN THE TABLE: no peer, and therefore no match. }
    FPeerSlot := 99;
    FHandlerRan := False;
    AssertTrue('an unknown slot matches no peer rule',
      Call(Req, FResp, C, Terminal));
    AssertTrue('so the handler runs', FHandlerRan);

    { NO PEER LOOKUP ASSIGNED AT ALL: same answer, and no crash. }
    FW.PeerLookup := nil;
    FHandlerRan := False;
    AssertTrue('without a peer table nothing matches',
      Call(Req, FResp, C, Terminal));
    AssertTrue('and the handler runs', FHandlerRan);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.Schedule(ASlot: Integer; ADelayMs: Integer;
  const AStatus: Word; const ABody: string);
begin
  Inc(FSchedCalls);
  FSchedSlot := ASlot;
  FSchedDelayMs := ADelayMs;
  FSchedStatus := AStatus;
  FSchedBody := ABody;
end;

procedure TFirewallEngineTest.ADelayParksAndResumesThroughTheCallback;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Delay: TFirewallRule;
begin
  { DECISION 9: a delay PARKS the connection — TResponse.Await plus the app's
    Schedule callback. The handler does not run now; it runs when the resume
    comes back through ResolveParked. And a delay past the cap gates instead. }
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    Delay := Rule('slow-down', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
    Delay.Action.Kind := faDelay;
    Delay.Action.DelayMs := 250;
    Delay.Action.Status := 429;
    Delay.Action.Body := 'slow down';
    AssertTrue('the delay is stored', FW.AddRule(Delay, Err));
    FW.Schedule := Schedule;

    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    C.Slot := 11;
    Call := FW.AsMiddleware;
    AssertTrue('the request is parked, not answered by the handler',
      Call(Req, FResp, C, Terminal));
    AssertFalse('the handler does NOT run now', FHandlerRan);
    AssertTrue('the response asks to be parked', FResp.Await);
    AssertEquals('the app was asked to schedule it once', 1, FSchedCalls);
    AssertEquals('on this slot', 11, FSchedSlot);
    AssertEquals('for the rule delay', 250, FSchedDelayMs);
    AssertEquals('with the rule status', 429, FSchedStatus);
    AssertEquals('and its body', 'slow down', FSchedBody);

    { PAST THE CAP: 503 instead of a park — a rule that parks for a minute is a
      connection held open for a minute. }
    Delay.Action.DelayMs := FirewallMaxDelayMs + 1;
    AssertTrue('the over-cap delay is replaced',
      FW.AddRule(Delay, Err));
    FResp.Await := False;
    FHandlerRan := False;
    FSchedCalls := 0;
    AssertTrue('it gates instead of parking', Call(Req, FResp, C, Terminal));
    AssertEquals('with a 503', 503, FResp.Status);
    AssertFalse('it does NOT ask the app to schedule', FSchedCalls > 0);
    AssertFalse('and the handler did not run', FHandlerRan);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.TheSameLinkGuardsWsAndTheApi;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Ws: TFirewallRule;
  Api: TFirewallRule;
  Check: TWsUpgradeCheck;
begin
  { THE LINK IS OUTERMOST, SO IT RUNS BEFORE ANY 101: /ws is a route like any
    other, and the upgrade decision happens in the protocol only AFTER the
    handler answers 101. A rule that gates /ws therefore gates it before the
    handshake — the same rule, the same link, no special case. }
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    Ws := Rule('no-ws', 1, [Group(gmAll,
      [Cond(fcPathPrefix, '/ws'), Cond(fcHeader, 'Upgrade=websocket')])]);
    AssertTrue('the ws rule is stored', FW.AddRule(Ws, Err));
    Api := Rule('no-api', 2, [Group(gmAll,
      [Cond(fcPathPrefix, '/api')])]);
    AssertTrue('the api rule is stored', FW.AddRule(Api, Err));
    Call := FW.AsMiddleware;

    Req := BuildRequest('GET', '/ws', ['Host: api.example.com',
      'Upgrade: websocket', 'Connection: Upgrade',
      'Sec-WebSocket-Version: 13',
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==']);
    Req.VersionMajor := 1;
    Req.VersionMinor := 1;
    { SANITY: this really is a valid handshake, so a refusal can only come from
      the firewall and not from a malformed fixture. }
    Check := WsCheckUpgrade(Req);
    AssertTrue('the fixture is a valid upgrade: ' + Check.Reason, Check.Ok);

    C := Ctx;
    { THE GATED WILDCARD: Result := False and nothing written — not even a 101,
      so no bytes reach the sink and the connection closes before the switch. }
    AssertFalse('the ws upgrade is gated before any 101',
      Call(Req, FResp, C, Terminal));
    AssertFalse('the handler never ran, so no 101 was built', FHandlerRan);
    AssertEquals('and nothing was written', 200, FResp.Status);

    { THE API PATH: the same link, a different rule, no special case. }
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    AssertFalse('the api is gated by the same link',
      Call(Req, FResp, C, Terminal));
    AssertEquals('and the last decision names the api rule', 'no-api',
      FW.LastDecision.RuleId);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.CloseSlot(ASlot: Integer);
begin
  Inc(FCloseCalls);
  FClosedSlot := ASlot;
end;

procedure TFirewallEngineTest.ACloseOpenRuleClosesTheMatchingLiveConnection;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Close: TFirewallRule;
begin
  { DECISION 18: a rule can close an ALREADY-OPEN connection. The gate ran at
    the 101; this is the push. src/http may not know a reactor exists, so the
    app supplies the callback and this is the firewall's half of it. }
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    Close := Rule('kill-live', 1, [Group(gmAll,
      [Cond(fcPathGlob, '/ws/*')])]);
    Close.Action.Kind := faCloseOpen;
    AssertTrue('the close-open rule is stored', FW.AddRule(Close, Err));
    FW.CloseSlot := CloseSlot;

    Req := BuildRequest('GET', '/ws/room1', ['Host: api.example.com']);
    C := Ctx;
    C.Slot := 42;
    Call := FW.AsMiddleware;
    { THE CURRENT REQUEST IS DROPPED: the slot is gone, so Result := False and
      nothing written — writing a status would be bytes into a closed fd. }
    AssertFalse('the connection is closed', Call(Req, FResp, C, Terminal));
    AssertFalse('the handler did not run', FHandlerRan);
    AssertEquals('the app was asked to close the slot', 42, FClosedSlot);
    AssertEquals('exactly once', 1, FCloseCalls);
    AssertEquals('and nothing was written', 200, FResp.Status);

    { A SLOT THE RULE DOES NOT MATCH IS NOT CLOSED. }
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    FCloseCalls := 0;
    FHandlerRan := False;
    AssertTrue('a non-matching path continues',
      Call(Req, FResp, C, Terminal));
    AssertTrue('the handler ran', FHandlerRan);
    AssertEquals('and nothing was closed', 0, FCloseCalls);

    { NO CALLBACK ASSIGNED: a rule that fired and did nothing would be a gate
      that silently opened, so it fails closed with a reason instead. }
    FW.CloseSlot := nil;
    Req := BuildRequest('GET', '/ws/room1', ['Host: api.example.com']);
    FHandlerRan := False;
    AssertTrue('with no callback the rule does not silently pass',
      Call(Req, FResp, C, Terminal));
    AssertEquals('it answers 503', 503, FResp.Status);
    AssertFalse('and the handler does not run', FHandlerRan);
  finally
    FW.Free;
  end;
end;

{ ---- PHASE 4: the rate limiter over an in-process TCacheStore ---- }

procedure TFirewallEngineTest.ARateLimitAnswers429WithRetryAfter;
var
  Store: IStorage;
  Cfg: TCacheStoreConfig;
  Cache: TCacheStore;
  Counter: TFirewallCacheRateCounter;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  RL: TFirewallRule;
begin
  { DECISIONS 10 and 22: the counter is ONE CACHE KEY in a single store, so
    the limit is the same in every web worker. v1's store is in-process. }
  Store := LocalStorage(MakeRoot);
  Cfg := DefaultCacheStoreConfig;
  Cache := TCacheStore.Create(Cfg, ClockMs);
  try
    Counter := TFirewallCacheRateCounter.Create(Cache);
    FW := TFirewall.Create(Store, Counter);
    try
      FW.Clock := ClockMs;
      FW.PeerLookup := PeerAt;
      RL := Rule('api-limit', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
      RL.Action.Kind := faRateLimit;
      RL.Action.Limit := 2;
      RL.Action.WindowMs := 1000;
      AssertTrue('the rate-limit rule is stored', FW.AddRule(RL, Err));

      Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
      C := Ctx;
      C.Slot := 5;
      FPeerSlot := 5;
      FPeerAddr := '203.0.113.7';
      Call := FW.AsMiddleware;

      { UNDER THE LIMIT: the handler answers. }
      FHandlerRan := False;
      AssertTrue('hit 1 is allowed', Call(Req, FResp, C, Terminal));
      AssertTrue('and the handler ran', FHandlerRan);
      FResp.ReleaseBody;
      FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);
      FHandlerRan := False;
      AssertTrue('hit 2 is allowed', Call(Req, FResp, C, Terminal));
      AssertTrue('and the handler ran', FHandlerRan);
      FResp.ReleaseBody;
      FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);

      { OVER IT: 429 and a Retry-After. }
      FHandlerRan := False;
      AssertTrue('hit 3 answers', Call(Req, FResp, C, Terminal));
      AssertEquals('with 429', 429, FResp.Status);
      AssertFalse('and the handler does NOT run', FHandlerRan);
      AssertTrue('a Retry-After is set', FResp.HasHeader('Retry-After'));
      AssertTrue('and it is a positive number of seconds',
        StrToIntDef(SliceText(FResp.GetHeader('Retry-After')), 0) > 0);

      { THE WINDOW EXPIRES AND THE NEXT REQUEST PASSES: the key's own deadline
        is the window, so the counter resets with no writer. }
      FResp.ReleaseBody;
      FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);
      FNow := FNow + 1001;
      FHandlerRan := False;
      AssertTrue('after the window the request is allowed again',
        Call(Req, FResp, C, Terminal));
      AssertTrue('and the handler runs', FHandlerRan);

      { THE COUNTER IS A CACHE KEY, NOT A WORKER-LOCAL INT: a second firewall
        sharing the same store sees the same count, so the limit holds across
        workers. }
      FResp.ReleaseBody;
      FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);
      FHandlerRan := False;
      AssertTrue('hit 2 after the reset is allowed',
        Call(Req, FResp, C, Terminal));
      FResp.ReleaseBody;
      FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);
      AssertTrue('hit 3 after the reset is 429 again',
        Call(Req, FResp, C, Terminal));
      AssertEquals('with 429', 429, FResp.Status);
    finally
      FW.Free;
    end;
  finally
    Cache.Free;
  end;
end;

procedure TFirewallEngineTest.ARateLimitIsTheSameInEveryWorker;
var
  Store: IStorage;
  Cfg: TCacheStoreConfig;
  Cache: TCacheStore;
  CounterA, CounterB: TFirewallCacheRateCounter;
  A, B: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  CallA, CallB: TMiddleware;
  RL: TFirewallRule;
  Allowed, Denied: Integer;
  I: Integer;

  procedure Hit(Call: TMiddleware);
  begin
    FResp.ReleaseBody;
    FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);
    FHandlerRan := False;
    Call(Req, FResp, C, Terminal);
    if FResp.Status = 429 then
      Inc(Denied)
    else
      Inc(Allowed);
  end;

begin
  { THE SPEC'S INTEGRATION TEST, in the shape v1 can satisfy: TWO FIREWALLS
    over ONE cache store, which is what two web workers share when the counter
    is a cache key rather than a worker-local int. Decision 10's other half —
    two web workers against ONE cache WORKER over the network — needs the RESP
    client and is the deferred cluster-phase item. }
  Store := LocalStorage(MakeRoot);
  Cfg := DefaultCacheStoreConfig;
  Cache := TCacheStore.Create(Cfg, ClockMs);
  try
    CounterA := TFirewallCacheRateCounter.Create(Cache);
    CounterB := TFirewallCacheRateCounter.Create(Cache);
    A := TFirewall.Create(Store, CounterA);
    try
      A.Clock := ClockMs;
      A.PeerLookup := PeerAt;
      B := TFirewall.Create(Store, CounterB);
      try
        B.Clock := ClockMs;
        B.PeerLookup := PeerAt;
        RL := Rule('api-limit', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
        RL.Action.Kind := faRateLimit;
        RL.Action.Limit := 4;
        RL.Action.WindowMs := 60000;
        AssertTrue('the rule is stored (A writes, B loads the same store)',
          A.AddRule(RL, Err));
        { B loads the rule the store now holds. }
        AssertTrue('B reloads', B.Reload(Err));

        Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
        C := Ctx;
        C.Slot := 5;
        FPeerSlot := 5;
        FPeerAddr := '203.0.113.7';
        CallA := A.AsMiddleware;
        CallB := B.AsMiddleware;
        Allowed := 0;
        Denied := 0;

        { EIGHT REQUESTS ALTERNATING BETWEEN THE TWO, against a limit of FOUR.
          If the count were worker-local each firewall would count its own four
          and every request would pass; because it is a cache key, exactly four
          pass. }
        for I := 1 to 8 do
          if Odd(I) then
            Hit(CallA)
          else
            Hit(CallB);

        AssertEquals('exactly the limit was allowed across both workers',
          4, Allowed);
        AssertEquals('and the rest were 429', 4, Denied);
      finally
        B.Free;
      end;
    finally
      A.Free;
    end;
  finally
    Cache.Free;
  end;
end;

procedure TFirewallEngineTest.ARateLimitFailsOpenWhenTheCounterRefuses;
var
  Store: IStorage;
  Cfg: TCacheStoreConfig;
  Tiny: TCacheStore;
  Counter: TFirewallCacheRateCounter;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  RL: TFirewallRule;
  RetryMs: Integer;
  CounterErr: string;
begin
  { DECISION 22 AND THE SPEC'S ERROR TABLE: a full store means the counter
    cannot count, and a rate limiter that cannot count must not become a second
    outage — the request is ALLOWED and the refusal is counted. }
  Store := LocalStorage(MakeRoot);
  Cfg := DefaultCacheStoreConfig;
  { ONE BYTE of budget: the very first counter write cannot fit, so every Hit
    is refused with irOutOfMemory. }
  Cfg.MaxBytes := 1;
  Tiny := TCacheStore.Create(Cfg, ClockMs);
  try
    Counter := TFirewallCacheRateCounter.Create(Tiny);
    FW := TFirewall.Create(Store, Counter);
    try
      FW.Clock := ClockMs;
      RL := Rule('api-limit', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
      RL.Action.Kind := faRateLimit;
      RL.Action.Limit := 1;
      RL.Action.WindowMs := 1000;
      AssertTrue('the rule is stored', FW.AddRule(RL, Err));
      Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
      C := Ctx;
      C.Slot := 5;
      Call := FW.AsMiddleware;

      FHandlerRan := False;
      AssertTrue('a refused counter ALLOWS the request',
        Call(Req, FResp, C, Terminal));
      AssertTrue('the handler runs', FHandlerRan);
      AssertTrue('and the refusal is counted', Counter.Failures >= 1);

      { A LIMIT OF ZERO IS NOT A RATE LIMIT: refused, fails open, counted. }
      RetryMs := 0;
      CounterErr := '';
      AssertTrue('a zero limit does not deny',
        Counter.Hit('k', 0, 1000, RetryMs, CounterErr));
      AssertTrue('and the refusal is counted', Counter.Failures >= 2);

      { A WINDOW OF ZERO IS THE SAME: no window, no limit. }
      AssertTrue('a zero window does not deny',
        Counter.Hit('k', 5, 0, RetryMs, CounterErr));
      AssertTrue('and the refusal is counted', Counter.Failures >= 3);
    finally
      FW.Free;
    end;
  finally
    Tiny.Free;
  end;
end;

procedure TFirewallEngineTest.ARateLimitFailsOpenWhenTheCacheIsUnreachable;
var
  Store: IStorage;
  Counter: TUnreachableRateCounter;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  RL: TFirewallRule;
begin
  { THE SPEC'S ERROR TABLE: "the cache worker is unreachable, or its store
    refuses the write (-OOM) -> the request is ALLOWED and the failure is
    COUNTED — rate limiting fails OPEN, never closed". The full-store case has
    its own test; this is the refused connection, which reaches the firewall as
    a True-with-an-error from a different IFirewallRateCounter. }
  Store := LocalStorage(MakeRoot);
  Counter := TUnreachableRateCounter.Create;
  FW := TFirewall.Create(Store, Counter);
  try
    FW.Clock := ClockMs;
    RL := Rule('api-limit', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
    RL.Action.Kind := faRateLimit;
    RL.Action.Limit := 1;
    RL.Action.WindowMs := 1000;
    AssertTrue('the rule is stored', FW.AddRule(RL, Err));
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    C := Ctx;
    C.Slot := 5;
    Call := FW.AsMiddleware;

    { A LIMIT OF 1 AND THE COUNTER CANNOT COUNT: the request must still be
      ALLOWED — one refusal must not lock the API out. }
    FHandlerRan := False;
    AssertTrue('an unreachable counter ALLOWS the request',
      Call(Req, FResp, C, Terminal));
    AssertTrue('the handler runs', FHandlerRan);
    AssertEquals('the counter was asked', 1, Counter.Calls);
    AssertTrue('and the FIREWALL counted the failure',
      FW.RateFailures = 1);

    { EVERY REQUEST WHILE IT IS UNREACHABLE FAILS OPEN, AND COUNTS: the count
      is how an operator sees that rate limiting is not actually in force. }
    FHandlerRan := False;
    AssertTrue('a second request is allowed too',
      Call(Req, FResp, C, Terminal));
    AssertTrue('the handler runs', FHandlerRan);
    AssertTrue('and the failure count grew', FW.RateFailures = 2);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.ARateLimitRuleNeedsACounter;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  RL: TFirewallRule;
begin
  { THE SPEC'S CONTRACT: "nil means rate-limit rules are refused at load with a
    reason rather than silently allowing". The refusal lands in LastError, where
    an operator sees it — not at request time, where the only symptom would be
    a 503 nobody could connect to a missing constructor argument. }
  Store := LocalStorage(MakeRoot);
  RL := Rule('api-limit', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
  RL.Action.Kind := faRateLimit;
  RL.Action.Limit := 10;
  RL.Action.WindowMs := 1000;

  { A FIREWALL WITH NO COUNTER: the stored rate-limit rule fails the load. }
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    AssertFalse('the rule is refused without a counter',
      FW.AddRule(RL, Err));
    AssertTrue('with a reason naming the counter',
      Pos('counter', Err) > 0);
  finally
    FW.Free;
  end;

  { THE SAME STORE WITH A COUNTER: the rule loads. }
  FW := TFirewall.Create(Store, TFirewallCacheRateCounter.Create);
  try
    FW.Clock := ClockMs;
    AssertTrue('the rule is accepted once a counter exists',
      FW.AddRule(RL, Err));
  finally
    FW.Free;
  end;
end;

{ ---- the route condition (TRouteMatch.Pattern) ---- }

procedure TFirewallEngineTest.ARouteRuleIsRefusedWhenTheFirewallHasNoRouter;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
begin
  { PLUGGABILITY. The firewall takes a router because a `route` condition needs
    one, but the router is an OPTIONAL module: an app that serves a single
    JSON-RPC handler has none. A route rule handed to a firewall with no router
    must be REFUSED with a reason — leaving it in the set would be a rule that
    silently never matches, which is the failure shape this feature refuses
    everywhere else (a rate-limit rule with no counter). }
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;

    AssertFalse('a route rule is refused with no router',
      FW.AddRule(Rule('by-route', 1,
        [Group(gmAll, [Cond(fcRoute, '/users/:id')])]), Err));
    AssertTrue('naming the router: ' + Err, Pos('router', Err) > 0);
    AssertEquals('and nothing was stored', 0, FW.Rules.Count);

    { A ROUTE PARAM needs the router too — the params come from the match. }
    AssertFalse('a route-param rule is refused too',
      FW.AddRule(Rule('by-param', 1,
        [Group(gmAll, [Cond(fcRouteParam, 'id=42')])]), Err));
    AssertTrue('naming the router: ' + Err, Pos('router', Err) > 0);

    { EVERYTHING ELSE IS FINE: a firewall with no router is a supported
      configuration, and a rule that does not need the router is accepted. }
    AssertTrue('a path rule is accepted with no router',
      FW.AddRule(DropRule('by-path', '/api'), Err));

    { AND THE LOAD PATH REFUSES THE SAME WAY: a route rule already in the store
      (written by another firewall that HAS a router) fails the load rather
      than sitting inert. }
    AssertTrue('a route rule is written straight to the store',
      Store.WriteAll(FirewallRuleKey('outside'),
        FirewallRuleToText(Rule('outside', 1,
          [Group(gmAll, [Cond(fcRoute, '/users/:id')])])), 0, Err));
    AssertFalse('so the reload is refused', FW.Reload(Err));
    AssertTrue('naming the router: ' + Err, Pos('router', Err) > 0);
    AssertTrue('and the last good set still enforces', FW.Rules.Count = 1);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.TheFirewallWorksWithNoRouter;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Gate: TFirewallRule;
begin
  { A SERVER WITH NO ROUTER IS A SUPPORTED SHAPE: one handler, no route table
    (the JSON-RPC case). The firewall must work there — nothing in the link
    needs a router except an fcRoute condition, and this proves the rest. }
  Store := LocalStorage(MakeRoot);
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    FW.PeerLookup := PeerAt;
    Gate := Rule('gate-api', 1, [Group(gmAll, [Cond(fcPathPrefix, '/api')])]);
    Gate.Action.Kind := faGate;
    Gate.Action.Status := 403;
    AssertTrue('a path rule is stored with no router', FW.AddRule(Gate, Err));
    Call := FW.AsMiddleware;
    C := Ctx;
    C.Slot := 5;
    FPeerSlot := 5;
    FPeerAddr := '203.0.113.7';

    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);
    FHandlerRan := False;
    AssertTrue('the gate answers', Call(Req, FResp, C, Terminal));
    AssertEquals('with its status', 403, FResp.Status);
    AssertFalse('and the handler does not run', FHandlerRan);

    { AN UNMATCHED PATH REACHES THE HANDLER, with no router to 404 it: that is
      the single-handler server's whole point. }
    Req := BuildRequest('GET', '/rpc', ['Host: api.example.com']);
    FHandlerRan := False;
    AssertTrue('a path the rule does not match reaches the handler',
      Call(Req, FResp, C, Terminal));
    AssertTrue('and the handler runs', FHandlerRan);

    { A PEER RULE ALSO WORKS: the peer comes from the app's lookup, not the
      router. }
    AssertTrue('a peer rule is accepted with no router',
      FW.AddRule(Rule('by-peer', 2,
        [Group(gmAll, [Cond(fcPeer, '203.0.113.7')])]), Err));
    Req := BuildRequest('GET', '/rpc', ['Host: api.example.com']);
    FHandlerRan := False;
    AssertFalse('a peer rule drops with no router', Call(Req, FResp, C, Terminal));
    AssertFalse('and the handler did not run', FHandlerRan);
  finally
    FW.Free;
  end;
end;

procedure TFirewallEngineTest.ARouteConditionMatchesTheMatchedPattern;
var
  Store: IStorage;
  R: TRouter;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  ByRoute: TFirewallRule;
begin
  { A `route` CONDITION NAMES THE PATTERN THAT MATCHED, not the path. That is
    the only way to say "this endpoint" without enumerating every id it takes:
    /users/:id covers /users/1 and /users/42 alike, and no path-prefix rule can.
    The link is outermost, so the router has not run when the facts are built —
    the firewall asks it for the match itself. }
  Store := LocalStorage(MakeRoot);
  R := TRouter.Create;
  try
    R.Get('/users/:id', Terminal);
    R.Compile;
    FRouteTable := R;
    FW := TFirewall.Create(Store);
    try
      FW.Clock := ClockMs;
      { THE APP SUPPLIES THE MATCH: the firewall has no router dependency. }
      FW.RouteLookup := RouteLookup;
      ByRoute := Rule('route-drop', 1,
        [Group(gmAll, [Cond(fcRoute, '/users/:id')])]);
      AssertTrue('the route rule is stored', FW.AddRule(ByRoute, Err));
      Call := FW.AsMiddleware;
      C := Ctx;

      { THE PARAMETERISED PATH MATCHES THE ROUTE: /users/42 is not literally
        the pattern, so this can only pass by asking the router. }
      Req := BuildRequest('GET', '/users/42', ['Host: api.example.com']);
      FHandlerRan := False;
      AssertFalse('a rule on the route drops /users/42',
        Call(Req, FResp, C, Terminal));
      AssertFalse('the handler did not run', FHandlerRan);
      AssertEquals('and the last decision names the rule', 'route-drop',
        FW.LastDecision.RuleId);

      { A DIFFERENT PATH IS A DIFFERENT ROUTE: the rule must not fire. }
      FHandlerRan := False;
      Req := BuildRequest('GET', '/health', ['Host: api.example.com']);
      AssertTrue('an unmatched path is not dropped',
        Call(Req, FResp, C, Terminal));
      AssertTrue('and the handler runs', FHandlerRan);
    finally
      FW.Free;
    end;
  finally
    R.Free;
  end;
end;

procedure TFirewallEngineTest.TheRouteMatchIsNotPaidWithoutARouteCondition;
var
  Store: IStorage;
  R: TRouter;
  FW: TFirewall;
  Err: string;
begin
  { THE ROUTER MATCH IS A SECOND MATCH: the link is outermost, so the router
    has not run yet when the facts are built. 104 ns, flat to 10k routes — and
    a rule set that names no route must not pay it, exactly as a set with no
    CIDR rule must not pay ParseIPv4 (FNeedsPeer). }
  Store := LocalStorage(MakeRoot);
  R := TRouter.Create;
  try
    R.Get('/users/:id', Terminal);
    R.Compile;
    FRouteTable := R;
    FW := TFirewall.Create(Store);
    try
      FW.Clock := ClockMs;
      FW.RouteLookup := RouteLookup;
      AssertTrue('a path rule is stored',
        FW.AddRule(DropRule('by-path', '/api'), Err));
      AssertFalse('a set with no route condition does not ask the router',
        FW.Rules.NeedsRoute);

      AssertTrue('a route rule is stored',
        FW.AddRule(Rule('by-route', 2,
          [Group(gmAll, [Cond(fcRoute, '/users/:id')])]), Err));
      AssertTrue('and then it does', FW.Rules.NeedsRoute);

      { THE OTHER TWO GATES, the same claim for the clock and the provider:
        a rule set must not pay a fact no rule asks for. }
      AssertFalse('a set with no window does not read the clock',
        FW.Rules.NeedsClock);
      AssertTrue('a window rule is stored',
        FW.AddRule(Rule('by-window', 3,
          [Group(gmAll, [Cond(fcTimeWindow, '22:00-06:00')])]), Err));
      AssertTrue('and then it does', FW.Rules.NeedsClock);

      AssertFalse('a set with no reputation rule does not ask the provider',
        FW.Rules.NeedsReputation);
      AssertTrue('a reputation rule is stored',
        FW.AddRule(Rule('by-rep', 4,
          [Group(gmAll, [Cond(fcReputation, '50')])]), Err));
      AssertTrue('and then it does', FW.Rules.NeedsReputation);
    finally
      FW.Free;
    end;
  finally
    R.Free;
  end;
end;

{ ---- the route-param and time-window conditions ---- }

procedure TFirewallEngineTest.NeedsFactGatesCoverEveryKind;
var
  Store: IStorage;
  R: TRouter;
  FW: TFirewall;
  Err: string;
  K: TFirewallConditionKind;
  Cond0: TFirewallCondition;
  RL: TFirewallRule;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Fired: Boolean;
  Kinds: TStringArray;
  Rep: TFakeReputation;
begin
  { EVERY CONDITION KIND THE LINK CAN ANSWER MUST ACTUALLY ANSWER. The fact
    gates in BuildFacts fill a fact only when a rule reads it, and a kind left
    off that list reads '' and its rule silently stops matching — no error,
    no warning, just a rule that never fires. This walks the enum. }
  Kinds := ['peer', 'peer-cidr', 'host', 'method', 'path-prefix', 'path-glob',
    'route', 'query-param', 'route-param', 'header', 'principal', 'scope',
    'time-window', 'reputation'];
  Store := LocalStorage(MakeRoot);
  R := TRouter.Create;
  try
    R.Get('/api/users/:id', Terminal);
    R.Compile;
    FRouteTable := R;
    for K := Low(TFirewallConditionKind) to High(TFirewallConditionKind) do
    begin
      { fcPrincipal and fcScope have no input in this fixture (Wirthy.Auth does
        not exist) — assert they do NOT fire rather than pretending. }
      FW := TFirewall.Create(Store);
      try
        FW.Clock := ClockMs;
        FW.PeerLookup := PeerAt;
        FW.RouteLookup := RouteLookup;
        C := Ctx;
        C.Slot := 5;
        FPeerSlot := 5;
        FPeerAddr := '203.0.113.7';
        { THE TARGET CARRIES A QUERY: fcQueryParam reads the query string, so a
          request without one cannot exercise that kind. BuildRequest splits at
          the '?', so the path stays /api/users/42. }
        Req := BuildRequest('GET', '/api/users/42?page=2',
          ['Host: api.example.com', 'Accept: */*']);
        { the facts this fixture can supply }
        FW.AllowList := nil;
        { fcReputation reads a score from the app's provider. A FRESH provider
          per iteration: FW holds an interface reference and FW.Free releases
          it, so one object reused across iterations would be a use-after-free. }
        Rep := TFakeReputation.Create;
        Rep.Peer := '203.0.113.7';
        Rep.Value := 60;
        Rep.Known := True;
        FW.Reputation := Rep;
        Cond0 := Cond(K, ValueFor(K));
        RL := Rule('k', 1, [Group(gmAll, [Cond0])]);
        RL.Action.Kind := faGate;
        RL.Action.Status := 403;
        AssertTrue('rule stored for ' + Kinds[Ord(K)], FW.AddRule(RL, Err));
        Call := FW.AsMiddleware;
        { A FRESH RESPONSE PER ITERATION. FResp is the fixture's one record
          and its status survives a call that wrote nothing, so reading
          FResp.Status read the PREVIOUS kind's 403 — which is how
          fcPrincipal appeared to fire. FHandlerRan is the unambiguous
          signal: the handler runs iff no rule fired. }
        FResp.ReleaseBody;
        FResp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);
        FHandlerRan := False;
        Call(Req, FResp, C, Terminal);
        Fired := not FHandlerRan;
        case K of
          fcPrincipal, fcScope:
            AssertFalse('kind ' + Kinds[Ord(K)] + ' has no fact yet', Fired);
        else
          AssertTrue('kind ' + Kinds[Ord(K)] + ' fires through the link', Fired);
        end;
      finally
        FW.Free;
      end;
    end;
  finally
    R.Free;
  end;
end;

procedure TFirewallEngineTest.ARouteParamConditionMatchesTheBoundParam;
var
  Store: IStorage;
  R: TRouter;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  ByParam: TFirewallRule;
begin
  { A ROUTE PARAM condition names a bound parameter and its value. The params
    come from the router match the link asks for, so this exercises the whole
    path: pattern -> params -> facts -> condition. }
  Store := LocalStorage(MakeRoot);
  R := TRouter.Create;
  try
    R.Get('/users/:id', Terminal);
    R.Compile;
    FRouteTable := R;
    FW := TFirewall.Create(Store);
    try
      FW.Clock := ClockMs;
      FW.RouteLookup := RouteLookup;
      ByParam := Rule('no-user-42', 1,
        [Group(gmAll, [Cond(fcRouteParam, 'id=42')])]);
      AssertTrue('the rule is stored', FW.AddRule(ByParam, Err));
      Call := FW.AsMiddleware;
      C := Ctx;

      { THE BOUND PARAM MATCHES: /users/42 binds id=42. }
      Req := BuildRequest('GET', '/users/42', ['Host: api.example.com']);
      FHandlerRan := False;
      AssertFalse('a rule on id=42 drops /users/42',
        Call(Req, FResp, C, Terminal));
      AssertFalse('the handler did not run', FHandlerRan);

      { A DIFFERENT VALUE IS NOT THE SAME PARAM. }
      FHandlerRan := False;
      Req := BuildRequest('GET', '/users/7', ['Host: api.example.com']);
      AssertTrue('a rule on id=42 leaves /users/7 alone',
        Call(Req, FResp, C, Terminal));
      AssertTrue('and the handler runs', FHandlerRan);

      { NO ROUTE MATCH AT ALL: no params, so no param condition can hold. }
      FHandlerRan := False;
      Req := BuildRequest('GET', '/health', ['Host: api.example.com']);
      AssertTrue('an unrouted path has no params to match',
        Call(Req, FResp, C, Terminal));
      AssertTrue('and the handler runs', FHandlerRan);
    finally
      FW.Free;
    end;
  finally
    R.Free;
  end;
end;

procedure TFirewallEngineTest.ATimeWindowConditionMatchesTheMinuteOfDay;
var
  Rules: TFirewallRuleArray;
  S: TFirewallRuleSet;
  D: TFirewallDecision;
  F: TFirewallFacts;
  Night: TFirewallRule;
begin
  { THE WINDOW IS A WINDOW OF THE DAY, tested on the facts with an injected
    minute — the engine takes the value, so nothing here has to mock a clock.
    "22:00-06:00" (1320-360) WRAPS midnight: it covers 22:00..23:59 AND
    00:00..05:59. A plain range test would make that window empty. }
  Night := Rule('night', 1,
    [Group(gmAll, [Cond(fcTimeWindow, '22:00-06:00')])]);
  SetLength(Rules, 1);
  Rules[0] := Night;
  S := TFirewallRuleSet.Create(Rules);
  try
    F := Facts;
    F.TimeOfDayMinutes := 23 * 60;         { 23:00 — inside }
    AssertTrue('23:00 is inside 22:00-06:00', S.Evaluate(F, 0, D));
    F.TimeOfDayMinutes := 3 * 60;          { 03:00 — inside the wrapped half }
    AssertTrue('03:00 is inside the wrapped half', S.Evaluate(F, 0, D));
    F.TimeOfDayMinutes := 12 * 60;         { 12:00 — outside }
    AssertFalse('12:00 is outside', S.Evaluate(F, 0, D));
    F.TimeOfDayMinutes := 6 * 60;          { 06:00 — the END, excluded }
    AssertFalse('06:00 is the end of the window, excluded',
      S.Evaluate(F, 0, D));
  finally
    S.Free;
  end;

  { A WINDOW THAT DOES NOT WRAP: end-EXCLUSIVE, so a business-hours block does
    not include the closing minute. }
  SetLength(Rules, 1);
  Rules[0] := Rule('day', 1,
    [Group(gmAll, [Cond(fcTimeWindow, '09:00-17:00')])]);
  S := TFirewallRuleSet.Create(Rules);
  try
    F := Facts;
    F.TimeOfDayMinutes := 9 * 60;
    AssertTrue('09:00 is inside 09:00-17:00', S.Evaluate(F, 0, D));
    F.TimeOfDayMinutes := 16 * 60 + 59;
    AssertTrue('16:59 is inside', S.Evaluate(F, 0, D));
    F.TimeOfDayMinutes := 17 * 60;
    AssertFalse('17:00 is excluded', S.Evaluate(F, 0, D));
    F.TimeOfDayMinutes := 8 * 60 + 59;
    AssertFalse('08:59 is outside', S.Evaluate(F, 0, D));
  finally
    S.Free;
  end;

  { NO CLOCK: -1 means unknown, and a window must NOT match rather than guess.
    A rule that can only be answered by a clock which is not there has no
    business firing. }
  SetLength(Rules, 1);
  Rules[0] := Night;
  S := TFirewallRuleSet.Create(Rules);
  try
    F := Facts;
    F.TimeOfDayMinutes := -1;
    AssertFalse('with no clock a window never matches', S.Evaluate(F, 0, D));
  finally
    S.Free;
  end;
end;

procedure TFirewallEngineTest.AReputationConditionMatchesTheProviderScore;
var
  Store: IStorage;
  FW: TFirewall;
  Err: string;
  Req: TRequest;
  C: TRequestContext;
  Call: TMiddleware;
  Rep: TFakeReputation;
  ByRep: TFirewallRule;
  Before: Integer;
begin
  { THE LIBRARY SHIPS NO DATA FILE (decision 16): the app supplies the score.
    A score AT OR ABOVE the threshold matches — higher is worse. }
  Store := LocalStorage(MakeRoot);
  Rep := TFakeReputation.Create;
  Rep.Peer := '203.0.113.7';
  Rep.Value := 60;
  Rep.Known := True;
  FW := TFirewall.Create(Store);
  try
    FW.Clock := ClockMs;
    FW.PeerLookup := PeerAt;
    FW.Reputation := Rep;
    ByRep := Rule('scrub', 1, [Group(gmAll, [Cond(fcReputation, '50')])]);
    AssertTrue('the rule is stored', FW.AddRule(ByRep, Err));
    Call := FW.AsMiddleware;
    C := Ctx;
    C.Slot := 5;
    FPeerSlot := 5;
    FPeerAddr := '203.0.113.7';
    Req := BuildRequest('GET', '/api/users', ['Host: api.example.com']);

    { 60 >= 50: the rule fires and the request is dropped. }
    FHandlerRan := False;
    AssertFalse('a score at or above the threshold drops',
      Call(Req, FResp, C, Terminal));
    AssertFalse('the handler did not run', FHandlerRan);
    AssertTrue('the provider was asked', Rep.Calls >= 1);

    { 10 < 50: the rule does not fire, the handler runs. }
    Rep.Value := 10;
    FHandlerRan := False;
    AssertTrue('a score below the threshold passes',
      Call(Req, FResp, C, Terminal));
    AssertTrue('and the handler runs', FHandlerRan);

    { NO SCORE: the provider answers False, and a condition on an unknown score
      must NOT match — fail closed, never guess a clean address. }
    Rep.Known := False;
    FHandlerRan := False;
    AssertTrue('an unknown score never matches',
      Call(Req, FResp, C, Terminal));
    AssertTrue('and the handler runs', FHandlerRan);

    { A NON-NUMERIC THRESHOLD never matches: a malformed rule must not become a
      rule that fires on everything. The good rule goes first — two rules at the
      same priority are ordered by insertion, so leaving `scrub` in place would
      answer with IT and the assertion would pass for the wrong reason. }
    AssertTrue('the good rule is removed', FW.RemoveRule('scrub', Err));
    Rep.Known := True;
    Rep.Value := 9999;
    AssertTrue('a malformed threshold is stored', FW.AddRule(
      Rule('bad-threshold', 1, [Group(gmAll, [Cond(fcReputation, 'high')])]),
      Err));
    AssertEquals('only the malformed rule is left', 1, FW.Rules.Count);
    FHandlerRan := False;
    AssertTrue('a non-numeric threshold never matches',
      Call(Req, FResp, C, Terminal));
    AssertTrue('and the handler runs', FHandlerRan);

    { THE GATE (NeedsReputation): a score is a PROVIDER CALL, so a rule set
      with no reputation condition must not ask for one. With the reputation
      rule replaced by a path rule the counter must not move. }
    AssertTrue('the malformed rule is removed',
      FW.RemoveRule('bad-threshold', Err));
    AssertTrue('a path rule is stored',
      FW.AddRule(DropRule('by-path', '/api'), Err));
    Before := Rep.Calls;
    FHandlerRan := False;
    Call(Req, FResp, C, Terminal);
    AssertEquals('the provider was NOT asked without a reputation rule',
      Before, Rep.Calls);
  finally
    { FW owns the interface reference (FReputation is an interface field, so
      the compiler finalises it), and Rep is a TInterfacedObject: freeing it
      here as well is a DOUBLE FREE — the access violation that proved it. }
    FW.Free;
  end;
end;

initialization
  RegisterTest(TFirewallEngineTest);
end.
