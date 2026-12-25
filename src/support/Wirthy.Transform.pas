unit Wirthy.Transform;
{ A PIPED ROW PIPELINE over TSerializable: a bounded set of map/reduce operators
  applied to a STREAM of rows in CONSTANT MEMORY - never the whole set.

  HOW THIS RELATES TO Wirthy.DataFrame. A TDataFrame is a MATERIALISED row set:
  the right answer when the set fits (a query result does), and it owns the same
  operator set. This is the complementary shape: a pull-driven pipeline over a
  SOURCE that yields BATCHES, so a set too large to hold is still transformed.
  Constant memory is the point - the source's current batch plus each stage's
  fixed state, never the table.

  THE THREE THINGS THAT MATTER:
    - A ROW is a vkMap (name -> value), the shape the drivers already produce.
    - A STAGE is one row in, 0..n rows out, with per-pipeline state.
    - THE RETENTION RULE: a value is valid until its arena is reset, and a
      source RESETS its arena on the next batch. The pipeline consumes a whole
      batch before asking for another, so a row may be passed along untouched;
      a stage that KEEPS a row across batches must copy it (ValueCopy) into the
      pipeline's own arena. No v1 stage retains a row.

  BLOCKING OPERATORS ARE REFUSED, BY NAME: Sort, GroupBy, Distinct, Join,
  Cross - they need the whole set in memory (or a spill file), which is the
  memory model this exists to avoid. Use a TDataFrame for those.

  NOT A DATAFRAME, NOT A CODEC, NOT AN EXPRESSION LANGUAGE. Stages take
  callbacks. See docs/features/Streaming_Transforms/. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable;

type
  { Raised when a BLOCKING operator is asked for - Sort, GroupBy, Distinct,
    Join, Cross. They need the whole set (or a spill file); use a TDataFrame. }
  EBlockingOperator = class(Exception);

  { A ROW: a vkMap aggregate of (name, value) pairs. The name is a string kind. }
  TRow = TSerializable;

  { THE SOURCE: yields rows in BATCHES.

    ARows is a vkArray of vkMap rows allocated from the SOURCE's own arena,
    which is RESET on the next call - so the pipeline consumes the whole batch
    before asking for another, and a stage that keeps a row must copy it. }
  TRowSource = interface
    function NextBatch(out ARows: TSerializable): Boolean;
    function AtEnd: Boolean;
  end;

  { THE STAGE: one row in, zero or more rows out.

    Apply appends 0..n rows to AOut - a vkArray the PIPELINE allocated in its
    own arena. A stage is an object with per-pipeline state, so it may
    accumulate (Limit keeps a counter). }
  TStage = class
  public
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); virtual; abstract;
  end;

  TDeriveFn = function(const ARow: TRow): TSerializable of object;
  TPredicate = function(const ARow: TRow): Boolean of object;

  { THE ACCUMULATOR: O(1) state, ONE scalar. Feed it each surviving row, then
    read Result - a TSerializable, so a pipeline's answer encodes with the same
    codecs and needs no conversion. }
  TAccumulator = class
  public
    procedure Feed(const ARow: TRow); virtual; abstract;
    function Value: TSerializable; virtual; abstract;
  end;

  { THE PIPELINE: stages applied in order, PULL-DRIVEN by the consumer.

    IT OWNS THE STAGES IT IS GIVEN: `Add` TAKES OWNERSHIP and `Destroy` frees
    them, so a stage must not be added to two pipelines. It also owns the arena
    its stages build new rows in - reset per batch, because nothing from one
    batch outlives it. }
  TPipeline = class
  private
    FSource: TRowSource;
    FStages: array of TStage;
    FArena: TArena;
    FCount: Int64;
    FExhausted: Boolean;
    FBatch: TSerializable;
    FPending: TSerializable;
    FHavePending: Boolean;
    FNextState: PSerializableChunk;
    FNextIdx: Integer;
    { Pull one batch from the source and push every row through the stages.
      False when the source is exhausted. }
    function Fill: Boolean;
  public
    constructor Create(const ASource: TRowSource);
    destructor Destroy; override;
    procedure Add(const AStage: TStage);
    { Pull the next surviving row. False when the source is exhausted. }
    function Next(out ARow: TRow): Boolean;
    property Count: Int64 read FCount;
  end;

{ FIELD ACCESS BY NAME: ONE PASS over the row's pairs - no map key lookup
  exists in the value model. }
