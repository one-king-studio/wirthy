unit Wirthy.EventWire.Test;
{ Tests for EventWire - the bus framing (docs/features/Events/).

  NO SOCKET. Framing is pure, so every test here is a byte-array test - the same
  payoff the RESP codec gets from the same separation.

  The load-bearing test is TruncationIsNeedMoreAtEveryOffset: the reader's retry
  loop depends on a truncated buffer consuming NOTHING, and it must hold at every
  possible truncation point, not just the convenient one. A single-case version of
  this test would pass while the reader corrupted a stream. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.EventWire;

type
  TEventWireTest = class(TTestCase)
  published
    procedure FrameRoundTripsEveryKind;
    procedure TruncationIsNeedMoreAtEveryOffset;
    procedure TwoFramesDecodeTheFirstOnly;
    procedure CorruptLengthIsAnErrorAndConsumesNothing;
    procedure UnknownKindIsAnError;
    procedure OverMaxFrameIsRefusedAtEncode;
    procedure BufferTooSmallIsRefused;
    procedure BinaryPayloadRoundTrips;
    procedure EmptyPayloadRoundTrips;
    procedure EmptyNameRoundTrips;
    procedure LongNameRoundTrips;
  end;

implementation

{ One frame, encoded into a string so a test can slice it cheaply.

  The buffer is SIZED FROM FrameSize rather than fixed, because a 1 KiB scratch
  buffer failed the 60,000-byte long-name test - and a helper that silently
  cannot express a legal frame is a harness bug that looks like a product bug. }
function EncodeToStr(AKind: TBusFrameKind; const AName, APayload: string): string;
var
  Buf: PByte;
  Written: PtrUInt;
  Cap: PtrUInt;
begin
  Cap := FrameSize(AKind, AName, APayload) + 64;
  GetMem(Buf, Cap);
  try
    if not FrameEncode(AKind, AName, APayload, Buf, Cap, Written) then
      raise Exception.Create('encode failed in test setup');
    SetLength(Result, Written);
    Move(Buf^, Result[1], Written);
  finally
    FreeMem(Buf);
  end;
end;

procedure TEventWireTest.FrameRoundTripsEveryKind;
var
  K: TBusFrameKind;
  S: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
begin
  for K := Low(TBusFrameKind) to High(TBusFrameKind) do
  begin
    S := EncodeToStr(K, 'order.created', 'id=42');
    AssertTrue('decodes: ' + IntToStr(Ord(K)),
      FrameDecode(PByte(S), PtrUInt(Length(S)), F, Consumed, Err));
    AssertEquals('kind preserved', Ord(K), Ord(F.Kind));
    AssertEquals('name preserved', 'order.created', F.Name);
    AssertEquals('payload preserved', 'id=42', F.Payload);
    AssertEquals('consumed the whole frame', PtrUInt(Length(S)), Consumed);
    AssertEquals('no error', '', Err);
  end;
end;

procedure TEventWireTest.TruncationIsNeedMoreAtEveryOffset;
var
  S: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
  Cut: Integer;
begin
  { EVERY offset, not one. For each truncation: decode must report False, consume
    NOTHING, and report NO error - because "need more" and "corrupt" send the
    caller down different paths, and confusing them either drops a valid frame or
    resumes a broken stream. }
  S := EncodeToStr(fkPublish, 'evt', 'payload');
  for Cut := 0 to Length(S) - 1 do
  begin
    F.Name := 'sentinel';
    AssertFalse('truncated at ' + IntToStr(Cut) + ' must not decode',
      FrameDecode(PByte(S), PtrUInt(Cut), F, Consumed, Err));
    AssertEquals('consumed nothing at ' + IntToStr(Cut), 0, Consumed);
    AssertEquals('need-more is not an error at ' + IntToStr(Cut), '', Err);
  end;
  { And the full length decodes, so the loop above is not passing vacuously. }
  AssertTrue('the untruncated frame decodes',
    FrameDecode(PByte(S), PtrUInt(Length(S)), F, Consumed, Err));
end;

procedure TEventWireTest.TwoFramesDecodeTheFirstOnly;
var
  S1, S2: string;
  Both: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
begin
  { A buffer holding several frames must consume EXACTLY one, so the caller
    advances correctly. Getting this wrong silently duplicates or skips events. }
  S1 := EncodeToStr(fkPublish, 'first', 'a');
  S2 := EncodeToStr(fkPublish, 'second', 'b');
  Both := S1 + S2;

  AssertTrue('decodes the first',
    FrameDecode(PByte(Both), PtrUInt(Length(Both)), F, Consumed, Err));
  AssertEquals('first name', 'first', F.Name);
  AssertEquals('consumed exactly the first frame', PtrUInt(Length(S1)), Consumed);

  { And from the remainder, the second. }
  AssertTrue('decodes the second',
    FrameDecode(PByte(Both) + Consumed, PtrUInt(Length(Both)) - Consumed,
      F, Consumed, Err));
  AssertEquals('second name', 'second', F.Name);
end;

procedure TEventWireTest.CorruptLengthIsAnErrorAndConsumesNothing;
var
  S: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
begin
  { A length beyond BusMaxFrame cannot come from an honest peer, so the stream is
    desynchronised. Reported as an ERROR, not as need-more: waiting for a frame
    that will never arrive is a hang, and resuming is garbage delivery. }
  S := EncodeToStr(fkPublish, 'evt', 'x');
  { Overwrite the length with something enormous. }
  PByte(S)[0] := $FF;
  PByte(S)[1] := $FF;
  PByte(S)[2] := $FF;
  PByte(S)[3] := $7F;
  AssertFalse('a huge length is refused',
    FrameDecode(PByte(S), PtrUInt(Length(S)), F, Consumed, Err));
  AssertEquals('consumed nothing', 0, Consumed);
  AssertTrue('and it IS an error', Err <> '');
end;

procedure TEventWireTest.UnknownKindIsAnError;
var
  S: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
begin
  { Byte 4 is the kind. 200 is not one. A complete frame with a bad kind is
    corruption, not a short read. }
  S := EncodeToStr(fkPublish, 'evt', 'x');
  PByte(S)[4] := 200;
  AssertFalse('unknown kind is refused',
    FrameDecode(PByte(S), PtrUInt(Length(S)), F, Consumed, Err));
  AssertEquals('consumed nothing', 0, Consumed);
  AssertTrue('and it IS an error', Err <> '');
end;

procedure TEventWireTest.OverMaxFrameIsRefusedAtEncode;
var
  Buf: PByte;
  Written: PtrUInt;
  Huge: string;
begin
  { Refused, never truncated: a truncated frame is silent corruption, a refusal
    is a bug the caller sees. }
  Huge := StringOfChar('x', BusMaxFrame + 1);
  GetMem(Buf, BusMaxFrame + 4096);
  try
    AssertFalse('over-long frame refused',
      FrameEncode(fkPublish, 'evt', Huge, Buf, BusMaxFrame + 4096, Written));
    AssertEquals('nothing written', 0, Written);
  finally
    FreeMem(Buf);
  end;
end;

procedure TEventWireTest.BufferTooSmallIsRefused;
var
  Buf: array[0..7] of Byte;
  Written: PtrUInt;
begin
  { A small buffer must be refused rather than written past. }
  AssertFalse('a small buffer is refused',
    FrameEncode(fkPublish, 'evt', 'a longish payload here', @Buf[0],
      SizeOf(Buf), Written));
  AssertEquals('nothing written', 0, Written);
end;

procedure TEventWireTest.BinaryPayloadRoundTrips;
var
  Payload: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
  Buf: array[0..255] of Byte;
  Written: PtrUInt;
begin
  { The bus is binary-safe: a payload with NUL and high bytes must come back
    byte-identical. Anything else means the format has an escaping convention
    nobody documented. }
  Payload := 'a' + #0 + 'b' + #255 + #254 + 'c';
  AssertTrue('encodes',
    FrameEncode(fkDeliver, 'evt', Payload, @Buf[0], SizeOf(Buf), Written));
  AssertTrue('decodes',
    FrameDecode(@Buf[0], Written, F, Consumed, Err));
  AssertEquals('binary payload preserved exactly', Payload, F.Payload);
end;

procedure TEventWireTest.EmptyPayloadRoundTrips;
var
  S: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
begin
  { A name-only event is legitimate - a signal, not a document. }
  S := EncodeToStr(fkPublish, 'cache.invalidate', '');
  AssertTrue('decodes',
    FrameDecode(PByte(S), PtrUInt(Length(S)), F, Consumed, Err));
  AssertEquals('name preserved', 'cache.invalidate', F.Name);
  AssertEquals('empty payload preserved', '', F.Payload);
end;

procedure TEventWireTest.EmptyNameRoundTrips;
var
  S: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
begin
  { The BUS tolerates an empty name so the framing has no special case; the
    POLICY of rejecting one belongs to Publish, which knows why. }
  S := EncodeToStr(fkHello, '', 'subscriptions');
  AssertTrue('decodes',
    FrameDecode(PByte(S), PtrUInt(Length(S)), F, Consumed, Err));
  AssertEquals('empty name preserved', '', F.Name);
  AssertEquals('payload preserved', 'subscriptions', F.Payload);
end;

procedure TEventWireTest.LongNameRoundTrips;
var
  Name: string;
  S: string;
  F: TBusFrame;
  Consumed: PtrUInt;
  Err: string;
begin
  { The name length is 2 bytes, so 65535 is the ceiling. A name near it must
    still round-trip: off-by-one here would truncate a routing key and deliver
    events to nobody, silently. }
  Name := StringOfChar('n', 60000);
  S := EncodeToStr(fkPublish, Name, 'p');
  AssertTrue('decodes',
    FrameDecode(PByte(S), PtrUInt(Length(S)), F, Consumed, Err));
  AssertEquals('long name preserved', Length(Name), Length(F.Name));
  AssertEquals('and is the same text', Name, F.Name);
end;

initialization
  RegisterTest(TEventWireTest);

end.
