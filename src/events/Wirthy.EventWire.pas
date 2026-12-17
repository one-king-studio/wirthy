unit Wirthy.EventWire;
{ The bus wire format: a 4-byte little-endian length, then the frame body.

  WHY A LENGTH PREFIX AND NOT DATAGRAMS. SOCK_SEQPACKET would remove this entire
  unit - one datagram is one event, so no prefix, no reassembly and no resync -
  and it is 1.75x SLOWER. Measured over the same receiver loop on both socket
  types (docs/research/bus-framing-measured.md):

    SOCK_STREAM, 4-byte prefix, parsing   1,743,125 events/s   574 ns
    SOCK_SEQPACKET, no parse                997,368 events/s  1002 ns

  A datagram costs an sk_buff allocation per message; the prefix parse is a few
  instructions on a contiguous buffer. The parse was never the expensive part.
  Do not "simplify" this away without reading that document.

  PURE BY DESIGN. Bytes in, a frame out. No socket, no connection state, no
  allocation policy - so every test here is a byte-array test with no loop and no
  thread, which is the same separation Resp uses and for the same reason.

  NEED-MORE IS NOT AN ERROR. A truncated buffer returns False with AConsumed = 0,
  so a caller appends and retries from the same offset. A corrupt length is an
  ERROR and is fatal: the stream is desynchronised and cannot be resynced
  honestly, so pretending otherwise would deliver garbage frames. }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

const
  { The largest frame the bus will carry. Bounds what a peer can make the
    supervisor allocate by claiming a length, and bounds the reassembly buffer.
    An event is kilobytes, not megabytes. }
  BusMaxFrame = 256 * 1024;

  { 4-byte length + 1-byte kind. }
  BusHeaderBytes = 5;

