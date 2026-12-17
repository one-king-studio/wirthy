unit Wirthy.NetWebSocketFrame;
{ RFC 6455 framing: the bytes, and nothing but the bytes.

  WHY THIS IS A SEPARATE UNIT WITH NO I/O. Framing is where the security-
  sensitive parsing lives - length fields, masking, control-frame rules - and it
  is the part most worth fuzzing. Keeping it free of sockets, the reactor and
  even TSlice means every rule can be tested with a byte array, which is the
  same argument that made HttpParser standalone. A framer that needs a socket to
  test gets tested far less.

  IT IS NOT SLOPPY ABOUT DIRECTION. Masking is asymmetric by design: a client
  MUST mask, and a server MUST fail the connection on an unmasked frame (RFC
  6455 5.1). Implementing only the accepting direction passes a naive test and
  is wrong, so ARole is a required argument here rather than something the
  caller is trusted to check.

  IT REFUSES, IT DOES NOT TRUNCATE. A length field is attacker-controlled and
  can claim 2^63-1 bytes. Every limit here returns a protocol error BEFORE any
  allocation, because the alternative - allocate on the claim - is a one-packet
  out-of-memory. }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

const
  { RFC 6455 5.5: control frames may not be fragmented and may not carry an
    extended length, so 125 is a hard ceiling, not a preference. }
  WsMaxControlPayload = 125;

  { 2 base bytes + up to 8 extended length + 4 mask key. A 15th byte is a
    parser bug, and saying so beats reading past the buffer. }
  WsMaxHeaderBytes = 14;

  { A sane default for the largest message accepted. Larger claims are refused,
    never accumulated. }
  WsDefaultMaxMessage = 16 * 1024 * 1024;

type
  TWsOpcode = (woContinuation, woText, woBinary, woClose, woPing, woPong);

  { Which end of the connection is decoding. Determines the masking rule. }
  TWsRole = (wrServer, wrClient);

  TWsDecodeOutcome = (
    { Not enough bytes for a whole header yet. Not an error - read more. }
    wdNeedMore,
    wdOk,
    { The payload exceeds the configured ceiling. A DISTINCT outcome from
      wdProtocolError because the peer told us the right thing - it just asked for
      more than we accept - and the closing code should say so: 1009 "message too
      big" rather than 1002 "protocol error". A peer cannot fix a parse failure by
      sending less, and it can fix a size refusal. }
    wdTooBig,
    { The peer broke the protocol. The connection must be failed. }
    wdProtocolError);

  TWsFrameHeader = record
    Fin: Boolean;
    Opcode: TWsOpcode;
    Masked: Boolean;
    MaskKey: array[0..3] of Byte;
    { The DECLARED payload length. Trusting it without checking AMaxMessage is
      the bug this type exists to prevent. }
    PayloadLen: QWord;
    { Bytes the header occupies, so the caller knows where the payload starts. }
    HeaderLen: PtrUInt;
  end;

function WsIsControl(AOpcode: TWsOpcode): Boolean;

{ Parse a frame header. Returns wdNeedMore, wdOk or wdProtocolError with AErr
  saying which rule was broken. Validates, in order: reserved bits, opcode,
  extended-length encoding, the masking direction, control-frame constraints, and
  the message-size ceiling. }
function WsDecodeHeader(ABuf: PByte; ALen: PtrUInt; ARole: TWsRole;
  AMaxMessage: QWord; out AHdr: TWsFrameHeader;
  out AErr: string): TWsDecodeOutcome;

{ XOR a payload with its mask key. Symmetric: the same call masks and unmasks.

  BYTE-WISE, deliberately. A word-at-a-time loop is the obvious optimisation and
  is roughly 4x faster on a large payload, but it needs alignment handling and a
  tail case, and this is the code most likely to be handed hostile input. The
  faster version is the upgrade path once there is a measurement saying it
  matters; masking is not on the per-request path for small frames. }
procedure WsApplyMask(ABuf: PByte; ALen: PtrUInt; const AKey: array of Byte);

{ How many bytes WsEncodeFrame will need, so a caller can size its buffer without
  guessing. Header plus payload. }
function WsRequiredFrameSize(APayloadLen: PtrUInt; AMask: Boolean): PtrUInt;

{ Encode one frame into ADest.

  False with AErr when the destination is too small, or when the combination is
  illegal: a control frame that is fragmented, or carries more than 125 bytes.
  Encoding an illegal frame would produce something the peer must reject, so it
  is refused here where the reason is known. }
