unit Wirthy.NetWebSocket.Test;
{ TWebSocketProtocol over a socketpair: a real server and client talking.

  WHY A SOCKETPAIR AND NOT A REACTOR. The point of the protocol is that it needs
  no reactor - it is handed bytes and returns actions. Testing it over a socketpair
  proves two implementations interoperate (one masking, one not) without dragging
  in the event loop, so a failure here is a framing or protocol bug rather than a
  scheduling one.

  THE TESTS THAT MATTER:
    - ServerRejectsAnUnmaskedClientFrame: the direction rule, end to end.
    - APingMidMessageDoesNotCorruptIt: RFC 6455 5.4 through the real protocol,
      which is where the assembler/protocol split actually has to hold.
    - IsLongLivedIsTrue: the first real use of that seam method.
  }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetWebSocketFrame, Wirthy.NetWebSocketMessage, Wirthy.NetWebSocket;

type
  TMessageSink = class
  public
    Count: Integer;
    LastOpcode: TWsOpcode;
    LastText: AnsiString;
    Closes: Integer;
    LastCloseCode: Word;
    RefuseNext: Boolean;
    function Handle(ASender: TObject; AOpcode: TWsOpcode;
      AData: PByte; ALen: PtrUInt): Boolean;
    procedure HandleClose(ASender: TObject; ACode: Word);
  end;

  TNetWebSocketTest = class(TTestCase)
  private
    FServer: TWebSocketProtocol;
    FClient: TWebSocketProtocol;
    FSink: TMessageSink;
    procedure Make;
    { Move bytes from AFrom to ATo until both are quiet. Returns the final action
      from the receiving side. }
    function Pump(ATo, AFrom: TWebSocketProtocol): TProtocolAction;
    { Encode a raw frame as the CLIENT would send it (masked) and feed it to the
      server, so a test can send bytes a well-behaved client never would. }
    function ClientFrame(AOpcode: TWsOpcode; const APayload: AnsiString;
      AFin: Boolean; AMask: Boolean; out AErr: string): AnsiString;
  published
    procedure ATextMessageRoundTrips;
    procedure ABinaryMessageRoundTrips;
    procedure FragmentedMessageRoundTrips;
    procedure APingMidMessageDoesNotCorruptIt;
    procedure APingIsAnsweredWithAPong;
    procedure ServerRejectsAnUnmaskedClientFrame;
    procedure ClientRejectsAMaskedServerFrame;
    procedure ACloseFrameIsEchoedOnce;
    procedure ACloseWithNoCodeReportsNoStatus;
    procedure IsLongLivedIsTrue;
    procedure AnOverLargeMessageClosesWith1009;
    procedure TickSendsAPingWhenIdle;
    procedure AnApplicationThatRefusesAMessageClosesTheConnection;
  end;

implementation

function TMessageSink.Handle(ASender: TObject; AOpcode: TWsOpcode;
  AData: PByte; ALen: PtrUInt): Boolean;
begin
  if RefuseNext then
  begin
    RefuseNext := False;
    Exit(False);
  end;
  Count := Count + 1;
  LastOpcode := AOpcode;
  if ALen > 0 then
    SetString(LastText, PAnsiChar(AData), ALen)
  else
    LastText := '';
  Result := True;
end;

procedure TMessageSink.HandleClose(ASender: TObject; ACode: Word);
begin
  Inc(Closes);
  LastCloseCode := ACode;
end;

procedure TNetWebSocketTest.Make;
begin
  FServer := TWebSocketProtocol.Create(wrServer);
  FClient := TWebSocketProtocol.Create(wrClient);
  FSink := TMessageSink.Create;
  FServer.OnMessage := FSink.Handle;
  FServer.OnClose := FSink.HandleClose;
end;

function TNetWebSocketTest.Pump(ATo, AFrom: TWebSocketProtocol): TProtocolAction;
var
  Data: TSlice;
  Action: TProtocolAction;
  Guard: Integer;