type
  TBusFrameKind = (
    fkHello,      { worker -> supervisor, once: the worker's subscription set }
    fkPublish,    { worker -> supervisor: route this }
    fkDeliver);   { supervisor -> worker: invoke local listeners }

  TBusFrame = record
    Kind: TBusFrameKind;
    Name: string;
    Payload: string;
  end;

{ Encode one frame into ABuf.

  False when the body would exceed BusMaxFrame or ABuf is too small; the frame is
  REFUSED rather than truncated, because a truncated frame is a silent corruption
  and a refusal is a bug the caller sees. }
function FrameEncode(AKind: TBusFrameKind; const AName, APayload: string;
  ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt): Boolean;

{ Decode one frame from ABuf.

  Returns False with AConsumed = 0 and AErr = '' when MORE BYTES ARE NEEDED -
  nothing was consumed, so the caller appends and retries from the same offset.

  Returns False with AErr set on a corrupt frame: a length beyond BusMaxFrame, or
  a kind byte that is not a known kind. AConsumed is 0 in that case too, but the
  stream cannot be resumed and the caller must close the connection.

  Returns True with AConsumed set to exactly the frame's length, so a caller can
  advance past it in a buffer holding several frames. }
function FrameDecode(ABuf: PByte; ALen: PtrUInt;
  out AFrame: TBusFrame; out AConsumed: PtrUInt; out AErr: string): Boolean;

{ The encoded size of a frame, before encoding it. Lets a caller reserve. }
function FrameSize(AKind: TBusFrameKind; const AName, APayload: string): PtrUInt;

implementation

const
  KindCode: array[TBusFrameKind] of Byte = (1, 2, 3);

function FrameSize(AKind: TBusFrameKind; const AName, APayload: string): PtrUInt;
begin
  { name length is 2 bytes, so a name longer than 65535 is refused at encode. }
  Result := BusHeaderBytes + PtrUInt(Length(AName)) + PtrUInt(Length(APayload));
end;

function FrameEncode(AKind: TBusFrameKind; const AName, APayload: string;
  ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt): Boolean;
var
  BodyLen, Total: PtrUInt;
  At: PtrUInt;
  NameLen: Integer;
begin
  AWritten := 0;
  NameLen := Length(AName);
  { 2 bytes carry the name length, so the ceiling is a real constraint rather
    than a formality. }
  if NameLen > 65535 then
    Exit(False);

  BodyLen := 1 + 2 + PtrUInt(NameLen) + PtrUInt(Length(APayload));
  if BodyLen > BusMaxFrame then
    Exit(False);

  Total := 4 + BodyLen;
  if ACap < Total then
    Exit(False);

  { Little-endian explicitly, not via a cast: the wire format must not depend on
    the host's byte order, and a cast reads as if it might. }
  ABuf[0] := Byte(BodyLen and $FF);
  ABuf[1] := Byte((BodyLen shr 8) and $FF);
  ABuf[2] := Byte((BodyLen shr 16) and $FF);
  ABuf[3] := Byte((BodyLen shr 24) and $FF);

  At := 4;
  ABuf[At] := KindCode[AKind];
  Inc(At);
  ABuf[At] := Byte(NameLen and $FF);
  ABuf[At + 1] := Byte((NameLen shr 8) and $FF);
  Inc(At, 2);
  if NameLen > 0 then
  begin
    Move(AName[1], ABuf[At], NameLen);
    Inc(At, PtrUInt(NameLen));
  end;
  if Length(APayload) > 0 then
  begin
    Move(APayload[1], ABuf[At], Length(APayload));
    Inc(At, PtrUInt(Length(APayload)));
  end;

  AWritten := Total;
  Result := True;
end;

function FrameDecode(ABuf: PByte; ALen: PtrUInt;
  out AFrame: TBusFrame; out AConsumed: PtrUInt; out AErr: string): Boolean;
var
  BodyLen, Total: PtrUInt;
  At: PtrUInt;
  NameLen, PayLen: Integer;
  KindByte: Byte;
  K: TBusFrameKind;
begin
  Result := False;
  AConsumed := 0;
  AErr := '';
  AFrame.Kind := fkPublish;
  AFrame.Name := '';
  AFrame.Payload := '';

  { NEED MORE: fewer bytes than a length prefix. }
  if ALen < 4 then
    Exit;

  BodyLen := PtrUInt(ABuf[0]) or (PtrUInt(ABuf[1]) shl 8)
    or (PtrUInt(ABuf[2]) shl 16) or (PtrUInt(ABuf[3]) shl 24);

  { A length beyond the bound is a DESYNC, not a large frame: no honest peer
    sends one, so it is reported as corruption and the caller closes. }
  if BodyLen > PtrUInt(BusMaxFrame) then
  begin
    AErr := Format('frame length %d exceeds the %d-byte maximum',
      [BodyLen, BusMaxFrame]);
    Exit;
  end;

  Total := 4 + BodyLen;
  { NEED MORE: the body has not arrived yet. }
  if ALen < Total then
    Exit;

  { From here the frame is complete, so anything wrong is corruption. }
  KindByte := ABuf[4];
  AFrame.Kind := fkPublish;
  for K := Low(TBusFrameKind) to High(TBusFrameKind) do
    if KindCode[K] = KindByte then
    begin
      AFrame.Kind := K;
      Break;
    end;
  if KindCode[AFrame.Kind] <> KindByte then
  begin
    AErr := Format('unknown frame kind %d', [KindByte]);
    Exit;
  end;

  if BodyLen < 3 then
  begin
    AErr := Format('frame body %d is too short for its header', [BodyLen]);
    Exit;
  end;

  NameLen := Integer(ABuf[5]) or (Integer(ABuf[6]) shl 8);
  if PtrUInt(3 + NameLen) > BodyLen then
  begin
    AErr := Format('name length %d overruns the frame body', [NameLen]);
    Exit;
  end;

  At := 7;
  if NameLen > 0 then
  begin
    SetLength(AFrame.Name, NameLen);
    Move(ABuf[At], AFrame.Name[1], NameLen);
    Inc(At, PtrUInt(NameLen));
  end;

  PayLen := Integer(BodyLen - 3 - PtrUInt(NameLen));
  if PayLen > 0 then
  begin
    SetLength(AFrame.Payload, PayLen);
    Move(ABuf[At], AFrame.Payload[1], PayLen);
  end;

  AConsumed := Total;
  Result := True;
end;

end.
