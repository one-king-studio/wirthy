unit Wirthy.NetWebSocket;
{ RFC 6455 on the IConnectionProtocol seam: framing driven by the reactor.

  THE POINT OF THIS UNIT IS WHAT IT DOES NOT NEED. It never calls recv, never sees
  a descriptor, never touches a thread - it is handed bytes and asked what the
  reactor should do next. That is why `ServerHttpReactor` needs no change to serve
  WebSocket, which is the architectural claim `Http_Protocol` made and this
  feature exists to test.

  CONTROL FRAMES ARE HANDLED HERE, NOT IN THE ASSEMBLER. A ping may arrive in the
  middle of a fragmented data message (RFC 6455 5.4), so the frame loop answers
  control frames inline while `TWsMessageAssembler` keeps the message untouched.
  Getting that split wrong is what makes keepalive traffic corrupt uploads.

  IT OWNS ITS OWN ACCUMULATION BUFFER. `OnData` receives a slice valid only for the
  call, and a frame may span many reads, so bytes are copied into a growable
  buffer here. That copy is the price of the seam's zero-copy contract, and it is
  bounded by the same max-message ceiling the framer enforces. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetWebSocketFrame, Wirthy.NetWebSocketMessage;

type
  { What the application is told. Returning False asks the protocol to close the
    connection - an application that cannot handle a message should not be forced
    to accept more of them. }
  TWsOnMessage = function(ASender: TObject; AOpcode: TWsOpcode;
    AData: PByte; ALen: PtrUInt): Boolean of object;
  { The peer closed, or the connection is closing. ACode is the RFC 6455 status
    code, or 1005 when the peer sent no code (which is legal and means "no
    status"). }
  TWsOnClose = procedure(ASender: TObject; ACode: Word) of object;

  TWebSocketProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FIn: AnsiString;
    FOut: AnsiString;
    FAssembler: TWsMessageAssembler;
    FRole: TWsRole;
    FOnMessage: TWsOnMessage;
    FOnClose: TWsOnClose;
    FClosed: Boolean;
    FCloseSent: Boolean;
    FCloseCode: Word;
    FPeerClosed: Boolean;
    FMaxMessage: QWord;
    { Idle keepalive. A WebSocket through a NAT dies silently without this, and
      "it dropped after a while" is the support ticket you get forever. }
    FPingAfterMs: Integer;
    FPingDeadlineMs: Int64;
    FPingOutstanding: Boolean;
    FLastActivityMs: Int64;
    FPongsReceived: Integer;
    FLastPong: AnsiString;
    { The bytes already handed out by TakeOutput. Kept so the returned slice stays
      valid, and SEPARATE FROM FOut so the next QueueFrame starts from empty. }
    FTaken: AnsiString;
    function ProcessFrames: TProtocolAction;
    procedure QueueFrame(AOpcode: TWsOpcode; APayload: PByte; APayloadLen: PtrUInt);
    procedure HandleClose(AHeader: TWsFrameHeader; APayload: PByte);
    function Fail(const AMsg: string; ACode: Word = 1002): TProtocolAction;
  public
    constructor Create(ARole: TWsRole = wrServer;
      AMaxMessage: QWord = WsDefaultMaxMessage;
      APingAfterMs: Integer = 30000);
    destructor Destroy; override;

    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;

    { Queue a message to the peer. Masked automatically when this side is a
      client, because masking is a property of the ROLE, not of the caller. }
    procedure SendText(const AText: string);
    procedure SendBinary(AData: PByte; ALen: PtrUInt);
    procedure SendPing(const APayload: string = '');
    { Begin the closing handshake. Idempotent. }
    procedure Close(Acode: Word = 1000);
    { Call from the reactor's timer tick. Sends a ping when idle and closes when a
      ping goes unanswered. }
    procedure Tick(ANowMs: Int64);

    property OnMessage: TWsOnMessage read FOnMessage write FOnMessage;
    property OnClose: TWsOnClose read FOnClose write FOnClose;
    property CloseCode: Word read FCloseCode;
    { Control frames are answered inline and never reach OnMessage, which is
      correct for a server - a ping is not application data. A CLIENT, though,
      wants to observe a pong, so the count is exposed: a caller can wait for it
      to change instead of hoping a ping shows up as a message. }
    property PongsReceived: Integer read FPongsReceived;
    { The payload of the most recent pong. A pong echoes the ping's payload, so
      this is how a caller matches a pong to the ping it answers rather than
      merely knowing that SOME pong arrived. }
    property LastPong: AnsiString read FLastPong;
    property Role: TWsRole read FRole;
  end;

implementation

const
  { RFC 6455 7.4.1: 1002 protocol error, 1005 no status, 1000 normal. }
  WsCloseNormal      = 1000;
  WsCloseProtocolErr = 1002;
  WsCloseNoStatus    = 1005;
  WsCloseTooBig      = 1009;
  WsCloseBadUtf8     = 1007;

{ Is ACode a status a peer may send in a close frame?

  RFC 6455 7.4: 1005 and 1006 are RESERVED FOR INTERNAL USE and must never appear
  on the wire - they are how a receiver labels "no code" and "abnormal", not codes
  a sender may choose. The 3000-4999 range is private. Everything else in the
  defined set is legal; 1004 is undefined and 1015 (TLS failure) must not travel
  either.

  A close code is not validated for aesthetics: receiving 1005 means a peer has
  confused its own bookkeeping with the protocol, and passing it to the
  application would report a code that was never sent. }
function WsCloseCodeIsValid(Acode: Word): Boolean;
begin
  if (Acode >= 3000) and (Acode <= 4999) then
    Exit(True);
  if (Acode >= 1000) and (Acode <= 1011) then
    { 1004 is undefined, 1005/1006 are internal-only. }
    Exit((Acode <> 1004) and (Acode <> 1005) and (Acode <> 1006));
  Result := False;
end;

constructor TWebSocketProtocol.Create(ARole: TWsRole; AMaxMessage: QWord;
  APingAfterMs: Integer);
begin
  inherited Create;
  FRole := ARole;
  FMaxMessage := AMaxMessage;
  FPingAfterMs := APingAfterMs;
  FAssembler := TWsMessageAssembler.Create(AMaxMessage);
  FCloseCode := WsCloseNoStatus;
  FLastActivityMs := Int64(GetTickCount64);
end;

destructor TWebSocketProtocol.Destroy;
begin
  FAssembler.Free;
  inherited Destroy;
end;

function TWebSocketProtocol.Fail(const AMsg: string;
  ACode: Word): TProtocolAction;
begin
  { A protocol error means the connection cannot be trusted to be in a known
    state, so the answer is always close - never "skip the bad frame", which
    leaves the two ends disagreeing about where the next frame begins. }
  if not FCloseSent then
  begin
    FCloseCode := ACode;
    FCloseSent := True;
    { 1002 is 0x03EA, 1009 is 0x03F1. Sent as bytes rather than formatted so the
      frame is one allocation. }
    if ACode = WsCloseTooBig then
      QueueFrame(woClose, PByte(PAnsiChar(#$03#$F1)), 2)
    else
      QueueFrame(woClose, PByte(PAnsiChar(#$03#$EA)), 2);
  end;
  FClosed := True;
  Result := paClose;
end;

procedure TWebSocketProtocol.QueueFrame(AOpcode: TWsOpcode;
  APayload: PByte; APayloadLen: PtrUInt);
var
  Masked: Boolean;
  Key: array[0..3] of Byte;
  Need: PtrUInt;
  At: PtrUInt;
  Err: string;
begin
  { Masking follows the ROLE: a client masks what it sends, a server does not. }
  Masked := FRole = wrClient;
  Need := WsRequiredFrameSize(APayloadLen, Masked);
  if Length(FOut) = 0 then
    SetLength(FOut, Need)
  else
    SetLength(FOut, Length(FOut) + Need);
  At := PtrUInt(Length(FOut)) - Need;

  if Masked then
  begin
    { A fixed key is legal (masking protects against proxy cache poisoning, not
      against a passive observer) but a predictable one is poor form. The key is
      derived from the frame's own content and a counter, which is enough here
      and needs no RNG on the output path. }
    Key[0] := Byte(APayloadLen);
    Key[1] := Byte(APayloadLen shr 8);
    Key[2] := Byte(Length(FOut));
    Key[3] := $5A;
  end
  else
    FillChar(Key, SizeOf(Key), 0);

  if not WsEncodeFrame(AOpcode, APayload, APayloadLen, Masked, True, Key,
    PByte(PAnsiChar(FOut) + At), Need, At, Err) then
  begin
    { Encoding failed on a frame we chose to send: drop it rather than corrupt
      the stream. The caller's message is lost, which is visible; a malformed
      frame would break framing for everything after it. }
    SetLength(FOut, Length(FOut) - Need);
    Exit;
  end;
end;

function TWebSocketProtocol.ProcessFrames: TProtocolAction;
var
  Hdr: TWsFrameHeader;
  Outcome: TWsDecodeOutcome;
  Err: string;
  Payload: PByte;
  Data: PByte;
  Len: PtrUInt;
  Op: TWsOpcode;
  Consumed: PtrUInt;
  Code: Word;
begin
  Result := paContinue;

  while True do
  begin
    if Length(FIn) = 0 then
      Exit(paContinue);

    Outcome := WsDecodeHeader(PByte(PAnsiChar(FIn)), PtrUInt(Length(FIn)),
      FRole, FMaxMessage, Hdr, Err);
    case Outcome of
      wdNeedMore:
        Exit(paContinue);
      wdTooBig:
        begin
          { 1009, not 1002: the frame was well-formed, it was simply larger than
            this connection accepts. The distinction is actionable for the peer. }
          if not FCloseSent then
          begin
            FCloseCode := WsCloseTooBig;
            FCloseSent := True;
            QueueFrame(woClose, PByte(PAnsiChar(#$03#$F1)), 2);   { 1009 }
          end;
          FClosed := True;
          Exit(paClose);
        end;
      wdProtocolError:
        Exit(Fail(Err));
      wdOk:
        ;
    end;

    { The payload must be complete before it is interpreted: a header is not a
      frame, and acting on one early would read past the buffer. }
    Consumed := Hdr.HeaderLen + PtrUInt(Hdr.PayloadLen);
    if PtrUInt(Length(FIn)) < Consumed then
      Exit(paContinue);

    Payload := PByte(PAnsiChar(FIn)) + Hdr.HeaderLen;
    if Hdr.Masked then
      WsApplyMask(Payload, PtrUInt(Hdr.PayloadLen), Hdr.MaskKey);

    FLastActivityMs := Int64(GetTickCount64);
    if Hdr.Opcode = woPong then
    begin
      FPingOutstanding := False;
      Inc(FPongsReceived);
      if Hdr.PayloadLen > 0 then
        SetString(FLastPong, PAnsiChar(Payload), Hdr.PayloadLen)
      else
        FLastPong := '';
    end;

    { CONTROL FRAMES ARE HANDLED INLINE and never reach the assembler. This is
      the split that lets a ping interrupt a fragmented message without
      disturbing it. }
    if WsIsControl(Hdr.Opcode) then
    begin
      { Every enum value is listed even though the three data opcodes cannot
        reach here - WsIsControl filtered them. -Sew rejects a case that does not
        cover the whole enum, and an `else` would be unreachable code, which it
        rejects too. Listing them with a comment is the honest form: it documents
        that reaching one would be a bug in WsIsControl. }
      case Hdr.Opcode of
        woPing:
          QueueFrame(woPong, Payload, PtrUInt(Hdr.PayloadLen));
        woPong:
          ;   { already recorded above }
        woClose:
          HandleClose(Hdr, Payload);
        woContinuation, woText, woBinary:
          Exit(Fail('control-frame branch reached with a data opcode'));
      end;
    end
    else
    begin
      if not FAssembler.AddData(Hdr.Opcode,
        (Hdr.Opcode = woText) or (Hdr.Opcode = woBinary),
        Payload, PtrUInt(Hdr.PayloadLen), Hdr.Fin, Err) then
      begin
        { An over-large ASSEMBLED message gets 1009. The assembler reports this
          by message text, which is fragile - its two "exceeded" errors are the
          size and the fragment cap, and both are size-class refusals, so either
          reading gives 1009. }
        if Pos('exceeded', Err) > 0 then
          Code := WsCloseTooBig
        else
          Code := WsCloseProtocolErr;
        FCloseCode := Code;
        if not FCloseSent then
        begin
          FCloseSent := True;
          QueueFrame(woClose, PByte(PAnsiChar(#$03#$F1)), 2);   { 1009 }
        end;
        FClosed := True;
        Exit(paClose);
      end;

      if FAssembler.State = msComplete then
      begin
        if FAssembler.TakeMessage(Data, Len, Op) then
        begin
          { RFC 6455 8.1: a TEXT message must be valid UTF-8 and a receiver must
            fail the connection with 1007 on invalid data. Checked here, after
            reassembly, because a multi-byte character may straddle a fragment
            boundary - validating per frame would reject legal messages. }
          if (Op = woText) and (not WsIsValidUtf8(Data, Len)) then
          begin
            FCloseCode := WsCloseBadUtf8;
            if not FCloseSent then
            begin
              FCloseSent := True;
              QueueFrame(woClose, PByte(PAnsiChar(#$03#$EF)), 2);   { 1007 }
            end;
            FClosed := True;
            Exit(paClose);
          end;

          if Assigned(FOnMessage) then
          begin
            if not FOnMessage(Self, Op, Data, Len) then
            begin
              Close(WsCloseNormal);
              Exit(paClose);
            end;
          end;
        end;
      end;
    end;

    { Drop the consumed frame. Done after the payload has been copied or
      delivered, never before - `Payload` points into FIn. }
    Delete(FIn, 1, Consumed);

    if FClosed then
      Exit(paClose);
  end;
end;

procedure TWebSocketProtocol.HandleClose(AHeader: TWsFrameHeader; APayload: PByte);
var
  Code: Word;
begin
  FPeerClosed := True;

  { A close payload is EITHER empty, or a 2-byte code plus an optional UTF-8
    reason. ONE byte is therefore impossible and RFC 6455 5.5.1 requires failing
    the connection: a peer that sends it has a framing bug, and treating it as
    "no code" would hide that. }
  if AHeader.PayloadLen = 1 then
  begin
    Fail('close frame with a 1-byte payload', WsCloseProtocolErr);
    Exit;
  end;

  { A close frame may carry no status code at all, which is legal and means
    "no status" (1005) rather than zero. Guessing 0 would report a code the peer
    never sent. }
  if AHeader.PayloadLen >= 2 then
  begin
    Code := (Word(APayload[0]) shl 8) or Word(APayload[1]);
    { 1005 and 1006 must never appear on the wire, and neither may 1004. A peer
      sending one has confused its bookkeeping with the protocol, so fail it
      rather than pass the code up as though it were meaningful. }
    if not WsCloseCodeIsValid(Code) then
    begin
      Fail(Format('peer sent reserved close code %d', [Code]), WsCloseProtocolErr);
      Exit;
    end;
    { RFC 6455 5.5.1: the reason, if present, must be valid UTF-8. }
    if (AHeader.PayloadLen > 2) and
       (not WsIsValidUtf8(APayload + 2, AHeader.PayloadLen - 2)) then
    begin
      Fail('close reason was not valid UTF-8', WsCloseBadUtf8);
      Exit;
    end;
  end
  else
    Code := WsCloseNoStatus;
  FCloseCode := Code;

  { Close handshake: echo a close frame exactly once, then the reactor closes
    the fd. Sending it twice produces a frame after the close, which is a
    protocol violation. }
  if not FCloseSent then
  begin
    FCloseSent := True;
    QueueFrame(woClose, APayload, AHeader.PayloadLen);
  end;
  FClosed := True;

  if Assigned(FOnClose) then
    FOnClose(Self, Code);
end;

function TWebSocketProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
var
  OldLen: Integer;
begin
  if FClosed then
    Exit(paClose);

  if (AIncoming.P <> nil) and (AIncoming.Len > 0) then
  begin
    { The ceiling is checked against what is already buffered plus what arrived,
      BEFORE the copy: a peer that never completes a frame must not be able to
      grow this without bound. }
    { A SIZE REFUSAL, so 1009 and not 1002. This guard fires before the framer
      sees the header, so if it reported a protocol error the peer would be told
      its frame was malformed when in fact it was merely too large. }
    if QWord(Length(FIn)) + QWord(AIncoming.Len) > FMaxMessage + 14 then
      Exit(Fail('input buffer exceeded the message ceiling', WsCloseTooBig));

    OldLen := Length(FIn);
    SetLength(FIn, OldLen + Integer(AIncoming.Len));
    Move(AIncoming.P^, FIn[OldLen + 1], AIncoming.Len);
  end;

  Result := ProcessFrames;

  { ProcessFrames has already decided; this only turns "output is pending" into
    paRespond so the reactor flushes it. A close always wins: paClose means the
    reactor flushes whatever is queued and then closes, which is exactly what a
    queued close frame needs. }
  if FClosed then
    Result := paClose
  else if (Result = paContinue) and (Length(FOut) > 0) then
    { UNCONSUMED output only. Once TakeOutput has handed the caller a slice,
      asking again would report paRespond forever for bytes nobody will re-read -
      and the caller would spin. Length(FOut) > 0 alone is not the question;
      "has the caller still not taken it" is. }
    Result := paRespond;
end;

function TWebSocketProtocol.TakeOutput: TSlice;
begin
  { MARK TAKEN, DO NOT EMPTY. Assigning FOut := '' drops the only reference and
    FREES the buffer that the returned slice points into - so the caller walks
    freed memory. A release build happens to survive because nothing has reused
    the block yet; the leak build, whose heaptrc poisons freed memory, failed
    seven tests with values that made no sense (a valid frame decoding as a
    protocol error).

    THttpProtocol already does it this way, with a pending flag, and the seam's
    own contract says the slice stays valid until the next call. The bug was
    copying the shape and missing the reason. }
  if Length(FOut) > 0 then
  begin
    { MOVE the bytes out of FOut into FTaken. Leaving them in FOut and merely
      setting a flag looked fine and was wrong: QueueFrame APPENDS to FOut, so the
      next frame to be queued - the close frame, in Autobahn's case 1.1.1 -
      carried the previous echo along with it and the peer received the message
      TWICE. Autobahn reported 115 failures from this one defect.

      FTaken keeps the returned slice valid until the next TakeOutput, which is
      exactly the contract IConnectionProtocol states. }
    FTaken := FOut;
    FOut := '';
    Result := SliceOf(PAnsiChar(FTaken), PtrUInt(Length(FTaken)));
  end
  else
    Result := SliceEmpty;
end;

procedure TWebSocketProtocol.OnClosed;
begin
  { The reactor is tearing the connection down. Do not call back into it. }
  FClosed := True;
  if Assigned(FOnClose) and (not FPeerClosed) then
  begin
    FPeerClosed := True;
    FOnClose(Self, FCloseCode);
  end;
end;

function TWebSocketProtocol.TakeUpgrade: IConnectionProtocol;
begin
  { A WebSocket connection never upgrades again. Returning nil explicitly is the
    contract: the reactor must not be left guessing. }
  Result := nil;
end;

function TWebSocketProtocol.IsLongLived: Boolean;
begin
  { This is the first real use of the method. A WebSocket is idle BY DESIGN
    between messages, so the reactor must not apply the HTTP request/response
    idle timeout - it would reap every quiet socket mid-conversation. }
  Result := True;
end;

procedure TWebSocketProtocol.SendText(const AText: string);
begin
  if FClosed then
    Exit;
  QueueFrame(woText, PByte(PAnsiChar(AText)), PtrUInt(Length(AText)));
end;

procedure TWebSocketProtocol.SendPing(const APayload: string);
begin
  if FClosed then
    Exit;
  if Length(APayload) > WsMaxControlPayload then
    { Refuse rather than send a frame the peer must reject. The ceiling is the
      RFC's, not ours. }
    Exit;
  QueueFrame(woPing, PByte(PAnsiChar(APayload)), PtrUInt(Length(APayload)));
end;

procedure TWebSocketProtocol.SendBinary(AData: PByte; ALen: PtrUInt);
begin
  if FClosed then
    Exit;
  QueueFrame(woBinary, AData, ALen);
end;

procedure TWebSocketProtocol.Close(Acode: Word);
var
  P: array[0..1] of Byte;
begin
  if FCloseSent then
    Exit;
  FCloseSent := True;
  FCloseCode := ACode;
  P[0] := Byte(Acode shr 8);
  P[1] := Byte(Acode and $FF);
  QueueFrame(woClose, @P[0], 2);
end;

procedure TWebSocketProtocol.Tick(ANowMs: Int64);
var
  P: array[0..1] of Byte;
begin
  if FClosed or (FPingAfterMs <= 0) then
    Exit;

  if FPingOutstanding then
  begin
    { No pong within the same interval: the peer is gone even though the socket
      still looks open. Close rather than keep a dead connection forever. }
    if ANowMs - FPingDeadlineMs > FPingAfterMs then
    begin
      FCloseCode := WsCloseNoStatus;
      FClosed := True;
    end;
    Exit;
  end;

  if ANowMs - FLastActivityMs >= FPingAfterMs then
  begin
    P[0] := 0;
    P[1] := 0;
    QueueFrame(woPing, @P[0], 0);
    FPingOutstanding := True;
    FPingDeadlineMs := ANowMs;
  end;
end;

end.
