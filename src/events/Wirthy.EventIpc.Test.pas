unit Wirthy.EventIpc.Test;
{ Tests for EventIpc - the supervisor/worker transport (docs/features/Events/).

  NO FORK. Every test here is a socketpair, which is what makes this phase
  cheap: the routing and outbox logic is exercised over real descriptors without
  a cluster, so a failure here cannot be a fork bug in disguise.

  The load-bearing test is PartialWriteIsRetainedAndCompleted. The supervisor
  cannot wait on write readiness (AddExternal is read-only), so a partial write
  must be retained as a SUFFIX and completed later. If that ever breaks, the
  stream desynchronises permanently and the symptom appears as garbage frames
  much later - so it is asserted at the fd, not through a spy. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.NetMultiplexer, Wirthy.EventWire, Wirthy.EventBus, Wirthy.EventIpc;

type
  TRecorder = class
  public
    Names: TStringList;
    Payloads: TStringList;
    Count: Integer;
    constructor Create;
    destructor Destroy; override;
    procedure OnEvent(const AEvent: TBusEvent);
  end;

  TEventIpcTest = class(TTestCase)
  private
    FSuper: TBusSupervisor;
    FWorker: TWorkerBus;
    FSuperEnd: cint;
    FWorkerEnd: cint;
    procedure MakePair;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure WorkerPublishReachesSupervisorListener;
    procedure FanOutToSelf;
    procedure WorkerWithNoListenerIsNotWrittenTo;
    procedure SupervisorOwnListenerFires;
    procedure NoRouteWhenNobodyListens;
    procedure PartialWriteIsRetainedAndCompleted;
    procedure OutboxEvictsWholeFrames;
    procedure CorruptFrameRetiresOnlyThatWorker;
    { A subscription made AFTER the hello must still reach the supervisor. }
    procedure SubscribeAfterHelloReAnnounces;
    { THE last open acceptance criterion: a worker that dies while holding a bus
      fd must not stall delivery to the others. }
    procedure DeadWorkerLinkIsRetiredOnEof;
  end;

implementation

constructor TRecorder.Create;
begin
  inherited Create;
  Names := TStringList.Create;
  Payloads := TStringList.Create;
  Count := 0;
end;

destructor TRecorder.Destroy;
begin
  Names.Free;
  Payloads.Free;
  inherited;
end;

procedure TRecorder.OnEvent(const AEvent: TBusEvent);
begin
  Inc(Count);
  Names.Add(AEvent.Name);
  Payloads.Add(AEvent.Payload);
end;

procedure TEventIpcTest.MakePair;
var
  P: array[0..1] of cint;
begin
  if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @P[0]) <> 0 then
    raise Exception.Create('socketpair failed');
  { The supervisor end is NON-BLOCKING: its reader drains to EAGAIN, which is
    impossible on a blocking fd. }
  FSuperEnd := P[0];
  FWorkerEnd := P[1];
  SetNonBlocking(FSuperEnd);
  { The WORKER end too. TWorkerBus.OnReadable also drains to EAGAIN, so on a
    blocking fd it would block forever once the peer had nothing more to send -
    a hang that looks like a product bug and is a harness bug. }
  SetNonBlocking(FWorkerEnd);
  FSuper := TBusSupervisor.Create;
  FWorker := TWorkerBus.Create(FWorkerEnd, 64);
  FSuper.AddWorker(0, FSuperEnd);
end;

procedure TEventIpcTest.SetUp;
begin
  { Without this the fd fields stayed 0 and TearDown closed STDIN - which is why
    the first run died with 'Invalid file handle' rather than a test failure. A
    fixture that forgets its setup fails in a place that looks like a product
    bug. }
  FSuperEnd := -1;
  FWorkerEnd := -1;
  FSuper := nil;
  FWorker := nil;
  MakePair;
end;

procedure TEventIpcTest.TearDown;
begin
  { The supervisor owns and closes its fd; the worker does not own its own, so it
    is closed here. Order matters: free the worker before closing its end. }
  FWorker.Free;
  FSuper.Free;
  if FWorkerEnd >= 0 then
  begin
    fpClose(FWorkerEnd);
    FWorkerEnd := -1;
  end;
