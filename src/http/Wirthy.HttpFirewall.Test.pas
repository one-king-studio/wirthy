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
  Wirthy.Storage, Wirthy.HttpFirewall;

type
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
    procedure ARuleTextRoundTripsAndRefusesAMalformedRule;
    procedure ARuleIsRemovedFromTheStoreAndTheSet;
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
end;

procedure TFirewallEngineTest.TearDown;
begin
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
  FW := TFirewall.Create(nil, Store);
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
  FW := TFirewall.Create(nil, Store);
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
  A := TFirewall.Create(nil, Store);
  try
    A.Clock := ClockMs;
    B := TFirewall.Create(nil, Store);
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
  FW := TFirewall.Create(nil, Store);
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
    FW := TFirewall.Create(nil, Store);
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

initialization
  RegisterTest(TFirewallEngineTest);
end.