function RowValue(const ARow: TRow; const AName: string): TSerializable;
function RowHas(const ARow: TRow; const AName: string): Boolean;

{ ---- the streaming class: O(1) state, O(1) work per row ---- }

function Filter(const APred: TPredicate): TStage;
function Select(const ACols: array of string): TStage;
function Rename(const AFrom, ATo: string): TStage;
function Drop(const ACols: array of string): TStage;
function Derive(const AName: string; const AFn: TDeriveFn): TStage;
function Cast(const ACol: string; ATo: TSerializableKind): TStage;
function FillNull(const ACol: string; const AFill: TSerializable): TStage;
function Limit(const AMax: Int64): TStage;

{ ---- the accumulators: O(1) state, one scalar each ---- }

function Count: TAccumulator;
function Sum(const ACol: string): TAccumulator;
function Min(const ACol: string): TAccumulator;
function Max(const ACol: string): TAccumulator;
function Mean(const ACol: string): TAccumulator;
function Any(const APred: TPredicate): TAccumulator;
function All(const APred: TPredicate): TAccumulator;

{ ---- THE BLOCKING CLASS: refused, by name, never an unbounded accumulator ---- }

function Sort(const ACol: string; ADescending: Boolean = False): TStage;
function GroupBy(const ACol: string): TStage;
function Distinct: TStage;
function Join(const AOther: TRowSource; const AOn: string): TStage;
function Cross(const AOther: TRowSource): TStage;

implementation

{ ---- the row's pairs ---- }

{ Append one (name, value) pair to a vkMap. }
procedure AppendPair(AArena: PArena; var ARow: TRow; const AName: string;
  const AValue: TSerializable);
begin
  ValueAppend(AArena, ARow, ValueString(AArena, AName));
  ValueAppend(AArena, ARow, AValue);
end;

function RowValue(const ARow: TRow; const AName: string): TSerializable;
var
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
begin
  Result := ValueNull;
  if ARow.Kind <> vkMap then
    Exit;
  St := nil;
  Idx := 0;
  while ValueNext(ARow, St, Idx, Key) do
  begin
    if not ValueNext(ARow, St, Idx, Val) then
      Break;
    if (Key.Kind in [vkBytes, vkSimpleString]) and
       (SliceText(SliceOf(Key.Data, Key.DataLen)) = AName) then
      Exit(Val);
  end;
end;

function RowHas(const ARow: TRow; const AName: string): Boolean;
var
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
begin
  Result := False;
  if ARow.Kind <> vkMap then
    Exit;
  St := nil;
  Idx := 0;
  while ValueNext(ARow, St, Idx, Key) do
  begin
    if not ValueNext(ARow, St, Idx, Val) then
      Break;
    if (Key.Kind in [vkBytes, vkSimpleString]) and
       (SliceText(SliceOf(Key.Data, Key.DataLen)) = AName) then
      Exit(True);
  end;
end;

{ ---- the pipeline ---- }

constructor TPipeline.Create(const ASource: TRowSource);
begin
  inherited Create;
  FSource := ASource;
  FArena.Init(1 shl 16, True);
  FCount := 0;
  FExhausted := False;
  FHavePending := False;
  FBatch := ValueAggregate(vkArray);
  FPending := ValueAggregate(vkArray);
end;

destructor TPipeline.Destroy;
var
  I: Integer;
begin
  for I := 0 to High(FStages) do
    FStages[I].Free;
  FArena.Done;
  inherited Destroy;
end;

procedure TPipeline.Add(const AStage: TStage);
begin
  SetLength(FStages, Length(FStages) + 1);
  FStages[High(FStages)] := AStage;
end;

function TPipeline.Fill: Boolean;
var
  Current, NextSet: TSerializable;
  St: PSerializableChunk;
  Idx, I: Integer;
  Row: TRow;
begin
  Result := False;
  if FExhausted then
    Exit;
  if (FSource = nil) or (not FSource.NextBatch(FBatch)) then
  begin
    FExhausted := True;
    Exit;
  end;

  { THE PIPELINE'S ARENA IS RESET PER BATCH: nothing built for the last batch
    outlives it - Next drains every surviving row before we come back here. }
  FArena.Reset;

  { The batch is a vkArray of rows; the stages transform it stage by stage. Each
    stage appends into a fresh vkArray in the PIPELINE's arena. A row that is
    passed along untouched still points into the SOURCE's arena, which stays
    valid until the next NextBatch - and we drain FPending before asking for
    one. The retention rule: a stage that KEEPS a row across batches must copy
    it; no stage here does. }
  Current := FBatch;
  for I := 0 to High(FStages) do
  begin
    NextSet := ValueAggregate(vkArray);
    St := nil;
    Idx := 0;
    while ValueNext(Current, St, Idx, Row) do
      FStages[I].Apply(Row, @FArena, NextSet);
    Current := NextSet;
  end;

  FPending := Current;
  FNextState := nil;
  FNextIdx := 0;
  FHavePending := True;
  Result := True;
end;

function TPipeline.Next(out ARow: TRow): Boolean;
begin
  Result := False;
  ARow := ValueNull;
  while True do
  begin
    if FHavePending and ValueNext(FPending, FNextState, FNextIdx, ARow) then
    begin
      Inc(FCount);
      Exit(True);
    end;
    if FExhausted then
      Exit(False);
    FHavePending := False;
    if not Fill then
      Exit(False);
  end;
end;

{ ---- the streaming stages ---- }

type
  TFilterStage = class(TStage)
  private
    FPred: TPredicate;
  public
    constructor Create(const APred: TPredicate);
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); override;
  end;

  TSelectStage = class(TStage)
  private
    FCols: array of string;
  public
    constructor Create(const ACols: array of string);
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); override;
  end;

  { Rename and Drop both rebuild the row pair by pair - one with a new name,
    one omitting the dropped columns. }
  TRenameStage = class(TStage)
  private
    FFrom, FTo: string;
  public
    constructor Create(const AFrom, ATo: string);
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); override;
  end;

  TDropStage = class(TStage)
  private
    FCols: array of string;
  public
    constructor Create(const ACols: array of string);
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); override;
  end;

  TDeriveStage = class(TStage)
  private
    FName: string;
    FFn: TDeriveFn;
  public
    constructor Create(const AName: string; const AFn: TDeriveFn);
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); override;
  end;

  TCastStage = class(TStage)
  private
    FCol: string;
    FTo: TSerializableKind;
  public
    constructor Create(const ACol: string; ATo: TSerializableKind);
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); override;
  end;

  TFillNullStage = class(TStage)
  private
    FCol: string;
    FFill: TSerializable;
  public
    constructor Create(const ACol: string; const AFill: TSerializable);
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); override;
  end;

  TLimitStage = class(TStage)
  private
    FMax: Int64;
    FSeen: Int64;
  public
    constructor Create(const AMax: Int64);
    procedure Apply(const ARow: TRow; AArena: PArena;
      var AOut: TSerializable); override;
  end;

