unit Wirthy.WorkPool.Test;
{ Tests for TWorkPool — the offload pool's own accounting.

  THE POOL IS THE SEAM EVERYTHING OFFLOADS THROUGH: the HTTP file offload, the
  cache's SQLite disk mode, the queue. A defect here is not one feature's
  problem, which is why the pending counter gets its own test even though the
  pool has been in the tree since the server extraction.

  NO SOCKET, NO REACTOR: a real pool of threads and a job that does nothing. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.WorkPool;

type
  { A job that does nothing: the accounting is what is under test. }
  TNullJob = class(TWorkJob)
  public
    procedure Run; override;
  end;

  { A job that RAISES, to prove the pool answers its slot and keeps its worker. }
  TBoomJob = class(TWorkJob)
  public
    procedure Run; override;
  end;

  TWorkPoolTest = class(TTestCase)
  published
    { THE LEAK THIS SUITE EXISTS FOR. `FPending` was incremented on submit and
      never decremented on completion, so after MaxPendingWork submissions the
      pool refused EVERY job for the life of the process - for the queue, for
      the cache's disk mode and for the HTTP offload path at once. }
    procedure APoolAcceptsWorkPastThePendingBoundOnceJobsComplete;
    { DESTROY WITH WORK STILL QUEUED FREES IT. The executor holds only the
      method pointer, so an item it never ran used to be leaked, with the
      TWorkJob it owned. Only heaptrc sees this: every assertion passes. }
    procedure QueuedWorkIsFreedWhenThePoolIsDestroyed;
    { A RAISING JOB ANSWERS ITS SLOT AND THE WORKER SURVIVES. The file path has
      no inner guard, so an exception used to leave the worker thread and kill
      it - one dead worker of four silently quarters the offload capacity. }
    procedure ARaisingJobIsAnsweredAndTheWorkerSurvives;
    { THE WAKEUP DESCRIPTOR IS PER POOL. A comment in the unit claimed one
      eventfd per process was the design; eventfd() returns a fresh fd per call
      and the pool has always stored it per instance. A shared one would let two
      pools drain each other's wakeups. }
    procedure EachPoolHasItsOwnWakeDescriptor;
  end;

implementation

procedure TNullJob.Run;
begin
  Status := 200;
  Body := '';
end;

procedure TBoomJob.Run;
begin
  raise Exception.Create('boom');
end;

procedure TWorkPoolTest.APoolAcceptsWorkPastThePendingBoundOnceJobsComplete;
var
  Pool: TWorkPool;
  Out_: TWorkOutcome;
  I: Integer;
  Waited: Integer;
  Ok: Boolean;
begin
  Pool := TWorkPool.Create(2);
  try
    { ONE JOB AT A TIME, WAITING FOR EACH OUTCOME: at every submission the
      pending count is legitimately zero, so no refusal is correct. The bound
      is about work OUTSTANDING, not work done. }
    for I := 1 to MaxPendingWork + 8 do
    begin
      if not Pool.SubmitJob(I mod 64, TNullJob.Create) then
        Fail('submission ' + IntToStr(I) + ' of ' +
          IntToStr(MaxPendingWork + 8) + ' was refused - the pending count ' +
          'is not released when a job completes');
      Ok := False;
      for Waited := 1 to 5000 do
      begin
        if Pool.Take(Out_) then
        begin
          Ok := True;
          Break;
        end;
        Sleep(1);
      end;
      if not Ok then
        Fail('no outcome for submission ' + IntToStr(I));
    end;
    { AND ONE MORE, after the loop, so the assertion is about the pool's state
      rather than the last iteration's. It is AWAITED, so the job object is
      freed before the pool is: a submission that is still queued when the pool
      goes away leaks, and the leak gate says so. }
    AssertTrue('the pool still accepts work after the bound was passed',
      Pool.SubmitJob(0, TNullJob.Create));
    Ok := False;
    for Waited := 1 to 5000 do
    begin
      if Pool.Take(Out_) then
      begin
        Ok := True;
        Break;
      end;
      Sleep(1);
    end;
    AssertTrue('and the last outcome arrived', Ok);
  finally
    Pool.Free;
  end;
end;

procedure TWorkPoolTest.QueuedWorkIsFreedWhenThePoolIsDestroyed;
var
  Pool: TWorkPool;
  I: Integer;
begin
  { A 1-thread pool with more work than it can finish before the free: the
    queued items never run, so their TWorkJob must still be freed. Under
    `make test-leak` a missing free is a heaptrc failure, not a failed
    assertion - that is the point of this test. }
  Pool := TWorkPool.Create(1);
  for I := 1 to 7 do
    Pool.SubmitJob(I, TNullJob.Create);
  Pool.Free;
end;

procedure TWorkPoolTest.ARaisingJobIsAnsweredAndTheWorkerSurvives;
var
  Pool: TWorkPool;
  Out_: TWorkOutcome;
  I: Integer;
  Waited: Integer;
  Ok: Boolean;
begin
  Pool := TWorkPool.Create(1);
  try
    Pool.SubmitJob(1, TBoomJob.Create);
    { Wait for the boom's own outcome, so the worker is back in its loop. }
    Ok := False;
    for Waited := 1 to 5000 do
    begin
      if Pool.Take(Out_) then
      begin
        Ok := True;
        Break;
      end;
      Sleep(1);
    end;
    AssertTrue('the raising job was answered', Ok);
    AssertEquals('with a failure status', 500, Out_.Status);

    { The same worker must still be able to run real work. }
    for I := 1 to 3 do
      AssertTrue('work accepted after the raise', Pool.SubmitJob(2, TNullJob.Create));
    Ok := False;
    for Waited := 1 to 5000 do
    begin
      if Pool.Take(Out_) then
      begin
        Ok := True;
        Break;
      end;
      Sleep(1);
    end;
    AssertTrue('the worker survived and produced an outcome', Ok);
    AssertEquals('and it is the good job', 200, Out_.Status);
  finally
    Pool.Free;
  end;
end;

procedure TWorkPoolTest.EachPoolHasItsOwnWakeDescriptor;
var
  A, B: TWorkPool;
begin
  { TWO POOLS, TWO DESCRIPTORS. A shared eventfd would let one pool's
    DrainWake swallow the other's completion signal - and a comment in the unit
    claimed the single descriptor was by design. It never was: eventfd()
    returns a fresh fd per call. }
  A := TWorkPool.Create(1);
  B := TWorkPool.Create(1);
  try
    AssertTrue('A has a wake fd', A.WakeFd >= 0);
    AssertTrue('B has a wake fd', B.WakeFd >= 0);
    AssertTrue('and they are distinct (A=' + IntToStr(A.WakeFd) +
      ', B=' + IntToStr(B.WakeFd) + ')', A.WakeFd <> B.WakeFd);
  finally
    B.Free;
    A.Free;
  end;
end;

initialization
  RegisterTest(TWorkPoolTest);

end.
