program firewall_bench;
{$mode delphi}{$H+}
{ WHAT DOES A FIREWALL DECISION COST, and would a compiler or an FSA pay?

  THE QUESTION. `FirewallEvaluate` walks rules in priority order because a
  priority sort is rebuilt inside the call (an insertion sort over a fresh
  `Order` array). At what rule count does that hurt, and is the per-condition
  work - parsing a CIDR, lowercasing a host, globbing a path - the real cost or
  is the machinery around it?

  THE ARMS (ns per evaluation, same facts every iteration):

    1. SCALING          N rules, the match at the FIRST rule, in the middle, and
                        at the LAST / no match. A decision costs less when the
                        winning rule is early (first match wins), so both ends
                        are reported and the growth between them is the scan.
    2. SORT OVERHEAD    FirewallEvaluate (which sorts + allocates a scratch
                        array every call) against the same rules walked in a
                        loop of FirewallRuleHolds with no sort and no
                        allocation. The difference is machinery, not matching.
    3. CONDITION COST   one rule, one condition, one of each kind: the per-kind
                        price of a match (CIDR parse, host normalise, glob...).

  USAGE: firewall_bench [iterations] }


uses
  {$ifdef unix}cthreads, cwstring, BaseUnix,{$endif}
  SysUtils, TypInfo, Wirthy.HttpFirewall;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;

function clock_gettime(clk_id: TClockId; tp: PTimeSpec): cint; cdecl;
  external 'c' name 'clock_gettime';

function NowNs: Int64;
var
  Ts: TTimeSpec;
begin
  if clock_gettime(CLOCK_MONOTONIC, @Ts) <> 0 then
    Exit(Int64(GetTickCount64) * 1000000);
  Result := Ts.tv_sec * 1000000000 + Ts.tv_nsec;
end;

const
  DefaultIters = 500000;

var
  GIters: Integer;

{ ---- facts ---- }

function MakeFacts: TFirewallFacts;
begin
  Result := Default(TFirewallFacts);
  Result.Path := '/api/users/42';
  Result.RawPath := '/api/users/42';
  Result.Method := 'POST';
  Result.Query := 'page=2&limit=10';
  Result.Host := 'api.example.com';
  Result.Peer := '203.0.113.7';
  SetLength(Result.Headers, 2);
  Result.Headers[0] := 'Content-Type: application/json';
  Result.Headers[1] := 'Accept: */*';
  Result.RouteId := '/api/users/:id';
  { THE NEW FACTS. RouteParams is what fcRouteParam compares; TimeOfDayMinutes
    what fcTimeWindow compares; the score what fcReputation compares. Without
    them the three conditions would read defaults and the bench would price a
    path no request takes. }
  SetLength(Result.RouteParams, 1);
  Result.RouteParams[0] := 'id=42';
  Result.TimeOfDayMinutes := 23 * 60;
  Result.ReputationScore := 60;
  Result.ReputationKnown := True;
  Result.PrincipalSubject := 'user-42';
  SetLength(Result.PrincipalScopes, 2);
  Result.PrincipalScopes[0] := 'read';
  Result.PrincipalScopes[1] := 'write';
end;

{ ---- rule builders ---- }

function Cond(AKind: TFirewallConditionKind; const AValue: string): TFirewallCondition;
begin
  Result := Default(TFirewallCondition);
  Result.Kind := AKind;
  Result.Value := AValue;
end;

function Group(const AConds: array of TFirewallCondition): TFirewallGroup;
var
  I: Integer;
begin
  Result := Default(TFirewallGroup);
  Result.Mode := gmAll;
  SetLength(Result.Conditions, Length(AConds));
  for I := 0 to Length(AConds) - 1 do
    Result.Conditions[I] := AConds[I];
end;

