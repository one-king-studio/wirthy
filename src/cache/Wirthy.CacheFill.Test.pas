unit Wirthy.CacheFill.Test;
{ Tests for TCacheFill (docs/features/Cache_Fill/).

  Colocated, because the gate needs only its own library: no socket, no reactor,
  no work pool, and NO SLEEPS - the clock is injected, exactly as the store's
  tests do it. The wake is the test object's own method, so a wake is a recorded
  call rather than a parked connection.

  The gate is pure bookkeeping: every transition happens with a NIL wake too,
  which is what makes a deadline a test rather than a wait. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.CacheStore, Wirthy.CacheFill;

type
  TCacheFillTest = class(TTestCase)
  private
    FFill: TCacheFill;
    FNow: Int64;
    { The recorded wakes, in order. }
    FWakeSlots: array of Integer;
    FWakeOutcomes: array of TCacheFillOutcome;
    FWakeKeys: array of AnsiString;
    FWakeCount: Integer;
    { Re-entrancy: when a wake for FReenterOnKey fires, the handler calls
      Complete on FReenterKey from inside it. Both empty means "do nothing". }
    FReenterOnKey: AnsiString;
    FReenterKey: AnsiString;
    FReenterHits: Integer;
    function Now: Int64;
    procedure Wake(ASlot: Integer; AOutcome: TCacheFillOutcome; const AKey: TSlice);
    procedure ResetWakes;
    function WakeCount: Integer;
    function WakeSlot(AIndex: Integer): Integer;
    function WakeOutcome(AIndex: Integer): TCacheFillOutcome;
    function WakeKey(AIndex: Integer): AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure AFirstCallerIsTheLeader;
    procedure ASecondCallerForTheSameKeyIsAwaiter;
    procedure ADifferentKeyGetsItsOwnFill;
    procedure CompleteAnswersEveryWaiterOnceAndClosesTheFill;
    procedure CompleteWithNoWaitersStillClosesTheFill;
    procedure AfterCompleteANewCallerIsTheLeader;
    procedure FailAnswersEveryWaiterAndLetsTheNextCallerRetry;
    procedure FailOnAKeyWithNoFillIsANoOp;
    procedure AbandonRemovesOnlyThatWaiter;
    procedure AbandonOfASlotThatIsNotWaitingIsFalse;
    procedure AbandonDoesNotAbortTheFill;
    procedure ExpireAnswersAWaiterWhoseDeadlinePassed;
    procedure ExpireClosesAFillWhoseDeadlinePassed;
    procedure ExpireDoesNothingBeforeTheDeadline;
    procedure BeginFillLazilyExpiresAnOverdueFill;
    procedure TheFillTableFullAnswersRefusedAndChangesNothing;
    procedure ARefusedKeyThatIsAlreadyBeingFilledIsStillAwaiter;
    procedure AKeyWithACopyOutlivingTheCallerIsStillFound;
    procedure StatsCountEveryTransition;
    procedure AWakeHandlerMayReEnterTheGate;
    procedure DestroyWithOpenFillsIsLeakClean;
    { The store pairing: the gate holds keys, never values, and a waiter reads
      the value the leader wrote. This is the contract decision 4 rests on. }
    procedure TheLeaderStoresTheValueAndTheWaiterReadsItFromTheStore;
  end;

implementation

function Sl(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Result := SliceEmpty
  else
    Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

{ --- the wake recorder ---------------------------------------------------- }

function TCacheFillTest.Now: Int64;
begin
  Result := FNow;
end;

procedure TCacheFillTest.Wake(ASlot: Integer; AOutcome: TCacheFillOutcome;
  const AKey: TSlice);
var
  K: AnsiString;
begin
  if FWakeCount >= Length(FWakeSlots) then
  begin
    SetLength(FWakeSlots, FWakeCount + 8);
    SetLength(FWakeOutcomes, FWakeCount + 8);
    SetLength(FWakeKeys, FWakeCount + 8);
  end;
  FWakeSlots[FWakeCount] := ASlot;
  FWakeOutcomes[FWakeCount] := AOutcome;
  { The key slice is the gate's own copy and is valid only during this call, so
    the recorder copies it - which is also the assertion that it was there. }
  K := SliceText(AKey);
  FWakeKeys[FWakeCount] := K;
  Inc(FWakeCount);

  if (FReenterKey <> '') and (K = FReenterOnKey) then
  begin
    Inc(FReenterHits);
    FFill.Complete(Sl(FReenterKey));
  end;
end;

procedure TCacheFillTest.ResetWakes;
begin
  FWakeCount := 0;
end;

function TCacheFillTest.WakeCount: Integer;
begin
  Result := FWakeCount;
end;

function TCacheFillTest.WakeSlot(AIndex: Integer): Integer;
begin
  Result := FWakeSlots[AIndex];
end;

function TCacheFillTest.WakeOutcome(AIndex: Integer): TCacheFillOutcome;
begin
  Result := FWakeOutcomes[AIndex];
end;

function TCacheFillTest.WakeKey(AIndex: Integer): AnsiString;
begin
  Result := FWakeKeys[AIndex];
end;

{ --- fixture --------------------------------------------------------------- }

procedure TCacheFillTest.SetUp;
var
  Cfg: TCacheFillConfig;
begin
  FNow := 1000;
  ResetWakes;
  FReenterOnKey := '';
  FReenterKey := '';
  FReenterHits := 0;
  Cfg := Default(TCacheFillConfig);
  Cfg.DeadlineMs := 500;
  Cfg.Wake := Wake;
  FFill := TCacheFill.Create(Cfg, Now);
end;

procedure TCacheFillTest.TearDown;
begin
  FreeAndNil(FFill);
end;

{ --- the decision ---------------------------------------------------------- }

procedure TCacheFillTest.AFirstCallerIsTheLeader;
begin
  AssertEquals('the first caller produces the value', Ord(cfLeader),
    Ord(FFill.BeginFill(Sl('page:1'), 1, 0)));
  AssertTrue('the key is in flight', FFill.InFlight(Sl('page:1')));
  AssertFalse('but no other key is', FFill.InFlight(Sl('page:2')));
  AssertEquals('one open fill', 1, FFill.OpenFills);
  AssertEquals('one fill started', 1, FFill.Stats.FillsStarted);
  AssertEquals('nobody is waiting yet', 0, FFill.WaiterCount(Sl('page:1')));
end;

procedure TCacheFillTest.ASecondCallerForTheSameKeyIsAwaiter;
begin
  AssertEquals('first is the leader', Ord(cfLeader),
    Ord(FFill.BeginFill(Sl('page:1'), 1, 0)));
  AssertEquals('second is a waiter', Ord(cfWaiter),
    Ord(FFill.BeginFill(Sl('page:1'), 2, 0)));
  AssertEquals('third too', Ord(cfWaiter),
    Ord(FFill.BeginFill(Sl('page:1'), 3, 0)));
  AssertEquals('two waiters', 2, FFill.WaiterCount(Sl('page:1')));
  AssertEquals('still one fill', 1, FFill.OpenFills);
  AssertEquals('still one fill started', 1, FFill.Stats.FillsStarted);
  AssertEquals('two waiters joined', 2, FFill.Stats.WaitersJoined);
end;

procedure TCacheFillTest.ADifferentKeyGetsItsOwnFill;
begin
  AssertEquals('key one', Ord(cfLeader), Ord(FFill.BeginFill(Sl('a'), 1, 0)));
  AssertEquals('key two is its own leader', Ord(cfLeader),
    Ord(FFill.BeginFill(Sl('b'), 2, 0)));
  AssertEquals('two open fills', 2, FFill.OpenFills);
  AssertEquals('no waiters anywhere', 0, FFill.WaiterCount(Sl('a')));
end;

{ --- complete -------------------------------------------------------------- }

procedure TCacheFillTest.CompleteAnswersEveryWaiterOnceAndClosesTheFill;
begin
  FFill.BeginFill(Sl('page:1'), 1, 0);
  FFill.BeginFill(Sl('page:1'), 2, 0);
  FFill.BeginFill(Sl('page:1'), 3, 0);
  ResetWakes;
  AssertEquals('two waiters answered', 2, FFill.Complete(Sl('page:1')));
  AssertEquals('two wakes', 2, WakeCount);
  AssertEquals('first slot', 2, WakeSlot(0));
  AssertEquals('second slot', 3, WakeSlot(1));
  AssertEquals('first outcome is filled', Ord(foFilled), Ord(WakeOutcome(0)));
  AssertEquals('second outcome is filled', Ord(foFilled), Ord(WakeOutcome(1)));
  AssertEquals('the key travels with the wake', AnsiString('page:1'),
    WakeKey(0));
  AssertFalse('the fill is closed', FFill.InFlight(Sl('page:1')));
  AssertEquals('no open fills left', 0, FFill.OpenFills);
  AssertEquals('one fill completed', 1, FFill.Stats.FillsCompleted);
  AssertEquals('two waiters answered (stats)', 2, FFill.Stats.WaitersAnswered);
end;

procedure TCacheFillTest.CompleteWithNoWaitersStillClosesTheFill;
begin
  FFill.BeginFill(Sl('solo'), 1, 0);
  AssertEquals('nobody to answer', 0, FFill.Complete(Sl('solo')));
  AssertEquals('no wakes', 0, WakeCount);
  AssertFalse('the fill is closed anyway', FFill.InFlight(Sl('solo')));
  AssertEquals('and counted as completed', 1, FFill.Stats.FillsCompleted);
end;

procedure TCacheFillTest.AfterCompleteANewCallerIsTheLeader;
begin
  FFill.BeginFill(Sl('k'), 1, 0);
  FFill.Complete(Sl('k'));
  AssertEquals('the next caller produces the next value', Ord(cfLeader),
    Ord(FFill.BeginFill(Sl('k'), 2, 0)));
  AssertEquals('two fills started in total', 2, FFill.Stats.FillsStarted);
end;

{ --- fail ------------------------------------------------------------------ }

procedure TCacheFillTest.FailAnswersEveryWaiterAndLetsTheNextCallerRetry;
begin
  FFill.BeginFill(Sl('k'), 1, 0);
  FFill.BeginFill(Sl('k'), 2, 0);
  FFill.BeginFill(Sl('k'), 3, 0);
  ResetWakes;
  AssertEquals('two waiters told', 2, FFill.Fail(Sl('k')));
  AssertEquals('two wakes', 2, WakeCount);
  AssertEquals('one outcome', Ord(foFailed), Ord(WakeOutcome(0)));
  AssertEquals('both outcomes', Ord(foFailed), Ord(WakeOutcome(1)));
  AssertFalse('the fill is closed', FFill.InFlight(Sl('k')));
  AssertEquals('one fill failed', 1, FFill.Stats.FillsFailed);
  { NOT cached as a success: the next caller retries as the leader. }
  AssertEquals('the next caller is a leader', Ord(cfLeader),
    Ord(FFill.BeginFill(Sl('k'), 4, 0)));
end;

procedure TCacheFillTest.FailOnAKeyWithNoFillIsANoOp;
begin
  AssertEquals('nothing to fail', 0, FFill.Fail(Sl('never-started')));
  AssertEquals('no wakes', 0, WakeCount);
  AssertEquals('nothing counted', 0, FFill.Stats.FillsFailed);
  AssertFalse('still no fill', FFill.InFlight(Sl('never-started')));
end;

{ --- abandon --------------------------------------------------------------- }

procedure TCacheFillTest.AbandonRemovesOnlyThatWaiter;
begin
  FFill.BeginFill(Sl('k'), 1, 0);
  FFill.BeginFill(Sl('k'), 2, 0);
  FFill.BeginFill(Sl('k'), 3, 0);
  AssertTrue('slot 2 is dropped', FFill.Abandon(2));
  AssertEquals('one waiter left', 1, FFill.WaiterCount(Sl('k')));
  ResetWakes;
  AssertEquals('only the surviving waiter is answered', 1,
    FFill.Complete(Sl('k')));
  AssertEquals('one wake', 1, WakeCount);
  AssertEquals('the survivor, not the abandoned slot', 3, WakeSlot(0));
  AssertEquals('one abandonment counted', 1, FFill.Stats.WaitersAbandoned);
end;

procedure TCacheFillTest.AbandonOfASlotThatIsNotWaitingIsFalse;
begin
  FFill.BeginFill(Sl('k'), 1, 0);
  FFill.BeginFill(Sl('k'), 2, 0);
  AssertFalse('slot 9 was never waiting', FFill.Abandon(9));
  AssertEquals('the waiter list is untouched', 1, FFill.WaiterCount(Sl('k')));
  AssertFalse('and nothing was counted', FFill.Stats.WaitersAbandoned <> 0);
end;

procedure TCacheFillTest.AbandonDoesNotAbortTheFill;
begin
  FFill.BeginFill(Sl('k'), 1, 0);
  FFill.BeginFill(Sl('k'), 2, 0);
  FFill.Abandon(2);
  AssertTrue('the fill is still in flight', FFill.InFlight(Sl('k')));
  AssertEquals('the leader has no waiters left', 0, FFill.WaiterCount(Sl('k')));
  { The LEADER's own connection closing is not an abandon of the fill: there is
    no slot in the fill record, so a leader that gives up calls Fail/Complete or
    lets the deadline pass. This test only pins that a waiter leaving does not. }
  AssertEquals('the fill can still complete', 0, FFill.Complete(Sl('k')));
  AssertFalse('and is then closed', FFill.InFlight(Sl('k')));
end;

{ --- deadlines ------------------------------------------------------------- }

procedure TCacheFillTest.ExpireAnswersAWaiterWhoseDeadlinePassed;
begin
  { The leader's fill has a long deadline; the waiter's is short. }
  FFill.BeginFill(Sl('k'), 1, FNow + 5000);
  FFill.BeginFill(Sl('k'), 2, FNow + 100);
  ResetWakes;
  AssertEquals('nothing has expired yet', 0, FFill.Expire);
  Inc(FNow, 150);
  AssertEquals('the short waiter is answered', 1, FFill.Expire);
  AssertEquals('one wake', 1, WakeCount);
  AssertEquals('the waiter slot', 2, WakeSlot(0));
  AssertEquals('expired, not filled', Ord(foExpired), Ord(WakeOutcome(0)));
  AssertTrue('the fill itself is still open for the leader', FFill.InFlight(Sl('k')));
  AssertEquals('one waiter expired', 1, FFill.Stats.WaitersExpired);
  AssertEquals('and the fill is not counted as expired', 0,
    FFill.Stats.FillsExpired);
end;

procedure TCacheFillTest.ExpireClosesAFillWhoseDeadlinePassed;
begin
  FFill.BeginFill(Sl('k'), 1, FNow + 100);
  FFill.BeginFill(Sl('k'), 2, FNow + 5000);
  ResetWakes;
  Inc(FNow, 150);
  AssertEquals('the fill expires: its waiter is answered', 1, FFill.Expire);
  AssertEquals('one wake', 1, WakeCount);
  AssertEquals('with expiry', Ord(foExpired), Ord(WakeOutcome(0)));
  AssertEquals('the waiter slot', 2, WakeSlot(0));
  AssertFalse('the fill is closed', FFill.InFlight(Sl('k')));
  AssertEquals('one fill expired', 1, FFill.Stats.FillsExpired);
  { A stalled producer must not keep the key locked against new callers. }
  AssertEquals('the next caller is a leader', Ord(cfLeader),
    Ord(FFill.BeginFill(Sl('k'), 3, 0)));
end;

procedure TCacheFillTest.ExpireDoesNothingBeforeTheDeadline;
begin
  FFill.BeginFill(Sl('k'), 1, FNow + 500);
  FFill.BeginFill(Sl('k'), 2, FNow + 500);
  ResetWakes;
  Inc(FNow, 100);
  AssertEquals('nobody expired', 0, FFill.Expire);
  AssertEquals('no wakes', 0, WakeCount);
  AssertEquals('the waiter is still registered', 1, FFill.WaiterCount(Sl('k')));
  AssertTrue('the fill is still open', FFill.InFlight(Sl('k')));
end;

procedure TCacheFillTest.BeginFillLazilyExpiresAnOverdueFill;
begin
  FFill.BeginFill(Sl('k'), 1, FNow + 100);
  FFill.BeginFill(Sl('k'), 2, FNow + 100);
  ResetWakes;
  Inc(FNow, 150);
  { NO Expire call: the overdue fill is expired on the way in. The caller is
    then decided afresh - and is the leader, never joined to a dead fill. }
  AssertEquals('the new caller is the leader', Ord(cfLeader),
    Ord(FFill.BeginFill(Sl('k'), 3, 0)));
  AssertEquals('the old waiter was answered on the way', 1, WakeCount);
  AssertEquals('with expiry', Ord(foExpired), Ord(WakeOutcome(0)));
  AssertEquals('the old waiter slot', 2, WakeSlot(0));
  AssertEquals('one fill expired', 1, FFill.Stats.FillsExpired);
  AssertEquals('and a second fill started', 2, FFill.Stats.FillsStarted);
  AssertEquals('the new fill has no waiters', 0, FFill.WaiterCount(Sl('k')));
end;

{ --- the bound ------------------------------------------------------------- }

procedure TCacheFillTest.TheFillTableFullAnswersRefusedAndChangesNothing;
var
  Cfg: TCacheFillConfig;
  G: TCacheFill;
begin
  Cfg := Default(TCacheFillConfig);
  Cfg.MaxFills := 2;
  Cfg.DeadlineMs := 500;
  Cfg.Wake := Wake;
  G := TCacheFill.Create(Cfg, Now);
  try
    AssertEquals('first', Ord(cfLeader), Ord(G.BeginFill(Sl('a'), 1, 0)));
    AssertEquals('second', Ord(cfLeader), Ord(G.BeginFill(Sl('b'), 2, 0)));
    AssertEquals('the third key is refused', Ord(cfRefused),
      Ord(G.BeginFill(Sl('c'), 3, 0)));
    AssertEquals('no third fill', 2, G.OpenFills);
    AssertFalse('the refused key is not in flight', G.InFlight(Sl('c')));
    AssertEquals('one refusal counted', 1, G.Stats.Refusals);
    AssertEquals('and no fill was started', 2, G.Stats.FillsStarted);
  finally
    G.Free;
  end;
end;

procedure TCacheFillTest.ARefusedKeyThatIsAlreadyBeingFilledIsStillAwaiter;
var
  Cfg: TCacheFillConfig;
  G: TCacheFill;
begin
  Cfg := Default(TCacheFillConfig);
  Cfg.MaxFills := 1;
  Cfg.DeadlineMs := 500;
  Cfg.Wake := Wake;
  G := TCacheFill.Create(Cfg, Now);
  try
    AssertEquals('the key fills', Ord(cfLeader), Ord(G.BeginFill(Sl('a'), 1, 0)));
    { THE FULL TABLE IS NOT A REFUSAL FOR A KEY ALREADY IN FLIGHT: refusing it
      would be the stampede. The second caller waits. }
    AssertEquals('the same key is a waiter', Ord(cfWaiter),
      Ord(G.BeginFill(Sl('a'), 2, 0)));
    AssertEquals('no refusal', 0, G.Stats.Refusals);
    AssertEquals('different key is refused', Ord(cfRefused),
      Ord(G.BeginFill(Sl('b'), 3, 0)));
  finally
    G.Free;
  end;
end;

{ --- the copy rule --------------------------------------------------------- }

procedure TCacheFillTest.AKeyWithACopyOutlivingTheCallerIsStillFound;
var
  Buf: array[0..7] of AnsiChar;
  K: TSlice;
begin
  { The caller's key buffer is reused for something else after the call - which
    is what a connection buffer does. The gate must have made its own copy. }
  Move('page:1'[1], Buf[0], 6);
  K := SliceOf(@Buf[0], 6);
  AssertEquals('leader', Ord(cfLeader), Ord(FFill.BeginFill(K, 1, 0)));
  Move('XXXXXX'[1], Buf[0], 6);
  AssertEquals('a fresh equal slice still finds the fill', Ord(cfWaiter),
    Ord(FFill.BeginFill(Sl('page:1'), 2, 0)));
  AssertEquals('and completes it', 1, FFill.Complete(Sl('page:1')));
  AssertEquals('the wake carries the key the gate copied', AnsiString('page:1'),
    WakeKey(0));
end;

{ --- the counters ---------------------------------------------------------- }

procedure TCacheFillTest.StatsCountEveryTransition;
begin
  { one fill that completed, with one waiter }
  FFill.BeginFill(Sl('done'), 1, 0);
  FFill.BeginFill(Sl('done'), 2, 0);
  FFill.Complete(Sl('done'));
  { one fill that failed, with one waiter }
  FFill.BeginFill(Sl('failed'), 1, 0);
  FFill.BeginFill(Sl('failed'), 2, 0);
  FFill.Fail(Sl('failed'));
  { one fill with a waiter that expired }
  FFill.BeginFill(Sl('expired'), 1, FNow + 5000);
  FFill.BeginFill(Sl('expired'), 2, FNow + 10);
  Inc(FNow, 50);
  FFill.Expire;
  { one waiter abandoned }
  FFill.BeginFill(Sl('abandoned'), 1, 0);
  FFill.BeginFill(Sl('abandoned'), 2, 0);
  FFill.Abandon(2);
  FFill.Complete(Sl('abandoned'));

  AssertEquals('fills started', 4, FFill.Stats.FillsStarted);
  AssertEquals('fills completed', 2, FFill.Stats.FillsCompleted);
  AssertEquals('fills failed', 1, FFill.Stats.FillsFailed);
  AssertEquals('fills expired', 0, FFill.Stats.FillsExpired);
  { FOUR, not five: each fill took exactly one waiter. }
  AssertEquals('waiters joined', 4, FFill.Stats.WaitersJoined);
  { Two: the one the Completed fill answered, and the one Fail told. The
    expired waiter is counted separately, and the abandoned one never got an
    answer at all. }
  AssertEquals('waiters answered', 2, FFill.Stats.WaitersAnswered);
  AssertEquals('waiters expired', 1, FFill.Stats.WaitersExpired);
  AssertEquals('waiters abandoned', 1, FFill.Stats.WaitersAbandoned);
  AssertEquals('refusals', 0, FFill.Stats.Refusals);
end;

{ --- re-entrancy ----------------------------------------------------------- }

procedure TCacheFillTest.AWakeHandlerMayReEnterTheGate;
begin
  { Two keys in flight; completing the first wakes a handler that completes the
    second. The gate is consistent before any wake fires, so this must work -
    and the second fill must NOT be double-closed. }
  FFill.BeginFill(Sl('first'), 1, 0);
  FFill.BeginFill(Sl('first'), 2, 0);
  FFill.BeginFill(Sl('second'), 3, 0);
  FFill.BeginFill(Sl('second'), 4, 0);
  ResetWakes;
  { The wake for the FIRST key triggers a Complete of the SECOND key. }
  FReenterOnKey := 'first';
  FReenterKey := 'second';
  FReenterHits := 0;
  AssertEquals('the first fill answers its waiter', 1,
    FFill.Complete(Sl('first')));
  AssertEquals('the handler re-entered once', 1, FReenterHits);
  { The nested Complete answers slot 4 and shares the same wake list. }
  AssertEquals('two wakes in total', 2, WakeCount);
  AssertEquals('one fill left open', 0, FFill.OpenFills);
  AssertFalse('first closed', FFill.InFlight(Sl('first')));
  AssertFalse('second closed by the re-entrant call', FFill.InFlight(Sl('second')));
end;

{ --- lifetime -------------------------------------------------------------- }

procedure TCacheFillTest.DestroyWithOpenFillsIsLeakClean;
var
  Cfg: TCacheFillConfig;
  G: TCacheFill;
begin
  Cfg := Default(TCacheFillConfig);
  Cfg.DeadlineMs := 500;
  Cfg.Wake := Wake;
  G := TCacheFill.Create(Cfg, Now);
  G.BeginFill(Sl('open-one'), 1, 0);
  G.BeginFill(Sl('open-one'), 2, 0);
  G.BeginFill(Sl('open-two'), 3, 0);
  G.BeginFill(Sl('open-two'), 4, 0);
  G.Free;
  { The leak gate is the assertion; reaching here with no exception is the
    other half - a dangling key copy would crash on free. }
  AssertTrue('freed with open fills', True);
end;

{ --- the store pairing ----------------------------------------------------- }

procedure TCacheFillTest.TheLeaderStoresTheValueAndTheWaiterReadsItFromTheStore;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  V: TSlice;
  Key: AnsiString;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  try
    Key := 'page:42';
    { MISS: nobody has it, and the gate makes this caller the leader. }
    AssertFalse('the cache misses', Store.Get(Sl(Key), V));
    AssertEquals('leader', Ord(cfLeader), Ord(FFill.BeginFill(Sl(Key), 1, 0)));
    { A second caller misses too - and waits rather than producing. }
    AssertFalse('the cache still misses', Store.Get(Sl(Key), V));
    AssertEquals('waiter', Ord(cfWaiter), Ord(FFill.BeginFill(Sl(Key), 2, 0)));
    { THE LEADER produces, stores, and completes. The gate never saw the value. }
    AssertEquals('stored', Ord(srOk),
      Ord(Store.SetValue(Sl(Key), Sl('<html>'), 0, False, False)));
    AssertEquals('one waiter answered', 1, FFill.Complete(Sl(Key)));
    { THE WAITER now reads the value out of the store like any other reader. }
    AssertTrue('the waiter reads the filled value', Store.Get(Sl(Key), V));
    AssertEquals('the bytes the leader wrote', AnsiString('<html>'),
      SliceText(V));
  finally
    Store.Free;
  end;
end;

initialization
  RegisterTest(TCacheFillTest);
end.
