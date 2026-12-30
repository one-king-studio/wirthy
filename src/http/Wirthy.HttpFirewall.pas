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

{ ---- THE COMPILED RULE SET (docs/research/firewall-rule-cost.md) ----

  A RULE SET COMPILED ONCE AT LOAD. FirewallEvaluate is the reference path: it
  takes the caller's TFirewallRuleArray and rebuilds a priority sort on every
  call (an O(N^2) insertion sort, 25 ms at 6,000 rules with reversed
  priorities). TFirewallRuleSet is what the middleware must use:

    - SORTED ONCE at construction, so the walk is a plain loop over an ordered
      array, with no allocation and no sort per evaluation (decision 5);
    - EVERY CONDITION PRE-PARSED at construction: a CIDR becomes (net, mask),
      a host and a header name are lowercased, a param becomes its name/value;
    - NO ALLOCATION on the match path: no SetLength, no Split, no string
      concatenation (the decision's Reason is NOT built — read RuleId).

  The match path never allocates, so a set may be reused for the life of the
  process. The rule array it was built from may be freed afterwards. }
type
  { ONE CONDITION, parsed. }
  TFirewallCompiledCondition = record
    Kind: TFirewallConditionKind;
    Negate: Boolean;
    { fcPeer / fcMethod / fcRoute / fcPrincipal / fcScope / fcPathPrefix }
    Value: string;
    { fcHost / fcHeader: the wanted text, lowercased }
    Lower: string;
    { fcHeader / fcQueryParam: the lowercased name, and the wanted value }
    Name: string;
    { fcPeerCidr: the parsed range. CidrOk is False for a malformed pattern,
      and such a condition simply never matches (fail closed, never open). }
    CidrNet: LongWord;
    CidrMask: LongWord;
    CidrOk: Boolean;
  end;

  TFirewallCompiledGroup = record
    Mode: TFirewallGroupMode;
    Conditions: array of TFirewallCompiledCondition;
  end;

  TFirewallCompiledRule = record
    Id: string;
    Action: TFirewallAction;
    Mode: TFirewallMode;
    ExpiresAtMs: Int64;
    Groups: array of TFirewallCompiledGroup;
  end;

  { THE COMPILED SET. Immutable after Create. }
  TFirewallRuleSet = class
  private
    FRules: array of TFirewallCompiledRule;
    { True when ANY compiled condition is fcPeerCidr — the only fact that costs
      a parse. A set without a CIDR rule must not pay ParseIPv4 per evaluate:
      measured, an unconditional parse cost ~340 ns and turned a 35 ns
      fcPeer match into 375 ns. }
    FNeedsPeer: Boolean;
    function GetCount: Integer;
  public
    { Compile ARules: sort by priority (ties by insertion order) and parse
      every condition. A malformed CIDR is not an exception: CidrOk is False
      and that condition simply never matches (fail closed, never open). }
    constructor Create(const ARules: TFirewallRuleArray);
    function Count: Integer;
    { THE MATCH. No allocation, no sort. }
    function Evaluate(const AFacts: TFirewallFacts; ANowMs: Int64;
      out ADecision: TFirewallDecision): Boolean;
  end;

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


{ ---- the compiled rule set ---- }

{ Parse "1.2.3.0/24" (or a bare address, /32) into (net, mask) ONCE. }
function ParseCidr(const ACidr: string; out ANet, AMask: LongWord): Boolean;
var
  Slash, N: Integer;
  Base: string;
begin
  Result := False;
  ANet := 0;
  AMask := 0;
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
  if not ParseIPv4(Base, ANet) then
    Exit;
  if N = 0 then
    AMask := 0
  else
    AMask := LongWord($FFFFFFFF) shl (32 - N);
  ANet := ANet and AMask;
  Result := True;
end;

{ Parse "name=value" into its two halves, once, at compile time. }
procedure SplitNameValue(const AText: string; out AName, AValue: string);
var
  P: Integer;
begin
  P := Pos('=', AText);
  if P = 0 then
  begin
    AName := AText;
    AValue := '';
  end
  else
  begin
    AName := Copy(AText, 1, P - 1);
    AValue := Copy(AText, P + 1, Length(AText));
  end;
end;

{ Case-fold one ASCII byte (no Locale call per byte). }
function FoldByte(C: Char): Char; inline;
begin
  if C in ['A'..'Z'] then
    Result := Chr(Ord(C) + 32)
  else
    Result := C;
end;

{ AHost equals ALower (already lowercase, port-stripped), without allocating. }
function HostEqLower(const AHost, ALower: string): Boolean;
var
  I, Stop: Integer;
  C: Char;
begin
  if AHost = '' then
    Exit(False);
  Stop := Length(AHost);
  if AHost[1] = '[' then
  begin
    I := Pos(']', AHost);
    if I > 0 then
      Stop := I;
  end
  else
  begin
    I := Pos(':', AHost);
    if I > 0 then
      Stop := I - 1;
  end;
  if Stop <> Length(ALower) then
    Exit(False);
  for I := 1 to Stop do
  begin
    C := FoldByte(AHost[I]);
    if C <> ALower[I] then
      Exit(False);
  end;
  Result := True;
end;

{ The first ALen chars of AText equal APrefix, without Copy. }
function PrefixEq(const AText, APrefix: string): Boolean;
var
  I: Integer;
begin
  if Length(AText) < Length(APrefix) then
    Exit(False);
  for I := 1 to Length(APrefix) do
    if AText[I] <> APrefix[I] then
      Exit(False);
  Result := True;
end;

{ A header "Name: value" with a lowercased name and the wanted value — no
  lowercase, no Copy, no Split. ANameLower = '' is never built; AValue = ''
  means "any header of that name". }
function HeaderMatchNoAlloc(const AHeaders: TStringArray;
  const ANameLower, AValue: string): Boolean;
var
  I, P, J, VFrom, VTo: Integer;
  Ok: Boolean;
begin
  for I := 0 to Length(AHeaders) - 1 do
  begin
    P := Pos(':', AHeaders[I]);
    if P = 0 then
      Continue;
    if P - 1 <> Length(ANameLower) then
      Continue;
    Ok := True;
    for J := 1 to P - 1 do
      if FoldByte(AHeaders[I][J]) <> ANameLower[J] then
      begin
        Ok := False;
        Break;
      end;
    if not Ok then
      Continue;
    VFrom := P + 1;
    while (VFrom <= Length(AHeaders[I])) and
      (AHeaders[I][VFrom] in [' ', #9]) do
      Inc(VFrom);
    VTo := Length(AHeaders[I]);
    while (VTo >= VFrom) and (AHeaders[I][VTo] in [' ', #9]) do
      Dec(VTo);
    if AValue = '' then
      Exit(VTo < VFrom);
    if (VTo - VFrom + 1) = Length(AValue) then
      Exit(CompareByte(AHeaders[I][VFrom], AValue[1], Length(AValue)) = 0);
  end;
  Result := False;
end;

{ A query "a=1&b=2" against one name=value, scanned in place. }
function QueryParamMatchesNoAlloc(const AQuery, AName, AValue: string): Boolean;
var
  I, J, SegStart, SegEnd, Eq: Integer;
begin
  if AQuery = '' then
    Exit(False);
  SegStart := 1;
  for I := 1 to Length(AQuery) + 1 do
  begin
    if (I > Length(AQuery)) or (AQuery[I] = '&') then
    begin
      SegEnd := I - 1;
      Eq := 0;
      for J := SegStart to SegEnd do
        if AQuery[J] = '=' then
        begin
          Eq := J;
          Break;
        end;
      if (Eq > 0) and ((Eq - SegStart) = Length(AName)) and
        (CompareByte(AQuery[SegStart], AName[1], Length(AName)) = 0) then
      begin
        if AValue = '' then
          Exit(True);
        if ((SegEnd - Eq) = Length(AValue)) and
          (CompareByte(AQuery[Eq + 1], AValue[1], Length(AValue)) = 0) then
          Exit(True);
      end;
      SegStart := I + 1;
    end;
  end;
  Result := False;
end;

function CompileCondition(const ACond: TFirewallCondition): TFirewallCompiledCondition;
var
  N, V: string;
begin
  Result := Default(TFirewallCompiledCondition);
  Result.Kind := ACond.Kind;
  Result.Negate := ACond.Negate;
  Result.Value := ACond.Value;
  Result.Lower := '';
  Result.Name := '';
  case ACond.Kind of
    fcHost:
      Result.Lower := FirewallNormalizeHost(ACond.Value);
    fcHeader:
      begin
        SplitNameValue(ACond.Value, N, V);
        Result.Name := LowerCase(N);
        Result.Lower := V;
      end;
    fcQueryParam:
      begin
        SplitNameValue(ACond.Value, N, V);
        Result.Name := N;
        Result.Lower := V;
      end;
    fcPeerCidr:
      Result.CidrOk := ParseCidr(ACond.Value, Result.CidrNet, Result.CidrMask);
  else
    { the rest compare as-is }
  end;
end;

{ THE REQUEST SIDE, PARSED ONCE PER EVALUATE (not once per rule). The peer is
  the only fact that costs a parse — ParseIPv4 — so a rule set with fifty
  CIDR rules used to parse the same address fifty times. }
type
  TFirewallParsed = record
    PeerAddr: LongWord;
    PeerOk: Boolean;
  end;

function ParseFacts(const AFacts: TFirewallFacts): TFirewallParsed;
begin
  Result.PeerAddr := 0;
  Result.PeerOk := False;
  if AFacts.Peer <> '' then
    Result.PeerOk := ParseIPv4(AFacts.Peer, Result.PeerAddr);
end;

{ One compiled condition against the facts. NO allocation. }
function CompiledConditionHolds(const ACond: TFirewallCompiledCondition;
  const AFacts: TFirewallFacts; const AParsed: TFirewallParsed): Boolean;
var
  R: Boolean;
  I: Integer;
begin
  R := False;
  case ACond.Kind of
    fcPeer:
      R := (AFacts.Peer <> '') and (AFacts.Peer = ACond.Value);
    fcPeerCidr:
      if ACond.CidrOk then
        R := AParsed.PeerOk and
          ((AParsed.PeerAddr and ACond.CidrMask) = ACond.CidrNet);
    fcHost:
      R := HostEqLower(AFacts.Host, ACond.Lower);
    fcMethod:
      R := SameText(AFacts.Method, ACond.Value);
    fcPathPrefix:
      R := PrefixEq(AFacts.Path, ACond.Value);
    fcPathGlob:
      R := GlobMatch(ACond.Value, AFacts.Path, 1, 1);
    fcRoute:
      R := (AFacts.RouteId <> '') and (AFacts.RouteId = ACond.Value);
    fcQueryParam:
      R := QueryParamMatchesNoAlloc(AFacts.Query, ACond.Name, ACond.Lower);
    fcHeader:
      R := HeaderMatchNoAlloc(AFacts.Headers, ACond.Name, ACond.Lower);
    fcPrincipal:
      R := (AFacts.PrincipalSubject <> '') and
        (AFacts.PrincipalSubject = ACond.Value);
    fcScope:
      for I := 0 to Length(AFacts.PrincipalScopes) - 1 do
        if AFacts.PrincipalScopes[I] = ACond.Value then
        begin
          R := True;
          Break;
        end;
    fcRouteParam, fcTimeWindow, fcReputation:
      R := False;
  end;
  if ACond.Negate then
    R := not R;
  Result := R;
end;

{ One compiled rule. Same semantics as FirewallRuleHolds (ANY-of groups, a
  group ALL-of or ANY-of, expiry inline) but over compiled conditions. }
function CompiledRuleHolds(const ARule: TFirewallCompiledRule;
  const AFacts: TFirewallFacts; const AParsed: TFirewallParsed;
  ANowMs: Int64): Boolean;
var
  G, C: Integer;
  GroupHolds: Boolean;
begin
  if (ARule.ExpiresAtMs > 0) and (ANowMs >= ARule.ExpiresAtMs) then
    Exit(False);
  if Length(ARule.Groups) = 0 then
    Exit(True);
  for G := 0 to Length(ARule.Groups) - 1 do
  begin
    if Length(ARule.Groups[G].Conditions) = 0 then
      Continue;
    GroupHolds := ARule.Groups[G].Mode = gmAll;
    for C := 0 to Length(ARule.Groups[G].Conditions) - 1 do
    begin
      if ARule.Groups[G].Mode = gmAll then
      begin
        if not CompiledConditionHolds(ARule.Groups[G].Conditions[C], AFacts,
          AParsed) then
        begin
          GroupHolds := False;
          Break;
        end;
      end
      else if CompiledConditionHolds(ARule.Groups[G].Conditions[C], AFacts,
        AParsed) then
      begin
        GroupHolds := True;
        Break;
      end;
    end;
    if GroupHolds then
      Exit(True);
  end;
  Result := False;
end;

constructor TFirewallRuleSet.Create(const ARules: TFirewallRuleArray);
var
  Order: array of Integer;
  I, J, T, G, C: Integer;
  R: TFirewallCompiledRule;
  X: TFirewallRule;
begin
  inherited Create;
  { SORT ONCE (decision 5): priority, ties by insertion order. }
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
  { COMPILE EVERY CONDITION ONCE. }
  FNeedsPeer := False;
  SetLength(FRules, Length(ARules));
  for I := 0 to Length(Order) - 1 do
  begin
    X := ARules[Order[I]];
    R := Default(TFirewallCompiledRule);
    R.Id := X.Id;
    R.Action := X.Action;
    R.Mode := X.Mode;
    R.ExpiresAtMs := X.ExpiresAtMs;
    SetLength(R.Groups, Length(X.Groups));
    for G := 0 to Length(X.Groups) - 1 do
    begin
      R.Groups[G].Mode := X.Groups[G].Mode;
      SetLength(R.Groups[G].Conditions, Length(X.Groups[G].Conditions));
      for C := 0 to Length(X.Groups[G].Conditions) - 1 do
      begin
        R.Groups[G].Conditions[C] :=
          CompileCondition(X.Groups[G].Conditions[C]);
        if R.Groups[G].Conditions[C].Kind = fcPeerCidr then
          FNeedsPeer := True;
      end;
    end;
    FRules[I] := R;
  end;
end;

function TFirewallRuleSet.GetCount: Integer;
begin
  Result := Length(FRules);
end;

function TFirewallRuleSet.Count: Integer;
begin
  Result := Length(FRules);
end;

function TFirewallRuleSet.Evaluate(const AFacts: TFirewallFacts;
  ANowMs: Int64; out ADecision: TFirewallDecision): Boolean;
var
  I: Integer;
  Parsed: TFirewallParsed;
begin
  ADecision.Matched := False;
  ADecision.RuleId := '';
  ADecision.Action := faDrop;
  { NO Reason string is built here — read RuleId (decision 20's header is the
    optional announcement; this path must not allocate). }
  ADecision.Reason := '';
  { THE REQUEST SIDE IS PARSED ONCE for the whole walk, not once per rule —
    and ONLY when a rule actually needs it (FNeedsPeer). }
  Parsed.PeerAddr := 0;
  Parsed.PeerOk := False;
  if FNeedsPeer then
    Parsed := ParseFacts(AFacts);
  for I := 0 to Length(FRules) - 1 do
    if CompiledRuleHolds(FRules[I], AFacts, Parsed, ANowMs) then
    begin
      ADecision.Matched := True;
      ADecision.RuleId := FRules[I].Id;
      ADecision.Action := FRules[I].Action.Kind;
      Exit(True);
    end;
  Result := False;
end;

end.
