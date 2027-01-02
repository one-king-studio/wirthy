unit Wirthy.HttpFirewall;
{ THE FIREWALL — the pure rule engine and its rule store (docs/features/Firewall).

  NO HTTP, NO SOCKET, NO REACTOR IN THIS FILE YET. The rule vocabulary is
  evaluated over a TFirewallFacts value so a rule can be tested without a
  server; the middleware link that builds the facts from a TRequest and applies
  the decision is the next phase (Firewall_v1.TODO.md, Phase 3).

  THREE LAYERS, in the order a request meets them:

    TFirewallFacts -> FirewallEvaluate  (the REFERENCE path: readable, allocates,
                                         rebuilds a priority sort per call — it
                                         stays as the definition and the
                                         differential oracle)
                   -> TFirewallRuleSet  (compiled once at load: sorted, every
                                         condition pre-parsed, no allocation on
                                         the match path. The link uses THIS one)
                   -> TFirewall        (the authority: the IStorage rule store,
                                         the reload, the version, the poll)

  A RULE IS A SMALL BOOLEAN (SPEC decision 6): the rule holds when ANY of its
  groups holds; a group is ALL-of (gmAll) or ANY-of (gmAny); any single
  condition can be negated. No groups means the rule matches every request —
  the kill-switch shape.

  FIRST MATCH WINS (SPEC decision 5): rules are walked by explicit priority,
  ties by insertion order, and the first rule that holds decides.

  EXPIRY IS INLINE (SPEC decision 12): a rule whose ExpiresAtMs has passed does
  not match, with no writer involved — an agent's block lapses by itself.

  THE STORE IS THE AUTHORITY (decision 14): rules live in IStorage (one key per
  rule) and are compiled into a TFirewallRuleSet, which the match path uses and
  which NEVER reads the store. A load failure keeps the LAST GOOD set (decision
  13) — an empty set would silently open everything.

  Deviation from the SPEC's contract block, recorded in the TODO: the facts
  carry the principal as plain strings (PrincipalSubject / PrincipalScopes)
  rather than a TPrincipal record, because Wirthy.Auth does not exist yet
  (src/auth is empty; the Auth unit is specced but unwritten). When Auth lands
  the facts can carry the record without changing the engine. }

{$mode delphi}{$H+}

interface

uses
  {$ifdef unix}BaseUnix,{$endif}
  SysUtils, Wirthy.Slice, Wirthy.Storage, Wirthy.CacheStore, Wirthy.HttpTypes,
  Wirthy.HttpResponse, Wirthy.HttpContext, Wirthy.HttpMiddleware;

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
    { THE BOUND ROUTE PARAMETERS, "name=value" one per entry — the same shape as
      Headers, and for the same reason: a rule names a parameter by name and
      compares its value ("id=42"), and a flat array needs no allocator on the
      match path. Empty when the path matched no pattern. }
    RouteParams: TStringArray;
    { MINUTES SINCE MIDNIGHT, 0..1439, for fcTimeWindow ("22:00-06:00"). -1 means
      "unknown" and a window condition then never matches — a rule that can only
      be answered by a clock must not guess one. The link always fills it. }
    TimeOfDayMinutes: Integer;
    { THE REPUTATION SCORE for the peer, from the app's provider (decision 16).
      ReputationKnown is a SEPARATE flag and not a sentinel: 0 is a legitimate
      score (clean), so -1 could not carry "unknown". A condition on a score
      the provider could not answer for never matches. }
    ReputationScore: Integer;
    ReputationKnown: Boolean;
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
    { fcTimeWindow: the parsed window, in minutes since midnight. Parsed ONCE
      here so the match path needs no Copy — the same reason the CIDR is parsed
      when the set is built. WindowOk is False for a malformed window (never
      matches). }
    WindowFrom: Integer;
    WindowTo: Integer;
    WindowOk: Boolean;
    { fcReputation: the threshold from the condition's Value. A score at or
      above ScoreMin matches (higher is worse — decision 16). ScoreOk is False
      for a non-numeric Value and such a condition never matches. }
    ScoreMin: Integer;
    ScoreOk: Boolean;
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
    { True when ANY compiled condition is fcRoute or fcRouteParam. Those need
      the app's route lookup to run — a match the link cannot read from the
      dispatcher, because the link is outermost and the router has not run yet
      (104 ns, flat to 10k routes). A rule set with no route condition must not
      pay it: this is the same gate FNeedsPeer is, for the same reason. }
    FNeedsRoute: Boolean;
    { True when a rule carries fcTimeWindow: the link must read the clock. A
      set without one must not pay a wall-clock call per request. }
    FNeedsClock: Boolean;
    { True when a rule carries fcReputation: the link must ask the provider for
      a score. A provider call per request for a rule set that has none would
      be a tax with no purpose. }
    FNeedsReputation: Boolean;
    { THE FACTS A RULE SET ACTUALLY READS. Measured: the HTTP `scan` arm cost
      -13.3% of /health while the 10-rule walk itself is 117 ns (1%), so the
      money is in BuildFacts — a SliceText per fact, a Trim+LowerCase for the
      host, and a SliceText plus a concat PER HEADER. A rule set that never
      looks at a header must not build an array of them.

      The gate is per FACT, and every condition kind must be listed here when
      it starts reading one — a fact left out reads '' and a rule silently
      stops matching, which is why NeedsFactGatesCoverEveryKind asserts the
      list against the enum. }
    FNeedsPath: Boolean;        { fcPathPrefix, fcPathGlob }
    FNeedsQuery: Boolean;       { fcQueryParam }
    FNeedsHost: Boolean;        { fcHost }
    FNeedsHeaders: Boolean;     { fcHeader }
    FNeedsPeerFact: Boolean;    { fcPeer, fcPeerCidr (the STRING, not the parse) }
    function GetCount: Integer;
  public
    { Compile ARules: sort by priority (ties by insertion order) and parse
      every condition. A malformed CIDR is not an exception: CidrOk is False
      and that condition simply never matches (fail closed, never open). }
    constructor Create(const ARules: TFirewallRuleArray);
    function Count: Integer;
    { True when a rule carries an fcRoute condition, so the link must ask the
      router which pattern matched. Read by the link; false for every rule set
      that does not name a route. }
    property NeedsRoute: Boolean read FNeedsRoute;
    { True when a rule carries an fcTimeWindow condition, so the link must fill
      TFirewallFacts.TimeOfDayMinutes. }
    property NeedsClock: Boolean read FNeedsClock;
    { True when a rule carries an fcReputation condition, so the link must ask
      the provider for a score. }
    property NeedsReputation: Boolean read FNeedsReputation;
    { Which FACTS the set reads, so BuildFacts fills only those. }
    property NeedsPath: Boolean read FNeedsPath;
    property NeedsQuery: Boolean read FNeedsQuery;
    property NeedsHost: Boolean read FNeedsHost;
    property NeedsHeaders: Boolean read FNeedsHeaders;
    property NeedsPeerFact: Boolean read FNeedsPeerFact;
    { THE MATCH. No allocation, no sort. }
    function Evaluate(const AFacts: TFirewallFacts; ANowMs: Int64;
      out ADecision: TFirewallDecision): Boolean;
    { THE SAME WALK, for the LINK: the decision AND the matched rule's action
      and mode, in one pass. A second lookup by id would be a linear scan over
      the set on every request that matched. }
    function EvaluateRule(const AFacts: TFirewallFacts; ANowMs: Int64;
      out ADecision: TFirewallDecision; out AAction: TFirewallAction;
      out AMode: TFirewallMode): Boolean;
  end;

{ ---- THE RULE STORE, THE RELOAD AND THE VERSION (Phase 2) ----

  THE STORE IS THE AUTHORITY (decision 14); the compiled set is the fast path
  and is NEVER read on the match path. A change reaches a worker by ONE integer
  compare per turn: an in-family writer bumps a shared counter, so the next turn
  obeys; an out-of-family writer bumps the store's version key, so the poll
  (PollMs) picks it up.

  LAYOUT: one key per rule under FirewallRuleKeyPrefix, holding the rule in a
  small line-oriented text form, plus ONE version key holding an Int64. A rule's
  key is the prefix and the rule id, so the id is a key SEGMENT: an id with a
  '/' or '..' in it is refused rather than allowed to walk out of the prefix. }

const
  FirewallRuleKeyPrefix = 'firewall/rules';
  FirewallVersionKey = 'firewall/version';

  { THE BOUNDS (the SPEC's contract block). A set over MaxRules is refused and
    the previous one stays; the poll is one store read per PollMs per worker. }
  FirewallMaxRules = 1024;
  FirewallDefaultPollMs = 1000;
  { A delay is a PARK, not a sleep: past this the link gates with a 503
    instead (decision 9). A rule that parks for a minute is a connection held
    open for a minute. }
  FirewallMaxDelayMs = 10000;

  { THE CACHE TENANT PREFIX (decision 21). Rate-limit counters live in the one
    shared cache worker's keyspace, apart from the auth validity grants and the
    config cache by this prefix: an un-prefixed key written by one tenant is
    servable by another (apps/server/WirthyServer.lpr:738 had to namespace per
    route for exactly that reason). }
  FirewallRateKeyPrefix = 'fw:ratelimit:';
  { 429 Too Many Requests. Not in HttpTypes' status table (that table is the
    parser's and the responder's); a firewall answer, so it is named here. }
  FirewallRateLimitStatus = 429;