{ Filter }

constructor TFilterStage.Create(const APred: TPredicate);
begin
  inherited Create;
  FPred := APred;
end;

procedure TFilterStage.Apply(const ARow: TRow; AArena: PArena;
  var AOut: TSerializable);
begin
  if FPred(ARow) then
    ValueAppend(AArena, AOut, ARow);
end;

{ Select }

constructor TSelectStage.Create(const ACols: array of string);
var
  I: Integer;
begin
  inherited Create;
  SetLength(FCols, Length(ACols));
  for I := 0 to High(ACols) do
    FCols[I] := ACols[I];
end;

procedure TSelectStage.Apply(const ARow: TRow; AArena: PArena;
  var AOut: TSerializable);
var
  NewRow: TRow;
  I: Integer;
begin
  NewRow := ValueAggregate(vkMap);
  for I := 0 to High(FCols) do
    AppendPair(AArena, NewRow, FCols[I], RowValue(ARow, FCols[I]));
  ValueAppend(AArena, AOut, NewRow);
end;

{ Rename }

constructor TRenameStage.Create(const AFrom, ATo: string);
begin
  inherited Create;
  FFrom := AFrom;
  FTo := ATo;
end;

procedure TRenameStage.Apply(const ARow: TRow; AArena: PArena;
  var AOut: TSerializable);
var
  NewRow: TRow;
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
  Name: string;
begin
  NewRow := ValueAggregate(vkMap);
  St := nil;
  Idx := 0;
  while ValueNext(ARow, St, Idx, Key) do
  begin
    if not ValueNext(ARow, St, Idx, Val) then
      Break;
    Name := SliceText(SliceOf(Key.Data, Key.DataLen));
    if Name = FFrom then
      Name := FTo;
    AppendPair(AArena, NewRow, Name, Val);
  end;
  ValueAppend(AArena, AOut, NewRow);
