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

{ Thin aliases over Wirthy.Base64 (src/support). Kept because the RFC 6455 code
  reads in its own terms and a caller should not care where base64 lives. }
function WsBase64Decode(const AText: string; out ABytes: TBytes): Boolean;
function WsBase64Encode(ABytes: PByte; ALen: PtrUInt): string;

{ base64(SHA1(client key + GUID)). The hash is over the client's base64 TEXT, not
  the decoded nonce: hashing the decoded bytes yields a plausible-looking value
  that every client rejects, which is the classic one-line mistake here. }
function WsAcceptKey(const AClientKey: string): string;

implementation

uses
  { BOTH LEAF UNITS IN src/support (index 1); this is index 2, so the edges
    point up. SHA-1 is our own (Wirthy.Hash) and not the RTL's `sha1` unit: the
    tree's hashing is first-party so it can be read in full and so the same
    primitives serve the Postgres driver's SCRAM-SHA-256.

    BASE64 LIVES IN src/support BECAUSE TWO PROTOCOLS SHARE IT, not because the
    rule forced it: `src/database` is index 13 and COULD use `src/net` (index
    2 - the gate refuses only an edge to a HIGHER index). An earlier comment
    here claimed otherwise and was wrong. A leaf shared by the WebSocket
    handshake and SCRAM still belongs on the leaf shelf. }
  Wirthy.Hash, Wirthy.Base64;

function WsBase64Decode(const AText: string; out ABytes: TBytes): Boolean;
begin
  { A THIN ALIAS, not a wrapper with a second implementation: one base64 in the
    tree. The RFC 6455 names stay so the WebSocket code reads as it did. }
  Result := Base64Decode(AText, ABytes);
end;

function WsBase64Encode(ABytes: PByte; ALen: PtrUInt): string;
begin
  Result := Base64Encode(ABytes, ALen);
end;

function WsAcceptKey(const AClientKey: string): string;
var
  Src: AnsiString;
  Digest: TSha1Digest;
begin
  { The hash is over the client's base64 TEXT plus the GUID, not over the decoded
    nonce. Hashing the decoded bytes produces a plausible-looking accept value
    that every client rejects, which is the classic one-line mistake here. }
  Src := AnsiString(AClientKey + WsHandshakeGuid);
  Digest := Sha1Of(PByte(PAnsiChar(Src)), PtrUInt(Length(Src)));
  Result := WsBase64Encode(PByte(@Digest[0]), SizeOf(Digest));
end;

{ Case-insensitive "does this header contain the token", because
  `Connection: keep-alive, Upgrade` is legal and common. Testing for equality with
  'upgrade' rejects a browser that did everything right. }

end.
