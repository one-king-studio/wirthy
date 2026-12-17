unit Wirthy.NetAsyncBridge.Test;
{ Tests for TAsyncBridge - the scheduler the reactor drives.

  The claim under test is narrow and load-bearing: work posted from ANY thread
  runs on the thread that calls DrainOnce, and it runs there in full. Without
  that, every Async Core continuation a worker resolves would mutate reactor state
  off-thread, which is the one thing the whole design forbids.

  NOTE ON STYLE: TNotify is `procedure of object` - a METHOD pointer, not a
  closure. FPC's anonymous procedures do not convert to it, so every piece of
  posted work here is a method on a small object. That is also the POD-friendly
  shape the bridge expects: a method reference is (Code, Data), both plain
  pointers, so copying it across a thread boundary is a memcpy of two fields. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, SyncObjs,
  Wirthy.AsyncBase, Wirthy.AsyncScheduler, Wirthy.NetAsyncBridge;

type
  { Records which thread ran a piece of work. }
  TRunProbe = class
  private
    FLock: TCriticalSection;
    FCount: Integer;
    FLastThread: TThreadID;
    FSum: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Note(AValue: Integer);
    property Count: Integer read FCount;
    property LastThread: TThreadID read FLastThread;
    property Sum: Integer read FSum;
  end;

  { One piece of posted work: records AValue into the probe. }
  TProbeJob = class
  private
    FProbe: TRunProbe;
    FValue: Integer;
  public
    constructor Create(AProbe: TRunProbe; AValue: Integer);
    procedure Run;
  end;

  { A job that posts a second job while running, to prove a chain resolves in one
    drain rather than one step per turn. }
  TChainJob = class
  private
    FBridge: TAsyncBridge;
    FProbe: TRunProbe;
    FInner: TProbeJob;
  public
    constructor Create(ABridge: TAsyncBridge; AProbe: TRunProbe);
    destructor Destroy; override;
    procedure Run;
  end;

  { Posts to the bridge from a worker thread. }
  TPoster = class(TThread)
  private
    FBridge: TAsyncBridge;
    FJob: TProbeJob;
    FPosted: Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(ABridge: TAsyncBridge; AJob: TProbeJob);
    property Posted: Boolean read FPosted;
  end;

  TNetAsyncBridgeTest = class(TTestCase)
  published
    procedure DrainRunsPostedWorkOnTheCallingThread;
    procedure DrainRunsAWholeBatchInOneCall;
    procedure DrainRunsWorkScheduledByWork;
    procedure PostFromAnotherThreadRunsOnTheDrainThread;
    procedure DrainOnceWithNothingPostedIsHarmless;
  end;

implementation

constructor TRunProbe.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FCount := 0;
  FLastThread := 0;
  FSum := 0;
end;

destructor TRunProbe.Destroy;
begin
  FLock.Free;
  inherited;
end;

procedure TRunProbe.Note(AValue: Integer);
begin
  FLock.Acquire;
  try
    Inc(FCount);
    Inc(FSum, AValue);
    FLastThread := GetCurrentThreadId;
  finally
    FLock.Release;
  end;
end;

constructor TProbeJob.Create(AProbe: TRunProbe; AValue: Integer);
begin
  inherited Create;
  FProbe := AProbe;
  FValue := AValue;
end;

procedure TProbeJob.Run;
begin
  FProbe.Note(FValue);
end;

constructor TChainJob.Create(ABridge: TAsyncBridge; AProbe: TRunProbe);
begin
  inherited Create;
  FBridge := ABridge;
  FProbe := AProbe;
end;

destructor TChainJob.Destroy;
begin
  FInner.Free;
  inherited;
end;

procedure TChainJob.Run;
begin
  FProbe.Note(10);
  { Post from inside a running continuation. It must run in the SAME drain.
    The chain OWNS the inner job; the bridge never owns posted work. }
  FInner := TProbeJob.Create(FProbe, 20);
  FBridge.Post(FInner.Run);
  FProbe.Note(1);
end;

constructor TPoster.Create(ABridge: TAsyncBridge; AJob: TProbeJob);
begin
  inherited Create(True);
  FBridge := ABridge;
  FJob := AJob;
  FPosted := False;
  FreeOnTerminate := False;
end;

procedure TPoster.Execute;
begin
  { Post from a WORKER thread. The method reference captures the job object, and
    the bridge must copy that reference rather than point at this stack frame. }
  FBridge.Post(FJob.Run);
  FPosted := True;
end;

procedure TNetAsyncBridgeTest.DrainRunsPostedWorkOnTheCallingThread;
var
  Bridge: TAsyncBridge;
  Probe: TRunProbe;
  Job: TProbeJob;
  DrainThread: TThreadID;
begin
  Bridge := TAsyncBridge.Create;
  Probe := TRunProbe.Create;
  Job := TProbeJob.Create(Probe, 1);
  try
    Bridge.Post(Job.Run);
    AssertEquals('nothing runs until the drain', 0, Probe.Count);

    DrainThread := GetCurrentThreadId;
    Bridge.DrainOnce;

    AssertEquals('the work ran exactly once', 1, Probe.Count);
    AssertEquals('and it ran on the draining thread',
      PtrUInt(DrainThread), PtrUInt(Probe.LastThread));
  finally
    Job.Free;
    Probe.Free;
    Bridge.Free;
  end;
end;

procedure TNetAsyncBridgeTest.DrainRunsAWholeBatchInOneCall;
var
  Bridge: TAsyncBridge;
  Probe: TRunProbe;
  J1, J2, J3: TProbeJob;
begin
  Bridge := TAsyncBridge.Create;
  Probe := TRunProbe.Create;
  J1 := TProbeJob.Create(Probe, 1);
  J2 := TProbeJob.Create(Probe, 2);
  J3 := TProbeJob.Create(Probe, 3);
  try
    Bridge.Post(J1.Run);
    Bridge.Post(J2.Run);
    Bridge.Post(J3.Run);

    Bridge.DrainOnce;

    AssertEquals('all three ran in one drain', 3, Probe.Count);
    AssertEquals('with the right values', 6, Probe.Sum);
  finally
    J3.Free;
    J2.Free;
    J1.Free;
    Probe.Free;
    Bridge.Free;
  end;
end;

procedure TNetAsyncBridgeTest.DrainRunsWorkScheduledByWork;
var
  Bridge: TAsyncBridge;
  Probe: TRunProbe;
  Chain: TChainJob;
begin
  Bridge := TAsyncBridge.Create;
  Probe := TRunProbe.Create;
  Chain := TChainJob.Create(Bridge, Probe);
  try
    Bridge.Post(Chain.Run);
    Bridge.DrainOnce;

    { A continuation that posts another must resolve in the SAME drain, or a
      chain of N stages costs N loop turns. 10 + 1 from the outer, 20 from the
      inner. }
    { THREE notes, not two: the outer job calls Note twice (10, then 1) and the
      inner once (20). The count proves the inner ran in the SAME drain. }
    AssertEquals('both stages ran in one drain', 3, Probe.Count);
    AssertEquals('outer notes then inner', 10 + 1 + 20, Probe.Sum);
  finally
    { Chain owns the inner job and frees it in its destructor. }
    Chain.Free;
    Probe.Free;
    Bridge.Free;
  end;
end;

procedure TNetAsyncBridgeTest.PostFromAnotherThreadRunsOnTheDrainThread;
var
  Bridge: TAsyncBridge;
  Probe: TRunProbe;
  Jobs: array[0..3] of TProbeJob;
  Posters: array[0..3] of TPoster;
  DrainThread: TThreadID;
  I: Integer;
begin
  { THE test. This is the whole reason the bridge exists: a worker posts, and the
    work must run on the DRAIN thread, not the worker. }
  Bridge := TAsyncBridge.Create;
  Probe := TRunProbe.Create;
  try
    for I := 0 to High(Jobs) do
    begin
      Jobs[I] := TProbeJob.Create(Probe, I + 1);
      Posters[I] := TPoster.Create(Bridge, Jobs[I]);
      Posters[I].Start;
    end;
    for I := 0 to High(Posters) do
    begin
      Posters[I].WaitFor;
      AssertTrue('poster ' + IntToStr(I) + ' posted', Posters[I].Posted);
      Posters[I].Free;
    end;

    { Every worker has returned. Nothing may have run: posted work waits for the
      reactor, and there is no reactor turn until DrainOnce. }
    AssertEquals('no worker ran the work itself', 0, Probe.Count);

    DrainThread := GetCurrentThreadId;
    Bridge.DrainOnce;

    AssertEquals('all four ran on the drain', 4, Probe.Count);
    AssertEquals('with the posted values', 1 + 2 + 3 + 4, Probe.Sum);
    AssertEquals('and on THIS thread, not a worker',
      PtrUInt(DrainThread), PtrUInt(Probe.LastThread));
  finally
    for I := 0 to High(Jobs) do
      Jobs[I].Free;
    Probe.Free;
    Bridge.Free;
  end;
end;

procedure TNetAsyncBridgeTest.DrainOnceWithNothingPostedIsHarmless;
var
  Bridge: TAsyncBridge;
begin
  Bridge := TAsyncBridge.Create;
  try
    Bridge.DrainOnce;
    Bridge.DrainOnce;
    AssertEquals('no work was invented', 0, Bridge.Posted);
  finally
    Bridge.Free;
  end;
end;

initialization
  RegisterTest(TNetAsyncBridgeTest);

end.
