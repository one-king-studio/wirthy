unit Wirthy.HttpLifecycle.Test;
{ Tests for TLifecycle - the request lifecycle as a hot stream.

  The load-bearing claim is the completion invariant: rsCompleted fires exactly
  once, on every path. A subject that never completes leaks its subscribers and
  everything they hold, and that failure is invisible until memory is measured
  hours later. So it gets asserted directly rather than trusted.

  The second claim is that the lifecycle OUTLIVES the response: rsFollowup and
  rsCompleted come after rsResponded. That is the reason this is a stream and not
  a callback - the connection and the request have different lifetimes. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.AsyncBase, Wirthy.AsyncObservable, Wirthy.AsyncSubject, Wirthy.HttpLifecycle;

type
  { Records every stage it sees. }
  TRecorder = class
  private
    FStages: array of TRequestStage;
    FCompletions: Integer;
  public
    procedure Note(const AStage: TRequestStage);
    function Count: Integer;
    function At(AIndex: Integer): TRequestStage;
    property Completions: Integer read FCompletions;
  end;

  { Counts terminal-hook calls. }
  TTerminalCounter = class
  private
    FCalls: Integer;
  public
    procedure Run(const AStage: TRequestStage);
    property Calls: Integer read FCalls;
  end;

  THttpLifecycleTest = class(TTestCase)
  published
    procedure BroadcastsEachStageToASubscriber;
    procedure FinishEmitsCompletedThenEnds;
    procedure FinishIsIdempotent;
    procedure CompletedComesAfterRespondedAndFollowup;
    procedure ALateSubscriberSeesNothing;
    procedure AdvanceAfterFinishRaises;
    procedure TerminalHookRunsExactlyOnce;
    procedure MultipleSubscribersAllSeeEveryStage;
    procedure DestructorCompletesIfTheOwnerForgot;
  end;

implementation

procedure TRecorder.Note(const AStage: TRequestStage);
begin
  SetLength(FStages, Length(FStages) + 1);
  FStages[Length(FStages) - 1] := AStage;
  if AStage = rsCompleted then
    Inc(FCompletions);
end;

function TRecorder.Count: Integer;
begin
  Result := Length(FStages);
end;

function TRecorder.At(AIndex: Integer): TRequestStage;
begin
  Result := FStages[AIndex];
end;

procedure TTerminalCounter.Run(const AStage: TRequestStage);
begin
  Inc(FCalls);
end;

procedure THttpLifecycleTest.BroadcastsEachStageToASubscriber;
var
  L: TLifecycle;
  R: TRecorder;
  Sub: ISubscription;
begin
  L := TLifecycle.Create;
  R := TRecorder.Create;
  try
    Sub := L.Subscribe(R.Note);
    L.Advance(rsReceived);
    L.Advance(rsMatched);
    L.Advance(rsHandling);
    L.Finish;

    AssertTrue('received the stages', R.Count >= 3);
    AssertEquals('first stage', Ord(rsReceived), Ord(R.At(0)));
    AssertEquals('second stage', Ord(rsMatched), Ord(R.At(1)));
    AssertEquals('third stage', Ord(rsHandling), Ord(R.At(2)));
    { The contract is that NO MORE VALUES arrive after completion - not that the
      subscription object flips a flag. TSubject stops delivering on OnComplete;
      the subscription's Closed property is a different concern. }
    AssertEquals('exactly one completion', 1, R.Completions);
  finally
    R.Free;
    L.Free;
  end;
end;

procedure THttpLifecycleTest.FinishEmitsCompletedThenEnds;
var
  L: TLifecycle;
  R: TRecorder;
begin
  L := TLifecycle.Create;
  R := TRecorder.Create;
  try
    L.Subscribe(R.Note);
    L.Advance(rsResponded);
    L.Finish;

    { The final value must be delivered, not dropped by an already-closed subject
      - which is why Finish broadcasts BEFORE completing. }
    AssertEquals('the last stage is completed',
      Ord(rsCompleted), Ord(R.At(R.Count - 1)));
    AssertEquals('exactly one completion', 1, R.Completions);
    AssertTrue('lifecycle reports finished', L.Finished);
  finally
    R.Free;
    L.Free;
  end;
end;

procedure THttpLifecycleTest.FinishIsIdempotent;
var
  L: TLifecycle;
  R: TRecorder;
begin
  L := TLifecycle.Create;
  R := TRecorder.Create;
  try
    L.Subscribe(R.Note);
    { An error path and a finally block can both call Finish without anyone
      checking first - that is the point of idempotence. }
    L.Finish;
    L.Finish;
    L.Finish;

    AssertEquals('completed exactly once despite three Finishes',
      1, R.Completions);
  finally
    R.Free;
    L.Free;
  end;
end;

procedure THttpLifecycleTest.CompletedComesAfterRespondedAndFollowup;
var
  L: TLifecycle;
  R: TRecorder;
  I, SeenResponded, SeenFollowup, SeenCompleted: Integer;
begin
  L := TLifecycle.Create;
  R := TRecorder.Create;
  try
    L.Subscribe(R.Note);
    L.Advance(rsReceived);
    L.Advance(rsMatched);
    L.Advance(rsResponded);
    { Follow-up work happens AFTER the response is queued. This ordering is the
      whole reason the lifecycle outlives the response. }
    L.Advance(rsFollowup);
    L.Finish;

    SeenResponded := -1;
    SeenFollowup := -1;
    SeenCompleted := -1;
    for I := 0 to R.Count - 1 do
    begin
      if R.At(I) = rsResponded then SeenResponded := I;
      if R.At(I) = rsFollowup then SeenFollowup := I;
      if R.At(I) = rsCompleted then SeenCompleted := I;
    end;

    AssertTrue('responded seen', SeenResponded >= 0);
    AssertTrue('followup seen', SeenFollowup >= 0);
    AssertTrue('completed seen', SeenCompleted >= 0);
    AssertTrue('followup after the response', SeenFollowup > SeenResponded);
    AssertTrue('completion last', SeenCompleted > SeenFollowup);
  finally
    R.Free;
    L.Free;
  end;
end;

procedure THttpLifecycleTest.ALateSubscriberSeesNothing;
var
  L: TLifecycle;
  R: TRecorder;
begin
  L := TLifecycle.Create;
  R := TRecorder.Create;
  try
    L.Advance(rsReceived);
    L.Finish;
    { A hot subject must not replay history: a middleware attaching after the
      fact sees nothing, not a stale sequence it might act on twice. }
    L.Subscribe(R.Note);
    AssertEquals('a late subscriber receives nothing', 0, R.Count);
  finally
    R.Free;
    L.Free;
  end;
end;

procedure THttpLifecycleTest.AdvanceAfterFinishRaises;
var
  L: TLifecycle;
  Raised: Boolean;
begin
  L := TLifecycle.Create;
  try
    L.Finish;
    Raised := False;
    try
      L.Advance(rsHandling);
    except
      on E: Exception do
        Raised := True;
    end;
    { Silently dropping it would hide a sequencing bug in the owner. }
    AssertTrue('advancing a finished lifecycle raises', Raised);
  finally
    L.Free;
  end;
end;

procedure THttpLifecycleTest.TerminalHookRunsExactlyOnce;
var
  L: TLifecycle;
  Counter: TTerminalCounter;
begin
  L := TLifecycle.Create;
  Counter := TTerminalCounter.Create;
  try
    L.SetTerminal(Counter.Run);
    L.Finish;
    L.Finish;
    { The hook is where a per-request arena is returned. Running it twice would
      release the same block twice. }
    AssertEquals('terminal ran once', 1, Counter.Calls);
  finally
    Counter.Free;
    L.Free;
  end;
end;

procedure THttpLifecycleTest.MultipleSubscribersAllSeeEveryStage;
var
  L: TLifecycle;
  R1, R2: TRecorder;
begin
  L := TLifecycle.Create;
  R1 := TRecorder.Create;
  R2 := TRecorder.Create;
  try
    { Multicast is the reason this is a TSubject and not a cold TObservable: two
      subscribers must both see the same single execution, not one each. }
    L.Subscribe(R1.Note);
    L.Subscribe(R2.Note);
    L.Advance(rsReceived);
    L.Advance(rsResponded);
    L.Finish;

    AssertEquals('first sees all three', 3, R1.Count);
    AssertEquals('second sees all three', 3, R2.Count);
    AssertEquals('both completed', 1, R1.Completions);
    AssertEquals('both completed', 1, R2.Completions);
  finally
    R2.Free;
    R1.Free;
    L.Free;
  end;
end;

procedure THttpLifecycleTest.DestructorCompletesIfTheOwnerForgot;
var
  L: TLifecycle;
  R: TRecorder;
  Sub: ISubscription;
begin
  L := TLifecycle.Create;
  R := TRecorder.Create;
  try
    Sub := L.Subscribe(R.Note);
    L.Advance(rsReceived);
    { Deliberately never call Finish: the destructor is the backstop so the
      subscriber cannot leak. }
    L.Free;
    L := nil;
    { The backstop must deliver rsCompleted as well as completing the subject, so
      a subscriber can distinguish a clean finish from an abandoned one. }
    AssertEquals('the backstop delivered completion', 1, R.Completions);
  finally
    { Only free the recorder; L is already gone. }
    R.Free;
  end;
end;

initialization
  RegisterTest(THttpLifecycleTest);

end.
