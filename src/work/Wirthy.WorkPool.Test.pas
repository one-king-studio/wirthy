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

  TWorkPoolTest = class(TTestCase)
  published
    { THE LEAK THIS SUITE EXISTS FOR. `FPending` was incremented on submit and
      never decremented on completion, so after MaxPendingWork submissions the
      pool refused EVERY job for the life of the process - for the queue, for
      the cache's disk mode and for the HTTP offload path at once. }
    procedure APoolAcceptsWorkPastThePendingBoundOnceJobsComplete;
  end;

implementation

procedure TNullJob.Run;
begin
  Status := 200;
  Body := '';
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

initialization
  RegisterTest(TWorkPoolTest);

end.