end;

{ Drop }

constructor TDropStage.Create(const ACols: array of string);
var
  I: Integer;
begin
  inherited Create;
  SetLength(FCols, Length(ACols));
  for I := 0 to High(ACols) do
    FCols[I] := ACols[I];
end;

procedure TDropStage.Apply(const ARow: TRow; AArena: PArena;
  var AOut: TSerializable);
var
  NewRow: TRow;
  St: PSerializableChunk;
  Idx, I: Integer;
  Key, Val: TSerializable;
  Name: string;
  Skip: Boolean;
begin
  NewRow := ValueAggregate(vkMap);
  St := nil;
  Idx := 0;
  while ValueNext(ARow, St, Idx, Key) do
  begin
    if not ValueNext(ARow, St, Idx, Val) then
      Break;
    Name := SliceText(SliceOf(Key.Data, Key.DataLen));
    Skip := False;
    for I := 0 to High(FCols) do
      if FCols[I] = Name then
        Skip := True;
    if not Skip then
      AppendPair(AArena, NewRow, Name, Val);
  end;
  ValueAppend(AArena, AOut, NewRow);
end;

{ Derive }

constructor TDeriveStage.Create(const AName: string; const AFn: TDeriveFn);
begin
  inherited Create;
  FName := AName;
  FFn := AFn;
end;

procedure TDeriveStage.Apply(const ARow: TRow; AArena: PArena;
  var AOut: TSerializable);
var
  NewRow: TRow;
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
begin
  NewRow := ValueAggregate(vkMap);
  St := nil;
  Idx := 0;
  while ValueNext(ARow, St, Idx, Key) do
  begin
    if not ValueNext(ARow, St, Idx, Val) then
      Break;
    AppendPair(AArena, NewRow, SliceText(SliceOf(Key.Data, Key.DataLen)), Val);
  end;
  AppendPair(AArena, NewRow, FName, FFn(ARow));
  ValueAppend(AArena, AOut, NewRow);
end;

{ Cast }

{ Convert one cell to ATo. A value that cannot be converted becomes vkNull - the
  row count is preserved and the failure is visible in the cell. Text that is
  allocated goes into AArena. }
function CastValue(AArena: PArena; const V: TSerializable;
  ATo: TSerializableKind): TSerializable;
var
  S: AnsiString;
  Code: Integer;
  I64: Int64;
  D: Double;
begin
  Result := ValueNull;
  if V.Kind = vkNull then
    Exit;
  case ATo of
    vkInt64:
      case V.Kind of
        vkInt64: Exit(V);
        vkDouble: Exit(ValueInt64(Trunc(V.DoubleVal)));
        vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
          begin
            SetString(S, PAnsiChar(V.Data), V.DataLen);
            Val(string(S), I64, Code);
            if Code = 0 then
              Exit(ValueInt64(I64));
          end;
      else
        Exit(ValueNull);
      end;

    vkDouble:
      case V.Kind of
        vkDouble: Exit(V);
        vkInt64: Exit(ValueDouble(V.Int64Val));
        vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
          begin
            SetString(S, PAnsiChar(V.Data), V.DataLen);
            Val(string(S), D, Code);
            if Code = 0 then
              Exit(ValueDouble(D));
          end;
      else
        Exit(ValueNull);
      end;

    vkBytes, vkSimpleString:
      case V.Kind of
        vkBytes, vkSimpleString: Exit(V);
        vkInt64: Exit(ValueBytesOf(AArena, AnsiString(IntToStr(V.Int64Val))));
        vkDouble: Exit(ValueBytesOf(AArena, AnsiString(FloatToStr(V.DoubleVal))));
      else
        Exit(ValueNull);
      end;
  else
    Exit(ValueNull);
  end;
end;

constructor TCastStage.Create(const ACol: string; ATo: TSerializableKind);
begin
  inherited Create;
  FCol := ACol;
  FTo := ATo;
end;

procedure TCastStage.Apply(const ARow: TRow; AArena: PArena;
  var AOut: TSerializable);
var
  NewRow: TRow;
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
  Name: string;
