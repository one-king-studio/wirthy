unit Wirthy.EventBus;
{ The bus contract, the routing index, and the LOCAL implementation.

  NO SOCKET, NO FORK, NO REACTOR. A local bus is one process: subscribe, publish,
  dispatch. That is what makes a bus test a unit test, and it is the same split
  LogCore uses - mechanism here, transport in a separate unit.

  ROUTING IS A COUNT, NOT A MATCH. The supervisor needs one question answered:
  does ANYBODY care about this name? `CountFor` answers it, and a zero answer
  means the event is dropped without a write to any worker. That is the whole
  reason routing lives in the supervisor rather than in the workers
  (docs/research/event-bus-ceiling.md): routing is not processing, and a count is
  cheaper than N writes plus N discards.

  DELIVERY IS DEFERRED BY DEFAULT, the same shape as the per-turn log drain and
  for the same reason: a listener must not run on the publisher's stack. On the
  reactor that stack is serving every connection. `bmInline` exists for tests and
  one-shot tools, and the suite asserts the difference rather than assuming it.

  AT-MOST-ONCE. Publish returns False when it dropped, never raises, never
  blocks. The queue is the escalation path when that is not good enough - see the
  FEATURE's "What it is not". }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.AsyncQueue;

const
  { The catch-all name. A listener registered on it receives every event, which
    is what an audit trail or a debug tap wants without enumerating names. }
  BusWildcard = '*';

  { Deferred queue bound in EVENTS, not bytes. Overflow drops the oldest and
    counts it, because a publisher cannot be blocked by a slow listener. }
  BusDefaultCapacity = 4096;

  { A supervisor's drain is bounded per call so one chatty worker cannot starve
    the others; this is the default for OnReadable. }
  BusDefaultMaxPerDrain = 256;

  { Per-worker outbox bound in BYTES. A worker whose socket is full accumulates
    at most this much before frames are dropped. }
  BusOutboxBytes = 64 * 1024;

type
  { A published event. NAME is what routing keys on; PAYLOAD is opaque and
    binary-safe - the bus never interprets it.

    Both are OWNED strings. A queued event outlives the publish call (the outbox
    holds a partial write across turns), so a slice into the caller's stack would
    dangle - the same reasoning that made TLogRecord own its text. }
  TBusEvent = record
    Name: string;
    Payload: string;
  end;

  { Invoked on the delivery path. MUST NOT block for an unbounded time: in the
    supervisor there is one delivery loop serving every worker, so a slow
    listener stalls all of them. Supervisor listeners dispatch rather than
    compute. }
  TBusListener = procedure(const AEvent: TBusEvent) of object;

  TBusMode = (bmDeferred, bmInline);

  EBusError = class(Exception);

  { Field names avoid Pascal's visibility directives: `published` is a section
    keyword, so a field called `Published` is a syntax error that names the field
    rather than the reason. Hence PublishedCount. }
  TBusStats = record
    PublishedCount: Int64;
    Delivered: Int64;
    Dropped: Int64;        { outbox or deferred-queue overflow }
    NoRoute: Int64;        { nothing listened; dropped without a write }
    Filtered: Int64;       { routed past a worker that had no listener }
    Pending: Integer;      { queued, undelivered }
    ListenerFailures: Int64;
  end;

  IBus = interface
    ['{C4F1A8E2-6D39-4B71-9C05-3E8A7D2B4F16}']
    { Register for AName. '*' means every event. Idempotent per (name, listener):
      registering the same pair twice must not double-deliver. }
    procedure Subscribe(const AName: string; AListener: TBusListener);
    procedure Unsubscribe(const AName: string; AListener: TBusListener);

    { Deliver to listeners. Returns False when the event was DROPPED, which is
      information rather than an error: at-most-once is the contract. Never
      blocks, never raises. }
    function Publish(const AName, APayload: string): Boolean;

    { Move pending work. Called once per reactor turn. }
    function Pump(AMax: Integer = BusDefaultMaxPerDrain): Integer;

    function Stats: TBusStats;
  end;

  { A name -> listener list index, plus the '*' catch-all.

    Shared by both transports, because "who receives this name" is the same
    question whether the listeners are in one process or spread across workers.
    A linear scan per name: a real application has tens of event names, not tens
    of thousands, and HttpRouter's 104 ns/match is for a problem with far more
    keys. }
  TRouteIndex = class
  private
    FNames: array of string;
    FLists: array of array of TBusListener;
    FCount: Integer;
    FWildcard: array of TBusListener;
    FWildCount: Integer;
    function IndexOfName(const AName: string): Integer;
    function ListHas(const AList: array of TBusListener;
      AListener: TBusListener): Integer;
    procedure DispatchList(const AList: array of TBusListener;
      const AEvent: TBusEvent; var AFailures: Int64);
  public
    constructor Create;
    procedure Add(const AName: string; AListener: TBusListener);
    procedure Remove(const AName: string; AListener: TBusListener);
    { How many listeners match AName, including '*'. The supervisor uses a zero
      answer to decide an event is not worth writing anywhere. }
    function CountFor(const AName: string): Integer;
    { True when at least one listener exists for AName. }
    function Wants(const AName: string): Boolean;
    { Invoke every matching listener. A raising listener is counted and does not
      stop the next one: one bad listener must not drop an event for everybody. }
    procedure DeliverTo(const AEvent: TBusEvent; out AFailures: Int64);
    function TotalListeners: Integer;
  end;

  { One process, no socket. }
  TLocalBus = class(TInterfacedObject, IBus)
  private
    FIndex: TRouteIndex;
    FMode: TBusMode;
    FQueue: TBoundedQueue<TBusEvent>;
    FStats: TBusStats;
  public
    constructor Create(AMode: TBusMode = bmDeferred;
      ACapacity: Integer = BusDefaultCapacity);
    destructor Destroy; override;

    procedure Subscribe(const AName: string; AListener: TBusListener);
    procedure Unsubscribe(const AName: string; AListener: TBusListener);
    function Publish(const AName, APayload: string): Boolean;
    function Pump(AMax: Integer = BusDefaultMaxPerDrain): Integer;
    function Stats: TBusStats;

    property RouteIndex: TRouteIndex read FIndex;
  end;

implementation

{ TRouteIndex }

constructor TRouteIndex.Create;
begin
  inherited Create;
  FCount := 0;
  FNames := nil;
  FLists := nil;
  FWildcard := nil;
  FWildCount := 0;
end;

function TRouteIndex.IndexOfName(const AName: string): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to FCount - 1 do
    if FNames[I] = AName then
      Exit(I);
end;

function TRouteIndex.ListHas(const AList: array of TBusListener;
  AListener: TBusListener): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to High(AList) do
    { Method references compare by both code and data pointer, which is what
      makes a duplicate subscribe detectable at all. }
    if (TMethod(AList[I]).Code = TMethod(AListener).Code)
      and (TMethod(AList[I]).Data = TMethod(AListener).Data) then
      Exit(I);
end;

procedure TRouteIndex.Add(const AName: string; AListener: TBusListener);
var
  Idx, N: Integer;
begin
  if not Assigned(AListener) then
    raise EBusError.Create('EventBus: Subscribe called with a nil listener');

  if AName = BusWildcard then
  begin
    if ListHas(FWildcard, AListener) >= 0 then
      Exit;                       { idempotent, not additive }
    SetLength(FWildcard, FWildCount + 1);
    FWildcard[FWildCount] := AListener;
    Inc(FWildCount);
    Exit;
  end;

  Idx := IndexOfName(AName);
  if Idx < 0 then
  begin
    SetLength(FNames, FCount + 1);
    SetLength(FLists, FCount + 1);
    FNames[FCount] := AName;
    FLists[FCount] := nil;
    Idx := FCount;
    Inc(FCount);
  end;

  if ListHas(FLists[Idx], AListener) >= 0 then
    Exit;
  N := Length(FLists[Idx]);
  SetLength(FLists[Idx], N + 1);
  FLists[Idx][N] := AListener;
end;

procedure TRouteIndex.Remove(const AName: string; AListener: TBusListener);
var
  Idx, At, I: Integer;
begin
  if AName = BusWildcard then
  begin
    At := ListHas(FWildcard, AListener);
    if At < 0 then
      Exit;
    for I := At to FWildCount - 2 do
      FWildcard[I] := FWildcard[I + 1];
    SetLength(FWildcard, FWildCount - 1);
    Dec(FWildCount);
    Exit;
  end;

  Idx := IndexOfName(AName);
  if Idx < 0 then
    Exit;
  At := ListHas(FLists[Idx], AListener);
  if At < 0 then
    Exit;
  { Compact rather than swap-with-last: delivery order should be registration
    order, and a swap silently reorders the remaining listeners. }
  for I := At to Length(FLists[Idx]) - 2 do
    FLists[Idx][I] := FLists[Idx][I + 1];
  SetLength(FLists[Idx], Length(FLists[Idx]) - 1);
end;

function TRouteIndex.CountFor(const AName: string): Integer;
var
  Idx: Integer;
begin
  Result := FWildCount;
  if AName = BusWildcard then
    Exit;
  Idx := IndexOfName(AName);
  if Idx >= 0 then
    Inc(Result, Length(FLists[Idx]));
end;

function TRouteIndex.Wants(const AName: string): Boolean;
begin
  Result := CountFor(AName) > 0;
end;

procedure TRouteIndex.DispatchList(const AList: array of TBusListener;
  const AEvent: TBusEvent; var AFailures: Int64);
var
  I: Integer;
begin
  for I := 0 to High(AList) do
  begin
    if not Assigned(AList[I]) then
      Continue;
    try
      AList[I](AEvent);
    except
      { One bad listener must not stop the others, and must never reach the
        reactor. Counted rather than silently swallowed. }
      Inc(AFailures);
    end;
  end;
end;

procedure TRouteIndex.DeliverTo(const AEvent: TBusEvent; out AFailures: Int64);
var
  Idx: Integer;
begin
  AFailures := 0;
  { Named listeners FIRST, then the wildcard. A specific listener seeing the
    event before an audit tap is the order that makes a tap useful for debugging
    the specific handler. }
  Idx := IndexOfName(AEvent.Name);
  if Idx >= 0 then
    DispatchList(FLists[Idx], AEvent, AFailures);
  if FWildCount > 0 then
    DispatchList(FWildcard, AEvent, AFailures);
end;

function TRouteIndex.TotalListeners: Integer;
var
  I: Integer;
begin
  Result := FWildCount;
  for I := 0 to FCount - 1 do
    Inc(Result, Length(FLists[I]));
end;

{ TLocalBus }

constructor TLocalBus.Create(AMode: TBusMode; ACapacity: Integer);
begin
  inherited Create;
  FIndex := TRouteIndex.Create;
  FMode := AMode;
  FStats := Default(TBusStats);
  if AMode = bmDeferred then
    FQueue := TBoundedQueue<TBusEvent>.Create(ACapacity)
  else
    FQueue := nil;
end;

destructor TLocalBus.Destroy;
begin
  if FQueue <> nil then
  begin
    { Release any queued event's strings before the queue goes, rather than
      depending on destructor ordering. }
    FQueue.Clear;
    FQueue.Free;
  end;
  FIndex.Free;
  inherited;
end;

procedure TLocalBus.Subscribe(const AName: string; AListener: TBusListener);
begin
  FIndex.Add(AName, AListener);
end;

procedure TLocalBus.Unsubscribe(const AName: string; AListener: TBusListener);
begin
  FIndex.Remove(AName, AListener);
end;

function TLocalBus.Publish(const AName, APayload: string): Boolean;
var
  E: TBusEvent;
  Failures: Int64;
begin
  Inc(FStats.PublishedCount);

  { An empty name cannot be routed, and silently accepting it would make every
    such event a NoRoute. Counted as a drop so it is visible. }
  if AName = '' then
  begin
    Inc(FStats.Dropped);
    Exit(False);
  end;

  if not FIndex.Wants(AName) then
  begin
    Inc(FStats.NoRoute);
    Exit(False);
  end;

  E.Name := AName;
  E.Payload := APayload;

  case FMode of
    bmInline:
      begin
        FIndex.DeliverTo(E, Failures);
        Inc(FStats.Delivered);
        Inc(FStats.ListenerFailures, Failures);
        Result := True;
      end;
    bmDeferred:
      begin
        { Push never blocks: when full it drops the OLDEST and counts it, so a
          publisher cannot be stalled by a slow listener. The drop count comes
          from the QUEUE (see Stats), not from a second counter here - one
          authority per number, or the two drift and the loss figure lies. }
        Result := FQueue.Push(E);
      end;
  end;
end;

function TLocalBus.Pump(AMax: Integer): Integer;
var
  E: TBusEvent;
  Failures: Int64;
begin
  Result := 0;
  if FQueue = nil then
    Exit;
  if AMax <= 0 then
    AMax := BusDefaultMaxPerDrain;
  { Bounded so a flood cannot extend one reactor turn without limit. }
  while Result < AMax do
  begin
    if not FQueue.TryPop(E) then
      Break;
    FIndex.DeliverTo(E, Failures);
    Inc(FStats.Delivered);
    Inc(FStats.ListenerFailures, Failures);
    Inc(Result);
  end;
end;

function TLocalBus.Stats: TBusStats;
begin
  Result := FStats;
  if FQueue <> nil then
  begin
    Result.Dropped := FQueue.Dropped;
    Result.Pending := FQueue.Count;
  end
  else
  begin
    Result.Dropped := FStats.Dropped;
    Result.Pending := 0;
  end;
end;

end.
