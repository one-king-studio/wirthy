unit Wirthy.HttpFirewall.Test;
{ The firewall's PURE rule engine — facts in, decision out.

  No HTTP, no socket, no reactor: every test builds a TFirewallFacts value and
  a rule set and asserts the value the engine answers. That is what makes the
  rule model testable before the middleware link exists (SPEC testing
  requirements, the Phase 1 bullets). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, Wirthy.HttpFirewall;

type
  TFirewallEngineTest = class(TTestCase)
  private
    function Facts: TFirewallFacts;
    function Cond(AKind: TFirewallConditionKind; const AValue: string;
      ANegate: Boolean = False): TFirewallCondition;
    function Group(AMode: TFirewallGroupMode;
      const AConds: array of TFirewallCondition): TFirewallGroup;
    function Rule(const AId: string; APriority: Integer;
      const AGroups: array of TFirewallGroup): TFirewallRule;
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
  end;

implementation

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

initialization
  RegisterTest(TFirewallEngineTest);
end.
