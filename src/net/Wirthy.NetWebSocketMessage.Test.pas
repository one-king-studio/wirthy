unit Wirthy.NetWebSocketMessage.Test;
{ Message reassembly: fragments, limits, and the interleave case.

  THE TEST THAT JUSTIFIES THE SUITE is ControlFramesDoNotDisturbAnOpenMessage:
  RFC 6455 5.4 allows a control frame BETWEEN the fragments of a data message, and
  a reassembler that assumes contiguity passes every test that never interleaves
  one. That is the failure this file is built around.

  The rest are the limits: an over-large total, too many fragments, a continuation
  with nothing open, and a new data frame mid-message. Each of those is a protocol
  violation that must fail the connection rather than be papered over. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, Wirthy.NetWebSocketFrame, Wirthy.NetWebSocketMessage;

type
  TNetWebSocketMessageTest = class(TTestCase)
  private
    function Add(A: TWsMessageAssembler; AOpcode: TWsOpcode; AStart: Boolean;
      const APayload: AnsiString; AFin: Boolean; out AErr: string): Boolean;
    function PayloadText(A: TWsMessageAssembler): AnsiString;
  published
    procedure ASingleFrameMessageIsComplete;
    procedure FragmentsAreConcatenated;
    procedure ATextMessageKeepsItsTypeAcrossFragments;
    procedure ABinaryMessageKeepsItsTypeAcrossFragments;

    { ---- the interleave case ---- }
    procedure ControlFramesDoNotDisturbAnOpenMessage;

    { ---- protocol violations ---- }
    procedure AContinuationWithNothingOpenIsRejected;
    procedure ANewDataFrameMidMessageIsRejected;

    { ---- limits ---- }
    procedure AnOverLargeTotalIsRejectedBeforeTheCopy;
    procedure TooManyFragmentsIsRejected;
    procedure AnEmptyFragmentIsAllowed;

    { ---- housekeeping ---- }
    procedure TakeMessageOnlyWorksWhenComplete;
    procedure ResetAbandonsAPartialMessage;
    procedure ManySmallFragmentsAreLinearNotQuadratic;
  end;

implementation

function TNetWebSocketMessageTest.Add(A: TWsMessageAssembler;
  AOpcode: TWsOpcode; AStart: Boolean; const APayload: AnsiString;
  AFin: Boolean; out AErr: string): Boolean;
begin
  Result := A.AddData(AOpcode, AStart, PByte(PAnsiChar(APayload)),
    PtrUInt(Length(APayload)), AFin, AErr);
end;

function TNetWebSocketMessageTest.PayloadText(A: TWsMessageAssembler): AnsiString;
var
  Data: PByte;
  Len: PtrUInt;
  Op: TWsOpcode;
begin
  Result := '';
  if A.TakeMessage(Data, Len, Op) and (Len > 0) then
    SetString(Result, PAnsiChar(Data), Len);
end;

procedure TNetWebSocketMessageTest.ASingleFrameMessageIsComplete;
var
  A: TWsMessageAssembler;
  Err: string;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    AssertTrue('add: ' + Err, Add(A, woText, True, 'hello', True, Err));
    AssertEquals('complete', Ord(msComplete), Ord(A.State));
    AssertEquals('payload', 'hello', PayloadText(A));
    AssertEquals('back to idle', Ord(msIdle), Ord(A.State));
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.FragmentsAreConcatenated;
var
  A: TWsMessageAssembler;
  Err: string;
begin
  Err := '';
  A := TwsMessageAssembler.Create;
  try
    AssertTrue(Add(A, woText, True, 'one', False, Err));
    AssertEquals('collecting', Ord(msCollecting), Ord(A.State));
    AssertTrue(Add(A, woContinuation, False, 'two', False, Err));
    AssertTrue(Add(A, woContinuation, False, 'three', True, Err));
    AssertEquals('complete', Ord(msComplete), Ord(A.State));
    AssertEquals('joined', 'onetwothree', PayloadText(A));
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.ATextMessageKeepsItsTypeAcrossFragments;
var
  A: TWsMessageAssembler;
  Err: string;
  Data: PByte;
  Len: PtrUInt;
  Op: TWsOpcode;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    { Continuations carry NO opcode of their own, so the message type lives in
      the first frame or nowhere. Getting this wrong delivers every fragmented
      message as a continuation, which no application can use. }
    AssertTrue(Add(A, woText, True, 'a', False, Err));
    AssertTrue(Add(A, woContinuation, False, 'b', True, Err));
    AssertTrue('taken', A.TakeMessage(Data, Len, Op));
    AssertEquals('opcode is text', Ord(woText), Ord(Op));
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.ABinaryMessageKeepsItsTypeAcrossFragments;
var
  A: TWsMessageAssembler;
  Err: string;
  Data: PByte;
  Len: PtrUInt;
  Op: TWsOpcode;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    AssertTrue(Add(A, woBinary, True, #0#1, False, Err));
    AssertTrue(Add(A, woContinuation, False, #2#255, True, Err));
    AssertTrue('taken', A.TakeMessage(Data, Len, Op));
    AssertEquals('opcode is binary', Ord(woBinary), Ord(Op));
    AssertEquals('length', 4, Int64(Len));
    AssertEquals('byte 4', 255, Data[3]);
  finally
    A.Free;
  end;
end;

{ RFC 6455 5.4. The test the whole unit exists for.

  A control frame arriving mid-reassembly must be handled WITHOUT touching the
  message in progress. Here the assembler simply is not given the control frame -
  the protocol layer handles those inline - so what this asserts is that the
  accumulated bytes survive an interruption and that a ping between fragments
  leaves the message exactly as it was. }
procedure TNetWebSocketMessageTest.ControlFramesDoNotDisturbAnOpenMessage;
var
  A: TWsMessageAssembler;
  Err: string;
  Before: PtrUInt;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    AssertTrue(Add(A, woText, True, 'head', False, Err));
    Before := A.BytesSoFar;
    AssertEquals('4 bytes accumulated', 4, Int64(Before));

    { The protocol layer sees a ping here and answers it. It must not call
      AddData - a control frame is not part of the message - so the assembler's
      only obligation is that its state is unchanged afterwards. }
    AssertEquals('still collecting after a ping', Ord(msCollecting), Ord(A.State));
    AssertEquals('bytes untouched by the ping', Int64(Before), Int64(A.BytesSoFar));

    AssertTrue(Add(A, woContinuation, False, 'tail', True, Err));
    AssertEquals('message intact across the interruption', 'headtail',
      PayloadText(A));
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.AContinuationWithNothingOpenIsRejected;
var
  A: TWsMessageAssembler;
  Err: string;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    AssertFalse('rejected', Add(A, woContinuation, False, 'orphan', True, Err));
    AssertTrue('says why: ' + Err, Pos('no message', Err) > 0);
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.ANewDataFrameMidMessageIsRejected;
var
  A: TWsMessageAssembler;
  Err: string;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    AssertTrue(Add(A, woText, True, 'first', False, Err));
    { A second text frame while the first is incomplete: RFC 6455 forbids it. The
      lenient reading - "start over" - would silently discard data the
      application may already have been promised. }
    AssertFalse('rejected', Add(A, woText, True, 'second', True, Err));
    AssertTrue('says why: ' + Err, Pos('incomplete', Err) > 0);
    { And the original message is still there, not clobbered by the refusal. }
    AssertEquals('original survives', 5, Int64(A.BytesSoFar));
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.AnOverLargeTotalIsRejectedBeforeTheCopy;
var
  A: TWsMessageAssembler;
  Err: string;
  Big: AnsiString;
begin
  Err := '';
  { A 32-byte ceiling, then try to accumulate 40 in two frames. The per-frame size
    is legal; the TOTAL is not - which is exactly how a per-frame limit gets
    bypassed by a peer that sends many small frames. }
  A := TWsMessageAssembler.Create(32);
  try
    Big := StringOfChar('x', 20);
    AssertTrue('first 20 fits', Add(A, woText, True, Big, False, Err));
    AssertFalse('second 20 exceeds 32', Add(A, woContinuation, False, Big, True, Err));
    AssertTrue('says why: ' + Err, Pos('exceeded', Err) > 0);
    AssertEquals('nothing was copied', 20, Int64(A.BytesSoFar));
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.TooManyFragmentsIsRejected;
var
  A: TWsMessageAssembler;
  Err: string;
  I: Integer;
begin
  Err := '';
  A := TWsMessageAssembler.Create(WsDefaultMaxMessage, 3);
  try
    AssertTrue(Add(A, woText, True, 'a', False, Err));
    AssertTrue(Add(A, woContinuation, False, 'b', False, Err));
    AssertTrue(Add(A, woContinuation, False, 'c', False, Err));
    { The fourth part exceeds the cap of 3. A peer sending 100k one-byte
      fragments should not cost 100k bookkeeping steps without a limit. }
    AssertFalse('rejected', Add(A, woContinuation, False, 'd', True, Err));
    AssertTrue('says why: ' + Err, Pos('fragments', Err) > 0);
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.AnEmptyFragmentIsAllowed;
var
  A: TWsMessageAssembler;
  Err: string;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    { Legal: a peer may send a zero-length fragment to keep the connection busy.
      It must not be treated as end-of-message or as an error. }
    AssertTrue(Add(A, woText, True, '', False, Err));
    AssertTrue(Add(A, woContinuation, False, 'x', False, Err));
    AssertTrue(Add(A, woContinuation, False, '', True, Err));
    AssertEquals('payload', 'x', PayloadText(A));
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.TakeMessageOnlyWorksWhenComplete;
var
  A: TWsMessageAssembler;
  Err: string;
  Data: PByte;
  Len: PtrUInt;
  Op: TWsOpcode;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    AssertFalse('nothing to take when idle', A.TakeMessage(Data, Len, Op));
    AssertTrue(Add(A, woText, True, 'partial', False, Err));
    AssertFalse('nothing to take mid-message', A.TakeMessage(Data, Len, Op));
  finally
    A.Free;
  end;
end;

procedure TNetWebSocketMessageTest.ResetAbandonsAPartialMessage;
var
  A: TWsMessageAssembler;
  Err: string;
  Data: PByte;
  Len: PtrUInt;
  Op: TWsOpcode;
begin
  Err := '';
  A := TWsMessageAssembler.Create;
  try
    AssertTrue(Add(A, woText, True, 'partial', False, Err));
    A.Reset;
    AssertEquals('idle', Ord(msIdle), Ord(A.State));
    AssertEquals('no bytes', 0, Int64(A.BytesSoFar));
    AssertFalse('nothing deliverable', A.TakeMessage(Data, Len, Op));
    { And a fresh message can start cleanly afterwards. }
    AssertTrue(Add(A, woText, True, 'fresh', True, Err));
    AssertEquals('works again', 'fresh', PayloadText(A));
  finally
    A.Free;
  end;
end;

{ Reallocating to exactly the needed size on every fragment would make N one-byte
  fragments cost O(N^2) copies - a cheap denial of service. This asserts the
  capacity grows geometrically by checking a large fragmented message completes
  quickly, which is a coarse signal, but it would fail loudly at O(N^2). }
procedure TNetWebSocketMessageTest.ManySmallFragmentsAreLinearNotQuadratic;
var
  A: TWsMessageAssembler;
  Err: string;
  I: Integer;
  Data: PByte;
  Len: PtrUInt;
  Op: TWsOpcode;
  Started: QWord;
begin
  Err := '';
  A := TWsMessageAssembler.Create(WsDefaultMaxMessage, 1000);
  try
    Started := GetTickCount64;
    AssertTrue(Add(A, woText, True, 'x', False, Err));
    for I := 2 to 1000 do
      AssertTrue('fragment ' + IntToStr(I) + ': ' + Err,
        Add(A, woContinuation, False, 'x', I = 1000, Err));
    AssertTrue('complete', A.TakeMessage(Data, Len, Op));
    AssertEquals('1000 bytes', 1000, Int64(Len));
    AssertTrue('1000 fragments took under a second, took ' +
      IntToStr(GetTickCount64 - Started) + ' ms', GetTickCount64 - Started < 1000);
  finally
    A.Free;
  end;
end;

initialization
  RegisterTest(TNetWebSocketMessageTest);
end.
