unit Wirthy.NetWebSocketAccept;
{ The RFC 6455 accept-key computation: base64 and SHA-1, at the PROTOCOL layer.

  WHY THIS IS IN src/net AND NOT WITH THE HANDSHAKE. It was written inside
  `HttpWebSocketUpgrade.pas` first, and the architecture test rejected it:
  `NetWebSocketClient` lives at src/net (index 2) and needs the accept key to
  VERIFY a server's reply, so computing it in src/http (index 15) created a
  downstream dependency - exactly the one-way rule the project enforces with a
  test rather than a convention.

  The split is not a workaround for the rule. Computing and CHECKING an accept key
  is RFC 6455 work - a GUID and a hash - while validating `Upgrade:` headers and
  writing a 101 is HTTP work and stays in src/http. The rule pointed at the
  correct boundary rather than merely forbidding the first attempt.

  SHA-1 HERE IS NOT A SECURITY CHOICE. RFC 6455 specifies it for this field, which
  proves the peer understood the protocol: a correlation check, not a signature.
  SHA-1 is broken for collision resistance, and a reader finding it in a TLS-era
  codebase deserves to know why it is present. }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

const
  { RFC 6455 1.3: the GUID concatenated with the client key before hashing. A
    fixed string - not a secret, not a nonce - and one wrong character makes every
    handshake fail. }
  WsHandshakeGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

function WsBase64Decode(const AText: string; out ABytes: TBytes): Boolean;
function WsBase64Encode(ABytes: PByte; ALen: PtrUInt): string;

{ base64(SHA1(client key + GUID)). The hash is over the client's base64 TEXT, not
  the decoded nonce: hashing the decoded bytes yields a plausible-looking value
  that every client rejects, which is the classic one-line mistake here. }
function WsAcceptKey(const AClientKey: string): string;

implementation

uses
  sha1;

const
  B64Alphabet: array[0..63] of AnsiChar =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

function B64Value(C: AnsiChar): Integer;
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

function WsBase64Decode(const AText: string; out ABytes: TBytes): Boolean;
var
  I, Acc, Bits, OutLen: Integer;
  V: Integer;
begin
  Result := False;
  SetLength(ABytes, (Length(AText) * 3) div 4 + 3);
  OutLen := 0;
  Acc := 0;
  Bits := 0;
  for I := 1 to Length(AText) do
  begin
    if AText[I] = '=' then
      Break;
    V := B64Value(AText[I]);
    { Whitespace is not legal base64, but some clients wrap long values. Treating
      it as an error would reject a handshake a browser would accept. }
    if V < 0 then
    begin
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

function WsBase64Encode(ABytes: PByte; ALen: PtrUInt): string;
var
  I: PtrUInt;
  Triple: Cardinal;
  Have: Integer;
  Out: AnsiString;
begin
  Result := '';
  if (ABytes = nil) or (ALen = 0) then
    Exit;
  SetLength(Out, ((ALen + 2) div 3) * 4);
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

    Out[((I div 3) * 4) + 1] := B64Alphabet[(Triple shr 18) and $3F];
    Out[((I div 3) * 4) + 2] := B64Alphabet[(Triple shr 12) and $3F];
    if Have > 1 then
      Out[((I div 3) * 4) + 3] := B64Alphabet[(Triple shr 6) and $3F]
    else
      Out[((I div 3) * 4) + 3] := '=';
    if Have > 2 then
      Out[((I div 3) * 4) + 4] := B64Alphabet[Triple and $3F]
    else
      Out[((I div 3) * 4) + 4] := '=';
    Inc(I, 3);
  end;
  Result := string(Out);
end;

function WsAcceptKey(const AClientKey: string): string;
var
  Src: AnsiString;
  Digest: TSHA1Digest;
  Ctx: TSHA1Context;
begin
  { The hash is over the client's base64 TEXT plus the GUID, not over the decoded
    nonce. Hashing the decoded bytes produces a plausible-looking accept value
    that every client rejects, which is the classic one-line mistake here. }
  Src := AnsiString(AClientKey + WsHandshakeGuid);
  SHA1Init(Ctx);
  SHA1Update(Ctx, PByte(PAnsiChar(Src))^, PtrUInt(Length(Src)));
  SHA1Final(Ctx, Digest);
  Result := WsBase64Encode(PByte(@Digest[0]), SizeOf(Digest));
end;

{ Case-insensitive "does this header contain the token", because
  `Connection: keep-alive, Upgrade` is legal and common. Testing for equality with
  'upgrade' rejects a browser that did everything right. }

end.
