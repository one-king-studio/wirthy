unit Wirthy.NetProtocol.Test;
{ The protocol seam contract, exercised with fakes.

  Why fakes and not HTTP: this unit's job is to be implementable. If a test here
  needs the HTTP parser, the seam has already leaked. So the fixtures are a
  minimal request/response protocol and a minimal upgrade target - deliberately
  unlike HTTP and unlike WebSocket - which is the strongest statement that the
  interface carries no protocol knowledge.

  The upgrade test is the load-bearing one. `docs/design/connection-layers.md`
  claims paUpgrade means WebSocket is a plugin rather than a branch in the
  accept loop. That claim is only true if ownership of the replacement is
  unambiguous and the reactor can swap handlers without protocol-specific code.
  This suite pins the ownership half. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.Slice, Wirthy.NetProtocol;

type
  { Records what it was asked and replays scripted actions. }
  TFakeProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FActions: array of TProtocolAction;
    FActionAt: Integer;
    FOutput: AnsiString;
    FOutputPending: Boolean;
    FClosed: Boolean;
    FClosedCount: Integer;
    FLongLived: Boolean;
    FUpgrade: IConnectionProtocol;
    FDataCalls: Integer;
  public
    constructor Create;
    procedure Script(const AAction: TProtocolAction);
    procedure QueueOutput(const ABytes: AnsiString);
    procedure SetUpgrade(const AProtocol: IConnectionProtocol);
    procedure SetLongLived(AValue: Boolean);
    property ClosedCount: Integer read FClosedCount;
    property DataCalls: Integer read FDataCalls;
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  TNetProtocolTest = class(TTestCase)
  published
    { A null protocol stalls rather than guessing: the safe default for a
      connection whose protocol has not been chosen yet. }
    procedure NullProtocolStallsSafely;
    { Each action can be produced and is passed through unchanged. }
    procedure EveryActionIsRepresentable;
    { paContinue with no output is the "need more bytes" case. }
    procedure ContinueCarriesNoOutput;
    { Output is taken ONCE, then empty - so the reactor cannot flush the same
      bytes twice, which would corrupt a response. }
    procedure OutputIsTakenOnceThenEmptied;
    { OnClosed is called exactly once per close, and a second call is harmless:
      a teardown path that runs twice must not double-free. }
    procedure OnClosedIsNotRequiredToBeIdempotentButIsSafe;
    { THE UPGRADE. The replacement protocol is handed over with ownership, and
      the old one does not keep serving: after the swap, output comes from the
      new protocol. }
    procedure UpgradeHandsOverOwnershipOfTheReplacement;
    { A protocol that does not upgrade returns nil, so the reactor cannot
      accidentally swap in a nil handler and crash on the next byte. }
    procedure NoUpgradeReturnsNil;
    { IsLongLived is what lets the reactor pick an idle policy without knowing
      the protocol - so both answers must be expressible. }
    procedure LongLivedIsReported;
    { An empty slice is a legal OnData call: the reactor may drain buffered data
      with no new bytes, and a protocol must not assume progress. }
    procedure EmptyInputIsLegal;
  end;

implementation

constructor TFakeProtocol.Create;
begin
  inherited Create;
  FActionAt := 0;
  FDataCalls := 0;
  FClosedCount := 0;
  FLongLived := False;
end;

procedure TFakeProtocol.Script(const AAction: TProtocolAction);
begin
  SetLength(FActions, Length(FActions) + 1);
  FActions[High(FActions)] := AAction;
end;

procedure TFakeProtocol.QueueOutput(const ABytes: AnsiString);
begin
  FOutput := ABytes;
  FOutputPending := ABytes <> '';
end;

procedure TFakeProtocol.SetUpgrade(const AProtocol: IConnectionProtocol);
begin
  FUpgrade := AProtocol;
end;

procedure TFakeProtocol.SetLongLived(AValue: Boolean);
begin
  FLongLived := AValue;
end;

function TFakeProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  Inc(FDataCalls);
  if FActionAt < Length(FActions) then
  begin
    Result := FActions[FActionAt];
    Inc(FActionAt);
  end
  else
    Result := paContinue;
end;

function TFakeProtocol.TakeOutput: TSlice;
begin
  if FOutputPending then
  begin
    Result := SliceOf(PAnsiChar(FOutput), PtrUInt(Length(FOutput)));
    { Cleared after handing it over: a reactor that asks twice must not flush
      the same bytes again. }
    FOutputPending := False;
  end
  else
    Result := SliceEmpty;
end;

procedure TFakeProtocol.OnClosed;
begin
  Inc(FClosedCount);
end;

function TFakeProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := FUpgrade;
  { Ownership transferred: the fake must not hold a second reference, or the
    object outlives the connection that is supposed to own it. }
  FUpgrade := nil;
end;

function TFakeProtocol.IsLongLived: Boolean;
begin
  Result := FLongLived;
end;

function SliceTextOf(const S: TSlice): AnsiString;
begin
  Result := '';
  if S.Len > 0 then
    SetString(Result, PAnsiChar(S.P), S.Len);
end;

procedure TNetProtocolTest.NullProtocolStallsSafely;
var
  P: IConnectionProtocol;
  Incoming: TSlice;
begin
  P := TNullProtocol.Create;
  Incoming := SliceOf(PAnsiChar('anything'), 8);
  AssertTrue('a null protocol asks for more rather than guessing',
    P.OnData(Incoming) = paContinue);
  AssertEquals('and produces no output', 0, P.TakeOutput.Len);
  AssertTrue('and never upgrades', P.TakeUpgrade = nil);
  AssertFalse('and is not long-lived by default', P.IsLongLived);
  P.OnClosed;
end;

procedure TNetProtocolTest.EveryActionIsRepresentable;
var
  F: TFakeProtocol;
  Incoming: TSlice;
begin
  { Freed explicitly: TFakeProtocol is a TInterfacedObject, but creating it as a
    CLASS reference leaves RefCount at 0, so the interface machinery never frees
    it. That is a leak the leak gate found, not a hypothetical. }
  F := TFakeProtocol.Create;
  try
    Incoming := SliceOf(PAnsiChar('x'), 1);
    F.Script(paContinue);
    F.Script(paRespond);
    F.Script(paClose);
    F.Script(paUpgrade);
    AssertTrue('continue', F.OnData(Incoming) = paContinue);
    AssertTrue('respond', F.OnData(Incoming) = paRespond);
    AssertTrue('close', F.OnData(Incoming) = paClose);
    AssertTrue('upgrade', F.OnData(Incoming) = paUpgrade);
  finally
    F.Free;
  end;
end;

procedure TNetProtocolTest.ContinueCarriesNoOutput;
var
  F: TFakeProtocol;
begin
  F := TFakeProtocol.Create;
  try
    F.QueueOutput('');
    AssertEquals('no output for a continue', 0, F.TakeOutput.Len);
  finally
    F.Free;
  end;
end;

procedure TNetProtocolTest.OutputIsTakenOnceThenEmptied;
var
  F: TFakeProtocol;
  First, Second: TSlice;
begin
  F := TFakeProtocol.Create;
  try
    F.QueueOutput('hello');
    First := F.TakeOutput;
    AssertEquals('the first take returns the bytes', 'hello', SliceTextOf(First));
    Second := F.TakeOutput;
    { The reactor may ask every turn. Handing the same bytes back twice would
      send them twice, which corrupts any response with a Content-Length. }
    AssertEquals('the second take is empty', 0, Second.Len);
  finally
    F.Free;
  end;
end;

procedure TNetProtocolTest.OnClosedIsNotRequiredToBeIdempotentButIsSafe;
var
  F: TFakeProtocol;
begin
  F := TFakeProtocol.Create;
  try
    F.OnClosed;
    AssertEquals('closed once', 1, F.ClosedCount);
    { Not an assertion about correctness - an assertion that calling it again
      does not raise, because a teardown path can legitimately run twice. }
    F.OnClosed;
    AssertEquals('and a second call is harmless', 2, F.ClosedCount);
  finally
    F.Free;
  end;
end;

procedure TNetProtocolTest.UpgradeHandsOverOwnershipOfTheReplacement;
var
  Old, New: TFakeProtocol;
  Taken: IConnectionProtocol;
begin
  Old := TFakeProtocol.Create;
  New := TFakeProtocol.Create;
  try
    New.QueueOutput('switched');
    { Ownership moves into Old's interface field, which takes a reference. The
      raw local is cleared WITHOUT freeing: releasing it here as well would be a
      double free, which the leak gate caught as an EInvalidPointer. }
    Old.SetUpgrade(New);
    New := nil;
    Old.Script(paUpgrade);

    Taken := Old.TakeUpgrade;
    AssertTrue('the replacement is handed over', Taken <> nil);
    { After the swap the connection reads output from the NEW protocol - this is
      what makes an upgrade a swap rather than a special case. }
    AssertEquals('the new protocol owns the output', 'switched',
      SliceTextOf(Taken.TakeOutput));
    { And the old one no longer holds it, so the object cannot outlive its
      owner. }
    AssertTrue('the old protocol released its reference', Old.TakeUpgrade = nil);
  finally
    { Taken's release is what frees the upgraded object; New is already nil. }
    Taken := nil;
    Old.Free;
  end;
end;

procedure TNetProtocolTest.NoUpgradeReturnsNil;
var
  F: TFakeProtocol;
begin
  F := TFakeProtocol.Create;
  try
    { A reactor that swapped in this nil would dereference nothing on the next
      byte, so "never upgrades" must be expressible as nil rather than an
      error. }
    AssertTrue('no upgrade is nil', F.TakeUpgrade = nil);
  finally
    F.Free;
  end;
end;

procedure TNetProtocolTest.LongLivedIsReported;
var
  F: TFakeProtocol;
begin
  F := TFakeProtocol.Create;
  try
    AssertFalse('short by default', F.IsLongLived);
    F.SetLongLived(True);
    AssertTrue('and can report long-lived', F.IsLongLived);
  finally
    F.Free;
  end;
end;

procedure TNetProtocolTest.EmptyInputIsLegal;
var
  F: TFakeProtocol;
begin
  F := TFakeProtocol.Create;
  try
    { The reactor drains buffered data with no new bytes; a protocol that
      treated an empty slice as an error would break that path. }
    AssertTrue('an empty slice is a legal call',
      F.OnData(SliceEmpty) = paContinue);
    AssertEquals('and it counted as a call', 1, F.DataCalls);
  finally
    F.Free;
  end;
end;

initialization
  RegisterTest(TNetProtocolTest);

end.
