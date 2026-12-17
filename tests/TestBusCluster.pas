unit TestBusCluster;
{ Tests for the cluster's bus wiring (docs/features/Events/).

  NO FORK IN THIS SUITE, DELIBERATELY. A forked fpcunit test is a hanging test:
  the child ends in Halt and the runner waits forever. So what is tested here is
  the part that is easy to get wrong and hard to see - the PAIR BOOKKEEPING -
  through the same kind of seam BuildWorkerReactor gave the settings
  propagation: create the pairs, close the ends one side does not own, assert
  which survive.

  The fd-leak and close-ordering logic is exactly the shape that passes review
  and fails at runtime: a worker that never sees EOF, or a supervisor that
  closes a sibling's end, does not error - it misbehaves later, in a place that
  looks unrelated. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix,
  Wirthy.HttpTypes, Wirthy.HttpRouter, Wirthy.ContainerRegistry, Wirthy.ServerHttpReactor, Wirthy.ServerSettings,
  Wirthy.ServerCluster;

type
  { A holder so the dummy handler can be a METHOD. TRequestHandler is `of object`,
    so a plain function will not bind to it - the same restriction that bit the
    service builder. }
  TDummyApp = class
  public
    function Handle(const ARequest: TRequest; out AStatus: Word;
      out ABody: string): Boolean;
  end;

  TBusClusterTest = class(TTestCase)
  private
    FDummy: TDummyApp;
    FRouter: TRouter;
    function MakeCluster(APairs: Integer): TCluster;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure PairsAreCreatedForEveryWorker;
    procedure PairsAreDistinct;
    procedure ChildClosesTheSupervisorEndOfItsOwnPair;
    procedure ChildClosesEverySiblingPair;
    procedure ChildKeepsExactlyOneEnd;
    procedure SupervisorModeKeepsOneEndPerWorker;
    procedure CloseIsIdempotent;
  end;

implementation

function TDummyApp.Handle(const ARequest: TRequest; out AStatus: Word;
  out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := '';
  Result := True;
end;

procedure TBusClusterTest.SetUp;
begin
  FDummy := TDummyApp.Create;
  FRouter := TRouter.Create;
end;

procedure TBusClusterTest.TearDown;
begin
  FreeAndNil(FRouter);
  FreeAndNil(FDummy);
end;

{ A cluster with APairs workers and its pairs prepared: no fork, no listener,
  no reactor. The caller owns the result. }
function TBusClusterTest.MakeCluster(APairs: Integer): TCluster;
begin
  Result := TCluster.Create(0, APairs, FDummy.Handle);
  Result.PrepareBusPairs;
end;

procedure TBusClusterTest.PairsAreCreatedForEveryWorker;
var
  C: TCluster;
begin
  C := MakeCluster(4);
  try
    AssertTrue('the bus came up', C.BusEnabled);
    AssertEquals('one pair per worker', 4, C.BusPairCount);
    AssertTrue('supervisor end 0 exists', C.BusSuperEndOf(0) >= 0);
    AssertTrue('worker end 0 exists', C.BusWorkerEndOf(0) >= 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.PairsAreDistinct;
var
  C: TCluster;
  I, J: Integer;
  A: Integer;
begin
  { Every fd must be unique. A duplicated descriptor would mean two workers
    sharing one stream - which corrupts both, and would be invisible until a
    message arrived at the wrong place. }
  C := MakeCluster(3);
  try
    for I := 0 to C.BusPairCount - 1 do
    begin
      A := C.BusSuperEndOf(I);
      AssertTrue('supervisor end is open: ' + IntToStr(I), A >= 0);
      for J := I + 1 to C.BusPairCount - 1 do
      begin
        AssertTrue('supervisor ends differ', A <> C.BusSuperEndOf(J));
        AssertTrue('a supervisor end is not another pair''s worker end',
          A <> C.BusWorkerEndOf(J));
      end;
    end;
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ChildClosesTheSupervisorEndOfItsOwnPair;
var
  C: TCluster;
begin
  { The child must not hold the supervisor's end: if it does, the supervisor
    never sees EOF when the worker dies, and a dead worker leaves a link that
    looks alive forever. }
  C := MakeCluster(3);
  try
    C.CloseChildEnds(1);
    AssertEquals('the child dropped its own supervisor end', -1,
      C.BusSuperEndOf(1));
    AssertTrue('but kept its own worker end', C.BusWorkerEndOf(1) >= 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ChildClosesEverySiblingPair;
var
  C: TCluster;
  I: Integer;
begin
  { Both ends of every OTHER pair. A child that kept a sibling's end would hold
    an open descriptor on a stream it must never touch, and the sibling would
    never see EOF. }
  C := MakeCluster(4);
  try
    C.CloseChildEnds(2);
    for I := 0 to C.BusPairCount - 1 do
    begin
      if I = 2 then
        Continue;
      AssertEquals('sibling supervisor end closed: ' + IntToStr(I), -1,
        C.BusSuperEndOf(I));
      AssertEquals('sibling worker end closed: ' + IntToStr(I), -1,
        C.BusWorkerEndOf(I));
    end;
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.ChildKeepsExactlyOneEnd;
var
  C: TCluster;
  I, Live: Integer;
begin
  { THE assertion that matters: after the child closes what it does not own,
    EXACTLY ONE descriptor in the whole table is still open. Any other count is
    a leak in one direction or a lost fd in the other. }
  C := MakeCluster(4);
  try
    C.CloseChildEnds(3);
    Live := 0;
    for I := 0 to C.BusPairCount - 1 do
    begin
      if C.BusSuperEndOf(I) >= 0 then
        Inc(Live);
      if C.BusWorkerEndOf(I) >= 0 then
        Inc(Live);
    end;
    AssertEquals('exactly one end survived in the child', 1, Live);
    AssertTrue('and it is the child''s own worker end',
      C.BusWorkerEndOf(3) >= 0);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.SupervisorModeKeepsOneEndPerWorker;
var
  C: TCluster;
  I, Live: Integer;
begin
  { The supervisor keeps exactly one end per worker and no worker ends at all.
    Keeping a worker end would mean the supervisor could never see EOF, because
    it holds the other half of the same pipe itself. }
  C := MakeCluster(3);
  try
    { The supervisor closes the worker ends AFTER the fork - a distinct step,
      because the children must inherit them first. }
    C.CloseSupervisorEnds;
    Live := 0;
    for I := 0 to C.BusPairCount - 1 do
    begin
      AssertTrue('supervisor end kept: ' + IntToStr(I), C.BusSuperEndOf(I) >= 0);
      AssertEquals('worker end dropped by the supervisor', -1,
        C.BusWorkerEndOf(I));
      Inc(Live);
    end;
    AssertEquals('one per worker', 3, Live);
  finally
    C.Free;
  end;
end;

procedure TBusClusterTest.CloseIsIdempotent;
var
  C: TCluster;
begin
  { Closing twice must not close an unrelated descriptor. This is the bug that
    made a test fixture close STDIN earlier in this project: a second close on a
    recycled fd number is silent corruption. }
  C := MakeCluster(2);
  try
    C.CloseChildEnds(0);
    C.CloseChildEnds(0);
    AssertEquals('still closed, not re-closed', -1, C.BusSuperEndOf(0));
    AssertTrue('and the worker end is untouched', C.BusWorkerEndOf(0) >= 0);
  finally
    C.Free;
  end;
end;

initialization
  RegisterTest(TBusClusterTest);

end.
