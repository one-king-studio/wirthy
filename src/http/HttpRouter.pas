unit HttpRouter;
{ A compiled route table: which action serves this request?

  WHY A TRIE AND NOT A LIST. The demo app matches with a chain of SliceEq calls,
  so every request pays for every route in source order. A trie costs
  O(segments x log siblings) regardless of how many routes exist - adding a
  thousand routes does not make an existing one slower. That property is asserted
  by a test, not assumed.

  WHY FLATTENED MOUNTS. A sub-router is a COMPILATION unit, not a runtime
  participant. Mount replays the child's route log under a prefix at boot, so
  dispatch cost is identical whether a route came from a mount or was added
  directly. Nesting dispatch (one virtual call per level, per request) buys a
  hierarchy that never changes after boot and charges for it forever.

  WHY IT OWNS `TRouteAction` RATHER THAN `TResponseHandler`. The reactor's handler
  type lives in src/server, above this library, and the one-way rule forbids
  using it here. The two are structurally identical, so an app assigns one to the
  other with no conversion.

  PARAMS ARE SLICES. A bound parameter points into the request's path, which
  points into the parse buffer. Nothing on the match path allocates, and the
  values are valid for the life of that request only. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, SupportSlice, HttpTypes, HttpResponse;

const
  { Beyond this a match FAILS rather than silently dropping a parameter: a route
    that needs more is a route that should take a structured body. }
  MaxRouteParams = 8;

type
  { The set of verbs a path accepts. Declared here rather than in HttpTypes
    because only routing needs it, and it keeps the wire types free of routing
    concerns. }
  THttpMethodSet = set of THttpMethod;

  { Structurally identical to the reactor's TResponseHandler. Declared here
    because src/http may not use src/server. }
  TRouteAction = function(const ARequest: TRequest;
    var AResponse: TResponse): Boolean of object;

  TRouteParam = record
    { The name from the PATTERN, as a slice into the node's own string storage -
      NOT a `string` field. A managed field here makes TRouteParams managed,
      which makes TRouteMatch managed, so every Match return would do refcount
      initialise and finalise over an 8-element array of strings. POD keeps a
      match a plain copy. Valid for the life of the router: the node owns the
      storage and never reassigns it. }
    Name: TSlice;
    { A slice INTO the request path. No copy either. }
    Value: TSlice;
  end;

  TRouteParams = record
    Count: Integer;
    Items: array[0..MaxRouteParams - 1] of TRouteParam;
  end;

  TRouteMatch = record
    { A pattern matched. False is a 404. }
    PathMatched: Boolean;
    { Nil when the path matched but the method did not - the 405 case. }
    Action: TRouteAction;
    { For 405: the methods this path does accept. Empty unless PathMatched. }
    Allowed: THttpMethodSet;
    Params: TRouteParams;
  end;

  { One node of the trie, stored in a flat array so a child is an index rather
    than a pointer from a separate allocation. }
  TRouteNode = record
    { Static children, kept SORTED by name so lookup is a binary search. Bounded
      sibling counts make that beat a hash on cache, and it avoids the
      TDictionary absent-key trap. }
    StaticNames: array of string;
    StaticKids: array of Integer;
    ParamKid: Integer;
    ParamName: string;
    WildKid: Integer;
    WildName: string;
    Actions: array[THttpMethod] of TRouteAction;
    HasAction: THttpMethodSet;
  end;

  { One entry in the registration log. Kept so Mount can replay it - that log is
    what makes flattening possible without the child knowing about its parent. }
  TRouteRecord = record
    Method: THttpMethod;
    Pattern: string;
    Action: TRouteAction;
  end;

  TRouter = class
  private
    FNodes: array of TRouteNode;
    FLog: array of TRouteRecord;
    FLogCount: Integer;
    function NewNode: Integer;
    procedure AddRecord(const AMethod: THttpMethod; const APattern: string;
      const AAction: TRouteAction; ALog: Boolean);
    { Find or create the child of ANode for a literal segment. }
    function StaticChild(ANode: Integer; const AName: string;
      ACreate: Boolean): Integer;
    function ParamChild(ANode: Integer; const AName: string;
      ACreate: Boolean): Integer;
    function WildChild(ANode: Integer; const AName: string;
      ACreate: Boolean): Integer;
    function FindStatic(ANode: Integer; const AName: string): Integer;
    { Allocation-free variant used by the match path. }
    function FindStaticSlice(ANode: Integer; const ASeg: TSlice): Integer;
  public
    constructor Create;
    destructor Destroy; override;

    { Register. Raises on a duplicate (method, pattern) rather than replacing:
      a silent overwrite is how two modules end up fighting over one path. }
    procedure Add(const AMethod: THttpMethod; const APattern: string;
      const AAction: TRouteAction);
    procedure Get(const APattern: string; const AAction: TRouteAction);
    procedure Post(const APattern: string; const AAction: TRouteAction);
    procedure Put(const APattern: string; const AAction: TRouteAction);
    procedure Patch(const APattern: string; const AAction: TRouteAction);
    procedure Delete(const APattern: string; const AAction: TRouteAction);
    procedure Head(const APattern: string; const AAction: TRouteAction);

    { Replay ARouter's routes under APrefix. Flattened at boot: the parent gets
      real routes, not a delegate. }
    procedure Mount(const APrefix: string; ARouter: TRouter);

    { Resolve a path. Params are bound as slices into APath and returned inside
      the match - there is exactly ONE params record, not an out-param copy plus
      a copy in the result. Passing params only through the out param and also
      copying them into the result made every match pay two ~260-byte record
      copies, and the reactor discarded both. }
    function Match(const APath: TSlice; const AMethod: THttpMethod): TRouteMatch; overload;
    function Match(const ARequest: TRequest): TRouteMatch; overload;

    property RouteCount: Integer read FLogCount;
  end;

{ The next non-empty segment of APath starting at AOffset. Returns False when the
  path is exhausted. Empty segments are skipped so `/users/` and `/users` cannot
  diverge - a trailing slash is not a different route. }
function NextSegment(const APath: TSlice; var AOffset: PtrUInt;
  out ASeg: TSlice): Boolean;
{ The remainder of APath from AOffset, or an empty slice. Used by `*name`. }
function RemainderSlice(const APath: TSlice; AOffset: PtrUInt): TSlice;

function MethodSetToText(const ASet: THttpMethodSet): string;

implementation

const
  NoNode = -1;

function NextSegment(const APath: TSlice; var AOffset: PtrUInt;
  out ASeg: TSlice): Boolean;
var
  Start: PtrUInt;
  P: PByte;
begin
  ASeg := SliceEmpty;
  { Skip leading separators, so an empty segment is never yielded. }
  while (AOffset < APath.Len) and ((APath.P + AOffset)^ = Ord('/')) do
    Inc(AOffset);
  if AOffset >= APath.Len then
    Exit(False);
  Start := AOffset;
  P := APath.P;
  while (AOffset < APath.Len) and ((P + AOffset)^ <> Ord('/')) do
    Inc(AOffset);
  ASeg := SliceOf(P + Start, AOffset - Start);
  Result := True;
end;

function RemainderSlice(const APath: TSlice; AOffset: PtrUInt): TSlice;
var
  P: PByte;
begin
  P := APath.P;
  while (AOffset < APath.Len) and ((P + AOffset)^ = Ord('/')) do
    Inc(AOffset);
  if AOffset >= APath.Len then
    Exit(SliceEmpty);
  Result := SliceOf(P + AOffset, APath.Len - AOffset);
end;

function MethodSetToText(const ASet: THttpMethodSet): string;
var
  M: THttpMethod;
  N: string;
begin
  Result := '';
  for M := Low(THttpMethod) to High(THttpMethod) do
  begin
    { VerbName, not a local copy: HttpTypes already owns the verb spelling, and
      a second table is a second thing to keep in sync. }
    N := VerbName(M);
    if (N <> '') and (M in ASet) then
    begin
      if Result <> '' then
        Result := Result + ',';
      Result := Result + N;
    end;
  end;
end;

constructor TRouter.Create;
begin
  inherited Create;
  FNodes := nil;
  FLog := nil;
  FLogCount := 0;
  NewNode;   { node 0 is the root }
end;

destructor TRouter.Destroy;
begin
  inherited;
end;

function TRouter.NewNode: Integer;
begin
  Result := Length(FNodes);
  SetLength(FNodes, Result + 1);
  FNodes[Result].StaticNames := nil;
  FNodes[Result].StaticKids := nil;
  FNodes[Result].ParamKid := NoNode;
  FNodes[Result].ParamName := '';
  FNodes[Result].WildKid := NoNode;
  FNodes[Result].WildName := '';
  FNodes[Result].HasAction := [];
end;

function CompareSegText(const ASeg: TSlice; const AText: string): Integer;
var
  I, N: PtrUInt;
  A, B: Byte;
begin
  { Compare a slice against a string WITHOUT materialising the slice as a
    string. SliceText in the match loop allocated one string per segment per
    request, which cost 19% of throughput on /health - measured, not guessed.
    ASCII case folding matches the CompareText behaviour the registration path
    already used, without the allocation. }
  Result := 0;
  N := ASeg.Len;
  if PtrUInt(Length(AText)) < N then
    N := PtrUInt(Length(AText));
  for I := 0 to N - 1 do
  begin
    A := (ASeg.P + I)^;
    B := Ord(AText[I + 1]);
    if (A >= Ord('A')) and (A <= Ord('Z')) then
      Inc(A, 32);
    if (B >= Ord('A')) and (B <= Ord('Z')) then
      Inc(B, 32);
    if A < B then
      Exit(-1);
    if A > B then
      Exit(1);
  end;
  if ASeg.Len < PtrUInt(Length(AText)) then
    Result := -1
  else if ASeg.Len > PtrUInt(Length(AText)) then
    Result := 1;
end;

function TRouter.FindStatic(ANode: Integer; const AName: string): Integer;
var
  Lo, Hi, Mid, Cmp: Integer;
begin
  Result := NoNode;
  Lo := 0;
  Hi := High(FNodes[ANode].StaticNames);
  while Lo <= Hi do
  begin
    Mid := (Lo + Hi) div 2;
    Cmp := CompareText(FNodes[ANode].StaticNames[Mid], AName);
    if Cmp = 0 then
      Exit(FNodes[ANode].StaticKids[Mid]);
    if Cmp < 0 then
      Lo := Mid + 1
    else
      Hi := Mid - 1;
  end;
end;

function TRouter.FindStaticSlice(ANode: Integer; const ASeg: TSlice): Integer;
var
  Lo, Hi, Mid, Cmp: Integer;
begin
  Result := NoNode;
  Lo := 0;
  Hi := High(FNodes[ANode].StaticNames);
  while Lo <= Hi do
  begin
    Mid := (Lo + Hi) div 2;
    Cmp := CompareSegText(ASeg, FNodes[ANode].StaticNames[Mid]);
    if Cmp = 0 then
      Exit(FNodes[ANode].StaticKids[Mid]);
    { The comparison is (SEGMENT, node name), so a negative result means the
      segment sorts BEFORE this child and the lower half is the next place to
      look. FindStatic's branches are the other way round because it compares
      (node name, target) - copying that direction here inverted the search and
      silently broke every node with more than one static sibling, which
      single-child nodes never reveal. }
    if Cmp < 0 then
      Hi := Mid - 1
    else
      Lo := Mid + 1;
  end;
end;

function TRouter.StaticChild(ANode: Integer; const AName: string;
  ACreate: Boolean): Integer;
var
  I, Ins: Integer;
begin
  Result := FindStatic(ANode, AName);
  if (Result <> NoNode) or (not ACreate) then
    Exit;

  Result := NewNode;
  { Insert keeping StaticNames sorted, so FindStatic's binary search holds. }
  Ins := 0;
  while (Ins <= High(FNodes[ANode].StaticNames)) and
        (CompareText(FNodes[ANode].StaticNames[Ins], AName) < 0) do
    Inc(Ins);
  SetLength(FNodes[ANode].StaticNames, Length(FNodes[ANode].StaticNames) + 1);
  SetLength(FNodes[ANode].StaticKids, Length(FNodes[ANode].StaticKids) + 1);
  for I := High(FNodes[ANode].StaticNames) downto Ins + 1 do
  begin
    FNodes[ANode].StaticNames[I] := FNodes[ANode].StaticNames[I - 1];
    FNodes[ANode].StaticKids[I] := FNodes[ANode].StaticKids[I - 1];
  end;
  FNodes[ANode].StaticNames[Ins] := AName;
  FNodes[ANode].StaticKids[Ins] := Result;
end;

function TRouter.ParamChild(ANode: Integer; const AName: string;
  ACreate: Boolean): Integer;
begin
  Result := FNodes[ANode].ParamKid;
  if (Result <> NoNode) or (not ACreate) then
    Exit;
  Result := NewNode;
  FNodes[ANode].ParamKid := Result;
  FNodes[ANode].ParamName := AName;
end;

function TRouter.WildChild(ANode: Integer; const AName: string;
  ACreate: Boolean): Integer;
begin
  Result := FNodes[ANode].WildKid;
  if (Result <> NoNode) or (not ACreate) then
    Exit;
  Result := NewNode;
  FNodes[ANode].WildKid := Result;
  FNodes[ANode].WildName := AName;
end;

procedure TRouter.AddRecord(const AMethod: THttpMethod; const APattern: string;
  const AAction: TRouteAction; ALog: Boolean);
var
  Node, Kid: Integer;
  Off: PtrUInt;
  Seg, Whole: TSlice;
  Name: string;

  procedure LogIt;
  begin
    if not ALog then
      Exit;
    if FLogCount >= Length(FLog) then
      SetLength(FLog, Length(FLog) + 16);
    FLog[FLogCount].Method := AMethod;
    FLog[FLogCount].Pattern := APattern;
    FLog[FLogCount].Action := AAction;
    Inc(FLogCount);
  end;

begin
  if APattern = '' then
    raise Exception.Create('TRouter: empty route pattern');
  if APattern[1] <> '/' then
    raise Exception.CreateFmt('TRouter: pattern must start with "/": %s',
      [APattern]);

  Node := 0;
  Whole.P := PByte(PChar(APattern));
  Whole.Len := PtrUInt(Length(APattern));
  Off := 0;
  while NextSegment(Whole, Off, Seg) do
  begin
    Name := SliceText(Seg);
    if (Name <> '') and (Name[1] = ':') then
      Kid := ParamChild(Node, Copy(Name, 2, Length(Name) - 1), True)
    else if (Name <> '') and (Name[1] = '*') then
    begin
      { A wildcard consumes the remainder, so it must be the last segment. }
      Kid := WildChild(Node, Copy(Name, 2, Length(Name) - 1), True);
      Node := Kid;
      Break;
    end
    else
      Kid := StaticChild(Node, Name, True);
    Node := Kid;
  end;

  if AMethod in FNodes[Node].HasAction then
    raise Exception.CreateFmt('TRouter: duplicate route %s %s',
      [VerbName(AMethod), APattern]);
  FNodes[Node].Actions[AMethod] := AAction;
  FNodes[Node].HasAction := FNodes[Node].HasAction + [AMethod];
  LogIt;
end;

procedure TRouter.Add(const AMethod: THttpMethod; const APattern: string;
  const AAction: TRouteAction);
begin
  { ALog = True: this router may itself be mounted. }
  AddRecord(AMethod, APattern, AAction, True);
end;

procedure TRouter.Get(const APattern: string; const AAction: TRouteAction);
begin
  Add(mGet, APattern, AAction);
end;

procedure TRouter.Post(const APattern: string; const AAction: TRouteAction);
begin
  Add(mPost, APattern, AAction);
end;

procedure TRouter.Put(const APattern: string; const AAction: TRouteAction);
begin
  Add(mPut, APattern, AAction);
end;

procedure TRouter.Patch(const APattern: string; const AAction: TRouteAction);
begin
  Add(mPatch, APattern, AAction);
end;

procedure TRouter.Delete(const APattern: string; const AAction: TRouteAction);
begin
  Add(mDelete, APattern, AAction);
end;

procedure TRouter.Head(const APattern: string; const AAction: TRouteAction);
begin
  Add(mHead, APattern, AAction);
end;

procedure TRouter.Mount(const APrefix: string; ARouter: TRouter);
var
  I: Integer;
  Prefix: string;
begin
  if (APrefix = '') or (APrefix[1] <> '/') then
    raise Exception.CreateFmt('TRouter: mount prefix must start with "/": %s',
      [APrefix]);
  Prefix := APrefix;
  { Normalise so `Mount('/api', r)` + `/users` gives `/api/users`, never
    `/api//users` or `/api/api/users`. }
  while (Length(Prefix) > 1) and (Prefix[Length(Prefix)] = '/') do
    System.Delete(Prefix, Length(Prefix), 1);
  if Prefix = '/' then
    Prefix := '';

  { REPLAY, do not delegate. The child's log becomes real routes here, which is
    what makes dispatch cost independent of nesting. }
  for I := 0 to ARouter.FLogCount - 1 do
    AddRecord(ARouter.FLog[I].Method, Prefix + ARouter.FLog[I].Pattern,
      ARouter.FLog[I].Action, True);
end;

function TRouter.Match(const APath: TSlice; const AMethod: THttpMethod): TRouteMatch;
var
  Node, Kid: Integer;
  Off: PtrUInt;
  Seg, Name: TSlice;
begin
  { Result.Params IS the single params record. Nothing is copied out of it. }
  Result.PathMatched := False;
  Result.Action := nil;
  Result.Allowed := [];
  Result.Params.Count := 0;

  Node := 0;
  Off := 0;
  while NextSegment(APath, Off, Seg) do
  begin
    Kid := FindStaticSlice(Node, Seg);
    if Kid <> NoNode then
    begin
      Node := Kid;
      Continue;
    end;
    if FNodes[Node].ParamKid <> NoNode then
    begin
      if Result.Params.Count >= MaxRouteParams then
        Exit;   { too many: fail the match rather than bind a partial set }
      Result.Params.Items[Result.Params.Count].Name :=
        SliceOf(PChar(FNodes[Node].ParamName),
          PtrUInt(Length(FNodes[Node].ParamName)));
      Result.Params.Items[Result.Params.Count].Value := Seg;
      Inc(Result.Params.Count);
      Node := FNodes[Node].ParamKid;
      Continue;
    end;
    if FNodes[Node].WildKid <> NoNode then
    begin
      if Result.Params.Count >= MaxRouteParams then
        Exit;
      Result.Params.Items[Result.Params.Count].Name :=
        SliceOf(PChar(FNodes[Node].WildName),
          PtrUInt(Length(FNodes[Node].WildName)));
      { The remainder from the CURRENT segment onward, separators intact. }
      Name := SliceOf(Seg.P, APath.Len - PtrUInt(Seg.P - APath.P));
      Result.Params.Items[Result.Params.Count].Value := Name;
      Inc(Result.Params.Count);
      Node := FNodes[Node].WildKid;
      Break;
    end;
    Exit;   { no child: no match }
  end;

  if FNodes[Node].HasAction = [] then
    Exit;   { a prefix, not a route }

  { The path is a route. Whether THIS method is one is a separate question,
    which is what makes 404 and 405 distinguishable. }
  Result.PathMatched := True;
  Result.Allowed := FNodes[Node].HasAction;
  if AMethod in FNodes[Node].HasAction then
    Result.Action := FNodes[Node].Actions[AMethod];
end;

function TRouter.Match(const ARequest: TRequest): TRouteMatch;
begin
  Result := Match(ARequest.Path, ARequest.Verb);
end;

end.
esult.Allowed := FNodes[Node].HasAction;
  if AMethod in FNodes[Node].HasAction then
    Result.Action := FNodes[Node].Actions[AMethod];
  Result.Params := AParams;
end;

function TRouter.Match(const ARequest: TRequest): TRouteMatch;
var
  P: TRouteParams;
begin
  Result := Match(ARequest.Path, ARequest.Verb, P);
end;

end.
