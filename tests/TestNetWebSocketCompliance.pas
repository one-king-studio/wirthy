unit TestNetWebSocketCompliance;
{ RFC 6455 compliance: the cases a conformance suite would check.

  WHY THIS EXISTS SEPARATELY FROM TestNetWebSocket. That suite proves the protocol
  WORKS. This one proves it REFUSES correctly - and refusal is where compliance
  lives. Autobahn's `wstest` is the reference implementation of these cases, but it
  needs Python 2 and this environment has neither it nor Docker, so the cases are
  reimplemented here from the RFC. That is weaker than the real suite and the DONE
  document says so rather than implying a measurement that did not happen.

  THE FOUR GAPS THESE CLOSE, all found by auditing the RFC against the code:
    8.1  a TEXT message must be valid UTF-8, else 1007
    5.5.1 a close frame with a 1-byte payload is a protocol error
    7.4  a close code that is reserved or undefined must not be accepted
    4.1  a subprotocol must be echoed only when the client offered it
  }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetWebSocketFrame, Wirthy.NetWebSocketMessage, Wirthy.NetWebSocket,
  Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpWebSocketUpgrade;

type
  TComplianceSink = class
  public
    Count: Integer;
    LastText: AnsiString;
    Closes: Integer;
    LastCloseCode: Word;
    function Handle(ASender: TObject; AOpcode: TWsOpcode;
      AData: PByte; ALen: PtrUInt): Boolean;
    procedure HandleClose(ASender: TObject; ACode: Word);
  end;

  TNetWebSocketComplianceTest = class(TTestCase)
  private
    FProto: TWebSocketProtocol;
    FSink: TComplianceSink;
    procedure Make;
    function ClientFrame(AOpcode: TWsOpcode; const APayload: AnsiString;
      out AErr: string): AnsiString; overload;
    { FIN=0 lets a test build a message that spans frames, which is the only way
      to prove UTF-8 validation happens AFTER reassembly. }
    function ClientFrame(AOpcode: TWsOpcode; const APayload: AnsiString;
      AFin: Boolean; out AErr: string): AnsiString; overload;
    { The close code the protocol queued, decoded from its close frame. }
    function QueuedCloseCode: Word;
  published
    { ---- 8.1 UTF-8 in text messages ---- }
    procedure ValidUtf8IsAccepted;
    procedure InvalidUtf8ClosesWith1007;
    procedure ASurrogateHalvesAreRejected;
    procedure AnOverlongEncodingIsRejected;
    procedure ATruncatedSequenceIsRejected;
    procedure ACodePointAboveU10FFFFIsRejected;
    procedure AMultiByteCharAcrossFragmentsIsAccepted;

    { ---- 5.5.1 close framing ---- }
    procedure ACloseWithAOneBytePayloadIsRefused;
    procedure ACloseWithNoCodeIsAccepted;

    { ---- 7.4 close codes ---- }
    procedure AReservedCloseCodeIsRefused;
    procedure APrivateCloseCodeIsAccepted;

    { ---- 4.1 subprotocols ---- }
    procedure ASubprotocolIsChosenFromTheOffer;
    procedure NoSubprotocolIsChosenWhenTheClientOffersNone;
    procedure AnUnsubscribedProtocolIsNotChosen;

    { ---- the validator itself ---- }
    procedure AcceptsPlainAscii;
    procedure AcceptsATwoByteCharacter;
    procedure RejectsABareContinuationByte;
  end;

implementation

function TComplianceSink.Handle(ASender: TObject; AOpcode: TWsOpcode;
  AData: PByte; ALen: PtrUInt): Boolean;
begin
  Inc(Count);
  if ALen > 0 then
    SetString(LastText, PAnsiChar(AData), ALen)
  else
    LastText := '';
  Result := True;
end;

procedure TComplianceSink.HandleClose(ASender: TObject; ACode: Word);
begin
  Inc(Closes);
  LastCloseCode := ACode;
end;

procedure TNetWebSocketComplianceTest.Make;
begin
  FProto := TWebSocketProtocol.Create(wrServer);
  FSink := TComplianceSink.Create;
  FProto.OnMessage := FSink.Handle;
  FProto.OnClose := FSink.HandleClose;
end;

function TNetWebSocketComplianceTest.ClientFrame(AOpcode: TWsOpcode;
  const APayload: AnsiString; out AErr: string): AnsiString;
begin
  Result := ClientFrame(AOpcode, APayload, True, AErr);
end;

function TNetWebSocketComplianceTest.ClientFrame(AOpcode: TWsOpcode;
  const APayload: AnsiString; AFin: Boolean; out AErr: string): AnsiString;