function WsEncodeFrame(AOpcode: TWsOpcode; APayload: PByte; APayloadLen: PtrUInt;
  AMask: Boolean; AFin: Boolean; const AMaskKey: array of Byte;
  ADest: PByte; ADestCap: PtrUInt; out AWritten: PtrUInt;
  out AErr: string): Boolean;

implementation

function WsIsControl(AOpcode: TWsOpcode): Boolean;
begin
  Result := (AOpcode = woClose) or (AOpcode = woPing) or (AOpcode = woPong);
end;

function ReadBE16(P: PByte): Word;
begin
  Result := (Word(P[0]) shl 8) or Word(P[1]);
end;

function ReadBE64(P: PByte): QWord;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to 7 do
    Result := (Result shl 8) or QWord(P[I]);
end;

{ Map the 4-bit opcode field. Values 0x3-0x7 and 0xB-0xF are reserved and MUST
  fail the connection (RFC 6455 5.2) - they are not "unknown, ignore", because a
  peer sending one is either broken or probing. }
function OpcodeFromNibble(ANibble: Byte; out AOpcode: TWsOpcode): Boolean;
begin
  Result := True;
  case ANibble of
    $0: AOpcode := woContinuation;
    $1: AOpcode := woText;
    $2: AOpcode := woBinary;
    $8: AOpcode := woClose;
    $9: AOpcode := woPing;
    $A: AOpcode := woPong;
  else
    { Reserved. Not unreachable - the input is a peer's byte. }
    Result := False;
  end;
end;

function WsDecodeHeader(ABuf: PByte; ALen: PtrUInt; ARole: TWsRole;
  AMaxMessage: QWord; out AHdr: TWsFrameHeader; out AErr: string): TWsDecodeOutcome;
var
  B0, B1: Byte;
  Len7: Byte;
  Need: PtrUInt;
begin
  AErr := '';
  FillChar(AHdr, SizeOf(AHdr), 0);

  if (ABuf = nil) or (ALen < 2) then
    Exit(wdNeedMore);

  B0 := ABuf[0];
  B1 := ABuf[1];

  { RSV1-3 must be zero: a set bit means an extension was used that we never
    negotiated, and RFC 6455 5.2 requires failing the connection. }
  if (B0 and $70) <> 0 then
  begin
    AErr := 'reserved bits set without a negotiated extension';
    Exit(wdProtocolError);
  end;

  AHdr.Fin := (B0 and $80) <> 0;
  if not OpcodeFromNibble(B0 and $0F, AHdr.Opcode) then
  begin
    AErr := Format('reserved opcode 0x%x', [B0 and $0F]);
    Exit(wdProtocolError);
  end;

  AHdr.Masked := (B1 and $80) <> 0;
  Len7 := B1 and $7F;
  Need := 2;

  if Len7 = 126 then
  begin
    Need := Need + 2;
    if ALen < Need then
      Exit(wdNeedMore);
    AHdr.PayloadLen := ReadBE16(ABuf + 2);
  end
  else if Len7 = 127 then
  begin
    Need := Need + 8;
    if ALen < Need then
      Exit(wdNeedMore);
    AHdr.PayloadLen := ReadBE64(ABuf + 2);
    { RFC 6455 5.2: the most significant bit MUST be 0. A "length" with it set
      is not a length, it is a negative number being smuggled through an
      unsigned field. }
    if (AHdr.PayloadLen and QWord($8000000000000000)) <> 0 then
    begin
      AErr := '64-bit payload length has the high bit set';
      Exit(wdProtocolError);
    end;
  end
  else
    AHdr.PayloadLen := Len7;

  if AHdr.Masked then
  begin
    Need := Need + 4;
    if ALen < Need then
      Exit(wdNeedMore);
    Move((ABuf + Need - 4)^, AHdr.MaskKey[0], 4);
  end;

  AHdr.HeaderLen := Need;

  { THE MASKING DIRECTION. A server receiving an unmasked frame must fail the
    connection; a client receiving a masked one must too. This is the check that
    a one-directional implementation silently omits. }
  case ARole of
    wrServer:
      if not AHdr.Masked then
      begin
        AErr := 'client frame was not masked (RFC 6455 5.1)';
        Exit(wdProtocolError);
      end;
    wrClient:
      if AHdr.Masked then
      begin
        AErr := 'server frame was masked (RFC 6455 5.1)';
        Exit(wdProtocolError);
      end;
  end;

  { Control frames: never fragmented, never extended-length. }
  if WsIsControl(AHdr.Opcode) then
  begin
    if not AHdr.Fin then
    begin
      AErr := 'control frame was fragmented';
      Exit(wdProtocolError);
    end;
    if AHdr.PayloadLen > WsMaxControlPayload then
    begin
      AErr := Format('control frame payload %d exceeds %d',
        [AHdr.PayloadLen, WsMaxControlPayload]);
      Exit(wdProtocolError);
    end;
  end;

  { THE SIZE CEILING, checked before anyone allocates. }
  if AHdr.PayloadLen > AMaxMessage then
  begin
    AErr := Format('frame claims %d bytes, over the %d limit',
      [AHdr.PayloadLen, AMaxMessage]);
    Exit(wdTooBig);
  end;

  Result := wdOk;
end;

procedure WsApplyMask(ABuf: PByte; ALen: PtrUInt; const AKey: array of Byte);
var
  I: PtrUInt;
begin
  if (ABuf = nil) or (ALen = 0) or (Length(AKey) < 4) then
    Exit;
  for I := 0 to ALen - 1 do
    ABuf[I] := ABuf[I] xor AKey[I mod 4];
end;

function WsRequiredFrameSize(APayloadLen: PtrUInt; AMask: Boolean): PtrUInt;
begin
  Result := 2;
  if APayloadLen >= 65536 then
    Result := Result + 8
  else if APayloadLen >= 126 then
    Result := Result + 2;
  if AMask then
    Result := Result + 4;
  Result := Result + APayloadLen;
end;

function WsEncodeFrame(AOpcode: TWsOpcode; APayload: PByte; APayloadLen: PtrUInt;
  AMask: Boolean; AFin: Boolean; const AMaskKey: array of Byte;
  ADest: PByte; ADestCap: PtrUInt; out AWritten: PtrUInt;
  out AErr: string): Boolean;
var
  B0, B1: Byte;
  At, I: PtrUInt;
begin
  Result := False;
  AWritten := 0;
  AErr := '';

  { Refuse to ENCODE an illegal frame: the peer would have to reject it, and a
    local error message is more useful than a remote close. }
  if WsIsControl(AOpcode) then
  begin
    if not AFin then
    begin
      AErr := 'a control frame cannot be fragmented';
      Exit;
    end;
    if APayloadLen > WsMaxControlPayload then
    begin
      AErr := Format('control frame payload %d exceeds %d',
        [APayloadLen, WsMaxControlPayload]);
      Exit;
    end;
  end;

  if AMask and (Length(AMaskKey) < 4) then
  begin
    AErr := 'masking requested with no mask key';
    Exit;
  end;

  if ADestCap < WsRequiredFrameSize(APayloadLen, AMask) then
  begin
    AErr := Format('destination too small: need %d, have %d',
      [WsRequiredFrameSize(APayloadLen, AMask), ADestCap]);
    Exit;
  end;

  B0 := 0;
  if AFin then
    B0 := B0 or $80;
  case AOpcode of
    woContinuation: B0 := B0 or $0;
    woText:         B0 := B0 or $1;
    woBinary:       B0 := B0 or $2;
    woClose:        B0 := B0 or $8;
    woPing:         B0 := B0 or $9;
    woPong:         B0 := B0 or $A;
  end;

  ADest[0] := B0;
  At := 1;

  if APayloadLen >= 65536 then
  begin
    B1 := 127;
    if AMask then
      B1 := B1 or $80;
    ADest[At] := B1;
    Inc(At);
    for I := 0 to 7 do
      ADest[At + I] := Byte((APayloadLen shr ((7 - I) * 8)) and $FF);
    Inc(At, 8);
  end
  else if APayloadLen >= 126 then
  begin
    B1 := 126;
    if AMask then
      B1 := B1 or $80;
    ADest[At] := B1;
    Inc(At);
    ADest[At] := Byte((APayloadLen shr 8) and $FF);
    ADest[At + 1] := Byte(APayloadLen and $FF);
    Inc(At, 2);
  end
  else
  begin
    B1 := Byte(APayloadLen);
    if AMask then
      B1 := B1 or $80;
    ADest[At] := B1;
    Inc(At);
  end;

  if AMask then
  begin
    for I := 0 to 3 do
      ADest[At + I] := AMaskKey[I];
    Inc(At, 4);
  end;

  if (APayload <> nil) and (APayloadLen > 0) then
  begin
    Move(APayload^, ADest[At], APayloadLen);
    if AMask then
      WsApplyMask(ADest + At, APayloadLen, AMaskKey);
    Inc(At, APayloadLen);
  end;

  AWritten := At;
  Result := True;
end;

end.
