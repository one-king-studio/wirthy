unit Wirthy.Base64;
{ Base64 (RFC 4648 section 4) at the LEAF, because two unrelated protocols need
  it and the one-way rule decides where it lives.

  WHY IT MOVED DOWN FROM src/net. It was written inside
  `Wirthy.NetWebSocketAccept` because the RFC 6455 accept key is
  `base64(SHA1(key + GUID))`. That was the wrong shelf the moment a second
  protocol wanted base64: Postgres SCRAM-SHA-256 sends a base64 client nonce
  and receives a base64 salt, and `src/database` is index 14 while `src/net` is
  index 2 - the one-way rule forbids the edge. Support is the leaf every
  library may use, so this is where it belongs.

  `WsBase64Encode`/`WsBase64Decode` remain in src/net as thin aliases, so no
  caller changes and the RFC 6455 code reads the same.

  THE TWO ASYMMETRIES ARE DELIBERATE, CARRIED OVER UNCHANGED:
    - ENCODE emits padding ('=') - both protocols require it.
    - DECODE accepts unpadded input AND tolerates embedded whitespace, because
      a peer that wraps a long value at 76 columns is doing what a human would
      and refusing it would reject a handshake a browser accepts. '=' ends the
      input (anything after it is ignored, as a lenient decoder does).
  A strict decoder is a different function; nothing needs one yet. }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

const
  { RFC 4648's alphabet, in index order. Exported so a test can assert the
    mapping rather than a whole encoded string.

    IT IS A STRING CONSTANT, SO IT IS 1-BASED: index 1 is 'A' and index 64 is
    '/'. Indexing it from 0 gives the wrong character for every value - the
    first version of this unit did exactly that and encoded 'f' as 'Yf==' (off
    by one in every position), which the RFC vector test caught. The encoder
    below adds 1 at each lookup; a reader should not have to guess which
    convention is in force. }
  Base64Alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

{ Encode ALen bytes at ABytes. An empty (or nil) input encodes to '' - not to
  a lone padding byte. }
function Base64Encode(ABytes: PByte; ALen: PtrUInt): string;

{ Decode AText. False on any byte outside the alphabet (after skipping
  whitespace); '=' terminates the input.

  ABytes is the caller's dynamic array and is resized exactly to the decoded
  length. On False it holds whatever was decoded before the bad byte, so a
  caller must check the result before trusting it. }
function Base64Decode(const AText: string; out ABytes: TBytes): Boolean;

implementation

function Base64Value(C: AnsiChar): Integer;
begin
  case C of
    'A'..'Z': Result := Ord(C) - Ord('A');
    'a'..'z': Result := Ord(C) - Ord('a') + 26;
    '0'..'9': Result := Ord(C) - Ord('0') + 52;
    '+': Result := 62;
    '/': Result := 63;
  else
    Result := -1;
  end;
end;

function Base64Encode(ABytes: PByte; ALen: PtrUInt): string;
var
  I: PtrUInt;
  Triple: Cardinal;
  Have: Integer;
  Out_: AnsiString;
begin
  Result := '';
  if (ABytes = nil) or (ALen = 0) then
    Exit;
  SetLength(Out_, ((ALen + 2) div 3) * 4);
  I := 0;
  while I < ALen do
  begin
    Have := Integer(ALen - I);
    if Have > 3 then
      Have := 3;
    Triple := Cardinal(ABytes[I]) shl 16;
    if Have > 1 then
      Triple := Triple or (Cardinal(ABytes[I + 1]) shl 8);
    if Have > 2 then
      Triple := Triple or Cardinal(ABytes[I + 2]);

    { + 1 ON EVERY LOOKUP: Base64Alphabet is a string constant and therefore
      1-based (index 1 is 'A'). Without it every character is the one before
      the right one - 'Z' becomes 'Y' - which is what the RFC vector test
      caught on the first run. }
    Out_[((I div 3) * 4) + 1] := Base64Alphabet[((Triple shr 18) and $3F) + 1];
    Out_[((I div 3) * 4) + 2] := Base64Alphabet[((Triple shr 12) and $3F) + 1];
    if Have > 1 then
      Out_[((I div 3) * 4) + 3] := Base64Alphabet[((Triple shr 6) and $3F) + 1]
    else
      Out_[((I div 3) * 4) + 3] := '=';
    if Have > 2 then
      Out_[((I div 3) * 4) + 4] := Base64Alphabet[(Triple and $3F) + 1]
    else
      Out_[((I div 3) * 4) + 4] := '=';
    Inc(I, 3);
  end;
  Result := string(Out_);
end;

function Base64Decode(const AText: string; out ABytes: TBytes): Boolean;
var
  I, Acc, Bits, OutLen, V: Integer;
begin
  Result := False;
  { ceil(3/4) of the input, plus 3 for the tail: an allocation, then a shrink.
    The length is the CALLER's, so a hostile 10 MB string allocates 7.5 MB -
    which is the caller's problem to bound, and the protocol layer does. }
  SetLength(ABytes, (Length(AText) * 3) div 4 + 3);
  OutLen := 0;
  Acc := 0;
  Bits := 0;
  for I := 1 to Length(AText) do
  begin
    if AText[I] = '=' then
      Break;
    V := Base64Value(AnsiChar(AText[I]));
    if V < 0 then
    begin
      { WHITESPACE IS TOLERATED, anything else is a refusal. A wrapped value is
        what a human would produce; an invalid character means the peer sent
        something that is not base64 at all. }
      if (AText[I] = ' ') or (AText[I] = #9) or (AText[I] = #10) or (AText[I] = #13) then
        Continue;
      Exit;
    end;
    Acc := (Acc shl 6) or V;
    Inc(Bits, 6);
    if Bits >= 8 then
    begin
      Dec(Bits, 8);
      ABytes[OutLen] := Byte((Acc shr Bits) and $FF);
      Inc(OutLen);
    end;
  end;
  SetLength(ABytes, OutLen);
  Result := True;
end;

end.