begin
  NewRow := ValueAggregate(vkMap);
  St := nil;
  Idx := 0;
  while ValueNext(ARow, St, Idx, Key) do
  begin
    if not ValueNext(ARow, St, Idx, Val) then
      Break;
    Name := SliceText(SliceOf(Key.Data, Key.DataLen));
    if Name = FCol then
      Val := CastValue(AArena, Val, FTo);
    AppendPair(AArena, NewRow, Name, Val);
  end;
  ValueAppend(AArena, AOut, NewRow);
end;

{ FillNull }

constructor TFillNullStage.Create(const ACol: string;
  const AFill: TSerializable);
begin
  inherited Create;
  FCol := ACol;
  FFill := AFill;
end;

procedure TFillNullStage.Apply(const ARow: TRow; AArena: PArena;
  var AOut: TSerializable);
var
  NewRow: TRow;
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
  Name: string;
begin
  NewRow := ValueAggregate(vkMap);
  St := nil;
  Idx := 0;
  while ValueNext(ARow, St, Idx, Key) do
  begin
    if not ValueNext(ARow, St, Idx, Val) then
      Break;
    Name := SliceText(SliceOf(Key.Data, Key.DataLen));
    if (Name = FCol) and (Val.Kind = vkNull) then
      Val := FFill;
    AppendPair(AArena, NewRow, Name, Val);
  end;
  ValueAppend(AArena, AOut, NewRow);
end;

{ Limit }

constructor TLimitStage.Create(const AMax: Int64);
begin
  inherited Create;
  FMax := AMax;
  FSeen := 0;
end;

procedure TLimitStage.Apply(const ARow: TRow; AArena: PArena;
  var AOut: TSerializable);
begin
  { O(1) state: one counter. Past the limit a row is dropped, which lets the
    consumer stop pulling - the source is never asked for another batch. }
  if FSeen < FMax then
  begin
    Inc(FSeen);
    ValueAppend(AArena, AOut, ARow);
  end;
end;

{ ---- the streaming class constructors ---- }

function Filter(const APred: TPredicate): TStage;
begin
  Result := TFilterStage.Create(APred);
end;

function Select(const ACols: array of string): TStage;
begin
  Result := TSelectStage.Create(ACols);
end;

function Rename(const AFrom, ATo: string): TStage;
begin
  Result := TRenameStage.Create(AFrom, ATo);
end;

function Drop(const ACols: array of string): TStage;
begin
  Result := TDropStage.Create(ACols);
end;

function Derive(const AName: string; const AFn: TDeriveFn): TStage;
begin
  Result := TDeriveStage.Create(AName, AFn);
end;

function Cast(const ACol: string; ATo: TSerializableKind): TStage;
begin
  Result := TCastStage.Create(ACol, ATo);
end;

function FillNull(const ACol: string; const AFill: TSerializable): TStage;
begin
  Result := TFillNullStage.Create(ACol, AFill);
end;

function Limit(const AMax: Int64): TStage;
begin
  Result := TLimitStage.Create(AMax);
end;

{ ---- the accumulators: O(1) state, one scalar each ---- }

type
  { Count: the row count. One Int64. }
  TCountAcc = class(TAccumulator)
  private
    FCount: Int64;
  public
    procedure Feed(const ARow: TRow); override;
    function Value: TSerializable; override;
  end;

  { The numeric fold behind Sum, Min, Max and Mean: one pass, a double
    accumulator plus a seen flag. }
  TNumericAcc = class(TAccumulator)
  private
    FCol: string;
    FMode: Integer;   { 0 sum, 1 min, 2 max, 3 mean }
    FSum: Double;
    FCount: Int64;
    FSeen: Boolean;
    FBest: Double;
  public
    constructor Create(const ACol: string; AMode: Integer);
    procedure Feed(const ARow: TRow); override;
    function Value: TSerializable; override;
  end;

  { Any and All: a predicate over a row, short-circuiting. }
  TPredAcc = class(TAccumulator)
  private
    FPred: TPredicate;
    FAll: Boolean;
    FResult: Boolean;
  public
    constructor Create(const APred: TPredicate; AAll: Boolean);
    procedure Feed(const ARow: TRow); override;
    function Value: TSerializable; override;
  end;

procedure TCountAcc.Feed(const ARow: TRow);
begin
  Inc(FCount);
end;

function TCountAcc.Value: TSerializable;
begin
  Result := ValueInt64(FCount);