function Rule(const AId: string; APriority: Integer;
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

{ A rule that NEVER matches the bench facts: a path prefix nobody uses. }
function MissRule(AIndex: Integer): TFirewallRule;
begin
  Result := Rule('miss' + IntToStr(AIndex), AIndex,
    [Group([Cond(fcPathPrefix, '/never/' + IntToStr(AIndex))])]);
end;

{ A rule that ALWAYS matches: the bench path prefix. }
function HitRule(AIndex: Integer): TFirewallRule;
begin
  Result := Rule('hit' + IntToStr(AIndex), AIndex,
    [Group([Cond(fcPathPrefix, '/api/')])]);
end;

{ ---- timing ---- }

type
  TBench = class
  public
    procedure Scaling;
    procedure SortOverhead;
    procedure ConditionCost;
    procedure Compiled;
    { THE COMPILED SET'S OWN SCALING: ns per rule on the path a deployment
      actually takes. The Scaling arm above prices the REFERENCE path, whose
      per-call sort dominates; this is the number a discriminator index would
      have to beat. }
    procedure CompiledScaling;
  end;

procedure TBench.Scaling;
var
  Rules: TFirewallRuleArray;
  F: TFirewallFacts;
  D: TFirewallDecision;
  I, K, N, M: Integer;
  T0, T1: Int64;
  Ns: Double;
begin
  WriteLn('SCALING - ns per FirewallEvaluate (same facts, match at a chosen rule)');
  WriteLn('----------------------------------------------------------------------');
  WriteLn(Format('%-8s %12s %12s %12s %12s',
    ['rules', 'match #1', 'match mid', 'match last', 'no match']));
  for K := 1 to 5 do
  begin
    case K of
      1: I := 1;
      2: I := 10;
      3: I := 100;
      4: I := 1000;
    else
      I := 10000;
    end;
    SetLength(Rules, I);
    { every rule misses, except the one under test }
    for N := 0 to I - 1 do
      Rules[N] := MissRule(N);

    { match at the FIRST rule }
    Rules[0] := HitRule(0);
    F := MakeFacts;
    T0 := NowNs;
    for M := 1 to GIters do
      FirewallEvaluate(Rules, F, 0, D);
    T1 := NowNs;
    Ns := (T1 - T0) / GIters;
    Write(Format('%-8d %12.1f', [I, Ns]));

    { match in the MIDDLE }
    Rules[0] := MissRule(0);
    Rules[I div 2] := HitRule(I div 2);
    T0 := NowNs;
    for M := 1 to GIters do
      FirewallEvaluate(Rules, F, 0, D);
    T1 := NowNs;
    Ns := (T1 - T0) / GIters;
    Write(Format(' %12.1f', [Ns]));

    { match at the LAST rule }
    Rules[I div 2] := MissRule(I div 2);
    Rules[I - 1] := HitRule(I - 1);
    T0 := NowNs;
    for M := 1 to GIters do
      FirewallEvaluate(Rules, F, 0, D);
    T1 := NowNs;
    Ns := (T1 - T0) / GIters;
    Write(Format(' %12.1f', [Ns]));

    { and NO rule matches: the whole set is scanned }
    Rules[I - 1] := MissRule(I - 1);
    T0 := NowNs;
    for M := 1 to GIters do
      FirewallEvaluate(Rules, F, 0, D);
    T1 := NowNs;
    Ns := (T1 - T0) / GIters;
    WriteLn(Format(' %12.1f', [Ns]));
  end;
  WriteLn;
end;

procedure TBench.SortOverhead;
var
  Rules: TFirewallRuleArray;
  F: TFirewallFacts;
  D: TFirewallDecision;
  I, K, N, M: Integer;
  T0, T1: Int64;
  WithSort, NoSort: Double;
  Matched: Boolean;
begin
  WriteLn('SORT + ALLOCATION inside FirewallEvaluate, against the same walk without it');
  WriteLn('----------------------------------------------------------------------');
  WriteLn(Format('%-8s %14s %14s %12s',
    ['rules', 'Evaluate (ns)', 'pre-sorted (ns)', 'overhead']));
  for K := 1 to 4 do
  begin
    case K of
      1: I := 10;
      2: I := 100;
      3: I := 1000;
      4: I := 10000;
    else
      I := 10000;
    end;
    SetLength(Rules, I);
    { priorities equal to the index, so the set is ALREADY in priority order }
    for N := 0 to I - 1 do
      Rules[N] := MissRule(N);
    Rules[I - 1] := HitRule(I - 1);
    F := MakeFacts;

    T0 := NowNs;
    for M := 1 to GIters do
      FirewallEvaluate(Rules, F, 0, D);
    T1 := NowNs;
    WithSort := (T1 - T0) / GIters;

    { the same walk with the sort removed: rules are pre-sorted by
      construction, so a plain loop over FirewallRuleHolds is the compiled
      shape a "rule set" would have if it were sorted once at load }
    Matched := False;
    T0 := NowNs;
    for M := 1 to GIters do
    begin
      Matched := False;
      for N := 0 to Length(Rules) - 1 do
        if FirewallRuleHolds(Rules[N], F, 0) then
        begin
          Matched := True;
          Break;
        end;
    end;
    T1 := NowNs;
    NoSort := (T1 - T0) / GIters;
    if not Matched then
      WriteLn('unreachable');

    WriteLn(Format('%-8d %14.1f %14.1f %11.1f%%',
      [Length(Rules), WithSort, NoSort,
       (WithSort - NoSort) / WithSort * 100]));
  end;
  WriteLn;
end;

procedure TBench.ConditionCost;
var
  F: TFirewallFacts;
  D: TFirewallDecision;
  Rules: TFirewallRuleArray;
  C: TFirewallCondition;
  K: Integer;
  T0, T1: Int64;
  Ns: Double;
  procedure RunOne(const AKind: TFirewallConditionKind; const AValue: string);
  var
    K2: Integer;
    Cond0: TFirewallCondition;
  begin
    Cond0 := Cond(AKind, AValue);
    SetLength(Rules, 1);
    Rules[0] := Rule('one', 1, [Group([Cond0])]);
    { one warm-up }
    FirewallEvaluate(Rules, F, 0, D);
    T0 := NowNs;
    for K2 := 1 to GIters do
      FirewallEvaluate(Rules, F, 0, D);
    T1 := NowNs;
    Ns := (T1 - T0) / GIters;
    WriteLn(Format('  %-14s %-28s %10.1f ns   (matches: %s)',
      [GetEnumName(TypeInfo(TFirewallConditionKind), Ord(AKind)),
       '''' + AValue + '''', Ns,
       BoolToStr(FirewallConditionHolds(Cond0, F), True)]));
  end;
begin
  WriteLn('CONDITION COST - one rule, one condition, ns per evaluation');
  WriteLn('----------------------------------------------------------------------');
  F := MakeFacts;
  C := Cond(fcPeer, '');

  RunOne(fcPeer, '203.0.113.7');
  RunOne(fcPeerCidr, '203.0.113.0/24');
  RunOne(fcPeerCidr, '203.0.113.0/32');
  RunOne(fcHost, 'api.example.com');
  RunOne(fcHost, 'other.example.com');
  RunOne(fcMethod, 'POST');
  RunOne(fcPathPrefix, '/api/');
  RunOne(fcPathGlob, '/api/*/42');
  RunOne(fcPathGlob, '/x/*/y/*/z');
  RunOne(fcRoute, '/api/users/:id');
  RunOne(fcQueryParam, 'page=2');
  RunOne(fcHeader, 'Accept=*/*');
  RunOne(fcHeader, 'Content-Type=application/json');
  RunOne(fcPrincipal, 'user-42');
  RunOne(fcScope, 'write');
  RunOne(fcRouteParam, 'id=42');
  RunOne(fcTimeWindow, '22:00-06:00');
  RunOne(fcTimeWindow, '09:00-17:00');
  RunOne(fcReputation, '50');
  WriteLn;
end;
procedure TBench.CompiledScaling;
var
  Rules: TFirewallRuleArray;
  F: TFirewallFacts;
  D: TFirewallDecision;
  S: TFirewallRuleSet;
  I, K, N, M: Integer;
  T0, T1: Int64;
  Ns: Double;
begin
  WriteLn('SCALING OF THE COMPILED SET - ns per Evaluate, no rule matches');
  WriteLn('----------------------------------------------------------------------');
  WriteLn(Format('%-8s %12s %14s', ['rules', 'no match', 'ns per rule']));
  F := MakeFacts;
  for K := 1 to 5 do
  begin
    case K of
      1: I := 1;
      2: I := 10;
      3: I := 100;
      4: I := 1000;
    else
      I := 10000;
    end;
    SetLength(Rules, I);
    for N := 0 to I - 1 do
      Rules[N] := MissRule(N);
    S := TFirewallRuleSet.Create(Rules);
    try
      { one warm-up }
      S.Evaluate(F, 0, D);
      T0 := NowNs;
      for M := 1 to GIters do
        S.Evaluate(F, 0, D);
      T1 := NowNs;
      Ns := (T1 - T0) / GIters;
      WriteLn(Format('%-8d %12.1f %14.2f',
        [I, Ns, Ns / I]));
    finally
      S.Free;
    end;
  end;
  WriteLn;
end;

procedure TBench.Compiled;
var
  F: TFirewallFacts;
  D: TFirewallDecision;
  S: TFirewallRuleSet;
  Rules: TFirewallRuleArray;
  I, K: Integer;
  T0, T1: Int64;
  Ref, Comp: Double;

  procedure One(const AKind: TFirewallConditionKind; const AValue: string);
  var
    K2: Integer;
    T2, T3: Int64;
    R: Double;
    C: Double;
  begin
    SetLength(Rules, 1);
    Rules[0] := Rule('r', 1, [Group([Cond(AKind, AValue)])]);
    S := TFirewallRuleSet.Create(Rules);
    try
      { reference: FirewallEvaluate (sorts + allocates per call) }
      FirewallEvaluate(Rules, F, 0, D);
      T2 := NowNs;
      for K2 := 1 to GIters do
        FirewallEvaluate(Rules, F, 0, D);
      T3 := NowNs;
      R := (T3 - T2) / GIters;
      { compiled: TFirewallRuleSet.Evaluate (no sort, no allocation) }
      S.Evaluate(F, 0, D);
      T2 := NowNs;
      for K2 := 1 to GIters do
        S.Evaluate(F, 0, D);
      T3 := NowNs;
      C := (T3 - T2) / GIters;
      WriteLn(Format('  %-12s %-22s ref %8.1f ns   compiled %8.1f ns   %5.2fx',
        [GetEnumName(TypeInfo(TFirewallConditionKind), Ord(AKind)), AValue,
         R, C, R / C]));
    finally
      S.Free;
    end;
  end;

begin
  WriteLn('COMPILED RULE SET vs the reference path (TFirewallRuleSet, sort once +');
  WriteLn('parsed conditions, no allocation) — one rule, then a 100-rule scan');
  WriteLn('----------------------------------------------------------------------');
  F := MakeFacts;
  One(fcPeerCidr, '203.0.113.0/24');
  One(fcHeader, 'Accept=*/*');
  One(fcQueryParam, 'page=2');
  One(fcHost, 'api.example.com');
  One(fcPathGlob, '/api/*/42');
  One(fcPathPrefix, '/api/');
  One(fcMethod, 'POST');
  One(fcPeer, '203.0.113.7');
  { THE THREE THAT ONLY RECENTLY STARTED MATCHING. The reference path re-parses
    a window per call; the compiled set pre-parsed it at load — that is the
    number worth seeing. }
  One(fcRouteParam, 'id=42');
  One(fcTimeWindow, '22:00-06:00');
  One(fcReputation, '50');

  { the scan: 100 rules, no match — the shape the compiled path must fix }
  SetLength(Rules, 100);
  for I := 0 to 99 do
    Rules[I] := Rule('m' + IntToStr(I), I, [Group([Cond(fcPathPrefix, '/never/' + IntToStr(I))])]);
  S := TFirewallRuleSet.Create(Rules);
  try
    FirewallEvaluate(Rules, F, 0, D);
    T0 := NowNs;
    for K := 1 to 20000 do
      FirewallEvaluate(Rules, F, 0, D);
    T1 := NowNs;
    Ref := (T1 - T0) / 20000;
    S.Evaluate(F, 0, D);
    T0 := NowNs;
    for K := 1 to 20000 do
      S.Evaluate(F, 0, D);
    T1 := NowNs;
    Comp := (T1 - T0) / 20000;
    WriteLn(Format('  100 rules, no match: ref %8.1f ns   compiled %8.1f ns   %5.2fx',
      [Ref, Comp, Ref / Comp]));
  finally
    S.Free;
  end;
  WriteLn;
end;


var
  B: TBench;
begin
  GIters := StrToIntDef(ParamStr(1), DefaultIters);
  if GIters <= 0 then
    GIters := DefaultIters;
  WriteLn(Format('firewall rule engine, %d evaluations per arm', [GIters]));
  WriteLn('======================================================================');
  WriteLn;
  B := TBench.Create;
  try
    B.Scaling;
    B.SortOverhead;
    B.ConditionCost;
    B.Compiled;
    B.CompiledScaling;
  finally
    B.Free;
  end;
end.