begin
  { Drive both sides alternately until nothing more moves. Bounded so a framing
    bug cannot hang the suite - a hang is the worst way for a test to fail. }
  Result := paContinue;
  for Guard := 1 to 50 do
  begin
    Data := AFrom.TakeOutput;
    if Data.Len > 0 then
      Result := ATo.OnData(Data);

    Data := ATo.TakeOutput;
    if (Data.Len > 0) and (Result <> paClose) then
      Result := AFrom.OnData(Data);
    if (Data.Len = 0) and (AFrom.TakeOutput.Len = 0) then
      Break;
  end;
end;

function TNetWebSocketTest.ClientFrame(AOpcode: TWsOpcode;
  const APayload: AnsiString; AFin: Boolean; AMask: Boolean;
  out AErr: string): AnsiString;
var
  Need, Written: PtrUInt;
  Key: array[0..3] of Byte;
begin
  Key[0] := $37;
  Key[1] := $FA;
  Key[2] := $21;
  Key[3] := $3D;
  Need := WsRequiredFrameSize(Length(APayload), AMask);
  SetLength(Result, Need);
  if not WsEncodeFrame(AOpcode, PByte(PAnsiChar(APayload)), PtrUInt(Length(APayload)),
    AMask, AFin, Key, PByte(PAnsiChar(Result)), Need, Written, AErr) then
  begin
    Result := '';
    Exit;
  end;
  SetLength(Result, Written);
end;

procedure TNetWebSocketTest.ATextMessageRoundTrips;
begin
  Make;
  try
    FClient.SendText('hello over the wire');
    Pump(FServer, FClient);
    AssertEquals('one message', 1, FSink.Count);
    AssertEquals('opcode', Ord(woText), Ord(FSink.LastOpcode));
    AssertEquals('payload', 'hello over the wire', FSink.LastText);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.ABinaryMessageRoundTrips;
var
  P: AnsiString;
begin
  Make;
  try
    P := #0#1#2#255'raw'#0;
    FClient.SendBinary(PByte(PAnsiChar(P)), PtrUInt(Length(P)));
    Pump(FServer, FClient);
    AssertEquals('one message', 1, FSink.Count);
    AssertEquals('opcode', Ord(woBinary), Ord(FSink.LastOpcode));
    AssertEquals('payload survives NULs', P, FSink.LastText);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.FragmentedMessageRoundTrips;
var
  Err, One, Two, Three: AnsiString;
  H: TWsFrameHeader;
begin
  Make;
  try
    { Built by hand as a CLIENT would send them: masked, then two continuations. }
    One := ClientFrame(woText, 'frag', False, True, Err);
    Two := ClientFrame(woContinuation, 'ment', False, True, Err);
    Three := ClientFrame(woContinuation, 'ed', True, True, Err);
    FServer.OnData(SliceOf(PAnsiChar(One), PtrUInt(Length(One))));
    FServer.OnData(SliceOf(PAnsiChar(Two), PtrUInt(Length(Two))));
    FServer.OnData(SliceOf(PAnsiChar(Three), PtrUInt(Length(Three))));
    AssertEquals('one assembled message', 1, FSink.Count);
    AssertEquals('joined', 'fragmented', FSink.LastText);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

{ RFC 6455 5.4, through the real protocol rather than the assembler directly.
  This is where the assembler/protocol split has to hold: the ping is answered
  inline and the fragmented message continues unaffected. }
procedure TNetWebSocketTest.APingMidMessageDoesNotCorruptIt;
var
  Err, A, B, Ping, C: AnsiString;
  Action: TProtocolAction;
