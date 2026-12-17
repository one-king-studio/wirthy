unit Wirthy.EventBus.Test;
{ Tests for EventBus - the route index and the local bus
  (docs/features/Events/).

  NO SOCKET, NO FORK. This is the layer that makes "a bus test is a unit test"
  true, which is why the local implementation exists at all.

  The load-bearing test is DeferredBusDeliversNothingUntilPump: it asserts the
  ABSENCE of work, so a regression that delivers on the publisher's stack fails
  here rather than in production - where that stack is the reactor's. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.EventBus;

type
  { Counts what it received, and records the order across several listeners. }
  TRecorder = class
  public
    Names: TStringList;
    Count: Integer;
    Raises: Boolean;
    Trace: TStringList;   { not owned; shared so cross-listener order is visible }
    Tag: string;
    constructor Create;
    destructor Destroy; override;
    procedure OnEvent(const AEvent: TBusEvent);
  end;

  TBusTest = class(TTestCase)
  published
    procedure RouteIndexCountsOnlyMatchingListeners;
    procedure WildcardReceivesEveryEvent;
    procedure DuplicateSubscribeIsIdempotent;
    procedure UnsubscribeStopsDelivery;
    procedure NilListenerRaises;
    procedure RaisingListenerDoesNotStopTheNext;
    procedure InlineBusDeliversImmediately;
    procedure DeferredBusDeliversNothingUntilPump;
    procedure DeferredDeliveryPreservesOrder;
    procedure NoRouteCountsAndQueuesNothing;
    procedure EmptyNameIsDropped;
    procedure OverflowDropsOldestAndCounts;
    procedure StatsReconcile;
    procedure PumpRespectsItsCap;
  end;

implementation

constructor TRecorder.Create;
begin
  inherited Create;
  Names := TStringList.Create;
  Count := 0;
  Raises := False;
  Tag := '';
end;

destructor TRecorder.Destroy;
begin
  Names.Free;
  inherited;
end;

procedure TRecorder.OnEvent(const AEvent: TBusEvent);
begin
  Inc(Count);
  Names.Add(AEvent.Name);
  if Trace <> nil then
    Trace.Add(Tag);
  if Raises then
    raise Exception.Create('listener failed on purpose');
end;

procedure TBusTest.RouteIndexCountsOnlyMatchingListeners;
var
  R: TRouteIndex;
  A, B: TRecorder;
begin
  R := TRouteIndex.Create;
  A := TRecorder.Create;
  B := TRecorder.Create;
  try
    R.Add('order.created', A.OnEvent);
    R.Add('order.created', B.OnEvent);
    R.Add('user.signup', A.OnEvent);
    AssertEquals('two for the name A and B registered', 2,
      R.CountFor('order.created'));
    AssertEquals('one for the other name', 1, R.CountFor('user.signup'));
    AssertEquals('none for an unregistered name', 0, R.CountFor('nothing.here'));
    AssertFalse('Wants is false when nothing matches',
      R.Wants('nothing.here'));
  finally
    A.Free;
    B.Free;
    R.Free;
  end;
end;

procedure TBusTest.WildcardReceivesEveryEvent;
var
  R: TRouteIndex;
  Tap: TRecorder;
  F: Int64;
  E: TBusEvent;
begin
  R := TRouteIndex.Create;
  Tap := TRecorder.Create;
  try
    R.Add(BusWildcard, Tap.OnEvent);
    AssertEquals('wildcard counts for any name', 1, R.CountFor('anything'));
    E.Name := 'anything';
    E.Payload := '';
    R.DeliverTo(E, F);
    AssertEquals('the tap received it', 1, Tap.Count);
  finally
    Tap.Free;
    R.Free;
  end;
end;

procedure TBusTest.DuplicateSubscribeIsIdempotent;
var
  R: TRouteIndex;
  A: TRecorder;
  F: Int64;
  E: TBusEvent;
begin
  { Registering the same pair twice must not double-deliver. This is easy to get
    wrong and produces duplicate side effects that look like a listener bug. }
  R := TRouteIndex.Create;
  A := TRecorder.Create;
  try
    R.Add('evt', A.OnEvent);
    R.Add('evt', A.OnEvent);
    R.Add('evt', A.OnEvent);
    AssertEquals('counted once', 1, R.CountFor('evt'));
    E.Name := 'evt';
    E.Payload := '';
    R.DeliverTo(E, F);
    AssertEquals('delivered once', 1, A.Count);
  finally
    A.Free;
    R.Free;
  end;
end;

procedure TBusTest.UnsubscribeStopsDelivery;
var
  R: TRouteIndex;
  A, B: TRecorder;
  F: Int64;
  E: TBusEvent;
begin
  R := TRouteIndex.Create;
  A := TRecorder.Create;
  B := TRecorder.Create;
  try
    R.Add('evt', A.OnEvent);
    R.Add('evt', B.OnEvent);
    R.Remove('evt', A.OnEvent);
    AssertEquals('one left', 1, R.CountFor('evt'));
    E.Name := 'evt';
    E.Payload := '';
    R.DeliverTo(E, F);
    AssertEquals('the removed one hears nothing', 0, A.Count);
    AssertEquals('the other still does', 1, B.Count);
  finally
    A.Free;
    B.Free;
    R.Free;
  end;
end;

procedure TBusTest.NilListenerRaises;
var
  R: TRouteIndex;
  Raised: Boolean;
begin
  { A nil listener is a boot-time programming error, not a runtime condition, so
    it raises rather than being silently ignored. }
  R := TRouteIndex.Create;
  try
    Raised := False;
    try
      R.Add('evt', nil);
    except
      on E: EBusError do
        Raised := True;
    end;
    AssertTrue('a nil listener raises EBusError', Raised);
  finally
    R.Free;
  end;
end;

procedure TBusTest.RaisingListenerDoesNotStopTheNext;
var
  R: TRouteIndex;
  Bad, Good: TRecorder;
  F: Int64;
  E: TBusEvent;
begin
  { One bad listener must not drop the event for everyone else, and must not
    reach the reactor. Counted instead. }
  R := TRouteIndex.Create;
  Bad := TRecorder.Create;
  Good := TRecorder.Create;
  try
    Bad.Raises := True;
    R.Add('evt', Bad.OnEvent);
    R.Add('evt', Good.OnEvent);
    E.Name := 'evt';
    E.Payload := '';
    R.DeliverTo(E, F);
    AssertEquals('the good listener still received', 1, Good.Count);
    AssertEquals('the failure is counted', 1, F);
  finally
    Bad.Free;
    Good.Free;
    R.Free;
  end;
end;

procedure TBusTest.InlineBusDeliversImmediately;
var
  B: IBus;
  A: TRecorder;
begin
  B := TLocalBus.Create(bmInline);
  A := TRecorder.Create;
  try
    B.Subscribe('evt', A.OnEvent);
    AssertTrue('published', B.Publish('evt', 'x'));
    AssertEquals('delivered without a Pump', 1, A.Count);
  finally
    A.Free;
  end;
end;

procedure TBusTest.DeferredBusDeliversNothingUntilPump;
var
  B: IBus;
  A: TRecorder;
begin
  { THE test. On the reactor the publisher's stack is serving every connection,
    so a listener must not run there. Asserting zero before Pump is what fails if
    delivery is ever "simplified" to inline. }
  B := TLocalBus.Create(bmDeferred, 16);
  A := TRecorder.Create;
  try
    B.Subscribe('evt', A.OnEvent);
    AssertTrue('published', B.Publish('evt', 'x'));
    AssertEquals('NOT delivered before Pump', 0, A.Count);
    AssertEquals('it is queued instead', 1, B.Stats.Pending);
    AssertEquals('Pump delivers it', 1, B.Pump);
    AssertEquals('now delivered', 1, A.Count);
    AssertEquals('queue drained', 0, B.Stats.Pending);
  finally
    A.Free;
  end;
end;

procedure TBusTest.DeferredDeliveryPreservesOrder;
var
  B: IBus;
  A: TRecorder;
  I: Integer;
begin
  B := TLocalBus.Create(bmDeferred, 64);
  A := TRecorder.Create;
  try
    B.Subscribe(BusWildcard, A.OnEvent);
    for I := 1 to 5 do
      B.Publish('evt', IntToStr(I));
    B.Pump;
    AssertEquals('all five', 5, A.Count);
    AssertEquals('order preserved', 'evt', A.Names[0]);
  finally
    A.Free;
  end;
end;

procedure TBusTest.NoRouteCountsAndQueuesNothing;
var
  B: IBus;
  S: TBusStats;
begin
  { An event nobody listens for is dropped without touching a queue. On the
    supervisor this is what keeps the fan-out at one write per INTERESTED worker
    instead of one per worker. }
  B := TLocalBus.Create(bmDeferred, 16);
  AssertFalse('publish with no listener returns False', B.Publish('nobody', 'x'));
  S := B.Stats;
  AssertEquals('counted as NoRoute', 1, S.NoRoute);
  AssertEquals('nothing queued', 0, S.Pending);
end;

procedure TBusTest.EmptyNameIsDropped;
var
  B: IBus;
begin
  B := TLocalBus.Create(bmInline);
  AssertFalse('an empty name is not routable', B.Publish('', 'x'));
  AssertEquals('counted as a drop', 1, B.Stats.Dropped);
end;

procedure TBusTest.OverflowDropsOldestAndCounts;
var
  B: IBus;
  A: TRecorder;
  S: TBusStats;
begin
  { A publisher cannot be blocked by a slow listener, so the queue drops the
    OLDEST and reports it. Losing lines loudly beats a stalled reactor. }
  B := TLocalBus.Create(bmDeferred, 4);
  A := TRecorder.Create;
  try
    B.Subscribe(BusWildcard, A.OnEvent);
    B.Publish('evt', '1');
    B.Publish('evt', '2');
    B.Publish('evt', '3');
    B.Publish('evt', '4');
    B.Publish('evt', '5');
    B.Publish('evt', '6');
    S := B.Stats;
    AssertEquals('capacity honoured', 4, S.Pending);
    AssertEquals('two dropped', 2, S.Dropped);
    B.Pump;
    AssertEquals('four delivered', 4, A.Count);
  finally
    A.Free;
  end;
end;

procedure TBusTest.StatsReconcile;
var
  B: IBus;
  A: TRecorder;
  S: TBusStats;
begin
  { Every Publish must be accounted for, so a loss figure is auditable rather
    than merely present. Delivered here is counted at DISPATCH, so the identity
    holds once the queue is drained. }
  B := TLocalBus.Create(bmDeferred, 8);
  A := TRecorder.Create;
  try
    B.Subscribe('heard', A.OnEvent);
    B.Publish('heard', 'a');
    B.Publish('heard', 'b');
    B.Publish('unheard', 'c');      { NoRoute }
    B.Pump;
    S := B.Stats;
    AssertEquals('three published', 3, S.PublishedCount);
    AssertEquals('two delivered', 2, S.Delivered);
    AssertEquals('one had no route', 1, S.NoRoute);
    AssertEquals('and it reconciles', S.PublishedCount, S.Delivered + S.NoRoute + S.Dropped);
  finally
    A.Free;
  end;
end;

procedure TBusTest.PumpRespectsItsCap;
var
  B: IBus;
  A: TRecorder;
  I: Integer;
begin
  { Bounded pumping is what keeps one reactor turn from growing with event
    volume - the same stall in a different shape. }
  B := TLocalBus.Create(bmDeferred, 64);
  A := TRecorder.Create;
  try
    B.Subscribe(BusWildcard, A.OnEvent);
    for I := 1 to 25 do
      B.Publish('evt', 'x');
    AssertEquals('cap honoured', 10, B.Pump(10));
    AssertEquals('10 delivered', 10, A.Count);
    AssertEquals('15 still queued', 15, B.Stats.Pending);
    AssertEquals('a second pass catches up', 15, B.Pump(100));
  finally
    A.Free;
  end;
end;

initialization
  RegisterTest(TBusTest);

end.