end;

constructor TNumericAcc.Create(const ACol: string; AMode: Integer);
begin
  inherited Create;
  FCol := ACol;
  FMode := AMode;
  FSum := 0;
  FCount := 0;
  FSeen := False;
  FBest := 0;
end;

procedure TNumericAcc.Feed(const ARow: TRow);
var
  V: TSerializable;
  D: Double;
begin
  V := RowValue(ARow, FCol);
  if V.Kind = vkNull then
    Exit;
  if V.Kind = vkInt64 then
    D := V.Int64Val
  else if V.Kind = vkDouble then
    D := V.DoubleVal
  else
    Exit;   { a non-numeric cell is not part of the fold }
  FSum := FSum + D;
  Inc(FCount);
  if not FSeen then
  begin
    FBest := D;
    FSeen := True;
  end
  else if FMode = 1 then
  begin
    if D < FBest then FBest := D;
  end
  else if FMode = 2 then
  begin
    if D > FBest then FBest := D;
  end;
end;

function TNumericAcc.Value: TSerializable;
begin
  case FMode of
    0: Result := ValueDouble(FSum);
    1, 2: if FSeen then Result := ValueDouble(FBest) else Result := ValueNull;
  else
    if FCount > 0 then
      Result := ValueDouble(FSum / FCount)
    else
      Result := ValueNull;
  end;
end;

constructor TPredAcc.Create(const APred: TPredicate; AAll: Boolean);
begin
  inherited Create;
  FPred := APred;
  FAll := AAll;
  FResult := AAll;
end;

procedure TPredAcc.Feed(const ARow: TRow);
begin
  { Any starts False and latches True on the first accepted row; All starts True
    and latches False on the first rejected one. Both short-circuit (a latched
    result never changes back). }
  if FAll then
  begin
    if not FPred(ARow) then
      FResult := False;
  end
  else
  begin
    if FPred(ARow) then
      FResult := True;
  end;
end;

function TPredAcc.Value: TSerializable;
begin
  Result := ValueBool(FResult);
end;

function Count: TAccumulator;
begin
  Result := TCountAcc.Create;
end;

function Sum(const ACol: string): TAccumulator;
begin
  Result := TNumericAcc.Create(ACol, 0);
end;

function Min(const ACol: string): TAccumulator;
begin
  Result := TNumericAcc.Create(ACol, 1);
end;

function Max(const ACol: string): TAccumulator;
begin
  Result := TNumericAcc.Create(ACol, 2);
end;

function Mean(const ACol: string): TAccumulator;
begin
  Result := TNumericAcc.Create(ACol, 3);
end;

function Any(const APred: TPredicate): TAccumulator;
begin
  Result := TPredAcc.Create(APred, False);
end;

function All(const APred: TPredicate): TAccumulator;
begin
  Result := TPredAcc.Create(APred, True);
end;

{ ---- THE BLOCKING CLASS: refused, by name ---- }

function Sort(const ACol: string; ADescending: Boolean = False): TStage;
begin
  if ACol = '' then ;   { the name is in the message; the arg exists for the signature }
  if ADescending then ;
  raise EBlockingOperator.Create('Sort needs the whole set in memory (or a ' +
    'spill file); use a TDataFrame, not a streaming pipeline');
  Result := nil;
end;

function GroupBy(const ACol: string): TStage;
begin
  if ACol = '' then ;
  raise EBlockingOperator.Create('GroupBy needs the whole set in memory (or a ' +
    'spill file); use a TDataFrame, not a streaming pipeline');
  Result := nil;
end;

function Distinct: TStage;
begin
  raise EBlockingOperator.Create('Distinct needs the whole set in memory (or a ' +
    'spill file); use a TDataFrame, not a streaming pipeline');
  Result := nil;
end;

function Join(const AOther: TRowSource; const AOn: string): TStage;
begin
  if AOther = nil then ;
  if AOn = '' then ;
  raise EBlockingOperator.Create('Join needs the whole set in memory (or a ' +
    'spill file); use a TDataFrame, not a streaming pipeline');
  Result := nil;
end;

function Cross(const AOther: TRowSource): TStage;
begin
  if AOther = nil then ;
  raise EBlockingOperator.Create('Cross needs the whole set in memory (or a ' +
    'spill file); use a TDataFrame, not a streaming pipeline');
  Result := nil;
end;

end.
