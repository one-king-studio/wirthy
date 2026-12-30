unit Wirthy.HttpFirewall;
{ THE FIREWALL'S PURE RULE ENGINE — facts in, decision out (docs/features/Firewall).

  NO HTTP, NO SOCKET, NO REACTOR IN THIS FILE YET. The rule vocabulary is
  evaluated over a TFirewallFacts value so a rule can be tested without a
  server; the middleware link that builds the facts from a TRequest and applies
  the decision is the next phase (Firewall_v1.TODO.md, Phase 3).

  A RULE IS A SMALL BOOLEAN (SPEC decision 6): the rule holds when ANY of its
  groups holds; a group is ALL-of (gmAll) or ANY-of (gmAny); any single
  condition can be negated. No groups means the rule matches every request —
  the kill-switch shape.

  FIRST MATCH WINS (SPEC decision 5): rules are walked by explicit priority,
  ties by insertion order, and the first rule that holds decides.

  EXPIRY IS INLINE (SPEC decision 12): a rule whose ExpiresAtMs has passed does
  not match, with no writer involved — an agent's block lapses by itself.

  Deviation from the SPEC's contract block, recorded in the TODO: the facts
  carry the principal as plain strings (PrincipalSubject / PrincipalScopes)
  rather than a TPrincipal record, because Wirthy.Auth does not exist yet
  (src/auth is empty; the Auth unit is specced but unwritten). When Auth lands
  the facts can carry the record without changing the engine. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice;

type
  { HOW a request came in — as many conditions as a rule may test. }
  TFirewallFacts = record
    Path: string;              { the decoded path }
    RawPath: string;           { as it arrived }
    Method: string;
    Query: string;             { without the '?' }
    Host: string;              { the Host header, lowercase, port stripped }
    Peer: string;              { the client address }
    Headers: TStringArray;     { "Name: value", one per header }
    RouteId: string;           { the matched route pattern, '' when none }
    PrincipalSubject: string;  { from Auth's link when it is in front }
    PrincipalScopes: TStringArray;
  end;

  { WHAT A RULE CAN LOOK AT. One kind per condition. }
  TFirewallConditionKind = (
    fcPeer, fcPeerCidr, fcHost, fcMethod, fcPathPrefix, fcPathGlob,
    fcRoute, fcQueryParam, fcRouteParam, fcHeader, fcPrincipal, fcScope,
    fcTimeWindow, fcReputation);

  { ONE TEST OVER THE FACTS. Negate inverts it, so an exception is a condition
    ("peer 1.2.3.0/24 AND NOT path /login") rather than a second action. }
  TFirewallCondition = record
    Kind: TFirewallConditionKind;
    { One open string per kind, parsed by the kind. }
    Value: string;
    Negate: Boolean;
  end;

  { A GROUP IS ALL-OF OR ANY-OF, never both. }
  TFirewallGroupMode = (gmAll, gmAny);

  TFirewallGroup = record
    Mode: TFirewallGroupMode;
    Conditions: array of TFirewallCondition;
  end;

  { WHAT FIRES when a rule holds. }
  TFirewallActionKind = (
    faDrop, faGate, faRedirect, faDelay, faRateLimit, faRewrite, faCloseOpen);

  TFirewallAction = record
    Kind: TFirewallActionKind;
    Status: Word;
    Body: string;
    Location: string;
    DelayMs: Integer;
    Limit: Integer;
    WindowMs: Integer;
    RetryAfterSec: Integer;
    HeaderName: string;
    HeaderValue: string;
  end;

  TFirewallMode = (fmEnforce, fmObserve);

  { ONE RULE. The rule holds when ANY of its GROUPS holds; a group holds
    according to its own Mode. No groups means the rule matches every request. }
  TFirewallRule = record
    Id: string;
    Priority: Integer;         { lower runs first; ties by insertion order }
    Groups: array of TFirewallGroup;
    Action: TFirewallAction;
    Mode: TFirewallMode;
    ExpiresAtMs: Int64;        { 0 = never; MONOTONIC ms }
  end;

  TFirewallRuleArray = array of TFirewallRule;

  { WHAT WAS DECIDED, for the log, the counter and a test. }
  TFirewallDecision = record
    Matched: Boolean;
    RuleId: string;
    Action: TFirewallActionKind;
    Reason: string;
  end;

{ Does ONE condition hold against the facts? (Negate applied.) }
function FirewallConditionHolds(const ACond: TFirewallCondition;
  const AFacts: TFirewallFacts): Boolean;

{ Does ONE rule hold? Group ANY-of, condition ALL/ANY, expiry inline. }
function FirewallRuleHolds(const ARule: TFirewallRule;
  const AFacts: TFirewallFacts; ANowMs: Int64): Boolean;

{ Walk the rules by priority and answer the first that holds. }
function FirewallEvaluate(const ARules: TFirewallRuleArray;
  const AFacts: TFirewallFacts; ANowMs: Int64;
  out ADecision: TFirewallDecision): Boolean;

{ Normalise a Host header value: lowercase, port stripped, IPv6 brackets
  kept. Exposed for a test. }
function FirewallNormalizeHost(const AHost: string): string;

implementation

const
  FirewallMaxParamBytes = 4096;

{ ---- small parsers ---- }

function FirewallNormalizeHost(const AHost: string): string;
var
  S: string;
  P: Integer;
begin
  S := LowerCase(Trim(AHost));
  Result := S;
  if S = '' then
    Exit;
  if S[1] = '[' then
  begin
    { an IPv6 literal keeps its brackets and loses the port }
    P := Pos(']', S);
    if P > 0 then
      Result := Copy(S, 1, P);
    Exit;
  end;
  P := Pos(':', S);
  if P > 0 then
    Result := Copy(S, 1, P - 1);
end;

function ParseIPv4(const S: string; out AAddr: LongWord): Boolean;
var
  Parts: TStringArray;
  I, V: Integer;
begin
  Result := False;
  AAddr := 0;
  Parts := S.Split(['.']);
  if Length(Parts) <> 4 then
    Exit;
  for I := 0 to 3 do
  begin
    if Parts[I] = '' then
      Exit;
    if not TryStrToInt(Parts[I], V) then
      Exit;
    if (V < 0) or (V > 255) then
      Exit;
    AAddr := AAddr * 256 + LongWord(V);
  end;
  Result := True;
end;

{ Does APeer lie in ACidr ("1.2.3.0/24") or equal it when no prefix is given? }
function CidrMatches(const APeer, ACidr: string): Boolean;
var
  P, Net, Mask: LongWord;
  Slash, N: Integer;
  Base: string;
begin
  Result := False;
  if not ParseIPv4(APeer, P) then
    Exit;
  Slash := Pos('/', ACidr);
  if Slash = 0 then
  begin
    Base := ACidr;
    N := 32;
  end
  else
  begin
    Base := Copy(ACidr, 1, Slash - 1);
    if not TryStrToInt(Copy(ACidr, Slash + 1, Length(ACidr) - Slash), N) then
      Exit;
  end;
  if (N < 0) or (N > 32) then
    Exit;
  if not ParseIPv4(Base, Net) then
    Exit;
  if N = 0 then
    Mask := 0
  else
    Mask := LongWord($FFFFFFFF) shl (32 - N);
  Result := (P and Mask) = (Net and Mask);
end;

{ A small bounded glob: '*' matches any run, '?' one byte (the storage driver's
  pattern language, generalised here for paths). }
function GlobMatch(const APattern, AText: string;
  APos, TPos: Integer): Boolean;
begin
  while (APos <= Length(APattern)) and (TPos <= Length(AText)) do
  begin
    if APattern[APos] = '*' then
    begin
      while (APos <= Length(APattern)) and (APattern[APos] = '*') do
        Inc(APos);
      if APos > Length(APattern) then
        Exit(True);
      while TPos <= Length(AText) do
      begin
        if GlobMatch(APattern, AText, APos, TPos) then
          Exit(True);
        Inc(TPos);
      end;
      Exit(False);
    end;
    if APattern[APos] = '?' then
    begin
      Inc(APos);
      Inc(TPos);
      Continue;
    end;
    if APattern[APos] <> AText[TPos] then
      Exit(False);
    Inc(APos);
    Inc(TPos);
  end;
  while (APos <= Length(APattern)) and (APattern[APos] = '*') do
    Inc(APos);
  Result := (APos > Length(APattern)) and (TPos > Length(AText));
end;

{ "name=value" against a query string or a header array. }
function NameValueMatches(const ANameValue, AQuery: string): Boolean;
var
  Pairs: TStringArray;
  I: Integer;
begin
  Result := False;
  if ANameValue = '' then
    Exit;
  Pairs := AQuery.Split(['&']);
  for I := 0 to Length(Pairs) - 1 do
    if Pairs[I] = ANameValue then
      Exit(True);
end;

function HeaderMatches(const AHeaders: TStringArray;
  const ANameValue: string): Boolean;
var
  I, P: Integer;
  Name, Value, Want: string;
begin
  Result := False;
  P := Pos('=', ANameValue);
  if P = 0 then
  begin
    { just a name: any header with that name }
    for I := 0 to Length(AHeaders) - 1 do
      if Pos(LowerCase(ANameValue) + ':', LowerCase(AHeaders[I])) = 1 then
        Exit(True);
    Exit;
  end;
  Name := LowerCase(Copy(ANameValue, 1, P - 1));
  Want := Copy(ANameValue, P + 1, Length(ANameValue));
  for I := 0 to Length(AHeaders) - 1 do
  begin
    Value := AHeaders[I];
    P := Pos(':', Value);
    if P = 0 then
      Continue;
    if LowerCase(Copy(Value, 1, P - 1)) = Name then
      if Trim(Copy(Value, P + 1, Length(Value))) = Want then
        Exit(True);
  end;
end;

{ ---- the condition ---- }

function FirewallConditionHolds(const ACond: TFirewallCondition;
  const AFacts: TFirewallFacts): Boolean;
var
  R: Boolean;
  I: Integer;
begin
  R := False;
  case ACond.Kind of
    fcPeer:
      R := (AFacts.Peer <> '') and (AFacts.Peer = ACond.Value);
    fcPeerCidr:
      R := CidrMatches(AFacts.Peer, ACond.Value);
    fcHost:
      R := (AFacts.Host <> '') and
        (FirewallNormalizeHost(AFacts.Host) = FirewallNormalizeHost(ACond.Value));
    fcMethod:
      R := SameText(AFacts.Method, ACond.Value);
    fcPathPrefix:
      R := (Length(AFacts.Path) >= Length(ACond.Value)) and
        (Copy(AFacts.Path, 1, Length(ACond.Value)) = ACond.Value);
    fcPathGlob:
      R := GlobMatch(ACond.Value, AFacts.Path, 1, 1);
    fcRoute:
      R := (AFacts.RouteId <> '') and (AFacts.RouteId = ACond.Value);
    fcQueryParam:
      R := NameValueMatches(ACond.Value, AFacts.Query);
    fcRouteParam:
      { route parameters are not on the facts yet — Phase 1's later bullet }
      R := False;
    fcHeader:
      R := HeaderMatches(AFacts.Headers, ACond.Value);
    fcPrincipal:
      R := (AFacts.PrincipalSubject <> '') and
        (AFacts.PrincipalSubject = ACond.Value);
    fcScope:
      begin
        for I := 0 to Length(AFacts.PrincipalScopes) - 1 do
          if AFacts.PrincipalScopes[I] = ACond.Value then
          begin
            R := True;
            Break;
          end;
      end;
    fcTimeWindow:
      { the clock is not on the facts yet — Phase 1's later bullet }
      R := False;
    fcReputation:
      { the provider is not on the engine yet — Phase 1's later bullet }
      R := False;
  end;
  if ACond.Negate then
    R := not R;
  Result := R;
end;

{ ---- the rule ---- }

function FirewallRuleHolds(const ARule: TFirewallRule;
  const AFacts: TFirewallFacts; ANowMs: Int64): Boolean;
var
  G, C: Integer;
  GroupHolds: Boolean;
begin
  { EXPIRY IS INLINE (decision 12): a lapsed rule does not match. }
  if (ARule.ExpiresAtMs > 0) and (ANowMs >= ARule.ExpiresAtMs) then
    Exit(False);
  { NO GROUPS = MATCHES EVERY REQUEST (the kill-switch shape). }
  if Length(ARule.Groups) = 0 then
    Exit(True);
  { ANY-of the groups. }
  for G := 0 to Length(ARule.Groups) - 1 do
  begin
    if Length(ARule.Groups[G].Conditions) = 0 then
    begin
      { an empty group cannot hold }
      Continue;
    end;
    GroupHolds := ARule.Groups[G].Mode = gmAll;
    for C := 0 to Length(ARule.Groups[G].Conditions) - 1 do
    begin
      if ARule.Groups[G].Mode = gmAll then
      begin
        if not FirewallConditionHolds(ARule.Groups[G].Conditions[C], AFacts) then
        begin
          GroupHolds := False;
          Break;
        end;
      end
      else
      begin
        if FirewallConditionHolds(ARule.Groups[G].Conditions[C], AFacts) then
        begin
          GroupHolds := True;
          Break;
        end;
      end;
    end;
    if GroupHolds then
      Exit(True);
  end;
  Result := False;
end;

function FirewallEvaluate(const ARules: TFirewallRuleArray;
  const AFacts: TFirewallFacts; ANowMs: Int64;
  out ADecision: TFirewallDecision): Boolean;
var
  Order: array of Integer;
  I, J, T: Integer;
begin
  ADecision := Default(TFirewallDecision);
  Result := False;
  { ORDER BY PRIORITY, TIES BY INSERTION (decision 5). An insertion sort over
    indices is enough: a rule set is small (FirewallMaxRules). }
  SetLength(Order, Length(ARules));
  for I := 0 to Length(Order) - 1 do
    Order[I] := I;
  for I := 1 to Length(Order) - 1 do
  begin
    T := Order[I];
    J := I - 1;
    while (J >= 0) and (ARules[Order[J]].Priority > ARules[T].Priority) do
    begin
      Order[J + 1] := Order[J];
      Dec(J);
    end;
    Order[J + 1] := T;
  end;
  for I := 0 to Length(Order) - 1 do
    if FirewallRuleHolds(ARules[Order[I]], AFacts, ANowMs) then
    begin
      ADecision.Matched := True;
      ADecision.RuleId := ARules[Order[I]].Id;
      ADecision.Action := ARules[Order[I]].Action.Kind;
      ADecision.Reason := 'rule ' + ARules[Order[I]].Id;
      Exit(True);
    end;
end;

end.