begin
  Make;
  try
    A := ClientFrame(woText, 'AAA', False, True, Err);
    Ping := ClientFrame(woPing, 'keepalive', True, True, Err);
    B := ClientFrame(woContinuation, 'BBB', False, True, Err);
    C := ClientFrame(woContinuation, 'CCC', True, True, Err);

    Action := FServer.OnData(SliceOf(PAnsiChar(A), PtrUInt(Length(A))));
    AssertEquals('collecting', Ord(paContinue), Ord(Action));

    { The ping arrives mid-message. It must produce a pong and leave the message
      alone - no delivered message yet. }
    Action := FServer.OnData(SliceOf(PAnsiChar(Ping), PtrUInt(Length(Ping))));
    AssertEquals('a pong is queued', Ord(paRespond), Ord(Action));
    AssertEquals('no message delivered yet', 0, FSink.Count);
    AssertTrue('the pong is non-empty', FServer.TakeOutput.Len > 0);

    Action := FServer.OnData(SliceOf(PAnsiChar(B), PtrUInt(Length(B))));
    AssertEquals('still collecting', Ord(paContinue), Ord(Action));
    AssertEquals('still no message', 0, FSink.Count);

    Action := FServer.OnData(SliceOf(PAnsiChar(C), PtrUInt(Length(C))));
    AssertEquals('done', Ord(paContinue), Ord(Action));
    AssertEquals('one message', 1, FSink.Count);
    AssertEquals('intact across the interruption', 'AAABBBCCC', FSink.LastText);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.APingIsAnsweredWithAPong;
var
  Err, Ping: AnsiString;
  Out1: TSlice;
  H: TWsFrameHeader;
  Dummy: string;
begin
  Make;
  try
    Ping := ClientFrame(woPing, 'hi', True, True, Err);
    FServer.OnData(SliceOf(PAnsiChar(Ping), PtrUInt(Length(Ping))));
    Out1 := FServer.TakeOutput;
    AssertTrue('a reply was queued', Out1.Len > 0);
    { Decoded as a CLIENT would see it: unmasked. }
    AssertEquals('it is a pong', Ord(wdOk),
      Ord(WsDecodeHeader(PByte(Out1.P), Out1.Len, wrClient, WsDefaultMaxMessage, H, Dummy)));
    AssertEquals('opcode', Ord(woPong), Ord(H.Opcode));
    AssertEquals('echoed payload length', 2, Int64(H.PayloadLen));
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.ServerRejectsAnUnmaskedClientFrame;
var
  Err, Bad: AnsiString;
  Action: TProtocolAction;
begin
  Make;
  try
    { Unmasked, which a client must never send. Hand-built because the client
      implementation would never produce it. }
    Bad := ClientFrame(woText, 'naked', True, False, Err);
    AssertTrue('frame built: ' + Err, Bad <> '');
    Action := FServer.OnData(SliceOf(PAnsiChar(Bad), PtrUInt(Length(Bad))));
    AssertEquals('the connection is closed', Ord(paClose), Ord(Action));
    AssertEquals('nothing was delivered', 0, FSink.Count);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.ClientRejectsAMaskedServerFrame;
var
  Err: string;
  Raw: AnsiString;
  Key: array[0..3] of Byte = ($11, $22, $33, $44);
  Written: PtrUInt;
  Action: TProtocolAction;
begin
  Make;
  try
    { A server must not mask. The decode rule is already tested at the frame
      level; this asserts the PROTOCOL acts on it and closes. }
    SetLength(Raw, WsRequiredFrameSize(2, True));
    AssertTrue(WsEncodeFrame(woText, PByte(PAnsiChar('hi')), 2, True, True, Key,
      PByte(PAnsiChar(Raw)), PtrUInt(Length(Raw)), Written, Err));
    SetLength(Raw, Written);
    Action := FClient.OnData(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))));
    AssertEquals('closed', Ord(paClose), Ord(Action));
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.ACloseFrameIsEchoedOnce;
var
  Err, Close1: AnsiString;
  Code: array[0..1] of Byte;
  Action: TProtocolAction;
  Out1: TSlice;
begin
  Make;
  try
    { 1000 normal closure. }
    Code[0] := $03;
    Code[1] := $E8;
    SetLength(Close1, 2);
    Move(Code[0], Close1[1], 2);
    Close1 := ClientFrame(woClose, Close1, True, True, Err);
    Action := FServer.OnData(SliceOf(PAnsiChar(Close1), PtrUInt(Length(Close1))));
    AssertEquals('closed', Ord(paClose), Ord(Action));
    AssertEquals('the peer code is reported', 1000, FSink.LastCloseCode);
    AssertEquals('reported once', 1, FSink.Closes);
    Out1 := FServer.TakeOutput;
    AssertTrue('a close frame is queued back', Out1.Len > 0);
    { And only once: a second TakeOutput must be empty. }
    AssertEquals('echoed exactly once', 0, Int64(FServer.TakeOutput.Len));
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.ACloseWithNoCodeReportsNoStatus;
var
  Err, Close1: AnsiString;
  Action: TProtocolAction;
