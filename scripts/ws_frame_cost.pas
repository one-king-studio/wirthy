program frame_cost;
{$mode delphi}{$H+}
{ Per-frame encode/decode cost, so a later claim is a number rather than a guess. }
uses SysUtils, Wirthy.NetWebSocketFrame;
var
  Payload: AnsiString;
  Buf: array[0..4095] of Byte;
  H: TWsFrameHeader;
  Err: string;
  N, I: Integer;
  Written: PtrUInt;
  T0: QWord;
  Sizes: array[0..3] of Integer = (64, 512, 1024, 4096);
  K: array[0..3] of Byte = (1,2,3,4);
begin
  for N := 0 to High(Sizes) do
  begin
    SetLength(Payload, Sizes[N]);
    FillChar(Payload[1], Sizes[N], 'x');
    T0 := GetTickCount64;
    for I := 1 to 200000 do
      WsEncodeFrame(woText, PByte(PAnsiChar(Payload)), PtrUInt(Sizes[N]), True,
        True, K, @Buf[0], SizeOf(Buf), Written, Err);
    WriteLn(Format('%5d B encode: %6d ns/frame', [Sizes[N],
      (GetTickCount64 - T0) * 1000000 div 200000]));
    WsEncodeFrame(woText, PByte(PAnsiChar(Payload)), PtrUInt(Sizes[N]), True,
      True, K, @Buf[0], SizeOf(Buf), Written, Err);
    T0 := GetTickCount64;
    for I := 1 to 200000 do
      WsDecodeHeader(@Buf[0], Written, wrServer, WsDefaultMaxMessage, H, Err);
    WriteLn(Format('%5d B decode: %6d ns/frame', [Sizes[N],
      (GetTickCount64 - T0) * 1000000 div 200000]));
  end;
end.
