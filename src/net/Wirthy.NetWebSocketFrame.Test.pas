unit Wirthy.NetWebSocketFrame.Test;
{ RFC 6455 framing, tested with byte arrays and nothing else.

  WHY NO SOCKETS HERE. The framing rules are where hostile input lands - length
  fields, masking direction, control-frame constraints - and every one of them is
  a pure function of bytes. A framer that needs a socket to test gets tested far
  less, which is exactly backwards for the security-sensitive part.

  THE TESTS THAT MATTER MOST are the rejections, not the round trips. A framer
  that encodes and decodes correctly but accepts an unmasked client frame is
  broken in the way that gets a proxy abused, and a round-trip test would pass
  it. So each masking direction is asserted separately, and each has a test that
  fails if the check is removed. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, Wirthy.NetWebSocketFrame;

type
  TNetWebSocketFrameTest = class(TTestCase)
  private
    { Encode APayload into a frame and return the raw bytes as a string, so a
      test can inspect the header without a second helper per case. }
    function Encode(AOpcode: TWsOpcode; const APayload: AnsiString;
      AMask, AFin: Boolean; const AKey: array of Byte;
      out AErr: string): AnsiString;
    { Decode the header of ARaw and report the outcome. }
    function Decode(const ARaw: AnsiString; ARole: TWsRole;
      out AHdr: TWsFrameHeader; out AErr: string): TWsDecodeOutcome;
  published
    { ---- round trips ---- }
    procedure RoundTripText;
    procedure RoundTripBinary;
    procedure RoundTripPing;
    procedure RoundTripClose;
    procedure ContinuationRoundTrip;

    { ---- length boundaries: 125, 126, 127, 65535, 65536 ---- }
    procedure LengthBoundariesUseTheRightEncoding;
    procedure A64BitLengthWithTheHighBitSetIsRejected;

    { ---- masking, BOTH directions ---- }
    procedure MaskingRoundTrips;
    procedure AnUnmaskedClientFrameIsRejected;
    procedure AMaskedServerFrameIsRejected;

    { ---- protocol violations ---- }
    procedure ReservedBitsAreRejected;
    procedure AReservedOpcodeIsRejected;
    procedure AFragmentedControlFrameIsRejected;
    procedure AnOversizeControlFrameIsRejected;
    procedure AnOversizeDataFrameIsRefusedBeforeAllocating;

    { ---- truncation is 'need more', never a partial frame ---- }
    procedure ATruncatedHeaderNeedsMore;
    procedure ATruncatedExtendedLengthNeedsMore;
    procedure ATruncatedMaskKeyNeedsMore;

    { ---- encoding refuses to produce an illegal frame ---- }
    procedure EncodingAFragmentedControlFrameIsRefused;
    procedure EncodingIntoATooSmallDestinationIsRefused;
    procedure RequiredSizeMatchesWhatIsWritten;

    { ---- fuzz ---- }
    procedure RandomBytesNeverCrash;
  end;

implementation

function TNetWebSocketFrameTest.Encode(AOpcode: TWsOpcode;
  const APayload: AnsiString; AMask, AFin: Boolean; const AKey: array of Byte;
  out AErr: string): AnsiString;
var
  Cap, Written: PtrUInt;
begin
  AErr := '';
  Cap := WsRequiredFrameSize(Length(APayload), AMask);
  SetLength(Result, Cap);
  if not WsEncodeFrame(AOpcode, PByte(PAnsiChar(APayload)), PtrUInt(Length(APayload)),
    AMask, AFin, AKey, PByte(PAnsiChar(Result)), Cap, Written, AErr) then
  begin
    Result := '';
    Exit;
  end;
  SetLength(Result, Written);
end;

function TNetWebSocketFrameTest.Decode(const ARaw: AnsiString; ARole: TWsRole;
  out AHdr: TWsFrameHeader; out AErr: string): TWsDecodeOutcome;
begin
  Result := WsDecodeHeader(PByte(PAnsiChar(ARaw)), PtrUInt(Length(ARaw)),
    ARole, WsDefaultMaxMessage, AHdr, AErr);
end;

procedure TNetWebSocketFrameTest.RoundTripText;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  Raw := Encode(woText, 'hello', False, True, Key, Err);
  AssertTrue('encode: ' + Err, Raw <> '');
  AssertEquals('header', Ord(wdOk), Ord(Decode(Raw, wrClient, H, Err)));
  AssertTrue('fin', H.Fin);
  AssertEquals('opcode', Ord(woText), Ord(H.Opcode));
  AssertEquals('length', 5, Int64(H.PayloadLen));
  AssertEquals('payload', 'hello', Copy(Raw, H.HeaderLen + 1, 5));
end;

procedure TNetWebSocketFrameTest.RoundTripBinary;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  Raw := Encode(woBinary, #0#1#2#255, False, True, Key, Err);
  AssertTrue('encode: ' + Err, Raw <> '');
  AssertEquals('ok', Ord(wdOk), Ord(Decode(Raw, wrClient, H, Err)));
  AssertEquals('opcode', Ord(woBinary), Ord(H.Opcode));
  AssertEquals('length', 4, Int64(H.PayloadLen));
end;

procedure TNetWebSocketFrameTest.RoundTripPing;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  Raw := Encode(woPing, 'hi', False, True, Key, Err);
  AssertTrue('encode: ' + Err, Raw <> '');
  AssertEquals('ok', Ord(wdOk), Ord(Decode(Raw, wrClient, H, Err)));
  AssertEquals('opcode', Ord(woPing), Ord(H.Opcode));
end;

procedure TNetWebSocketFrameTest.RoundTripClose;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  { A close frame carries a 2-byte status code and no reason here: 1000 normal. }
  Raw := Encode(woClose, #$03#$E8, False, True, Key, Err);
  AssertTrue('encode: ' + Err, Raw <> '');
  AssertEquals('ok', Ord(wdOk), Ord(Decode(Raw, wrClient, H, Err)));
  AssertEquals('opcode', Ord(woClose), Ord(H.Opcode));
  AssertEquals('length', 2, Int64(H.PayloadLen));
end;

procedure TNetWebSocketFrameTest.ContinuationRoundTrip;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  Raw := Encode(woContinuation, 'tail', True, True, Key, Err);
  AssertTrue('encode: ' + Err, Raw <> '');
  AssertEquals('ok', Ord(wdOk), Ord(Decode(Raw, wrServer, H, Err)));
  AssertEquals('opcode', Ord(woContinuation), Ord(H.Opcode));
end;

{ The 7-bit field means 125 directly, 126 says "next 2 bytes", 127 says "next 8".
  Getting the boundary wrong by one silently misparses every larger frame, so all
  four boundaries are asserted independently. }
procedure TNetWebSocketFrameTest.LengthBoundariesUseTheRightEncoding;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
  Payload: AnsiString;
begin
  { 125 -> 7-bit inline, 2-byte header (unmasked) }
  Payload := StringOfChar('a', 125);
  Raw := Encode(woText, Payload, False, True, Key, Err);
  { Decode FIRST, then assert on the header. Comparing Decode's OUTCOME to a
    header length is the mistake this comment exists to stop being repeated -
    wdOk is 1, so it silently "passed" as a length of 1. }
  AssertEquals('125 decodes', Ord(wdOk), Ord(Decode(Raw, wrClient, H, Err)));
  AssertEquals('125 header len', 2, Int64(H.HeaderLen));
  AssertEquals('125 payload', 125, Int64(H.PayloadLen));

  { 126 -> extended 16-bit, 4-byte header }
  Payload := StringOfChar('a', 126);
  Raw := Encode(woText, Payload, False, True, Key, Err);
  Decode(Raw, wrClient, H, Err);
  AssertEquals('126 header len', 4, Int64(H.HeaderLen));
  AssertEquals('126 payload', 126, Int64(H.PayloadLen));

  { 127 is still 16-bit (the first value above 126) }
  Payload := StringOfChar('a', 127);
  Raw := Encode(woText, Payload, False, True, Key, Err);
  Decode(Raw, wrClient, H, Err);
  AssertEquals('127 header len', 4, Int64(H.HeaderLen));

  { 65535 is the last 16-bit value }
  Payload := StringOfChar('a', 65535);
  Raw := Encode(woText, Payload, False, True, Key, Err);
  Decode(Raw, wrClient, H, Err);
  AssertEquals('65535 header len', 4, Int64(H.HeaderLen));
  AssertEquals('65535 payload', 65535, Int64(H.PayloadLen));

  { 65536 crosses into the 64-bit form }
  Payload := StringOfChar('a', 65536);
  Raw := Encode(woText, Payload, False, True, Key, Err);
  Decode(Raw, wrClient, H, Err);
  AssertEquals('65536 header len', 10, Int64(H.HeaderLen));
  AssertEquals('65536 payload', 65536, Int64(H.PayloadLen));
end;

procedure TNetWebSocketFrameTest.A64BitLengthWithTheHighBitSetIsRejected;
var
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  { Build a client frame claiming a length with the top bit set. RFC 6455 5.2
    requires it to be 0; a set bit is a negative number smuggled through an
    unsigned field. Hand-built because the encoder would never produce it. }
  Raw := #$81#$FF + #$80#0#0#0#0#0#0#1 + 'abcd';
  AssertEquals('rejected', Ord(wdProtocolError), Ord(Decode(Raw, wrServer, H, Err)));
  AssertTrue('says why: ' + Err, Pos('high bit', Err) > 0);
end;

procedure TNetWebSocketFrameTest.MaskingRoundTrips;
var
  Key: array[0..3] of Byte = ($37, $FA, $21, $3D);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
  Payload: AnsiString;
begin
  Raw := Encode(woText, 'masked payload', True, True, Key, Err);
  AssertTrue('encode: ' + Err, Raw <> '');
  AssertEquals('ok', Ord(wdOk), Ord(Decode(Raw, wrServer, H, Err)));
  AssertTrue('masked flag', H.Masked);
  AssertEquals('mask key byte 0', 0, Ord(H.MaskKey[0]) - $37);

  { Unmask and compare: the payload on the wire must NOT be plaintext. }
  SetLength(Payload, Int64(H.PayloadLen));
  Move((PByte(PAnsiChar(Raw)) + H.HeaderLen)^, Payload[1], Int64(H.PayloadLen));
  AssertTrue('the wire does not carry plaintext', Payload <> 'masked payload');
  WsApplyMask(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload)), H.MaskKey);
  AssertEquals('unmasked', 'masked payload', Payload);
end;

{ RFC 6455 5.1: a server MUST fail the connection on an unmasked client frame.
  This is the check a one-directional implementation omits. }
procedure TNetWebSocketFrameTest.AnUnmaskedClientFrameIsRejected;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  Raw := Encode(woText, 'hi', False, True, Key, Err);
  AssertEquals('server rejects an unmasked frame',
    Ord(wdProtocolError), Ord(Decode(Raw, wrServer, H, Err)));
  AssertTrue('names the rule: ' + Err, Pos('not masked', Err) > 0);
  { And the SAME bytes are fine for a client: this is direction, not corruption. }
  AssertEquals('but a client accepts them',
    Ord(wdOk), Ord(Decode(Raw, wrClient, H, Err)));
end;

{ The mirror rule, and the one nobody writes a test for. }
procedure TNetWebSocketFrameTest.AMaskedServerFrameIsRejected;
var
  Key: array[0..3] of Byte = ($11, $22, $33, $44);
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  Raw := Encode(woText, 'hi', True, True, Key, Err);
  AssertEquals('client rejects a masked server frame',
    Ord(wdProtocolError), Ord(Decode(Raw, wrClient, H, Err)));
  AssertTrue('names the rule: ' + Err, Pos('masked', Err) > 0);
  AssertEquals('but a server accepts it',
    Ord(wdOk), Ord(Decode(Raw, wrServer, H, Err)));
end;

procedure TNetWebSocketFrameTest.ReservedBitsAreRejected;
var
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  { RSV1 set, text, masked, len 0. An extension we never negotiated. }
  Raw := #$C1#$80 + #0#0#0#0;
  AssertEquals('rejected', Ord(wdProtocolError), Ord(Decode(Raw, wrServer, H, Err)));
  AssertTrue('says why: ' + Err, Pos('reserved', Err) > 0);
end;

procedure TNetWebSocketFrameTest.AReservedOpcodeIsRejected;
var
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  { opcode 0x3 is reserved. }
  Raw := #$83#$80 + #0#0#0#0;
  AssertEquals('rejected', Ord(wdProtocolError), Ord(Decode(Raw, wrServer, H, Err)));
  AssertTrue('says why: ' + Err, Pos('opcode', Err) > 0);
end;

procedure TNetWebSocketFrameTest.AFragmentedControlFrameIsRejected;
var
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  { Encoded by hand: the encoder refuses to produce this (tested below), so the
    decoder must be tested against bytes a hostile peer could send. }
  Raw := #$09#$80 + #0#0#0#0;   { FIN=0, ping, masked, len 0 }
  AssertEquals('rejected', Ord(wdProtocolError), Ord(Decode(Raw, wrServer, H, Err)));
  AssertTrue('says why: ' + Err, Pos('fragmented', Err) > 0);
end;

procedure TNetWebSocketFrameTest.AnOversizeControlFrameIsRejected;
var
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  Err := '';
  { ping with declared length 126 - requires extended length, which control
    frames may never use. }
  Raw := #$89#$FE + #$00#$7E + #0#0#0#0;
  AssertEquals('rejected', Ord(wdProtocolError), Ord(Decode(Raw, wrServer, H, Err)));
  AssertTrue('says why: ' + Err, Pos('exceeds', Err) > 0);
end;

procedure TNetWebSocketFrameTest.AnOversizeDataFrameIsRefusedBeforeAllocating;
var
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
begin
  { Claim 1 TiB. The decoder must refuse on the claim; a moment's reflection says
    nobody is going to allocate it, and a framer that tries is one packet from
    OOM. }
  Raw := #$82#$FF + #$00#$00#$01#$00#$00#$00#$00#$00 + #0#0#0#0;
  { wdTooBig, not wdProtocolError: the frame is well-formed and the peer asked
    for more than we accept, which is a different thing from a parse failure and
    earns a different close code (1009, not 1002). }
  AssertEquals('refused as too big', Ord(wdTooBig), Ord(Decode(Raw, wrServer, H, Err)));
  AssertTrue('says why: ' + Err, Pos('limit', Err) > 0);
end;

procedure TNetWebSocketFrameTest.ATruncatedHeaderNeedsMore;
var
  H: TWsFrameHeader;
  Err: string;
begin
  AssertEquals('empty', Ord(wdNeedMore), Ord(Decode('', wrServer, H, Err)));
  AssertEquals('1 byte', Ord(wdNeedMore), Ord(Decode(#$81, wrServer, H, Err)));
end;

procedure TNetWebSocketFrameTest.ATruncatedExtendedLengthNeedsMore;
var
  H: TWsFrameHeader;
  Err: string;
begin
  { Says 16-bit length, supplies only one of the two bytes. }
  AssertEquals('needs more', Ord(wdNeedMore),
    Ord(Decode(#$81#$FE#$00, wrServer, H, Err)));
end;

procedure TNetWebSocketFrameTest.ATruncatedMaskKeyNeedsMore;
var
  H: TWsFrameHeader;
  Err: string;
begin
  { Masked, length 0, but only 2 of the 4 key bytes. }
  AssertEquals('needs more', Ord(wdNeedMore),
    Ord(Decode(#$81#$80#$01#$02, wrServer, H, Err)));
end;

procedure TNetWebSocketFrameTest.EncodingAFragmentedControlFrameIsRefused;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Raw: AnsiString;
  Err: string;
begin
  Raw := Encode(woPing, 'x', False, False, Key, Err);
  AssertEquals('refused', '', Raw);
  AssertTrue('says why: ' + Err, Pos('fragmented', Err) > 0);
end;

procedure TNetWebSocketFrameTest.EncodingIntoATooSmallDestinationIsRefused;
var
  Key: array[0..3] of Byte = (0, 0, 0, 0);
  Buf: array[0..3] of Byte;
  Written: PtrUInt;
  Err: string;
begin
  AssertFalse('too small',
    WsEncodeFrame(woText, PByte(PAnsiChar('hello')), 5, False, True, Key,
      @Buf[0], SizeOf(Buf), Written, Err));
  AssertTrue('says why: ' + Err, Pos('too small', Err) > 0);
end;

procedure TNetWebSocketFrameTest.RequiredSizeMatchesWhatIsWritten;
var
  Key: array[0..3] of Byte = (9, 8, 7, 6);
  Sizes: array[0..4] of PtrUInt = (0, 1, 125, 126, 65536);
  I: Integer;
  Buf: AnsiString;
  Written: PtrUInt;
  Err: string;
  Payload: AnsiString;
begin
  Err := '';
  for I := 0 to High(Sizes) do
  begin
    SetLength(Payload, Sizes[I]);
    if Sizes[I] > 0 then
      FillChar(Payload[1], Sizes[I], 'z');
    SetLength(Buf, WsRequiredFrameSize(Sizes[I], True));
    AssertTrue('encode ' + IntToStr(Sizes[I]) + ': ' + Err,
      WsEncodeFrame(woText, PByte(PAnsiChar(Payload)), Sizes[I], True, True, Key,
        PByte(PAnsiChar(Buf)), PtrUInt(Length(Buf)), Written, Err));
    AssertEquals('size predicts the write for ' + IntToStr(Sizes[I]),
      Int64(Length(Buf)), Int64(Written));
  end;
end;

procedure TNetWebSocketFrameTest.RandomBytesNeverCrash;
var
  I, J: Integer;
  Raw: AnsiString;
  H: TWsFrameHeader;
  Err: string;
  Seed: Cardinal;
begin
  { A deterministic PRNG so a failure is reproducible: a fuzz test that cannot be
    re-run is a story, not a test. }
  Seed := 12345;
  for I := 1 to 2000 do
  begin
    SetLength(Raw, 1 + (I mod 32));
    for J := 1 to Length(Raw) do
    begin
      { -Crtio includes OVERFLOW checking, and this LCG overflows a Cardinal by
        design - that is what an LCG does. Disabling the check for the two lines
        that are meant to wrap, rather than changing the generator, keeps the
        sequence reproducible. }
      {$PUSH}{$Q-}{$R-}
      Seed := Seed * 1103515245 + 12345;
      {$POP}
      Raw[J] := AnsiChar((Seed shr 16) and $FF);
    end;
    { The only acceptable outcomes are a verdict. Nothing may raise, and a
      "successful" parse of random bytes is not itself a problem - the caller
      then validates the opcode and length. }
    try
      WsDecodeHeader(PByte(PAnsiChar(Raw)), PtrUInt(Length(Raw)), wrServer,
        WsDefaultMaxMessage, H, Err);
    except
      on E: Exception do
        Fail('iteration ' + IntToStr(I) + ' raised ' + E.ClassName + ': ' + E.Message);
    end;
  end;
  AssertTrue('2000 random inputs handled', True);
end;

initialization
  RegisterTest(TNetWebSocketFrameTest);
end.