type
  { THE INJECTED CLOCK (decision 12) — the TCacheStore convention: a test that
    expires a rule or waits for a poll must not sleep. }
  TFirewallClockMs = function: Int64 of object;

  { THE SHARED VERSION COUNTER — decision 11's IN-FAMILY half. ONE Int64 in an
    anonymous MAP_SHARED block created BEFORE the fork (the TCacheBudget shape),
    so every worker's child inherits the same page. A writer bumps it with one
    interlocked add and every worker's OnTurn sees the change on its NEXT TURN —
    no poll interval, no store read.

    ITS LIMIT, and why the poll still exists: the block lives only in the process
    that created it and the children forked after it. An EXTERNAL agent (another
    parent, another lifetime) cannot map it, so it writes the store's version key
    and the poll picks that up. Both mechanisms, because the agent may be either.

    This class does NOT own the rules: it is one number. The store stays the
    authority (decision 14); the counter only says "look now". }
  TFirewallSharedVersion = class
  private
    FBlock: Pointer;
  public
    constructor Create;
    destructor Destroy; override;
    { The current value. A plain read: one Int64, aligned. }
    function Value: Int64;
    { ONE INTERLOCKED ADD. Safe from any worker in the fork family. }
    procedure Bump;
  end;

  { AN OPTIONAL REPUTATION PROVIDER (decision 16). The library ships no data
    file and no GeoIP dependency: the app supplies the score, and an address
    the provider cannot answer for is simply unknown. }
  IFirewallReputation = interface
    ['{7E4B1C9A-2D63-4F05-8B71-0C9E3A5D2F16}']
    { A score for an address: 0 clean, higher worse. ACached may be True when
      the provider itself caches. False means "no score" — never "score 0". }
    function Score(const APeer: string; out AScore: Integer): Boolean;
  end;

  { THE RATE COUNTER SEAM (decisions 10 and 22). Declared here because the
    firewall's constructor names it; the v1 implementation over an in-process
    TCacheStore is Phase 4. }
  IFirewallRateCounter = interface
    ['{3A9F7C21-5E84-4D6B-9B02-7C1E5A8D3F64}']
    function Hit(const AKey: string; ALimit, AWindowMs: Integer;
      out ARetryAfterMs: Integer; out AError: string): Boolean;
  end;

  { THE PEER ADDRESS SOURCE (decision 2): the app fills a slot-keyed table from
    the core's OnAccept. A missing slot answers False — and then no peer
    condition can match, which is the right way round: an unknown peer is not a
    licence to match a rule that was written about somebody else. }
  TFirewallPeerLookup = function(ASlot: Integer; out APeer: string): Boolean
    of object;

  { THE ROUTE LOOKUP — the ROUTER IS AN OPTIONAL MODULE, and this is how the
    firewall stays independent of it. Same shape as PeerLookup, for the same
    reason: only the app knows whether it has a router, so the app supplies the
    match.

    The link runs OUTERMOST, before the router has run, so `fcRoute` and
    `fcRouteParam` cannot read a match the dispatcher already made. This callback
    makes that match without the firewall knowing what a TRouter is — and a
    firewall with no lookup refuses a route rule at load rather than letting it
    sit inert.

    False means "no route matched" (an unrouted path, or the 405 case where the
    path matched but the method did not): no route condition then holds. }
  TFirewallRouteLookup = function(const ARequest: TRequest;
    out APattern: string; out AParams: TRouteParams): Boolean of object;

  { THE DECISION LOG (decision 20: "counted per rule; logged"). The app's line:
    the firewall does not own a logger (src/http has none), so it reports. }
  TFirewallDecisionLog = procedure(const ADecision: TFirewallDecision) of object;

  { THE DELAY SCHEDULER (decision 9): the app parks and resumes. The firewall
    cannot call TReactor.ResolveParked — src/http may not use src/server. }
  TFirewallSchedule = procedure(ASlot: Integer; ADelayMs: Integer;
    const AStatus: Word; const ABody: string) of object;

  { THE LIVE-CONNECTION CLOSE (decision 18). }
  TFirewallCloseSlot = procedure(ASlot: Integer) of object;

  { THE v1 RATE COUNTER (decision 22): ONE CACHE KEY per (rule, client) in an
    in-process TCacheStore — `IncrBy` is atomic and preserves the TTL, and
    `SetDeadline` is the window. No RESP client exists in the tree, so this is
    what v1 ships; the non-blocking one replaces it behind the same interface.

    A FULL STORE FAILS OPEN (decision 22 / the SPEC's error table): the request
    is ALLOWED and the refusal is counted, because a rate limiter that cannot
    count must not become a second outage. }
  TFirewallCacheRateCounter = class(TInterfacedObject, IFirewallRateCounter)
  private
    FStore: TCacheStore;
    FOwnsStore: Boolean;
    FFailures: Int64;
  public
    { AStore nil: make a private store (a single worker — the deployment v1
      targets). Otherwise the caller's, NOT owned. }
    constructor Create(AStore: TCacheStore = nil);
    destructor Destroy; override;
    function Hit(const AKey: string; ALimit, AWindowMs: Integer;
      out ARetryAfterMs: Integer; out AError: string): Boolean;
    { How many times a counter operation was refused (a full store, a store
      that would not hold the key). An operator reads it; a test asserts it. }
    property Failures: Int64 read FFailures;
    property Store: TCacheStore read FStore;
  end;

function FirewallConditionKindName(AKind: TFirewallConditionKind): string;
function FirewallActionKindName(AKind: TFirewallActionKind): string;
{ The store key of one rule, and the reason it may not be one ('' when ok). }
function FirewallRuleKey(const AId: string): string;
function FirewallRuleIdRefusal(const AId: string): string;
{ THE TEXT FORM: one rule to text, and text back. FromText refuses a malformed
  rule with the reason — an unknown kind or action is a refusal, never a silent
  "matches nothing" (decision 13). }
function FirewallRuleToText(const ARule: TFirewallRule): string;
function FirewallRuleFromText(const AText: string; out ARule: TFirewallRule;
  out AError: string): Boolean;
{ Everything a load must refuse: the id, the action's required fields, the
  action's status range, and each condition's pattern (a CIDR, a name=value,
  a window). }
function FirewallValidateRule(const ARule: TFirewallRule;
  out AError: string): Boolean;
{ True when the rule carries a condition that only the ROUTER can answer
  (fcRoute, fcRouteParam). A firewall with no router must refuse such a rule at
  load with a reason — not let it sit in the set matching nothing. }
function FirewallRuleNeedsRouter(const ARule: TFirewallRule): Boolean;

type
  { THE FIREWALL. One per worker, owned by the app.

    TWO HALVES, and the split is the performance argument: the AUTHORITY half
    (the store, the reload, the version) runs once a turn; the LINK half
    (AsMiddleware) runs once a request and reads only the compiled set. }
  TFirewall = class
  private
    { THE APP'S ROUTE LOOKUP (nil when the app has no router — the pluggable
      case). The firewall has no router dependency: it asks. }
    FRouteLookup: TFirewallRouteLookup;
    FStore: IStorage;
    FList: IStorageList;
    FRate: IFirewallRateCounter;
    FRules: TFirewallRuleSet;
    { The version THIS set was loaded at, and the last poll's clock. Both are
      the whole cost of a turn that changes nothing: one compare, and a store
      read only once per PollMs. }
    FVersion: Int64;
    FLastPollMs: Int64;
    { THE IN-FAMILY COUNTER (decision 11). Nil costs one Assigned test per
      turn: an app that does not share one falls back to the poll alone. NOT
      owned — the app creates it before the fork and every child shares it. }
    FShared: TFirewallSharedVersion;
    { WHAT THIS WORKER LAST SAW in the shared block. Compared with the block's
      own value, NOT with FVersion: the block counts BUMPS and is not the
      store's version key — they start at different numbers and only the block's
      own delta means "somebody wrote". }
    FSharedSeen: Int64;
    FPollMs: Integer;
    FClock: TFirewallClockMs;
    FLastError: string;
    FLoadFailures: Int64;
    FReloads: Int64;
    { THE LINK'S STATE. LastDecision is read after a request; FPeer is a
      firewall-owned buffer because faRewrite must hand ANext a header array
      that outlives this call (decision 17). }
    FLastDecision: TFirewallDecision;
    FPeer: string;
    { faRewrite (decision 17): ARequest is const, so the link copies the record
      and points Headers at FIREWALL-OWNED storage. The bytes are these two
      string arrays (one string per header name/value) and the slices are built
      AFTER all of them are assigned, so a string that moves as it grows cannot
      leave an earlier slice dangling. Lifetime: until the request completes. }
    FRewriteHeaders: array of THeader;
    FRewriteNames: array of string;
    FRewriteValues: array of string;
    { THE KNOBS (the SPEC's names for them). }
    FPeerLookup: TFirewallPeerLookup;
    FSchedule: TFirewallSchedule;
    FCloseSlot: TFirewallCloseSlot;
    FDecisionLog: TFirewallDecisionLog;
    { THE OPTIONAL REPUTATION PROVIDER (decision 16). Nil is the default and
      costs one Assigned test per turn: no provider, no score, and an
      fcReputation condition never matches. }
    FReputation: IFirewallReputation;
    FTrustedProxies: TStringArray;
    FAllowList: TStringArray;
    FAnnounceRule: Boolean;
    FObserved: Int64;
    { RATE-LIMIT FAILURES (the SPEC's error table: "the cache worker is
      unreachable, or its store refuses the write — the request is ALLOWED and
      the failure is COUNTED"). Counted HERE and not only inside the counter,
      because the next IFirewallRateCounter (the RESP client) will not have a
      Failures property — the firewall is the one place every implementation's
      failure passes through. }
    FRateFailures: Int64;
    { PER-RULE COUNTS (decision 20). A parallel array rather than a dictionary:
      the rule ids are few (FirewallMaxRules) and a hit is a linear scan of a
      short array — no allocation, no hash, no TDictionary absent-key trap. }
    FHitIds: array of string;
    FHitCounts: array of Int64;
    function NowMs: Int64;
    function ReadVersion(out AVersion: Int64; out AError: string): Boolean;
    function BumpVersion(out AError: string): Boolean;
    function LoadFromStore(out ARules: TFirewallRuleArray;
      out AVersion: Int64; out AError: string): Boolean;
    { THE LINK. Builds the facts from a TRequest, evaluates, applies. }
    function Link(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext; const ANext: TNextLink): Boolean;
    procedure BuildFacts(const ARequest: TRequest; ASlot: Integer;
      out AFacts: TFirewallFacts);
    function ClientOf(const ARequest: TRequest; ASlot: Integer): string;
    function IsAllowListed(const APath: string): Boolean;
    function ApplyAction(const AAction: TFirewallAction; const ARuleId: string;
      const AFacts: TFirewallFacts; const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext;
      const ANext: TNextLink): Boolean;
  public
    constructor Create(const AStore: IStorage;
      const ARate: IFirewallRateCounter = nil);
    destructor Destroy; override;

    { THE MECHANISM. Assign to the app's middleware chain; register it FIRST so
      it is outermost. Covering /ws is automatic: /ws is a route. }
    function AsMiddleware: TMiddleware;

    { THE LAST DECISION this link made — for a test or a log. }
    function LastDecision: TFirewallDecision;

    { Evaluate the CURRENT set — the link's half without the HTTP.
      THE MATCH PATH: it never touches the store. }
    function Evaluate(const AFacts: TFirewallFacts; ANowMs: Int64;
      out ADecision: TFirewallDecision): Boolean;

    { ---- rule management (the store is the authority; these write it) ---- }
    function AddRule(const ARule: TFirewallRule; out AError: string): Boolean;
    function RemoveRule(const ARuleId: string; out AError: string): Boolean;
    { Reload from the store now. False KEEPS THE LAST GOOD SET (decision 13). }
    function Reload(out AError: string): Boolean;
    { Once per turn: compare the version, poll when due, re-read when it moved.
      False is never returned — a reload failure keeps the last good set. }
    function OnTurn: Boolean;

    { How many times each rule has fired, by id (decision 20: "counted per
      rule"). Sorted by id so an operator's diff is stable. }
    function HitCount(const ARuleId: string): Int64;
    function Hits: TStringArray;

    { ---- the knobs ---- }
    property PeerLookup: TFirewallPeerLookup read FPeerLookup write FPeerLookup;
    { THE ROUTER, AS THE APP SEES IT. Nil means no router: a route condition
      then has nothing to match and such a rule is refused at load. }
    property RouteLookup: TFirewallRouteLookup read FRouteLookup
      write FRouteLookup;
    property Schedule: TFirewallSchedule read FSchedule write FSchedule;
    property CloseSlot: TFirewallCloseSlot read FCloseSlot write FCloseSlot;
    property Reputation: IFirewallReputation read FReputation write FReputation;
    property DecisionLog: TFirewallDecisionLog read FDecisionLog
      write FDecisionLog;
    property TrustedProxies: TStringArray read FTrustedProxies
      write FTrustedProxies;
    property AllowList: TStringArray read FAllowList write FAllowList;
    property PollMs: Integer read FPollMs write FPollMs;
    { THE SHARED COUNTER, assigned by the app BEFORE the fork. Nil means the
      poll is the only mechanism (correct, just one PollMs slower to notice). }
    property SharedVersion: TFirewallSharedVersion read FShared write FShared;
    property AnnounceRule: Boolean read FAnnounceRule write FAnnounceRule;
    property Clock: TFirewallClockMs read FClock write FClock;
    property Rules: TFirewallRuleSet read FRules;
    { The reason the last load failed, and how many have failed (decision 13:
      counted and logged with the reason). }
    property LastError: string read FLastError;
    property LoadFailures: Int64 read FLoadFailures;
    property Reloads: Int64 read FReloads;
    { Observing rules: matched, counted and logged, and NEVER applied. }
    property Observing: Int64 read FObserved;
    { How many times the rate counter could not answer and the request was
      ALLOWED (fail open). An operator reads it; a test asserts it. }
    property RateFailures: Int64 read FRateFailures;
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

{ "HH:MM" to minutes since midnight. Used by both the window parse done when
  the rule set is built and the readable reference matcher. }
function TimeOfDayOk(const AText: string; out AMinutes: Integer): Boolean;
var
  H, M: Integer;
begin
  Result := False;
  AMinutes := 0;
  if (Length(AText) <> 5) or (AText[3] <> ':') then
    Exit;
  if not TryStrToInt(Copy(AText, 1, 2), H) then
    Exit;
  if not TryStrToInt(Copy(AText, 4, 2), M) then
    Exit;
  if (H < 0) or (H > 23) or (M < 0) or (M > 59) then
    Exit;
  AMinutes := H * 60 + M;
  Result := True;
end;
{ A TIME WINDOW, "22:00-06:00", against a minute of the day. A window that
  WRAPS midnight (start > end) is the common case for a night block, so it is
  the half-open test `m >= A or m < B` rather than a plain range. A window that
  does not wrap is `m >= A and m < B` — end-EXCLUSIVE, so "09:00-17:00" does not
  include 17:00 exactly, which is what an operator writing a business-hours
  block means. }
function TimeWindowMatches(const AWindow: string; AMinutes: Integer): Boolean;
var
  Dash, A, B: Integer;
begin
  Result := False;
  if AMinutes < 0 then
    Exit;                     { no clock: never match, never guess }
  Dash := Pos('-', AWindow);
  if Dash = 0 then
    Exit;
  if not TimeOfDayOk(Copy(AWindow, 1, Dash - 1), A) then
    Exit;
  if not TimeOfDayOk(Copy(AWindow, Dash + 1, Length(AWindow) - Dash), B) then
    Exit;
  if A <= B then
    Result := (AMinutes >= A) and (AMinutes < B)
  else
    { WRAPS MIDNIGHT: 22:00-06:00 covers 22:00..23:59 and 00:00..05:59. }
    Result := (AMinutes >= A) or (AMinutes < B);
end;

{ THE WALL CLOCK, as minutes since midnight (0..1439). Read only when a rule
  carries an fcTimeWindow condition, and only from the link — the engine itself
  takes the value on the facts, so a test asserts a window with an injected
  number and nothing has to mock a clock. }
function FirewallLocalMinutesOfDay: Integer;
var
  T: TSystemTime;
begin
  GetLocalTime(T);
  Result := Integer(T.Hour) * 60 + Integer(T.Minute);
end;

{ "name=value" against the bound route parameters. The readable definition —
  the compiled set has an allocation-free twin (RouteParamMatchesNoAlloc) and
  the differential test asserts the two agree. }
function RouteParamMatches(const AParams: TStringArray;
  const ANameValue: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if ANameValue = '' then
    Exit;
  for I := 0 to Length(AParams) - 1 do
    if AParams[I] = ANameValue then
      Exit(True);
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
  Threshold: Integer;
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
      R := RouteParamMatches(AFacts.RouteParams, ACond.Value);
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
      { THE READABLE DEFINITION — the compiled set has the same rule with the
        window pre-parsed (two integer compares, no Copy) and the differential
        test asserts the two agree. }
      R := TimeWindowMatches(ACond.Value, AFacts.TimeOfDayMinutes);
    fcReputation:
      { A SCORE AT OR ABOVE THE THRESHOLD matches: higher is worse (decision
        16), so "scrub this address" is `reputation >= 50`. A non-numeric
        threshold or an unknown score never matches — fail closed. }
      if TryStrToInt(ACond.Value, Threshold) and AFacts.ReputationKnown then
        R := AFacts.ReputationScore >= Threshold;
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

{ Parse "name=value" into its two halves, once, when the rule set is built. }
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

{ A route parameter, "name=value", against the bound params. The same scan as
  the query one: a linear walk, no Split, no allocation. }
function RouteParamMatchesNoAlloc(const AParams: TStringArray;
  const AName, AValue: string): Boolean;
var
  I, Eq: Integer;
begin
  for I := 0 to Length(AParams) - 1 do
  begin
    Eq := Pos('=', AParams[I]);
    if Eq = 0 then
      Continue;
    if (Eq - 1) = Length(AName) then
      if CompareByte(AParams[I][1], AName[1], Length(AName)) = 0 then
      begin
        if AValue = '' then
          Exit(True);
        if (Length(AParams[I]) - Eq) = Length(AValue) then
          if CompareByte(AParams[I][Eq + 1], AValue[1], Length(AValue)) = 0 then
            Exit(True);
      end;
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
  Dash: Integer;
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
    fcRouteParam:
      begin
        { "name=value" against the bound params: the name as written, the value
          compared exactly — a route param is an identifier, not a header. }
        SplitNameValue(ACond.Value, N, V);
        Result.Name := N;
        Result.Lower := V;
      end;
    fcTimeWindow:
      begin
        { THE WINDOW IS PARSED AT COMPILE, like the CIDR: the match path then
          needs two integer compares and no Copy. }
        Dash := Pos('-', ACond.Value);
        if (Dash > 0) and
           TimeOfDayOk(Copy(ACond.Value, 1, Dash - 1), Result.WindowFrom) and
           TimeOfDayOk(Copy(ACond.Value, Dash + 1, Length(ACond.Value) - Dash),
             Result.WindowTo) then
          Result.WindowOk := True;
      end;
    fcReputation:
      if TryStrToInt(ACond.Value, Result.ScoreMin) then
        Result.ScoreOk := True;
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
    fcRouteParam:
      R := RouteParamMatchesNoAlloc(AFacts.RouteParams, ACond.Name,
        ACond.Lower);
    fcTimeWindow:
      { THE WINDOW IS PRE-PARSED: two integer compares, no Copy, and a window
        that wraps midnight is the half-open `>= from or < to`.

        NO CLOCK MEANS NO MATCH: TimeOfDayMinutes < 0 is "unknown", and a rule
        that can only be answered by a clock which is not there must not fire
        — the same fail-closed shape a malformed window takes. Without this
        guard a -1 minute is BELOW every WindowFrom, so a wrapping window
        (`>= 1320 or < 360`) would MATCH a request that has no clock at all. }
      if ACond.WindowOk and (AFacts.TimeOfDayMinutes >= 0) then
      begin
        if ACond.WindowFrom <= ACond.WindowTo then
          R := (AFacts.TimeOfDayMinutes >= ACond.WindowFrom) and
            (AFacts.TimeOfDayMinutes < ACond.WindowTo)
        else
          R := (AFacts.TimeOfDayMinutes >= ACond.WindowFrom) or
            (AFacts.TimeOfDayMinutes < ACond.WindowTo);
      end;
    fcReputation:
      { THE SAME RULE AS THE REFERENCE: at or above the threshold, and only
        when the provider actually answered. A non-numeric threshold never
        matches. }
      if ACond.ScoreOk and AFacts.ReputationKnown then
        R := AFacts.ReputationScore >= ACond.ScoreMin;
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

{ A rule the router must answer. The firewall is a PLUGGABLE module: an app may
  have no router at all (a single JSON-RPC handler needs none), and then a route
  condition has nothing to match against. Refused rather than silently inert —
  the same fail-loud shape a rate-limit rule with no counter takes. }
function FirewallRuleNeedsRouter(const ARule: TFirewallRule): Boolean;
var
  G, C: Integer;
begin
  Result := False;
  for G := 0 to Length(ARule.Groups) - 1 do
    for C := 0 to Length(ARule.Groups[G].Conditions) - 1 do
      case ARule.Groups[G].Conditions[C].Kind of
        fcRoute, fcRouteParam: Exit(True);
      else
        ;
      end;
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
  FNeedsRoute := False;
  FNeedsClock := False;
  FNeedsReputation := False;
  FNeedsPath := False;
  FNeedsQuery := False;
  FNeedsHost := False;
  FNeedsHeaders := False;
  FNeedsPeerFact := False;
  SetLength(FRules, Length(ARules));
  for I := 0 to Length(Order) - 1 do
  begin
    X := ARules[Order[I]];
    R := Default(TFirewallCompiledRule);
    R.Id := X.Id;
    R.Action := X.Action;
    R.Mode := X.Mode;
    R.ExpiresAtMs := X.ExpiresAtMs;
    { A RATE-LIMIT ACTION READS THE COUNTER KEY: the peer, or the path when
      there is no peer. Gated on the action as well as the condition kinds —
      an action that fires with an unfilled fact would key every request on ''. }
    if X.Action.Kind = faRateLimit then
    begin
      FNeedsPeerFact := True;
      FNeedsPath := True;
    end;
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
        if R.Groups[G].Conditions[C].Kind = fcRoute then
          FNeedsRoute := True;
        { A ROUTE PARAM also needs the router match: the params come from it. }
        if R.Groups[G].Conditions[C].Kind = fcRouteParam then
          FNeedsRoute := True;
        if R.Groups[G].Conditions[C].Kind = fcTimeWindow then
          FNeedsClock := True;
        if R.Groups[G].Conditions[C].Kind = fcReputation then
          FNeedsReputation := True;
        { WHICH FACT each kind reads — see the gate comment on the fields. }
        case R.Groups[G].Conditions[C].Kind of
          fcPathPrefix, fcPathGlob: FNeedsPath := True;
          fcQueryParam: FNeedsQuery := True;
          fcHost: FNeedsHost := True;
          fcHeader: FNeedsHeaders := True;
          fcPeer, fcPeerCidr: FNeedsPeerFact := True;
        else
          ;
        end;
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

{ ---- THE RULE TEXT FORM (Phase 2) ----

  LINE-ORIENTED, ONE FIELD PER LINE, because it is a configuration file an
  operator reads and edits by hand and the diffs must be readable. Every VALUE
  is escaped (backslash, CR, LF) so a gate body with a newline in it round-trips
  and a malformed line is a refusal rather than a silent partial rule.

  The names are the SPEC's own (docs/features/Firewall/Firewall_v1.SPEC.md, the
  action table), so a rule in the store reads the same as a rule in the doc. }

function FirewallConditionKindName(AKind: TFirewallConditionKind): string;
begin
  case AKind of
    fcPeer: Result := 'peer';
    fcPeerCidr: Result := 'peer-cidr';
    fcHost: Result := 'host';
    fcMethod: Result := 'method';
    fcPathPrefix: Result := 'path-prefix';
    fcPathGlob: Result := 'path-glob';
    fcRoute: Result := 'route';
    fcQueryParam: Result := 'query-param';
    fcRouteParam: Result := 'route-param';
    fcHeader: Result := 'header';
    fcPrincipal: Result := 'principal';
    fcScope: Result := 'scope';
    fcTimeWindow: Result := 'time-window';
    fcReputation: Result := 'reputation';
  end;
end;

function ConditionKindOfName(const AName: string;
  out AKind: TFirewallConditionKind): Boolean;
var
  K: TFirewallConditionKind;
begin
  Result := True;
  for K := Low(TFirewallConditionKind) to High(TFirewallConditionKind) do
    if FirewallConditionKindName(K) = AName then
    begin
      AKind := K;
      Exit;
    end;
  Result := False;
end;

function FirewallActionKindName(AKind: TFirewallActionKind): string;
begin
  case AKind of
    faDrop: Result := 'drop';
    faGate: Result := 'gate';
    faRedirect: Result := 'redirect';
    faDelay: Result := 'delay';
    faRateLimit: Result := 'rate-limit';
    faRewrite: Result := 'rewrite';
    faCloseOpen: Result := 'close-open';
  end;
end;

function ActionKindOfName(const AName: string;
  out AKind: TFirewallActionKind): Boolean;
var
  K: TFirewallActionKind;
begin
  Result := True;
  for K := Low(TFirewallActionKind) to High(TFirewallActionKind) do
    if FirewallActionKindName(K) = AName then
    begin
      AKind := K;
      Exit;
    end;
  Result := False;
end;

{ ONE FIELD. The escaping is the whole reason a multiline gate body survives:
  '\' becomes '\\', a LF becomes '\n', a CR becomes '\r'. Nothing else is
  touched, so a path, a header or a CIDR is written exactly as it is read. }
function EscapeField(const AText: string): string;
var
  I: Integer;
  C: Char;
begin
  Result := '';
  for I := 1 to Length(AText) do
  begin
    C := AText[I];
    case C of
      '\': Result := Result + '\\';
      #10: Result := Result + '\n';
      #13: Result := Result + '\r';
    else
      Result := Result + C;
    end;
  end;
end;

function UnescapeField(const AText: string; out AOut: string;
  out AError: string): Boolean;
var
  I: Integer;
  C: Char;
begin
  Result := False;
  AOut := '';
  AError := '';
  I := 1;
  while I <= Length(AText) do
  begin
    C := AText[I];
    if C <> '\' then
    begin
      AOut := AOut + C;
      Inc(I);
      Continue;
    end;
    if I = Length(AText) then
    begin
      { A trailing backslash is a truncated escape: refuse, never guess. }
      AError := 'dangling escape in a rule field';
      Exit;
    end;
    Inc(I);
    case AText[I] of
      '\': AOut := AOut + '\';
      'n': AOut := AOut + #10;
      'r': AOut := AOut + #13;
    else
      begin
        AError := 'unknown escape \' + AText[I] + ' in a rule field';
        Exit;
      end;
    end;
    Inc(I);
  end;
  Result := True;
end;

function FirewallRuleToText(const ARule: TFirewallRule): string;
var
  G, C: Integer;
  Cond: TFirewallCondition;
begin
  Result := '';
  Result := Result + 'id=' + EscapeField(ARule.Id) + #10;
  Result := Result + 'priority=' + IntToStr(ARule.Priority) + #10;
  if ARule.Mode = fmObserve then
    Result := Result + 'mode=observe' + #10
  else
    Result := Result + 'mode=enforce' + #10;
  Result := Result + 'expires=' + IntToStr(ARule.ExpiresAtMs) + #10;
  Result := Result + 'action=' + FirewallActionKindName(ARule.Action.Kind) + #10;
  Result := Result + 'status=' + IntToStr(ARule.Action.Status) + #10;
  Result := Result + 'body=' + EscapeField(ARule.Action.Body) + #10;
  Result := Result + 'location=' + EscapeField(ARule.Action.Location) + #10;
  Result := Result + 'delay-ms=' + IntToStr(ARule.Action.DelayMs) + #10;
  Result := Result + 'limit=' + IntToStr(ARule.Action.Limit) + #10;
  Result := Result + 'window-ms=' + IntToStr(ARule.Action.WindowMs) + #10;
  Result := Result + 'retry-after=' + IntToStr(ARule.Action.RetryAfterSec) + #10;
  Result := Result + 'header-name=' + EscapeField(ARule.Action.HeaderName) + #10;
  Result := Result + 'header-value=' + EscapeField(ARule.Action.HeaderValue) + #10;
  for G := 0 to Length(ARule.Groups) - 1 do
  begin
    if ARule.Groups[G].Mode = gmAny then
      Result := Result + 'group=any' + #10
    else
      Result := Result + 'group=all' + #10;
    for C := 0 to Length(ARule.Groups[G].Conditions) - 1 do
    begin
      Cond := ARule.Groups[G].Conditions[C];
      Result := Result + 'cond=' + FirewallConditionKindName(Cond.Kind);
      if Cond.Negate then
        Result := Result + '|not|'
      else
        Result := Result + '|is|';
      Result := Result + EscapeField(Cond.Value) + #10;
    end;
  end;
end;

function FirewallRuleFromText(const AText: string; out ARule: TFirewallRule;
  out AError: string): Boolean;
var
  I, J, LineNo: Integer;
  Line, Key, Val, S: string;
  VInt: Integer;
  K: TFirewallConditionKind;
  AK: TFirewallActionKind;
  Group: TFirewallGroup;
  Cond: TFirewallCondition;
  HasGroup: Boolean;
begin
  Result := False;
  AError := '';
  ARule := Default(TFirewallRule);
  ARule.Mode := fmEnforce;
  ARule.Action.Kind := faDrop;
  SetLength(ARule.Groups, 0);
  Group := Default(TFirewallGroup);
  Group.Mode := gmAll;
  SetLength(Group.Conditions, 0);
  HasGroup := False;
  LineNo := 0;
  I := 1;
  while I <= Length(AText) do
  begin
    J := I;
    while (J <= Length(AText)) and (AText[J] <> #10) do
      Inc(J);
    Line := Copy(AText, I, J - I);
    if (Length(Line) > 0) and (Line[Length(Line)] = #13) then
      Line := Copy(Line, 1, Length(Line) - 1);
    I := J + 1;
    Inc(LineNo);
    if Trim(Line) = '' then
      Continue;
    if Pos('=', Line) = 0 then
    begin
      AError := 'rule text line ' + IntToStr(LineNo) + ': no "="';
      Exit;
    end;
    Key := Copy(Line, 1, Pos('=', Line) - 1);
    Val := Copy(Line, Pos('=', Line) + 1, Length(Line));
    if Key = 'id' then
    begin
      if not UnescapeField(Val, S, AError) then
        Exit;
      ARule.Id := S;
    end
    else if Key = 'priority' then
    begin
      if not TryStrToInt(Val, ARule.Priority) then
      begin
        AError := 'rule text: priority is not a number';
        Exit;
      end;
    end
    else if Key = 'mode' then
    begin
      if Val = 'enforce' then
        ARule.Mode := fmEnforce
      else if Val = 'observe' then
        ARule.Mode := fmObserve
      else
      begin
        AError := 'rule text: unknown mode "' + Val + '"';
        Exit;
      end;
    end
    else if Key = 'expires' then
    begin
      if not TryStrToInt64(Val, ARule.ExpiresAtMs) then
      begin
        AError := 'rule text: expires is not an integer';
        Exit;
      end;
    end
    else if Key = 'action' then
    begin
      if not ActionKindOfName(Val, AK) then
      begin
        AError := 'rule text: unknown action "' + Val + '"';
        Exit;
      end;
      ARule.Action.Kind := AK;
    end
    else if Key = 'status' then
    begin
      if not TryStrToInt(Val, VInt) then
      begin
        AError := 'rule text: status is not a number';
        Exit;
      end;
      ARule.Action.Status := Word(VInt);
    end
    else if Key = 'body' then
    begin
      if not UnescapeField(Val, S, AError) then
        Exit;
      ARule.Action.Body := S;
    end
    else if Key = 'location' then
    begin
      if not UnescapeField(Val, S, AError) then
        Exit;
      ARule.Action.Location := S;
    end
    else if Key = 'delay-ms' then
    begin
      if not TryStrToInt(Val, ARule.Action.DelayMs) then
      begin
        AError := 'rule text: delay-ms is not a number';
        Exit;
      end;
    end
    else if Key = 'limit' then
    begin
      if not TryStrToInt(Val, ARule.Action.Limit) then
      begin
        AError := 'rule text: limit is not a number';
        Exit;
      end;
    end
    else if Key = 'window-ms' then
    begin
      if not TryStrToInt(Val, ARule.Action.WindowMs) then
      begin
        AError := 'rule text: window-ms is not a number';
        Exit;
      end;
    end
    else if Key = 'retry-after' then
    begin
      if not TryStrToInt(Val, ARule.Action.RetryAfterSec) then
      begin
        AError := 'rule text: retry-after is not a number';
        Exit;
      end;
    end
    else if Key = 'header-name' then
    begin
      if not UnescapeField(Val, S, AError) then
        Exit;
      ARule.Action.HeaderName := S;
    end
    else if Key = 'header-value' then
    begin
      if not UnescapeField(Val, S, AError) then
        Exit;
      ARule.Action.HeaderValue := S;
    end
    else if Key = 'group' then
    begin
      { A new group closes the previous one. }
      if HasGroup then
      begin
        SetLength(ARule.Groups, Length(ARule.Groups) + 1);
        ARule.Groups[Length(ARule.Groups) - 1] := Group;
        Group := Default(TFirewallGroup);
        SetLength(Group.Conditions, 0);
      end;
      HasGroup := True;
      if Val = 'all' then
        Group.Mode := gmAll
      else if Val = 'any' then
        Group.Mode := gmAny
      else
      begin
        AError := 'rule text: unknown group mode "' + Val + '"';
        Exit;
      end;
    end
    else if Key = 'cond' then
    begin
      if not HasGroup then
      begin
        AError := 'rule text: a condition before any group';
        Exit;
      end;
      { "kind|is|value" or "kind|not|value": the VALUE is the rest of the line,
        so a value containing '|' is not truncated. }
      Cond := Default(TFirewallCondition);
      begin
        J := Pos('|', Val);
        if J = 0 then
        begin
          AError := 'rule text: a condition needs kind|is|value';
          Exit;
        end;
        S := Copy(Val, 1, J - 1);
        Val := Copy(Val, J + 1, Length(Val));
        if not ConditionKindOfName(S, K) then
        begin
          AError := 'rule text: unknown condition kind "' + S + '"';
          Exit;
        end;
        Cond.Kind := K;
        J := Pos('|', Val);
        if J = 0 then
        begin
          AError := 'rule text: a condition needs kind|is|value';
          Exit;
        end;
        S := Copy(Val, 1, J - 1);
        if S = 'not' then
          Cond.Negate := True
        else if S = 'is' then
          Cond.Negate := False
        else
        begin
          AError := 'rule text: the condition polarity must be is or not';
          Exit;
        end;
        if not UnescapeField(Copy(Val, J + 1, Length(Val)), S, AError) then
          Exit;
        Cond.Value := S;
      end;
      SetLength(Group.Conditions, Length(Group.Conditions) + 1);
      Group.Conditions[Length(Group.Conditions) - 1] := Cond;
    end
    else
    begin
      AError := 'rule text: unknown field "' + Key + '"';
      Exit;
    end;
  end;
  if HasGroup then
  begin
    SetLength(ARule.Groups, Length(ARule.Groups) + 1);
    ARule.Groups[Length(ARule.Groups) - 1] := Group;
  end;
  Result := True;
end;

{ "name=value" for a header or a query parameter, and a "HH:MM-HH:MM" window —
  the two patterns a rule's value can be malformed in. }
function TimeWindowOk(const AWindow: string): Boolean;
var
  Dash, A, B: Integer;
begin
  Result := False;
  Dash := Pos('-', AWindow);
  if Dash = 0 then
    Exit;
  if not TimeOfDayOk(Copy(AWindow, 1, Dash - 1), A) then
    Exit;
  if not TimeOfDayOk(Copy(AWindow, Dash + 1, Length(AWindow) - Dash), B) then
    Exit;
  Result := True;
end;

function FirewallRuleIdRefusal(const AId: string): string;
begin
  Result := '';
  if AId = '' then
    Exit('the rule id is empty');
  if Pos('/', AId) > 0 then
    Exit('the rule id contains "/": it would leave the rules prefix: ' + AId);
  if Pos('..', AId) > 0 then
    Exit('the rule id contains "..": ' + AId);
  if Pos(#10, AId) > 0 then
    Exit('the rule id contains a newline: ' + AId);
  if Pos(#0, AId) > 0 then
    Exit('the rule id contains a NUL byte');
end;

function FirewallRuleKey(const AId: string): string;
begin
  Result := FirewallRuleKeyPrefix + '/' + AId + '.rule';
end;

function FirewallValidateRule(const ARule: TFirewallRule;
  out AError: string): Boolean;
var
  G, C: Integer;
  R: string;
  Net, Mask: LongWord;
begin
  Result := False;
  AError := '';
  R := FirewallRuleIdRefusal(ARule.Id);
  if R <> '' then
  begin
    AError := R;
    Exit;
  end;
  { THE ACTION'S OWN REQUIREMENTS. A gate with no status answers nothing; a
    redirect with no Location is not a redirect. Refused at load, with the id. }
  case ARule.Action.Kind of
    faDrop, faCloseOpen:
      ;
    faGate:
      if (ARule.Action.Status < 100) or (ARule.Action.Status > 599) then
      begin
        AError := 'rule ' + ARule.Id + ': a gate needs a status in 100..599';
        Exit;
      end;
    faRedirect:
      begin
        if (ARule.Action.Status < 300) or (ARule.Action.Status > 399) then
        begin
          AError := 'rule ' + ARule.Id + ': a redirect needs a 3xx status';
          Exit;
        end;
        if ARule.Action.Location = '' then
        begin
          AError := 'rule ' + ARule.Id + ': a redirect needs a Location';
          Exit;
        end;
      end;
    faDelay:
      if ARule.Action.DelayMs <= 0 then
      begin
        AError := 'rule ' + ARule.Id + ': a delay needs a positive DelayMs';
        Exit;
      end;
    faRateLimit:
      if (ARule.Action.Limit <= 0) or (ARule.Action.WindowMs <= 0) then
      begin
        AError := 'rule ' + ARule.Id +
          ': a rate-limit needs a positive Limit and WindowMs';
        Exit;
      end;
    faRewrite:
      if ARule.Action.HeaderName = '' then
      begin
        AError := 'rule ' + ARule.Id + ': a rewrite needs a HeaderName';
        Exit;
      end;
  end;
  for G := 0 to Length(ARule.Groups) - 1 do
    for C := 0 to Length(ARule.Groups[G].Conditions) - 1 do
    begin
      if ARule.Groups[G].Conditions[C].Value = '' then
      begin
        AError := 'rule ' + ARule.Id + ': condition ' + IntToStr(G) + '.' +
          IntToStr(C) + ' has no value';
        Exit;
      end;
      case ARule.Groups[G].Conditions[C].Kind of
        fcPeerCidr:
          if not ParseCidr(ARule.Groups[G].Conditions[C].Value, Net, Mask) then
          begin
            AError := 'rule ' + ARule.Id + ': condition ' + IntToStr(G) + '.' +
              IntToStr(C) + ' is not a CIDR: ' +
              ARule.Groups[G].Conditions[C].Value;
            Exit;
          end;
        fcHeader, fcQueryParam:
          if Pos('=', ARule.Groups[G].Conditions[C].Value) = 0 then
          begin
            AError := 'rule ' + ARule.Id + ': condition ' + IntToStr(G) + '.' +
              IntToStr(C) + ' needs name=value: ' +
              ARule.Groups[G].Conditions[C].Value;
            Exit;
          end;
        fcTimeWindow:
          if not TimeWindowOk(ARule.Groups[G].Conditions[C].Value) then
          begin
            AError := 'rule ' + ARule.Id + ': condition ' + IntToStr(G) + '.' +
              IntToStr(C) + ' is not a HH:MM-HH:MM window: ' +
              ARule.Groups[G].Conditions[C].Value;
            Exit;
          end;
      else
        ;
      end;
    end;
  Result := True;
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

function TFirewallRuleSet.EvaluateRule(const AFacts: TFirewallFacts;
  ANowMs: Int64; out ADecision: TFirewallDecision; out AAction: TFirewallAction;
  out AMode: TFirewallMode): Boolean;
var
  I: Integer;
  Parsed: TFirewallParsed;
begin
  ADecision.Matched := False;
  ADecision.RuleId := '';
  ADecision.Action := faDrop;
  ADecision.Reason := '';
  AAction := Default(TFirewallAction);
  AMode := fmEnforce;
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
      AAction := FRules[I].Action;
      AMode := FRules[I].Mode;
      Exit(True);
    end;
  Result := False;
end;

{ ---- TFirewall: the store, the reload and the version (Phase 2) ----

  THE COST MODEL (decision 11). A turn with nothing changed costs one integer
  compare in the caller (FVersion vs the shared counter) — and here one store
  read per PollMs and nothing else. The match path touches the store NEVER: it
  reads the already-compiled FRules, which is why FList/FStore appear in no
  method Evaluate can reach.

  A FAILED LOAD IS NOT AN EMPTY SET (decision 13). Reload builds a brand-new
  TFirewallRuleSet and swaps it in only on success, so a corrupt store leaves
  the previous set enforcing. The reason is kept in LastError and counted in
  LoadFailures, which is what "counted and logged" means at this layer — the
  app's log line reads them. }

constructor TFirewall.Create(const AStore: IStorage;
  const ARate: IFirewallRateCounter);
var
  Err: string;
begin
  inherited Create;
  FRouteLookup := nil;
  FStore := AStore;
  FRate := ARate;
  FRules := nil;
  FVersion := 0;
  FLastPollMs := 0;
  FPollMs := FirewallDefaultPollMs;
  FClock := nil;
  FLastError := '';
  FLoadFailures := 0;
  FReloads := 0;
  FLastDecision := Default(TFirewallDecision);
  FPeer := '';
  SetLength(FRewriteHeaders, 0);
  SetLength(FRewriteNames, 0);
  SetLength(FRewriteValues, 0);
  FPeerLookup := nil;
  FSchedule := nil;
  FCloseSlot := nil;
  FDecisionLog := nil;
  FReputation := nil;
  SetLength(FTrustedProxies, 0);
  SetLength(FAllowList, 0);
  FAnnounceRule := False;
  FObserved := 0;
  SetLength(FHitIds, 0);
  SetLength(FHitCounts, 0);
  { A store that cannot LIST cannot enumerate the rules, and reading only a
    version key would silently enforce NOTHING — the empty-set failure of
    decision 13. Refused as a load failure, so LastError says why. }
  FList := nil;
  if (FStore <> nil) and not Supports(FStore, IStorageList, FList) then
  begin
    FList := nil;
    FLastError := 'the store does not support listing: rules cannot be loaded';
    Inc(FLoadFailures);
    { An empty compiled set: a firewall with no rules allows every request —
      which is the router's own behaviour, unchanged (decision 4). }
    FRules := TFirewallRuleSet.Create(nil);
    Exit;
  end;
  { THE FIRST LOAD. Failure is recorded, never raised: the object is still
    usable and the app may reload once the store is fixed. }
  if FStore <> nil then
  begin
    if not Reload(Err) then
      FLastError := Err;
  end
  else
  begin
    FRules := TFirewallRuleSet.Create(nil);
    FLastError := 'no store: the rule set is empty';
  end;
  FLastPollMs := NowMs;
end;

destructor TFirewall.Destroy;
begin
  FRules.Free;
  FRules := nil;
  FList := nil;
  FRate := nil;
  FStore := nil;
  inherited Destroy;
end;

function TFirewall.NowMs: Int64;
begin
  if Assigned(FClock) then
    Result := FClock()
  else
    Result := Int64(GetTickCount64);
end;

function TFirewall.ReadVersion(out AVersion: Int64; out AError: string): Boolean;
var
  Data: string;
begin
  Result := False;
  AVersion := 0;
  AError := '';
  if FStore = nil then
  begin
    AError := 'no store';
    Exit;
  end;
  if not FStore.Exists(FirewallVersionKey) then
  begin
    { NO VERSION KEY YET is version 0, not a failure: a fresh store has no
      rules and loading it is a no-op. }
    Exit(True);
  end;
  if not FStore.ReadAll(FirewallVersionKey, Data, AError) then
    Exit;
  if not TryStrToInt64(Trim(Data), AVersion) then
  begin
    AError := 'the version key is not an integer';
    Exit;
  end;
  Result := True;
end;

{ ---- TFirewallSharedVersion ---- }

constructor TFirewallSharedVersion.Create;
begin
  inherited Create;
  {$ifdef unix}
  FBlock := fpmmap(nil, 4096, PROT_READ or PROT_WRITE,
    MAP_SHARED or MAP_ANONYMOUS, -1, 0);
  if FBlock = MAP_FAILED then
    raise Exception.Create('TFirewallSharedVersion: mmap failed: errno ' +
      IntToStr(fpgeterrno));
  {$else}
  GetMem(FBlock, SizeOf(Int64));
  {$endif}
  { The mmap is already zeroed; the heap fallback is not. }
  PInt64(FBlock)^ := 0;
end;

destructor TFirewallSharedVersion.Destroy;
begin
  if FBlock <> nil then
  begin
    {$ifdef unix}
    fpMunmap(FBlock, 4096);
    {$else}
    FreeMem(FBlock);
    {$endif}
    FBlock := nil;
  end;
  inherited Destroy;
end;

function TFirewallSharedVersion.Value: Int64;
begin
  Result := PInt64(FBlock)^;
end;

procedure TFirewallSharedVersion.Bump;
begin
  { INTERLOCKED: two workers racing here must not lose one bump. The return
    value is the value BEFORE the add and is not needed. }
  InterLockedExchangeAdd64(PInt64(FBlock)^, 1);
end;

function TFirewall.BumpVersion(out AError: string): Boolean;
var
  V: Int64;
begin
  Result := False;
  AError := '';
  if not ReadVersion(V, AError) then
    Exit;
  { ONE ATOMIC-ENOUGH WRITE. Not shared memory: the writer may be another
    process, so the authority is the store (decision 14). Two writers racing
    here can lose one bump — the loser's rule write still lands, and the next
    poll sees a version that moved. The id-keyed rules are the truth. }
  Result := FStore.WriteAll(FirewallVersionKey, IntToStr(V + 1),
    StorageDefaultMode, AError);
  { AND THE SHARED BUMP, when there is one: that is what makes an IN-FAMILY
    writer (AddRule, an embedded monitor) reach every worker on its NEXT TURN
    rather than the next poll. The store write is the authority; the bump is
    only "look now". }
  if Result and (FShared <> nil) then
    FShared.Bump;
end;

{ Build a compiled set from the store. ARules is the raw array; a caller that
  only wants the set calls Reload. Every refusal carries the rule's key so an
  operator can find the file. }
function TFirewall.LoadFromStore(out ARules: TFirewallRuleArray;
  out AVersion: Int64; out AError: string): Boolean;
var
  Keys: TStringArray;
  I: Integer;
  Data, RuleId: string;
  R: TFirewallRule;
  J: Integer;
begin
  Result := False;
  AError := '';
  AVersion := 0;
  SetLength(ARules, 0);
  if FList = nil then
  begin
    AError := 'the store does not support listing: rules cannot be loaded';
    Exit;
  end;
  if not ReadVersion(AVersion, AError) then
    Exit;
  if not FList.List(FirewallRuleKeyPrefix, Keys, AError) then
  begin
    { A MISSING DIRECTORY IS AN EMPTY RULE SET, not an error: a firewall that
      has never been given a rule has none to enforce, and the router's own
      behaviour is the answer (decision 4). Any other refusal is a failure. }
    if Pos('not a directory', AError) > 0 then
    begin
      AError := '';
      Result := True;
      Exit;
    end;
    Exit;
  end;
  if Length(Keys) > FirewallMaxRules then
  begin
    AError := 'the rule set has ' + IntToStr(Length(Keys)) +
      ' rules, over FirewallMaxRules (' + IntToStr(FirewallMaxRules) + ')';
    Exit;
  end;
  SetLength(ARules, Length(Keys));
  for I := 0 to Length(Keys) - 1 do
  begin
    if not FStore.ReadAll(Keys[I], Data, AError) then
    begin
      AError := 'cannot read ' + Keys[I] + ': ' + AError;
      Exit;
    end;
    if not FirewallRuleFromText(Data, R, AError) then
    begin
      AError := Keys[I] + ': ' + AError;
      Exit;
    end;
    if not FirewallValidateRule(R, AError) then
    begin
      AError := Keys[I] + ': ' + AError;
      Exit;
    end;
    { THE COUNTER IS REQUIRED FOR A RATE-LIMIT RULE (the SPEC's contract:
      "nil means rate-limit rules are refused at load with a reason rather than
      silently allowing"). Refused at LOAD, so the operator sees it in
      LastError — not at request time, where the only symptom would be a 503
      nobody connected to a missing constructor argument. }
    if (R.Action.Kind = faRateLimit) and (FRate = nil) then
    begin
      AError := Keys[I] + ': rule ' + R.Id +
        ' is a rate-limit but the firewall has no counter';
      Exit;
    end;
    { A ROUTE CONDITION WITHOUT A ROUTER is refused at load for the same
      reason: the firewall is a pluggable module and an app may have no router
      at all (a single JSON-RPC handler needs none). Left unrefused the rule
      would sit in the set matching nothing. }
    if (not Assigned(FRouteLookup)) and FirewallRuleNeedsRouter(R) then
    begin
      AError := Keys[I] + ': rule ' + R.Id +
        ' needs the router, and this firewall was built with none';
      Exit;
    end;
    { THE KEY IS THE ID. A rule whose stored id disagrees with its own filename
      is a hand-edit mistake: the id is what gets logged and counted, so a
      mismatch would report a rule that does not exist. Refused, and both sides
      are named. }
    RuleId := FirewallRuleKey(R.Id);
    if RuleId <> Keys[I] then
    begin
      AError := Keys[I] + ': the stored id "' + R.Id +
        '" belongs at ' + RuleId;
      Exit;
    end;
    { A DUPLICATE ID would make the decision's RuleId ambiguous. }
    for J := 0 to I - 1 do
      if ARules[J].Id = R.Id then
      begin
        AError := Keys[I] + ': duplicate rule id "' + R.Id + '"';
        Exit;
      end;
    ARules[I] := R;
  end;
  { THE SET IS BUILT FROM THE STORE, SO THE VERSION READ BEFORE IT IS THE ONE
    IT REPRESENTS. A writer that moved in between bumps again, so the next poll
    sees the difference and re-reads: no window in which a stale set looks
    current. }
  Result := True;
end;

function TFirewall.Reload(out AError: string): Boolean;
var
  Rules: TFirewallRuleArray;
  V: Int64;
  NewSet: TFirewallRuleSet;
begin
  Result := False;
  AError := '';
  if not LoadFromStore(Rules, V, AError) then
  begin
    { DECISION 13: the LAST GOOD SET KEEPS ENFORCING. Nothing is swapped. }
    FLastError := AError;
    Inc(FLoadFailures);
    Exit;
  end;
  NewSet := TFirewallRuleSet.Create(Rules);
  FRules.Free;
  FRules := NewSet;
  FVersion := V;
  FLastError := '';
  Inc(FReloads);
  FLastPollMs := NowMs;
  Result := True;
end;

function TFirewall.OnTurn: Boolean;
var
  Err: string;
  V: Int64;
begin
  { FALSE IS NEVER RETURNED (the contract): a reload failure keeps the last
    good set, and a turn must not stop the loop. }
  Result := True;
  if FStore = nil then
    Exit;
  { THE IN-FAMILY COUNTER FIRST (decision 11): one compare, and it answers on
    THIS turn rather than the next poll. An in-process writer (AddRule, an
    embedded monitor) bumps it, so every worker in the fork family obeys
    immediately. }
  if FShared <> nil then
  begin
    if FShared.Value <> FSharedSeen then
    begin
      FSharedSeen := FShared.Value;
      if not Reload(Err) then
        FLastError := Err;
      { ALREADY RELOADED THIS TURN — nothing for the poll to do until its
        timer comes round again. NOT an unconditional Exit: an app that holds a
        shared counter must STILL poll, or an out-of-family writer (which
        cannot map the block) would never be noticed. Decision 11 says both,
        because the agent may be either. }
      Exit;
    end;
  end;
  { THE OUT-OF-FAMILY POLL. Not every turn reads the store: one read per
    PollMs, which bounds the cost of a writer this process cannot map. A clock
    that went BACKWARDS invalidates the stamp — which is how a test's injected
    clock (assigned after Create) starts clean instead of waiting out a poll
    interval measured on the real one. }
  if (FPollMs > 0) and (NowMs >= FLastPollMs) and
    (NowMs - FLastPollMs < FPollMs) then
    Exit;
  FLastPollMs := NowMs;
  if not ReadVersion(V, Err) then
  begin
    FLastError := Err;
    Inc(FLoadFailures);
    Exit;
  end;
  if V = FVersion then
    Exit;
  if not Reload(Err) then
    FLastError := Err;
end;

function TFirewall.AddRule(const ARule: TFirewallRule;
  out AError: string): Boolean;
var
  Err: string;
begin
  Result := False;
  AError := '';
  if FStore = nil then
  begin
    AError := 'no store: a rule cannot be persisted';
    Exit;
  end;
  if not FirewallValidateRule(ARule, AError) then
    Exit;
  { A RATE-LIMIT RULE WITHOUT A COUNTER IS REFUSED AT THE WRITE, not stored and
    then discovered at load: the answer to the caller is False with a reason
    naming the counter, and nothing is persisted. }
  if (ARule.Action.Kind = faRateLimit) and (FRate = nil) then
  begin
    AError := 'rule ' + ARule.Id +
      ' is a rate-limit but the firewall has no counter';
    Exit;
  end;
  { THE SAME REFUSAL AT THE WRITE: a route condition with no router is refused
    rather than stored and then discovered at load. }
  if (not Assigned(FRouteLookup)) and FirewallRuleNeedsRouter(ARule) then
  begin
    AError := 'rule ' + ARule.Id +
      ' needs the router, and this firewall was built with none';
    Exit;
  end;
  { THE DRIVER DOES NOT MAKE PARENT DIRECTORIES: EnsureDirectory first, or the
    first rule a firewall is ever given fails with "cannot open for write". }
  if not FStore.EnsureDirectory(FirewallRuleKeyPrefix, AError) then
  begin
    AError := 'cannot create the rules directory: ' + AError;
    Exit;
  end;
  if not FStore.WriteAll(FirewallRuleKey(ARule.Id), FirewallRuleToText(ARule),
    StorageDefaultMode, AError) then
  begin
    AError := 'cannot write the rule ' + ARule.Id + ': ' + AError;
    Exit;
  end;
  { THE STORE IS THE AUTHORITY, so the write lands first and the version bump
    is what makes every worker look. A bump failure is not a rule failure: the
    rule IS stored, so the answer is True and the reason rides in AError. }
  if not BumpVersion(Err) then
    AError := 'rule stored, but the version bump failed: ' + Err;
  if not Reload(Err) then
    AError := 'rule stored, but the reload failed: ' + Err;
  Result := True;
end;

function TFirewall.RemoveRule(const ARuleId: string;
  out AError: string): Boolean;
var
  Err: string;
begin
  Result := False;
  AError := '';
  if FStore = nil then
  begin
    AError := 'no store: a rule cannot be removed';
    Exit;
  end;
  if FirewallRuleIdRefusal(ARuleId) <> '' then
  begin
    AError := FirewallRuleIdRefusal(ARuleId);
    Exit;
  end;
  if not FStore.Delete(FirewallRuleKey(ARuleId), AError) then
  begin
    AError := 'cannot delete the rule ' + ARuleId + ': ' + AError;
    Exit;
  end;
  if not BumpVersion(Err) then
    AError := 'rule removed, but the version bump failed: ' + Err;
  if not Reload(Err) then
    AError := 'rule removed, but the reload failed: ' + Err;
  Result := True;
end;

function TFirewall.Evaluate(const AFacts: TFirewallFacts; ANowMs: Int64;
  out ADecision: TFirewallDecision): Boolean;
begin
  { THE MATCH PATH. FRules only — no store read, no store reference, no
    allocation beyond what the compiled set itself does (which is none). }
  if FRules = nil then
  begin
    ADecision := Default(TFirewallDecision);
    Exit(False);
  end;
  Result := FRules.Evaluate(AFacts, ANowMs, ADecision);
end;

{ ---- TFirewall: the middleware link and the actions (Phase 3) ----

  THE LINK'S CONTRACT (SPEC decisions 7 and 8):

    drop     Result := False and NOTHING WRITTEN. The dispatcher returns False
             to the protocol, which closes the slot: the socket goes with no
             bytes. Returning False AFTER writing a status would lose the bytes.
    gate     a status + optional body, Result := True. The handler never runs.
    redirect a 3xx + Location, Result := True.
    others   the handler runs (they rewrite or park, not answer).

  A RULE THAT FIRED IS ALWAYS COUNTED AND ALWAYS LOGGED — before the socket is
  closed, because a drop has no second chance to report itself (decision 20).
  In Observe mode the rule matches and is counted and logged, and NOTHING is
  applied: the request continues to the handler. }

const
  { The response header that names the rule which fired. OFF by default
    (decision 20): a gate that advertises itself is a map of the gate. }
  FirewallAnnounceHeader = 'X-Firewall-Rule';

procedure TFirewall.BuildFacts(const ARequest: TRequest; ASlot: Integer;
  out AFacts: TFirewallFacts);
var
  I: Integer;
  HostText: string;
  Pat: string;
  Params: TRouteParams;
begin
  AFacts := Default(TFirewallFacts);
  { EACH FACT IS BUILT ONLY WHEN A RULE READS IT. Measured: the HTTP `scan` arm
    cost -13.3% of /health while the 10-rule walk is 117 ns (1%), so the money
    is HERE — a SliceText per fact, a Trim+LowerCase for the host, and a
    SliceText plus a concat PER HEADER. The gates are on the rule set
    (NeedsPath / NeedsQuery / ...), set at compile from the condition kinds.

    A gated-off fact is '' / empty, which is what it would have been for a
    request that carried none — no condition can match on it, and none asks. }
  { THE ALLOW LIST READS THE PATH TOO (decision 19) and it is firewall state,
    not a rule: a group-less kill switch carries no path condition, so
    NeedsPath would be false while the gate still has to ask whether the path
    is exempt. An allow-listed path must still be reachable. }
  if (FRules = nil) or FRules.NeedsPath or (Length(FAllowList) > 0) then
  begin
    { THE PARSER DOES NOT PERCENT-DECODE, so Path and RawPath are the same text
      today. Both are filled because a rule may match either and the day the
      parser starts decoding is not the day to change the engine's contract. }
    AFacts.Path := SliceText(ARequest.Path);
    AFacts.RawPath := AFacts.Path;
  end;
  AFacts.Method := VerbName(ARequest.Verb);
  if (FRules = nil) or FRules.NeedsQuery then
    AFacts.Query := SliceText(ARequest.QueryString);
  if (FRules <> nil) and FRules.NeedsHost then
  begin
    HostText := SliceText(RequestHeader(ARequest, 'Host'));
    AFacts.Host := FirewallNormalizeHost(HostText);
  end;
  { THE PEER IS ALSO THE REPUTATION KEY, so a reputation rule needs the string
    even when no peer condition exists. }
  if (FRules = nil) or FRules.NeedsPeerFact or FRules.NeedsReputation then
    AFacts.Peer := ClientOf(ARequest, ASlot);
  { THE MATCHED ROUTE PATTERN, from the APP'S LOOKUP. The link is outermost,
    so the router has not run yet when the facts are built — the app supplies
    the match through TFirewallRouteLookup, and it is asked ONLY when a rule
    actually carries an fcRoute or fcRouteParam condition (FRules.NeedsRoute).
    A set without one does not name a route and never pays.

    The firewall has NO router dependency (the router is an optional module);
    an app with no router leaves RouteLookup nil, and such a rule is refused at
    load rather than left inert.

    ONE MATCH, TWO FACTS: the pattern AND the bound params come out of the same
    callback, so a route-param rule does not pay a second one. False means no
    route matched — including the 405 case — and no route condition then holds. }
  AFacts.RouteId := '';
  SetLength(AFacts.RouteParams, 0);
  if (FRules <> nil) and FRules.NeedsRoute and Assigned(FRouteLookup) then
    if FRouteLookup(ARequest, Pat, Params) then
    begin
      AFacts.RouteId := Pat;
      SetLength(AFacts.RouteParams, Params.Count);
      for I := 0 to Params.Count - 1 do
        AFacts.RouteParams[I] := SliceText(Params.Items[I].Name) + '=' +
          SliceText(Params.Items[I].Value);
    end;
  { THE CLOCK, for fcTimeWindow. -1 is "unknown" and a window then never
    matches: a rule that can only be answered by a clock must not guess one.
    Read ONLY when a rule carries a window — a wall-clock call per request for
    a rule set that has none would be a tax with no purpose. }
  AFacts.TimeOfDayMinutes := -1;
  if (FRules <> nil) and FRules.NeedsClock then
    AFacts.TimeOfDayMinutes := FirewallLocalMinutesOfDay;
  { THE REPUTATION SCORE, from the app's provider. Known is a separate flag:
    0 is a legitimate score, so a sentinel could not carry "unknown". Asked
    only when a rule carries an fcReputation condition — a provider call per
    request for a rule set that has none would be a tax with no purpose. }
  AFacts.ReputationScore := 0;
  AFacts.ReputationKnown := False;
  if (FRules <> nil) and FRules.NeedsReputation and Assigned(FReputation) then
    AFacts.ReputationKnown := FReputation.Score(AFacts.Peer,
      AFacts.ReputationScore);
  if (FRules <> nil) and FRules.NeedsHeaders then
  begin
    SetLength(AFacts.Headers, ARequest.HeaderCount);
    for I := 0 to ARequest.HeaderCount - 1 do
      AFacts.Headers[I] := SliceText(ARequest.Headers[I].Name) + ': ' +
        SliceText(ARequest.Headers[I].Value);
  end;
end;

{ WHO THE CLIENT IS (decision 3). The socket peer first; X-Forwarded-For is
  honoured ONLY from a trusted proxy, and then the client is the first address
  from the RIGHT that is not itself a trusted proxy — so a client that sends a
  forged chain cannot promote itself past the real proxy. '' when the app has no
  peer table for this slot: an unknown peer must not match a rule written about
  somebody else. }
function TFirewall.ClientOf(const ARequest: TRequest; ASlot: Integer): string;
var
  Forwarded, Item: string;
  Parts: TStringArray;
  I, J: Integer;
  Trimmed: string;
  function IsTrusted(const AAddr: string): Boolean;
  var
    K: Integer;
  begin
    for K := 0 to Length(FTrustedProxies) - 1 do
      if FTrustedProxies[K] = AAddr then
        Exit(True);
    Result := False;
  end;
begin
  Result := '';
  if not Assigned(FPeerLookup) then
    Exit;
  if not FPeerLookup(ASlot, FPeer) then
    Exit('');
  Result := FPeer;
  if Length(FTrustedProxies) = 0 then
    Exit;
  if not IsTrusted(Result) then
    Exit;
  Forwarded := SliceText(RequestHeader(ARequest, 'X-Forwarded-For'));
  if Forwarded = '' then
    Exit;
  Parts := Forwarded.Split([',']);
  for I := Length(Parts) - 1 downto 0 do
  begin
    Trimmed := Trim(Parts[I]);
    if Trimmed = '' then
      Continue;
    Item := Trimmed;
    { A bounded parse: strip a port and any IPv6 brackets, and refuse a value
      that is not an address at all rather than trusting it. }
    if (Item <> '') and (Item[1] = '[') then
    begin
      J := Pos(']', Item);
      if J > 0 then
        Item := Copy(Item, 2, J - 2);
    end
    else
    begin
      J := LastDelimiter(':', Item);
      if (J > 0) and (Pos(':', Item) = J) then
        Item := Copy(Item, 1, J - 1);
    end;
    if (Item = '') or (Length(Item) > 45) then
      Continue;
    if not IsTrusted(Item) then
      Exit(Item);
  end;
end;

{ IS THIS PATH EXEMPT FROM THE GATE? (decision 19). A kill switch is a rule,
  not a flag: the allow list is the exemption the kill-switch rule consults, so
  the paths an operator must still reach survive the switch. }

function TFirewall.IsAllowListed(const APath: string): Boolean;
var
  I: Integer;
  P: string;
begin
  for I := 0 to Length(FAllowList) - 1 do
  begin
    P := FAllowList[I];
    if P = '' then
      Continue;
    if APath = P then
      Exit(True);
    { A PREFIX ONLY ON A SEGMENT BOUNDARY: an allow-listed '/health' must not
      exempt '/healthz'. }
    if (Length(P) > 0) and (P[Length(P)] <> '/') then
      P := P + '/';
    if (Length(APath) >= Length(P)) and (Copy(APath, 1, Length(P)) = P) then
      Exit(True);
  end;
  Result := False;
end;

function TFirewall.ApplyAction(const AAction: TFirewallAction;
  const ARuleId: string; const AFacts: TFirewallFacts;
  const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext; const ANext: TNextLink): Boolean;
var
  I, N, Target: Integer;
  NewReq: TRequest;
  Found: Boolean;
  CounterKey: string;
  RetryAfterMs: Integer;
  CounterErr: string;
  Limit: Integer;
begin
  case AAction.Kind of
    faDrop:
      begin
        { NOTHING WRITTEN, and FALSE (decision 8): the protocol closes the
          socket with no bytes — indistinguishable from a network fault. }
        Result := False;
      end;
    faGate:
      begin
        AResponse.Status := AAction.Status;
        if AAction.Body <> '' then
          AResponse.SetBodyText(AAction.Body);
        Result := True;
      end;
    faRedirect:
      begin
        AResponse.Status := AAction.Status;
        AResponse.SetHeader('Location', AAction.Location);
        Result := True;
      end;
    faDelay:
      begin
        { DECISION 9: a delay PARKS the connection, it never blocks the loop.
          Past FirewallMaxDelayMs it gates instead (503) — a rule that parks
          for a minute is a connection held open for a minute. }
        if AAction.DelayMs > FirewallMaxDelayMs then
        begin
          AResponse.Status := Status503ServiceUnavailable;
          AResponse.SetBodyText('firewall: delay is over FirewallMaxDelayMs');
          Exit(True);
        end;
        { The firewall cannot reach the reactor (src/http may not use
          src/server), so the APP resumes through its own Schedule callback. }
        AResponse.Await := True;
        if not Assigned(FSchedule) then
        begin
          { NO SCHEDULER: nobody would ever resume this connection, so parking
            it would hold a slot until the read timeout. Fail closed with a
            reason instead of a hang. }
          AResponse.Await := False;
          AResponse.Status := Status503ServiceUnavailable;
          AResponse.SetBodyText('firewall: a delay rule needs a Schedule callback');
          Exit(True);
        end;
        if AAction.Status = 0 then
          FSchedule(ACtx.Slot, AAction.DelayMs, Status200OK, AAction.Body)
        else
          FSchedule(ACtx.Slot, AAction.DelayMs, AAction.Status, AAction.Body);
        Result := True;
      end;
    faRateLimit:
      begin
        { DECISION 10/22: the counter is ONE CACHE KEY, so the limit is the
          same in every web worker. A nil counter means the rule set could not
          enforce a rate limit, and a rule that fires must not silently pass:
          fail closed with a reason (the constructor refuses these rules at
          load, so this is the belt to that braces). }
        if FRate = nil then
        begin
          AResponse.Status := Status503ServiceUnavailable;
          AResponse.SetBodyText('firewall: a rate-limit rule needs a counter');
          Exit(True);
        end;
        { WHO IS BEING COUNTED. The client address, or the path when there is
          no peer — a rule with no client dimension would otherwise share one
          global counter, which is a different rule than the operator wrote. }
        if AFacts.Peer <> '' then
          CounterKey := ARuleId + ':' + AFacts.Peer
        else
          CounterKey := ARuleId + ':' + AFacts.Path;
        Limit := AAction.Limit;
        if FRate.Hit(CounterKey, Limit, AAction.WindowMs, RetryAfterMs,
          CounterErr) then
        begin
          { UNDER THE LIMIT — the handler answers. A non-empty CounterErr means
            the counter COULD NOT COUNT and answered True (fail open): count
            that here, where every implementation's failure passes. }
          if CounterErr <> '' then
            Inc(FRateFailures);
          Result := ANext(ARequest, AResponse, ACtx);
        end
        else
        begin
          { OVER IT: 429 + Retry-After (decision 7's rate-limit row). }
          AResponse.Status := FirewallRateLimitStatus;
          if AAction.RetryAfterSec > 0 then
            AResponse.SetHeader('Retry-After',
              IntToStr(AAction.RetryAfterSec))
          else if RetryAfterMs > 0 then
            AResponse.SetHeader('Retry-After',
              IntToStr((RetryAfterMs + 999) div 1000))
          else
            AResponse.SetHeader('Retry-After', '1');
          if AAction.Body <> '' then
            AResponse.SetBodyText(AAction.Body);
          Result := True;
        end;
      end;
    faCloseOpen:
      begin
        { DECISION 18: a live connection — an upgraded WebSocket a gate let
          through, or any socket already open. The gate ran at the 101; this is
          the push. The app owns the slot table (src/http may not know a
          reactor exists), so it is the app's CloseSlot that closes it. }
        if not Assigned(FCloseSlot) then
        begin
          { NO CALLBACK: nobody can close anything, and answering 200 would be
            a rule that fired and did nothing. Fail closed with a reason. }
          AResponse.Status := Status503ServiceUnavailable;
          AResponse.SetBodyText('firewall: a close-open rule needs a CloseSlot callback');
          Exit(True);
        end;
        FCloseSlot(ACtx.Slot);
        { THE CURRENT REQUEST IS DROPPED TOO: the slot is gone, so there is no
          connection left to answer — writing a status would be bytes into a
          closed fd. }
        Result := False;
      end;
    faRewrite:
      begin
        { DECISION 17: ARequest is const, so the record is COPIED and its header
          array points at firewall-owned storage. The slices are built after
          every string is assigned, so a string that reallocates as it grows
          cannot leave an earlier slice dangling. Lifetime: until the request
          completes — which is this call and the chain below it. }
        N := ARequest.HeaderCount;
        Found := False;
        for I := 0 to N - 1 do
          if SameText(SliceText(ARequest.Headers[I].Name),
            AAction.HeaderName) then
            Found := True;
        if Found then
          Target := N
        else
          Target := N + 1;
        SetLength(FRewriteNames, Target);
        SetLength(FRewriteValues, Target);
        for I := 0 to N - 1 do
        begin
          FRewriteNames[I] := SliceText(ARequest.Headers[I].Name);
          FRewriteValues[I] := SliceText(ARequest.Headers[I].Value);
        end;
        if Found then
        begin
          { Replace EVERY existing copy: two of the same name is a smuggling
            shape, and leaving one behind would let the handler read the old
            value. }
          for I := 0 to N - 1 do
            if SameText(FRewriteNames[I], AAction.HeaderName) then
              FRewriteValues[I] := AAction.HeaderValue;
        end
        else
        begin
          FRewriteNames[N] := AAction.HeaderName;
          FRewriteValues[N] := AAction.HeaderValue;
        end;
        SetLength(FRewriteHeaders, Target);
        for I := 0 to Target - 1 do
        begin
          FRewriteHeaders[I].Name.P := PByte(PChar(FRewriteNames[I]));
          FRewriteHeaders[I].Name.Len := PtrUInt(Length(FRewriteNames[I]));
          FRewriteHeaders[I].Value.P := PByte(PChar(FRewriteValues[I]));
          FRewriteHeaders[I].Value.Len := PtrUInt(Length(FRewriteValues[I]));
        end;
        NewReq := ARequest;
        NewReq.Headers := @FRewriteHeaders[0];
        NewReq.HeaderCount := Target;
        Result := ANext(NewReq, AResponse, ACtx);
      end;
  end;
  { NO `else`: every TFirewallActionKind is named above, and -Sew turns an
    unhandled enum branch into a compile error — which is exactly what should
    happen the day a new action kind is added and nobody wires it up. The
    fail-closed rule the else used to carry is now per action: a rule whose
    callback is not assigned answers 503 with a reason rather than passing. }
end;

function TFirewall.Link(const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext; const ANext: TNextLink): Boolean;
var
  Facts: TFirewallFacts;
  D: TFirewallDecision;
  Action: TFirewallAction;
  RuleMode: TFirewallMode;
  Now: Int64;
  I: Integer;
begin
  { THE MATCH PATH: FRules only. No store read, no store reference. }
  if (FRules = nil) or (FRules.Count = 0) then
    Exit(ANext(ARequest, AResponse, ACtx));
  BuildFacts(ARequest, ACtx.Slot, Facts);
  Now := NowMs;
  if not FRules.EvaluateRule(Facts, Now, D, Action, RuleMode) then
  begin
    FLastDecision := D;
    Exit(ANext(ARequest, AResponse, ACtx));
  end;
  FLastDecision := D;

  { COUNTED PER RULE, AND LOGGED — BEFORE the action runs, because a drop has
    no second chance to report itself (decision 20). }
  I := 0;
  while (I < Length(FHitIds)) and (FHitIds[I] <> D.RuleId) do
    Inc(I);
  if I = Length(FHitIds) then
  begin
    SetLength(FHitIds, I + 1);
    SetLength(FHitCounts, I + 1);
    FHitIds[I] := D.RuleId;
    FHitCounts[I] := 0;
  end;
  Inc(FHitCounts[I]);
  if Assigned(FDecisionLog) then
    FDecisionLog(D);

  { OBSERVE MODE: counted, logged, and NOTHING applied (decision 7). }
  if RuleMode = fmObserve then
  begin
    Inc(FObserved);
    Exit(ANext(ARequest, AResponse, ACtx));
  end;

  { THE ALLOW LIST (decision 19): the kill switch is a rule that gates
    everything, and the allow list is what it must leave reachable. Checked
    for a GATING action only — a drop or a rewrite was never meant to be
    exempted, and exempting a drop would be a bypass. }
  if (Action.Kind = faGate) and IsAllowListed(Facts.Path) then
    Exit(ANext(ARequest, AResponse, ACtx));

  { The rule that fired came out of the compiled set; EvaluateRule handed back
    its ACTION and MODE in the same walk, so there is nothing to look up. }
  D.Action := Action.Kind;
  Result := ApplyAction(Action, D.RuleId, Facts, ARequest, AResponse, ACtx,
    ANext);
end;

function TFirewall.AsMiddleware: TMiddleware;
begin
  Result := Link;
end;

function TFirewall.LastDecision: TFirewallDecision;
begin
  Result := FLastDecision;
end;

function TFirewall.HitCount(const ARuleId: string): Int64;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to Length(FHitIds) - 1 do
    if FHitIds[I] = ARuleId then
      Exit(FHitCounts[I]);
end;

function TFirewall.Hits: TStringArray;
var
  I: Integer;
begin
  Result := nil;
  SetLength(Result, Length(FHitIds));
  for I := 0 to Length(FHitIds) - 1 do
    Result[I] := FHitIds[I] + '=' + IntToStr(FHitCounts[I]);
end;

{ ---- THE v1 RATE COUNTER (Phase 4, decision 22) ----

  ONE CACHE KEY per (rule, client), holding a base-10 Int64. `IncrBy` does the
  read-modify-write INSIDE the store and preserves the TTL, so the count is
  atomic and the window is the key's own deadline — no GET-then-SET race, and
  no separate expiry bookkeeping.

  A COUNTER WITH NO DEADLINE YET GETS ONE: `IncrBy` on a fresh key writes it
  with no expiry, so the hit that creates the key sets the window. Subsequent
  hits leave it alone (the window does not slide — a sliding window would let a
  steady stream of requests keep a client locked out forever).

  FAIL OPEN (decision 22 and the SPEC's error table): a full store means the
  counter cannot count, and a rate limiter that cannot count must not become a
  second outage. The request is ALLOWED, AError says why, and Failures counts
  it. }

constructor TFirewallCacheRateCounter.Create(AStore: TCacheStore);
var
  Cfg: TCacheStoreConfig;
begin
  inherited Create;
  if AStore = nil then
  begin
    Cfg := DefaultCacheStoreConfig;
    FStore := TCacheStore.Create(Cfg);
    FOwnsStore := True;
  end
  else
  begin
    FStore := AStore;
    FOwnsStore := False;
  end;
  FFailures := 0;
end;

destructor TFirewallCacheRateCounter.Destroy;
begin
  if FOwnsStore then
    FStore.Free;
  FStore := nil;
  inherited Destroy;
end;

function TFirewallCacheRateCounter.Hit(const AKey: string; ALimit,
  AWindowMs: Integer; out ARetryAfterMs: Integer; out AError: string): Boolean;
var
  Key: string;
  K: TSlice;
  Count: Int64;
  Res: TCacheIncrResult;
  Ttl: Int64;
begin
  Result := True;
  ARetryAfterMs := 0;
  AError := '';
  if (ALimit <= 0) or (AWindowMs <= 0) then
  begin
    { A COUNT WITH NO LIMIT IS NOT A RATE LIMIT: refuse the count, allow the
      request (fail open), and say so. }
    Inc(FFailures);
    AError := 'rate-limit: a limit and a window are both required';
    Exit;
  end;
  { THE TENANT PREFIX (decision 21): this keyspace is shared with the auth
    validity grants and the config cache, so a counter must name itself. }
  Key := FirewallRateKeyPrefix + AKey;
  K := SliceOf(PChar(Key), PtrUInt(Length(Key)));
  Res := FStore.IncrBy(K, 1, Count);
  case Res of
    irOk:
      ;
    irNotANumber, irOverflow, irOutOfMemory, irKeyTooLarge:
      begin
        { EVERY REFUSAL FAILS OPEN and is counted. irOutOfMemory is the full
          store; the rest mean the key cannot be a counter — neither is a
          reason to deny a request. }
        Inc(FFailures);
        case Res of
          irOutOfMemory: AError := 'rate-limit: the cache store is full';
          irKeyTooLarge: AError := 'rate-limit: the counter key is too large';
          irOverflow: AError := 'rate-limit: the counter would overflow';
        else
          AError := 'rate-limit: the counter key is not a number';
        end;
        Exit;
      end;
  end;
  { THE WINDOW IS THE KEY'S DEADLINE, set by the hit that CREATED the key so
    the window does not slide. A key that already has a deadline keeps it. }
  if Count = 1 then
    FStore.SetDeadline(K, FStore.ExpireAtMs(Int64(AWindowMs)));
  if Count <= Int64(ALimit) then
    Exit;
  { OVER THE LIMIT: the remainder of the window is the Retry-After. TtlMs is
    -2 for a missing key and -1 for a key with no TTL; neither can happen on a
    key this call just incremented, and a negative answer becomes the window
    itself rather than a header a client cannot act on. }
  Ttl := FStore.TtlMs(K);
  if Ttl < 0 then
    ARetryAfterMs := AWindowMs
  else
    ARetryAfterMs := Integer(Ttl);
  Result := False;
end;

end.