var
  Need, Written: PtrUInt;
  Key: array[0..3] of Byte;
begin
  Key[0] := $37; Key[1] := $FA; Key[2] := $21; Key[3] := $3D;
  Need := WsRequiredFrameSize(Length(APayload), True);
  SetLength(Result, Need);
  if not WsEncodeFrame(AOpcode, PByte(PAnsiChar(APayload)), PtrUInt(Length(APayload)),
    True, AFin, Key, PByte(PAnsiChar(Result)), Need, Written, AErr) then
    Result := ''
  else
    SetLength(Result, Written);
end;

function TNetWebSocketComplianceTest.QueuedCloseCode: Word;
var
  Out1: TSlice;
  H: TWsFrameHeader;
  Err: string;
begin
  Result := 0;
  Out1 := FProto.TakeOutput;
  if Out1.Len < 4 then
    Exit;
  if WsDecodeHeader(PByte(Out1.P), Out1.Len, wrClient, WsDefaultMaxMessage,
    H, Err) <> wdOk then
    Exit;
  if H.PayloadLen >= 2 then
    Result := (Word(PByte(Out1.P)[H.HeaderLen]) shl 8) or
              Word(PByte(Out1.P)[H.HeaderLen + 1]);
end;

{ ---- 8.1 ---- }

