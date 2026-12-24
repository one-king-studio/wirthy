unit Wirthy.Base64.Test;
{ RFC 4648 base64, with the two leniencies the decoders in this tree rely on
  stated as tests rather than assumed.

  THE VECTORS ARE RFC 4648 SECTION 10's, verbatim. The leniencies are NOT in
  the RFC: padding is emitted on encode, unpadded input and embedded whitespace
  are accepted on decode. Those are tested separately and labelled, so a
  reader can tell which behaviour is the standard and which is ours. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, Wirthy.Base64;

type
  TBase64Test = class(TTestCase)
  private
    function Enc(const AText: AnsiString): string;
    function Dec(const AText: string; out ABytes: TBytes): Boolean;
  published
    { ---- RFC 4648 section 10 vectors ---- }
    procedure EncodesTheRfc4648Vectors;
    procedure DecodesTheRfc4648Vectors;
    procedure RoundTripsEveryLengthUpTo64;

    { ---- degenerate inputs ---- }
    procedure EmptyInputEncodesToEmptyAndDecodesToNothing;
    procedure LooksUpTheAlphabetInIndexOrder;

    { ---- the deliberate leniencies ---- }
    procedure DecodeAcceptsUnpaddedInput;
    procedure DecodeSkipsEmbeddedWhitespace;
    procedure DecodeStopsAtPaddingAndIgnoresWhatFollows;
    procedure DecodeRejectsAByteOutsideTheAlphabet;
  end;

implementation

function TBase64Test.Enc(const AText: AnsiString): string;
begin
  Result := Base64Encode(PByte(PAnsiChar(AText)), PtrUInt(Length(AText)));
end;

function TBase64Test.Dec(const AText: string; out ABytes: TBytes): Boolean;
begin
  Result := Base64Decode(AText, ABytes);
end;

procedure TBase64Test.EncodesTheRfc4648Vectors;
begin
  AssertEquals('""', '', Enc(''));
  AssertEquals('"f"', 'Zg==', Enc('f'));
  AssertEquals('"fo"', 'Zm8=', Enc('fo'));
  AssertEquals('"foo"', 'Zm9v', Enc('foo'));
  AssertEquals('"foob"', 'Zm9vYg==', Enc('foob'));
  AssertEquals('"fooba"', 'Zm9vYmE=', Enc('fooba'));
  AssertEquals('"foobar"', 'Zm9vYmFy', Enc('foobar'));
  { The RFC's own "Man" example. }
  AssertEquals('"Man"', 'TWFu', Enc('Man'));
  AssertEquals('"Ma"', 'TWE=', Enc('Ma'));
  AssertEquals('"M"', 'TQ==', Enc('M'));
end;

procedure TBase64Test.DecodesTheRfc4648Vectors;
var
  B: TBytes;
begin
  AssertTrue('"Zg=="', Dec('Zg==', B));
  { COMPARED AS BYTES, not by casting @B[0] to a string: a dynamic array has no
    NUL terminator, so reading it as a C string runs past the end and picks up
    whatever the heap holds. The debug build happened to see a zero; the leak
    build did not, and the MOJIBake was the gate catching a bad test. }
  AssertEquals('one byte', 1, Length(B));
  AssertEquals('f', Ord('f'), B[0]);

  AssertTrue('"Zm8="', Dec('Zm8=', B));
  AssertEquals('fo', 2, Length(B));
  AssertEquals('f', Ord('f'), B[0]);
  AssertEquals('o', Ord('o'), B[1]);

  AssertTrue('"Zm9vYmFy"', Dec('Zm9vYmFy', B));
  AssertEquals('foobar', 6, Length(B));
  AssertEquals('f', Ord('f'), B[0]);
  AssertEquals('r', Ord('r'), B[5]);
end;

procedure TBase64Test.RoundTripsEveryLengthUpTo64;
var
  Src: AnsiString;
  I, J: Integer;
  B: TBytes;
begin
  { Every length, every byte value: an encoder and a decoder that agree only on
    the RFC's seven vectors can still disagree at a length boundary (3, 4, 63,
    64 - where the padding count changes). }
  for I := 1 to 64 do
  begin
    SetLength(Src, I);
    for J := 1 to I do
      Src[J] := AnsiChar((J * 7 + I) and $FF);
    AssertTrue('decode ' + IntToStr(I), Dec(Enc(Src), B));
    AssertEquals('length ' + IntToStr(I), I, Length(B));
    for J := 1 to I do
      AssertEquals('byte ' + IntToStr(J) + ' of ' + IntToStr(I),
        Ord(Src[J]), B[J - 1]);
  end;
end;

procedure TBase64Test.EmptyInputEncodesToEmptyAndDecodesToNothing;
var
  B: TBytes;
begin
  AssertEquals('encode nil', '',
    Base64Encode(nil, 0));
  AssertTrue('decode empty', Dec('', B));
  AssertEquals('nothing decoded', 0, Length(B));
end;

procedure TBase64Test.LooksUpTheAlphabetInIndexOrder;
begin
  { Index 0 is 'A', 25 is 'Z', 26 is 'a', 51 is 'z', 52 is '0', 61 is '9',
    62 is '+', 63 is '/'. An alphabet in the wrong order encodes everything
    wrong; asserting the table beats asserting one string. }
  AssertEquals('len', 64, Length(Base64Alphabet));
  AssertEquals('0', 'A', Base64Alphabet[1]);
  AssertEquals('25', 'Z', Base64Alphabet[26]);
  AssertEquals('26', 'a', Base64Alphabet[27]);
  AssertEquals('51', 'z', Base64Alphabet[52]);
  AssertEquals('52', '0', Base64Alphabet[53]);
  AssertEquals('61', '9', Base64Alphabet[62]);
  AssertEquals('62', '+', Base64Alphabet[63]);
  AssertEquals('63', '/', Base64Alphabet[64]);
end;

procedure TBase64Test.DecodeAcceptsUnpaddedInput;
var
  B: TBytes;
begin
  { DELIBERATE LENIENCY, not RFC 4648: a peer that omits the padding is
    common. 'Zg' decodes to the same single byte as 'Zg=='. }
  AssertTrue('Zg', Dec('Zg', B));
  AssertEquals('one byte', 1, Length(B));
  AssertEquals('f', Ord('f'), B[0]);

  AssertTrue('Zm8', Dec('Zm8', B));
  AssertEquals('two bytes', 2, Length(B));
end;

procedure TBase64Test.DecodeSkipsEmbeddedWhitespace;
var
  B: TBytes;
begin
  { DELIBERATE LENIENCY: a value wrapped at 76 columns by a human or a mail
    client is still base64. Refusing it would reject a handshake a browser
    accepts. }
  AssertTrue('wrapped', Dec('Zm9v'#13#10'YmFy', B));
  AssertEquals('six bytes', 6, Length(B));
  AssertEquals('f', Ord('f'), B[0]);
  AssertEquals('r', Ord('r'), B[5]);
end;

procedure TBase64Test.DecodeStopsAtPaddingAndIgnoresWhatFollows;
var
  B: TBytes;
begin
  AssertTrue('trailing junk after the padding', Dec('Zg==!!!!', B));
  AssertEquals('one byte', 1, Length(B));
end;

procedure TBase64Test.DecodeRejectsAByteOutsideTheAlphabet;
var
  B: TBytes;
begin
  { The strict half: a character that is not base64 is a refusal, not a
    silently skipped byte - skipping would make two different strings decode
    to the same value. }
  AssertFalse('!!!!', Dec('!!!!', B));
  AssertFalse('a dash', Dec('ab-c', B));
  AssertFalse('a dot', Dec('ab.c', B));
end;

initialization
  RegisterTest(TBase64Test);
end.