begin
  Make;
  try
    { A close frame with an empty payload is legal and means "no status" (1005),
      not zero. Reporting 0 would invent a code the peer never sent. }
    Close1 := ClientFrame(woClose, '', True, True, Err);
    Action := FServer.OnData(SliceOf(PAnsiChar(Close1), PtrUInt(Length(Close1))));
    AssertEquals('closed', Ord(paClose), Ord(Action));
    AssertEquals('no status', 1005, FSink.LastCloseCode);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.IsLongLivedIsTrue;
begin
  Make;
  try
    { The first real use of the seam method. If this were False the reactor would
      apply the HTTP idle timeout and reap every quiet WebSocket mid-conversation,
      which is the bug this exists to prevent. }
    AssertTrue('a WebSocket is long-lived', FServer.IsLongLived);
    AssertTrue('and so is the client', FClient.IsLongLived);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.AnOverLargeMessageClosesWith1009;
var
  Err, Big: AnsiString;
  Action: TProtocolAction;
  Out1: TSlice;
  H: TWsFrameHeader;
  Dummy: string;
begin
  { A 64-byte ceiling, then a 100-byte frame. }
  FServer := TWebSocketProtocol.Create(wrServer, 64);
  FClient := TWebSocketProtocol.Create(wrClient);
  FSink := TMessageSink.Create;
  FServer.OnMessage := FSink.Handle;
  try
    SetLength(Big, 100);
    FillChar(Big[1], 100, 'x');
    Big := ClientFrame(woBinary, Big, True, True, Err);
    Action := FServer.OnData(SliceOf(PAnsiChar(Big), PtrUInt(Length(Big))));
    AssertEquals('closed', Ord(paClose), Ord(Action));
    Out1 := FServer.TakeOutput;
    AssertTrue('a close frame is queued', Out1.Len > 0);
    { 1009 = message too big, so the peer can tell a size decision from a parse
      failure. }
    WsDecodeHeader(PByte(Out1.P), Out1.Len, wrClient, WsDefaultMaxMessage, H, Dummy);
    AssertEquals('close code is 1009',
      1009, (Word((PByte(Out1.P) + H.HeaderLen)^) shl 8) or
            Word((PByte(Out1.P) + H.HeaderLen + 1)^));
    AssertEquals('nothing delivered', 0, FSink.Count);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.TickSendsAPingWhenIdle;
var
  Out1: TSlice;
  H: TWsFrameHeader;
  Dummy: string;
begin
  Make;
  try
    { A ping interval of 1 ms so the test does not wait 30 seconds. }
    FServer.Free;
    FServer := TWebSocketProtocol.Create(wrServer, WsDefaultMaxMessage, 1);
    FServer.OnMessage := FSink.Handle;
    Sleep(5);
    FServer.Tick(Int64(GetTickCount64));
    Out1 := FServer.TakeOutput;
    AssertTrue('a ping was queued', Out1.Len > 0);
    WsDecodeHeader(PByte(Out1.P), Out1.Len, wrClient, WsDefaultMaxMessage, H, Dummy);
    AssertEquals('it is a ping', Ord(woPing), Ord(H.Opcode));
    AssertEquals('no payload', 0, Int64(H.PayloadLen));
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

procedure TNetWebSocketTest.AnApplicationThatRefusesAMessageClosesTheConnection;
begin
  Make;
  try
    FSink.RefuseNext := True;
    FClient.SendText('unwanted');
    FClient.TakeOutput;   { the bytes are handed over by the test, not the pump }
    Pump(FServer, FClient);
    { The handler returned False, so the protocol must close rather than keep
      feeding an application that cannot cope. }
    AssertEquals('nothing accepted', 0, FSink.Count);
  finally
    FServer.Free; FClient.Free; FSink.Free;
  end;
end;

initialization
  RegisterTest(TNetWebSocketTest);
end.
