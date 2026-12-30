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

initialization
  RegisterTest(TFirewallEngineTest);
end.