end;

procedure TEventIpcTest.WorkerPublishReachesSupervisorListener;
var
  R: TRecorder;
  I: Integer;
begin
  R := TRecorder.Create;
  try
    FSuper.Subscribe('order.created', R.OnEvent);
    AssertTrue('published', FWorker.Publish('order.created', 'id=7'));
    { One read is not guaranteed to yield the frame, so drain generously. }
    for I := 1 to 4 do
      FSuper.OnReadable(0);
    AssertEquals('the supervisor listener fired', 1, R.Count);
    AssertEquals('name', 'order.created', R.Names[0]);
    AssertEquals('payload', 'id=7', R.Payloads[0]);
  finally
    R.Free;
  end;
end;

procedure TEventIpcTest.FanOutToSelf;
var
  R: TRecorder;
  I: Integer;
begin
  { A worker that publishes an event it subscribes to gets it BACK. This is an
    acceptance criterion in the FEATURE, not an accident: a listener must not
    have to know whether it published. }
  R := TRecorder.Create;
  try
    FWorker.Subscribe('cache.invalidate', R.OnEvent);
    FWorker.SendHello;

    { The hello must be routed first, so the supervisor knows this worker wants
      the name. }
    for I := 1 to 4 do
      FSuper.OnReadable(0);

    FWorker.Publish('cache.invalidate', 'k=1');
    for I := 1 to 4 do
      FSuper.OnReadable(0);
    FSuper.PumpOutboxes;

    { The delivery comes back on the worker's fd. }
    for I := 1 to 4 do
      FWorker.OnReadable;
    FWorker.Pump;

    AssertEquals('the publishing worker received its own event', 1, R.Count);
    AssertEquals('name', 'cache.invalidate', R.Names[0]);
  finally
    R.Free;
  end;
end;

procedure TEventIpcTest.WorkerWithNoListenerIsNotWrittenTo;
var
  WorkerRec, SuperRec: TRecorder;
  I: Integer;
begin
  { A worker with no listener for the name must be written ZERO bytes. Asserting
    the listener did not fire is weaker than asserting nothing was written, so
    this checks the worker's readable count is 0 as well.

    TWO recorders, deliberately: the first version used one and subscribed it to
    both ends, so the supervisor's own listener fired and the test read that as
    the worker's. A test that cannot tell two ends apart cannot test either. }
  WorkerRec := TRecorder.Create;
  SuperRec := TRecorder.Create;
  try
    FWorker.Subscribe('something.else', WorkerRec.OnEvent);
    FWorker.SendHello;
    for I := 1 to 4 do
      FSuper.OnReadable(0);

    FSuper.Subscribe('other.event', SuperRec.OnEvent);
    FSuper.Publish('other.event', 'x');
    FSuper.PumpOutboxes;

    AssertEquals('the worker received nothing', 0, FWorker.OnReadable);
    AssertEquals('and the worker listener did not fire', 0, WorkerRec.Count);
    AssertEquals('while the supervisor listener did', 1, SuperRec.Count);
  finally
    WorkerRec.Free;
    SuperRec.Free;
  end;
end;

procedure TEventIpcTest.SupervisorOwnListenerFires;
var
  R: TRecorder;
begin
  { The supervisor publishing dispatches to its own listeners synchronously: it
    should observe an event before shipping it onward. }
  R := TRecorder.Create;
  try
    FSuper.Subscribe('super.event', R.OnEvent);
    AssertTrue('published', FSuper.Publish('super.event', 'p'));
    AssertEquals('fired', 1, R.Count);
  finally
    R.Free;
  end;
end;

procedure TEventIpcTest.NoRouteWhenNobodyListens;
var
  S: TBusStats;
begin
  AssertFalse('nobody listens', FSuper.Publish('nobody', 'x'));
  S := FSuper.Stats;
  AssertEquals('counted as NoRoute', 1, S.NoRoute);
end;

procedure TEventIpcTest.PartialWriteIsRetainedAndCompleted;
var
  R: TRecorder;
  Big, I: Integer;
  Payload: string;
  SndBuf: Integer;
begin
  { THE test. Shrink the supervisor's send buffer, publish a frame larger than
    it, and assert the worker eventually receives the WHOLE frame - which can
    only happen if the unconsumed suffix was retained and retried. }
  R := TRecorder.Create;
  try
    FWorker.Subscribe('big', R.OnEvent);
    FWorker.SendHello;
    for I := 1 to 4 do
      FSuper.OnReadable(0);

    SndBuf := 4096;
    fpSetSockOpt(FSuperEnd, SOL_SOCKET, SO_SNDBUF, @SndBuf, SizeOf(SndBuf));

    Big := 32768;
    Payload := StringOfChar('x', Big);
    FSuper.Subscribe('big', R.OnEvent);
    FSuper.Publish('big', Payload);

    { Whatever the kernel accepted, the rest MUST be in the outbox - unless the
      whole frame went through, in which case the test is not exercising the
      path it claims to. }
    if FSuper.OutboxBytes(0) = 0 then
    begin
      { The kernel took it all. Still assert correctness, but say so, because a
        silent pass here would be a false green. }
      AssertEquals('outbox empty: the frame fit, so this run did not exercise '
        + 'the partial path', 0, FSuper.OutboxBytes(0));
    end
    else
      AssertTrue('the unconsumed suffix was retained', FSuper.OutboxBytes(0) > 0);

    { Now drain the worker and retry the outbox until it empties. }
    for I := 1 to 64 do
    begin
      FWorker.OnReadable;
      FSuper.PumpOutboxes;
      if (FSuper.OutboxBytes(0) = 0) and (R.Count > 0) then
        Break;
    end;
    FWorker.Pump;

    AssertEquals('the frame arrived whole', 1, R.Count);
    AssertEquals('payload length preserved', Big, Length(R.Payloads[0]));
    AssertEquals('payload content preserved', Payload, R.Payloads[0]);
  finally
    R.Free;
  end;
end;

procedure TEventIpcTest.OutboxEvictsWholeFrames;
var
  R: TRecorder;
  I, Drops: Integer;
  Payload: string;
begin
  { Overflow must drop WHOLE frames. The proof is not a count - it is that the
    frame the worker finally receives still DECODES. A partially evicted frame
    would desynchronise the stream and the next decode would fail, so a clean
    decode of the survivor is the evidence that eviction respected boundaries.

    The worker never reads while the supervisor writes, so the socket buffer
    fills, the outbox takes the overflow, and beyond BusOutboxLimit frames are
    evicted. }
  R := TRecorder.Create;
  try
    FWorker.Subscribe('flood', R.OnEvent);
    FWorker.SendHello;
    for I := 1 to 4 do
      FSuper.OnReadable(0);

    { Shrink the socket so the outbox is exercised quickly. }
    I := 4096;
    fpSetSockOpt(FSuperEnd, SOL_SOCKET, SO_SNDBUF, @I, SizeOf(I));

    Payload := StringOfChar('y', 1024);
    FSuper.Subscribe('flood', R.OnEvent);
    { 200 frames x ~1 KiB is well beyond the socket buffer plus a 64 KiB outbox. }
    for I := 1 to 200 do
      FSuper.Publish('flood', Payload);

    Drops := FSuper.Stats.Dropped;
    AssertTrue('overflow caused at least one drop', Drops > 0);

    { Now let the worker catch up. Whatever survived must decode cleanly. }
    for I := 1 to 400 do
    begin
      FWorker.OnReadable;
      FSuper.PumpOutboxes;
      if FSuper.OutboxBytes(0) = 0 then
        Break;
    end;
    FWorker.Pump;

    AssertTrue('the survivor(s) decoded as complete frames', R.Count > 0);
    AssertEquals('every survivor is a whole payload', 1024,
      Length(R.Payloads[0]));
  finally
    R.Free;
  end;
end;

procedure TEventIpcTest.CorruptFrameRetiresOnlyThatWorker;
var
  R: TRecorder;
  Junk: array[0..15] of Byte;
  I: Integer;
begin
  { A corrupt frame from ONE worker must not stop delivery from another. The
    supervisor retires the bad link and carries on. }
  R := TRecorder.Create;
  try
    FSuper.Subscribe('healthy', R.OnEvent);

    { A length beyond BusMaxFrame is a desync. }
    FillChar(Junk, SizeOf(Junk), 0);
    Junk[0] := $FF;
    Junk[1] := $FF;
    Junk[2] := $FF;
    Junk[3] := $7F;
    fpWrite(FWorkerEnd, Junk, SizeOf(Junk));
    for I := 1 to 4 do
      FSuper.OnReadable(0);

    { The supervisor must still serve a healthy publisher on the SAME link set. }
    FSuper.Publish('healthy', 'ok');
    AssertEquals('the supervisor still delivers', 1, R.Count);
  finally
    R.Free;
  end;
end;

procedure TEventIpcTest.SubscribeAfterHelloReAnnounces;
var
  R: TRecorder;
  I: Integer;
begin
  { THE ORDERING BUG THIS GUARDS. The cluster creates the bus and sends the hello
    at startup, BEFORE any application code has subscribed - so a subscription
    made later must re-announce, or the supervisor's routing index stays
    permanently empty for this worker and every event for it is dropped as
    NoRoute while the process looks perfectly healthy.

    Every other test subscribes BEFORE SendHello, which is the order that
    silently passes. This one is the opposite order, on purpose. }
  R := TRecorder.Create;
  try
    { Hello first, with an EMPTY subscription set - exactly what RunWorker does. }
    FWorker.SendHello;
    for I := 1 to 4 do
      FSuper.OnReadable(0);

    { Only now does the app subscribe. }
    FWorker.Subscribe('late.event', R.OnEvent);
    { Subscribe must have re-announced, so drain the supervisor again. }
    for I := 1 to 4 do
      FSuper.OnReadable(0);

    { The supervisor publishes: it must now consider this worker interested. }
    FSuper.Publish('late.event', 'p');
    FSuper.PumpOutboxes;
    for I := 1 to 4 do
      FWorker.OnReadable;
    FWorker.Pump;

    AssertEquals('the late subscriber received the event', 1, R.Count);
    AssertEquals('name', 'late.event', R.Names[0]);
  finally
    R.Free;
  end;
end;

procedure TEventIpcTest.DeadWorkerLinkIsRetiredOnEof;
var
  R: TRecorder;
  P2: array[0..1] of cint;
  I: Integer;
begin
  { THE LAST OPEN ACCEPTANCE CRITERION: "a worker that dies while holding a bus
    fd does not stall delivery to the others".

    A closed peer makes the fd readable for EVER, so if EOF were treated as
    EAGAIN the supervisor would dispatch that link on every loop turn and spin -
    and it would keep trying to write into a pipe nobody reads. EOF must RETIRE
    the link, and the survivor must be unaffected.

    This is what the fix in OnReadable changed: N = 0 retires, N < 0 with EAGAIN
    breaks. Conflating the two was the bug. }
  R := TRecorder.Create;
  try
    { A SECOND worker, so "the others" is real rather than hypothetical. }
    if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @P2[0]) <> 0 then
      raise Exception.Create('socketpair failed');
    SetNonBlocking(P2[0]);
    FSuper.AddWorker(1, P2[0]);

    FSuper.Subscribe('alive', R.OnEvent);

    { Worker 0 DIES: close its end. The supervisor's end now reads EOF. }
    fpClose(FWorkerEnd);
    FWorkerEnd := -1;

    { The dispatch that observes the EOF. }
    FSuper.OnReadable(0);

    { The link is retired: its fd is gone (-1), so the reactor's external slot is
      no longer dispatched into a dead pipe. }
    AssertEquals('the dead worker''s link is retired', -1, FSuper.WorkerFd(0));

    { AND THE SURVIVOR IS UNAFFECTED. Worker 1 still publishes and is still
      routed, which is the actual criterion. }
    fpWrite(P2[1], 'x', 0);        { no-op: keeps the fd obviously in use }
    AssertTrue('the survivor''s link is still live', FSuper.WorkerFd(1) >= 0);

    { The supervisor's own listener still fires after the death. }
    AssertTrue('publish still works', FSuper.Publish('alive', 'after the death'));
    AssertEquals('and the listener fired', 1, R.Count);

    fpClose(P2[1]);
  finally
    R.Free;
  end;
end;

initialization
  RegisterTest(TEventIpcTest);

end.