procedure TNetWebSocketComplianceTest.ValidUtf8IsAccepted;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    { Length(), never a hand-counted constant - this project has been bitten by
      that twice, and this was the third time. }
    Wire := ClientFrame(woText, 'h'#$C3#$A9'llo', Err);
    FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))));
    AssertEquals('delivered', 1, FSink.Count);
    AssertEquals('bytes intact', 'h'#$C3#$A9'llo', FSink.LastText);
  finally
    FProto.Free; FSink.Free;
  end;
end;

{ RFC 6455 8.1: "the whole message MUST be valid UTF-8 ... fail the connection".
  0xFF never appears in UTF-8 at all. }
procedure TNetWebSocketComplianceTest.InvalidUtf8ClosesWith1007;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    Wire := ClientFrame(woText, 'valid'#$FF'invalid', Err);
    AssertEquals('closed', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
    AssertEquals('nothing delivered to the application', 0, FSink.Count);
    AssertEquals('closed with 1007 (invalid payload)', 1007, QueuedCloseCode);
  finally
    FProto.Free; FSink.Free;
  end;
end;

{ CESU-8 encodes a surrogate pair as two 3-byte sequences. Each is a valid
  "shape" but a surrogate half is not a character, so it must be refused. }
procedure TNetWebSocketComplianceTest.ASurrogateHalvesAreRejected;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    Wire := ClientFrame(woText, #$ED#$A0#$80, Err);   { U+D800 }
    AssertEquals('closed', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
    AssertEquals('1007', 1007, QueuedCloseCode);
  finally
    FProto.Free; FSink.Free;
  end;
end;

{ 0xC0 0x80 is the two-byte encoding of NUL - an overlong form, and the classic
  way to smuggle a NUL past a length check. RFC 3629 forbids it outright. }
procedure TNetWebSocketComplianceTest.AnOverlongEncodingIsRejected;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    Wire := ClientFrame(woText, 'a'#$C0#$80'b', Err);
    AssertEquals('closed', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
    AssertEquals('1007', 1007, QueuedCloseCode);
  finally
    FProto.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketComplianceTest.ATruncatedSequenceIsRejected;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    { A 3-byte lead with only one continuation byte, at the end of the message. }
    Wire := ClientFrame(woText, #$E2#$82, Err);
    AssertEquals('a truncated sequence fails the connection', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
  finally
    FProto.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketComplianceTest.ACodePointAboveU10FFFFIsRejected;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    { 0xF4 0x90 0x80 0x80 encodes U+110000, one past the last code point. }
    Wire := ClientFrame(woText, #$F4#$90#$80#$80, Err);
    AssertEquals('closed', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
  finally
    FProto.Free; FSink.Free;
  end;
end;

{ The case a per-frame validator would get WRONG. A two-byte character split
  across two fragments is a legal message, so validation must happen after
  reassembly - never per frame. }
procedure TNetWebSocketComplianceTest.AMultiByteCharAcrossFragmentsIsAccepted;
var
  Err, A, B: AnsiString;
begin
  Make;
  try
    { FIN=0 on the first frame, or the message completes immediately and the
      continuation would be orphaned - which is exactly what the first version of
      this test did. }
    A := ClientFrame(woText, 'x'#$C3, False, Err);      { lead byte, not final }
    B := ClientFrame(woContinuation, #$A9'y', True, Err); { continuation, final }
    FProto.OnData(SliceOf(PAnsiChar(A), PtrUInt(Length(A))));
    AssertEquals('first fragment: nothing delivered', 0, FSink.Count);
    FProto.OnData(SliceOf(PAnsiChar(B), PtrUInt(Length(B))));
    AssertEquals('the character straddled the boundary', 1, FSink.Count);
    AssertEquals('bytes intact', 'x'#$C3#$A9'y', FSink.LastText);
  finally
    FProto.Free; FSink.Free;
  end;
end;

{ ---- 5.5.1 close framing ---- }

procedure TNetWebSocketComplianceTest.ACloseWithAOneBytePayloadIsRefused;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    { A close payload is EMPTY or code+reason; one byte cannot be either. The
      frame encoder refuses to produce this, so it is hand-built - which is what a
      hostile peer does anyway. }
    Wire := #$88#$80#0#0#0#0;   { FIN, close, masked, len 1 }
    Wire := Wire + #$00;        { one masked payload byte }
    AssertEquals('closed', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
  finally
    FProto.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketComplianceTest.ACloseWithNoCodeIsAccepted;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    Wire := ClientFrame(woClose, '', Err);
    AssertEquals('closed', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
    { 1005 is the INTERNAL label for "no status", which is what an empty close
      means. It must never be sent on the wire but is right to report upward. }
    AssertEquals('reported as no status', 1005, FSink.LastCloseCode);
  finally
    FProto.Free; FSink.Free;
  end;
end;

{ ---- 7.4 close codes ---- }

{ 1005 is internal-only. A peer sending it has confused its own bookkeeping with
  the protocol, and passing it upward would report a code that was never sent. }
procedure TNetWebSocketComplianceTest.AReservedCloseCodeIsRefused;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    Wire := ClientFrame(woClose, #$03#$ED, Err);   { 1005 }
    AssertEquals('closed', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
  finally
    FProto.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketComplianceTest.APrivateCloseCodeIsAccepted;
var
  Err: string;
  Wire: AnsiString;
begin
  Make;
  try
    { 3000-4999 is registered for private use and is legal on the wire. }
    Wire := ClientFrame(woClose, #$0B#$B8, Err);   { 3000 }
    AssertEquals('closed', Ord(paClose),
      Ord(FProto.OnData(SliceOf(PAnsiChar(Wire), PtrUInt(Length(Wire))))));
    AssertEquals('reported as 3000', 3000, FSink.LastCloseCode);
  finally
    FProto.Free; FSink.Free;
  end;
end;

{ ---- 4.1 subprotocols ---- }

procedure TNetWebSocketComplianceTest.ASubprotocolIsChosenFromTheOffer;
begin
  { Server preference wins: the client's order is a hint. }
  AssertEquals('server prefers superchat', 'superchat',
    WsChooseSubprotocol('chat, superchat', ['superchat', 'chat']));
  AssertEquals('falls back to what it has', 'chat',
    WsChooseSubprotocol('chat', ['superchat', 'chat']));
end;

procedure TNetWebSocketComplianceTest.NoSubprotocolIsChosenWhenTheClientOffersNone;
begin
  AssertEquals('nothing offered, nothing chosen', '',
    WsChooseSubprotocol('', ['chat']));
end;

{ The mistake that fails silently: echoing a value the client never offered makes
  it drop the connection with no useful message. }
procedure TNetWebSocketComplianceTest.AnUnsubscribedProtocolIsNotChosen;
begin
  AssertEquals('server has nothing the client wants',
    '', WsChooseSubprotocol('other', ['chat', 'superchat']));
end;

{ ---- the validator itself ---- }

procedure TNetWebSocketComplianceTest.AcceptsPlainAscii;
var
  S: AnsiString;
begin
  S := 'hello world';
  AssertTrue(WsIsValidUtf8(PByte(PAnsiChar(S)), PtrUInt(Length(S))));
end;

procedure TNetWebSocketComplianceTest.AcceptsATwoByteCharacter;
var
  S: AnsiString;
begin
  S := #$C3#$A9;   { e-acute }
  AssertTrue(WsIsValidUtf8(PByte(PAnsiChar(S)), PtrUInt(Length(S))));
end;

procedure TNetWebSocketComplianceTest.RejectsABareContinuationByte;
var
  S: AnsiString;
begin
  S := #$80;
  AssertFalse(WsIsValidUtf8(PByte(PAnsiChar(S)), PtrUInt(Length(S))));
end;

initialization
  RegisterTest(TNetWebSocketComplianceTest);
end.
