program buspath_bench;
{$mode delphi}{$H+}
{ The FULL bus path: publish -> frame -> supervisor route -> fan out -> deliver.

  WHY THIS IS NOT bus_bench.pas. That probe measures the supervisor's READ side
  alone: it parses length-prefixed frames off socketpairs and counts them, with a
  blocking writer thread as the producer. It is the ceiling the design was budgeted
  against (675 ns/event) and it says so in its own header.

  What it does NOT include is everything between a worker's Publish call and a
  listener running: the frame encode, the write, the supervisor's reassembly, the
  route lookup, the fan-out decision, the second encode, the write back, the
  worker's decode, and the deferred pump. This measures that path end to end, so a
  regression in any of those steps shows up as a number rather than as a belief.

  One socketpair, one worker, one supervisor, one listener - the smallest
  configuration that exercises every step. Iterations are amortised because
  GetTickCount64 is millisecond resolution. }

uses
  cthreads, SysUtils, Classes, BaseUnix, Sockets, Wirthy.NetMultiplexer,
  Wirthy.EventWire, Wirthy.EventBus, Wirthy.EventIpc;

const
  Iterations = 200000;

type
  TCounter = class
  public
    Hits: Int64;
    procedure OnEvent(const AEvent: TBusEvent);
  end;

procedure TCounter.OnEvent(const AEvent: TBusEvent);
begin
  Inc(Hits);
end;

var
  P: array[0..1] of cint;
  Super: TBusSupervisor;
  Worker: TWorkerBus;
  C, C2: TCounter;
  StartMs, Elapsed: Int64;
  I: Integer;
  Received: Int64;

begin
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));

  if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @P[0]) <> 0 then
  begin
    WriteLn(StdErr, 'socketpair failed errno=', fpgeterrno);
    Halt(1);
  end;
  { Both ends NON-BLOCKING: every drain in the transport goes to EAGAIN, which is
    impossible on a blocking fd. }
  SetNonBlocking(P[0]);
  SetNonBlocking(P[1]);

  Super := TBusSupervisor.Create;
  Worker := TWorkerBus.Create(P[1], 4096);
  Super.AddWorker(0, P[0]);

  { The worker listens for the name it will publish. Fan-out to self is the
    deliberate behaviour, so this is the simplest path that exercises everything. }
  C := TCounter.Create;
  C2 := TCounter.Create;
  Worker.Subscribe('bench', C.OnEvent);
  Super.Subscribe('bench', C2.OnEvent);

  { Announce the subscription, then drain the hello through the supervisor -
    exactly what the real cluster does at startup. }
  Worker.SendHello;
  for I := 1 to 8 do
    Super.OnReadable(0);

  WriteLn('full bus path (publish -> route -> deliver), 1 worker, 1 supervisor');
  WriteLn('iterations: ', Iterations);

  StartMs := Int64(GetTickCount64);
  Received := 0;
  for I := 1 to Iterations do
  begin
    Worker.Publish('bench', 'payload');
    { One pass of the three loops a reactor would drive: the supervisor's
      readability, its outbox retry, and the worker's readability plus pump. }
    Super.OnReadable(0);
    Super.PumpOutboxes;
    Worker.OnReadable;
    Received := Received + Worker.Pump;
  end;
  Elapsed := Int64(GetTickCount64) - StartMs;
  if Elapsed <= 0 then
    Elapsed := 1;

  WriteLn(Format('elapsed_ms      %d', [Elapsed]));
  WriteLn(Format('delivered       %d', [Received]));
  WriteLn(Format('events/s        %.0f', [Received * 1000.0 / Elapsed]));
  WriteLn(Format('ns/event        %.0f', [Elapsed * 1000000.0 / Iterations]));
  WriteLn;
  WriteLn(Format('supervisor listener fired   %d', [C2.Hits]));
  WriteLn(Format('worker listener fired       %d', [C.Hits]));
  WriteLn(Format('dropped                     %d', [Super.Stats.Dropped]));
  WriteLn(Format('NoRoute                     %d', [Super.Stats.NoRoute]));

  Worker.Free;
  Super.Free;
  C.Free;
  C2.Free;
end.
