unit Wirthy.PgAuth;
{ The Postgres authentication exchange: the bytes a client sends and the state
  it keeps, with no socket and no reactor.

  EVERYTHING HERE IS DRIVEN BY A PAYLOAD. `TPgAuth.Handle` takes the bytes of
  an `Authentication*` message (after the type byte and the length) and returns
  what to send back, or that the exchange is finished. That is what makes the
  whole thing a unit test: the RFC 7677 vector is a few byte arrays.

  THREE MECHANISMS, IN THE ORDER THE SERVER PICKS THEM:
    - AuthenticationCleartextPassword (3) - the password, verbatim;
    - AuthenticationMD5Password (5) - md5("md5" + md5(password + user) + salt);
    - AuthenticationSASL (10) + SASLContinue (11) + SASLFinal (12) -
      SCRAM-SHA-256, the modern default.
  The mechanism is the SERVER's choice (it lists them in the SASL message); the
  client picks SCRAM-SHA-256 when offered and refuses otherwise, rather than
  falling back to a weaker one silently.

  SCRAM-SHA-256 (RFC 5802, RFC 7677) IS THE POINT. It proves the password
  without sending it, and the server proves back that it knows the stored key.
  The composition is published and the test asserts the RFC's own vector:

      SaltedPassword = PBKDF2(HMAC-SHA-256, password, salt, i, 32)
      ClientKey      = HMAC(SaltedPassword, "Client Key")
      StoredKey      = SHA-256(ClientKey)
      AuthMessage    = client-first-bare , server-first , client-final-without-proof
      ClientSignature= HMAC(StoredKey, AuthMessage)
      ClientProof    = ClientKey XOR ClientSignature
      ServerSignature= HMAC(HMAC(SaltedPassword, "Server Key"), AuthMessage)

  WHAT IS CHECKED RATHER THAN TRUSTED: the server nonce must START WITH the
  client nonce (a server that returns its own nonce is replaying or confused,
  and the proof would be over a nonce we never chose); a mandatory extension
  ('m=') is refused (this client does not implement one, and ignoring it is
  answering a question without reading it); an iteration count of zero is
  refused (PBKDF2 is defined with c >= 1, and c = 0 leaves the salted password
  equal to the password); and the server signature is compared in constant
  time - a mismatch means the peer does not know the password, and
  authenticating it would let an impostor in. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Hash, Wirthy.Base64;

type
  { What the server asked for. The four SASL-ish kinds are one exchange; the
    enum names each message so a caller can switch without arithmetic. }
  TPgAuthCode = (
    akOk,             { 0: AuthenticationOk - the exchange is over }
    akCleartext,      { 3 }
    akMd5Password,    { 5 }
    akSasl,           { 10: a list of mechanism names }
    akSaslContinue,   { 11: the server-first message }
    akSaslFinal);     { 12: the server signature }

  TPgAuthMessage = record
    Kind: TPgAuthCode;
    Code: LongWord;
    { The bytes after the int32 code. A VIEW into the caller's payload. }
    Data: TSlice;
  end;

  { What the exchange did.

    arNeedReply  AReply holds the payload to send (framed as a 'p' message)
    arAwaitOk    nothing to send: the SCRAM server signature has been verified
                 and the only message left is the server's AuthenticationOk
    arDone       the exchange is over (AuthenticationOk arrived)
    arFailed     it failed; AErr says why

    arAwaitOk IS NOT arNeedReply WITH AN EMPTY STRING. Framing an empty 'p'
    message is a MALFORMED frontend message, and a live Postgres 19 answers it
    `invalid frontend message type 112` - which is exactly what happened
    before this value existed. Nothing to send means send NOTHING. }
  TPgAuthResult = (arNeedReply, arAwaitOk, arDone, arFailed);

  { ONE CLIENT'S AUTH EXCHANGE. Not reusable: it holds the nonces and the
    expected server signature of a single handshake. }
  TPgAuth = class
  private
    FUser: string;
    FPassword: string;
    FClientNonce: string;
    FClientFirstBare: string;
    FServerSignature: TSha256Digest;
    FHaveServerSignature: Boolean;
    FFinalSent: Boolean;
    FFailed: Boolean;
  public
    { AClientNonce is injectable so the RFC's vector reproduces exactly. An
      empty nonce means "generate one" - see PgNewNonce. }
    constructor Create(const AUser, APassword, AClientNonce: string);

    { Handle one Authentication* payload. On arNeedReply, AReply is the reply's
      PAYLOAD (the caller frames it as 'p'). On arFailed, AErr says why. }
    function Handle(const APayload: TSlice; out AReply: string;
      out AErr: string): TPgAuthResult;

    { True once the server signature has been verified. }
    property HaveServerSignature: Boolean read FHaveServerSignature;
  end;

{ Classify an Authentication* payload: a big-endian int32 code and the data
  that follows it. False on a payload shorter than the code or an unknown code
  - an unknown code is REFUSED, not treated as "continue", because that is how
  an unsupported requirement gets silently passed over. }
function PgParseAuthMessage(const APayload: TSlice; out AMsg: TPgAuthMessage;
  out AErr: string): Boolean;

{ SASLInitialResponse: mechanism name (NUL), int32 length of the response,
  then the response bytes. }
function PgSaslInitialResponse(const AMechanism, AResponse: string): string;

{ SASLResponse: the message alone, no header. }
function PgSaslResponse(const AResponse: string): string;

{ md5 as Postgres uses it: md5("md5" + md5(password + user) + salt), lower-case
  hex. The OUTER hash is over the 32 ASCII hex characters of the inner one, not
  over its 16 raw bytes - the classic one-line mistake. }
function PgMd5Password(const AUser, APassword: string; const ASalt: TSlice): string;

{ A client nonce for SCRAM: 18 random bytes, base64, no '=' (a 24-character
  result, which is the RFC's own shape). Uses the OS CSPRNG when it can
  (/dev/urandom) and falls back to the clock and pid otherwise - the fallback
  is correlated, not unpredictable, and is a stated ceiling rather than a
  claimed property. }
function PgNewNonce: string;

implementation

uses
  BaseUnix;

const
  AuthOk = 0;
  AuthCleartext = 3;
  AuthMd5Password = 5;
  AuthSasl = 10;
  AuthSaslContinue = 11;
  AuthSaslFinal = 12;

function ReadBE32(P: PByte): LongWord; inline;
begin
  Result := (LongWord(P[0]) shl 24) or (LongWord(P[1]) shl 16) or
            (LongWord(P[2]) shl 8) or LongWord(P[3]);
end;

function PgParseAuthMessage(const APayload: TSlice; out AMsg: TPgAuthMessage;
  out AErr: string): Boolean;
var
  Code: LongWord;
begin
  AMsg.Kind := akOk;
  AMsg.Code := 0;
  AMsg.Data := SliceEmpty;
  AErr := '';
  Result := False;

  if (APayload.P = nil) or (APayload.Len < 4) then
  begin
    AErr := 'Postgres Authentication message is shorter than its 4-byte code';
    Exit;
  end;

  Code := ReadBE32(APayload.P);
  AMsg.Code := Code;
  AMsg.Data := SliceOf(APayload.P + 4, APayload.Len - 4);

  case Code of
    AuthOk: AMsg.Kind := akOk;
    AuthCleartext: AMsg.Kind := akCleartext;
    AuthMd5Password: AMsg.Kind := akMd5Password;
    AuthSasl: AMsg.Kind := akSasl;
    AuthSaslContinue: AMsg.Kind := akSaslContinue;
    AuthSaslFinal: AMsg.Kind := akSaslFinal;
  else
    begin
      AErr := Format('unsupported Postgres authentication code %d', [Code]);
      Exit;
    end;
  end;
  Result := True;
end;

function PgSaslInitialResponse(const AMechanism, AResponse: string): string;
var
  Mech: AnsiString;
  Resp: AnsiString;
  N: Integer;
begin
  Mech := AnsiString(AMechanism);
  Resp := AnsiString(AResponse);
  N := Length(Resp);
  { mechanism NUL, int32 length, response }
  SetLength(Result, Length(Mech) + 1 + 4 + N);
  Move(PAnsiChar(Mech)^, Result[1], Length(Mech));
  Result[Length(Mech) + 1] := #0;
  Result[Length(Mech) + 2] := AnsiChar((N shr 24) and $FF);
  Result[Length(Mech) + 3] := AnsiChar((N shr 16) and $FF);
  Result[Length(Mech) + 4] := AnsiChar((N shr 8) and $FF);
  Result[Length(Mech) + 5] := AnsiChar(N and $FF);
  if N > 0 then
    Move(PAnsiChar(Resp)^, Result[Length(Mech) + 6], N);
end;

function PgSaslResponse(const AResponse: string): string;
begin
  Result := AResponse;
end;

function PgMd5Password(const AUser, APassword: string; const ASalt: TSlice): string;
var
  Inner, Outer: TMd5Digest;
  InnerText: AnsiString;
  Ctx: TMd5Context;
begin
  { inner = md5(password + user), as 32 lower-case hex characters }
  InnerText := AnsiString(APassword + AUser);
  Inner := Md5Of(PByte(PAnsiChar(InnerText)), PtrUInt(Length(InnerText)));
  InnerText := AnsiString(HashHex(@Inner[0], SizeOf(Inner)));

  { outer = md5(inner_hex + salt), as 32 lower-case hex characters.

    THE OUTER HASH IS OVER THE 32 ASCII HEX CHARACTERS of the inner digest,
    not over its 16 raw bytes: that is what Postgres computes, and hashing the
    raw digest gives a plausible value the server rejects.

    The hex text and the salt are fed into ONE context rather than concatenated
    into a temporary string - one less allocation, and no chance of losing the
    salt's embedded NULs to a string round-trip. }
  Md5Init(Ctx);
  Md5Update(Ctx, PByte(PAnsiChar(InnerText)), PtrUInt(Length(InnerText)));
  if (ASalt.P <> nil) and (ASalt.Len > 0) then
    Md5Update(Ctx, ASalt.P, ASalt.Len);
  Md5Final(Ctx, Outer);

  Result := 'md5' + HashHex(@Outer[0], SizeOf(Outer));
end;

{ ---- SCRAM attribute parsing ---- }

{ Read the named attribute's VALUE from a SCRAM message. A SCRAM message is a
  comma-separated list of `k=v` pairs; an attribute with an empty value is
  still present, which is why AFound is separate from the value. }
function AttrValue(const AMessage, AName: string; out AValue: string): Boolean;
var
  Parts: TStringArray;
  I: Integer;
  P: string;
begin
  Result := False;
  AValue := '';
  Parts := AMessage.Split([',']);
  for I := 0 to High(Parts) do
  begin
    P := Parts[I];
    if (Length(P) >= 2) and (P[1] = AName) and (P[2] = '=') then
    begin
      AValue := Copy(P, 3, Length(P));
      Exit(True);
    end;
  end;
end;

{ SCRAM's username escaping: '=' becomes '=3D' and ',' becomes '=2C'. Without
  it a user name containing a comma splits the attribute list and the server
  reads a different name than we meant. }
function ScramEscape(const AText: string): string;
begin
  Result := StringReplace(AText, '=', '=3D', [rfReplaceAll]);
  Result := StringReplace(Result, ',', '=2C', [rfReplaceAll]);
end;

constructor TPgAuth.Create(const AUser, APassword, AClientNonce: string);
begin
  inherited Create;
  FUser := AUser;
  FPassword := APassword;
  if AClientNonce = '' then
    FClientNonce := PgNewNonce
  else
    FClientNonce := AClientNonce;
  FClientFirstBare := 'n=' + ScramEscape(FUser) + ',r=' + FClientNonce;
  FHaveServerSignature := False;
  FFinalSent := False;
  FFailed := False;
end;

function TPgAuth.Handle(const APayload: TSlice; out AReply: string;
  out AErr: string): TPgAuthResult;
var
  Msg: TPgAuthMessage;
  Text: string;
  ServerFirst: string;
  Nonce, SaltB64, IterText, ChannelBinding: string;
  Salt: TBytes;
  Iterations: LongInt;
  I, Code: Integer;
  Salted: TSha256Digest;
  ClientKey, StoredKey, ClientSig, ServerKey, Proof: TSha256Digest;
  AuthMessage: AnsiString;
  ServerFirstAnsi: AnsiString;
  ClientFinalNoProof: string;
  FullNonce: string;
begin
  AReply := '';
  AErr := '';
  if FFailed then
  begin
    AErr := 'the authentication exchange already failed';
    Exit(arFailed);
  end;

  if not PgParseAuthMessage(APayload, Msg, AErr) then
    Exit(arFailed);

  case Msg.Kind of
    akOk: Exit(arDone);

    akCleartext:
    begin
      { THE PASSWORD MESSAGE IS NUL-TERMINATED ON THE WIRE: the payload is the
        password followed by a zero byte, not the bare text. Framing it without
        the NUL sends a string the server reads past the end of. }
      AReply := FPassword + #0;
      Exit(arNeedReply);
    end;

    akMd5Password:
    begin
      { The salt is the 4 bytes after the code. A server that sends a different
        length is not speaking this protocol. }
      if Msg.Data.Len <> 4 then
      begin
        AErr := 'AuthenticationMD5Password did not carry a 4-byte salt';
        FFailed := True;
        Exit(arFailed);
      end;
      { NUL-terminated like the cleartext one: the payload is the md5 text
        followed by a zero byte. }
      AReply := PgMd5Password(FUser, FPassword, Msg.Data) + #0;
      Exit(arNeedReply);
    end;

    akSasl:
    begin
      { The server lists mechanisms, NUL-separated with a final NUL. Pick
        SCRAM-SHA-256; if it is not offered, refuse rather than fall back to
        something weaker silently. }
      Text := SliceText(Msg.Data);
      if Pos('SCRAM-SHA-256'#0, Text) = 0 then
      begin
        AErr := 'Postgres offered no SCRAM-SHA-256 mechanism';
        FFailed := True;
        Exit(arFailed);
      end;
      AReply := PgSaslInitialResponse('SCRAM-SHA-256',
        'n,,' + FClientFirstBare);
      Exit(arNeedReply);
    end;

    akSaslContinue:
    begin
      ServerFirst := SliceText(Msg.Data);

      { m= is a mandatory extension: this client implements none, so it refuses
        rather than answering a question it did not read. }
      if AttrValue(ServerFirst, 'm', Nonce) then
      begin
        AErr := 'the server required a SCRAM extension this client does not implement';
        FFailed := True;
        Exit(arFailed);
      end;

      if not AttrValue(ServerFirst, 'r', Nonce) then
      begin
        AErr := 'the SCRAM server-first message has no nonce';
        FFailed := True;
        Exit(arFailed);
      end;
      { THE NONCE MUST START WITH OURS. A server returning its own nonce is
        replaying or confused, and the proof would be over a nonce we never
        chose - a reflection, not an authentication. }
      if Copy(Nonce, 1, Length(FClientNonce)) <> FClientNonce then
      begin
        AErr := 'the SCRAM server nonce does not begin with the client nonce';
        FFailed := True;
        Exit(arFailed);
      end;
      FullNonce := Nonce;

      if not AttrValue(ServerFirst, 's', SaltB64) then
      begin
        AErr := 'the SCRAM server-first message has no salt';
        FFailed := True;
        Exit(arFailed);
      end;
      if not Base64Decode(SaltB64, Salt) then
      begin
        AErr := 'the SCRAM salt is not valid base64';
        FFailed := True;
        Exit(arFailed);
      end;

      if not AttrValue(ServerFirst, 'i', IterText) then
      begin
        AErr := 'the SCRAM server-first message has no iteration count';
        FFailed := True;
        Exit(arFailed);
      end;
      Val(IterText, Iterations, Code);
      { c >= 1 by definition; zero would leave the salted password equal to the
        password itself. An upper bound is the caller's policy, not this
        parser's, but a nonsensical value is refused here. }
      if (Code <> 0) or (Iterations < 1) then
      begin
        AErr := 'the SCRAM iteration count is not a positive integer';
        FFailed := True;
        Exit(arFailed);
      end;

      { SaltedPassword = PBKDF2(HMAC-SHA-256, password, salt, i, 32) }
      Pbkdf2HmacSha256(PByte(PAnsiChar(AnsiString(FPassword))),
        PtrUInt(Length(FPassword)),
        PByte(@Salt[0]), PtrUInt(Length(Salt)), Iterations,
        @Salted[0], SizeOf(Salted));

      { ClientKey = HMAC(SaltedPassword, "Client Key"); StoredKey = SHA-256(ClientKey) }
      ClientKey := HmacSha256(@Salted[0], SizeOf(Salted),
        PByte(PAnsiChar(AnsiString('Client Key'))), 10);
      StoredKey := Sha256Of(@ClientKey[0], SizeOf(ClientKey));

      { channel binding "n,," base64 = biws; no channel binding in v1 }
      ChannelBinding := Base64Encode(PByte(PAnsiChar(AnsiString('n,,'))), 3);
      ClientFinalNoProof := 'c=' + ChannelBinding + ',r=' + FullNonce;

      { AuthMessage = client-first-bare , server-first (as sent) , client-final-without-proof }
      AuthMessage := AnsiString(FClientFirstBare + ',' + ServerFirst + ',' +
        ClientFinalNoProof);
      ServerFirstAnsi := AuthMessage;

      { ClientSignature = HMAC(StoredKey, AuthMessage); Proof = ClientKey XOR it }
      ClientSig := HmacSha256(@StoredKey[0], SizeOf(StoredKey),
        PByte(PAnsiChar(ServerFirstAnsi)), PtrUInt(Length(ServerFirstAnsi)));
      for I := 0 to 31 do
        Proof[I] := ClientKey[I] xor ClientSig[I];

      { The server proves back: ServerSignature = HMAC(ServerKey, AuthMessage) }
      ServerKey := HmacSha256(@Salted[0], SizeOf(Salted),
        PByte(PAnsiChar(AnsiString('Server Key'))), 10);
      FServerSignature := HmacSha256(@ServerKey[0], SizeOf(ServerKey),
        PByte(PAnsiChar(ServerFirstAnsi)), PtrUInt(Length(ServerFirstAnsi)));
      FHaveServerSignature := True;

      AReply := ClientFinalNoProof + ',p=' +
        Base64Encode(@Proof[0], SizeOf(Proof));
      FFinalSent := True;
      Exit(arNeedReply);
    end;

    akSaslFinal:
    begin
      { The server's signature must match the one we computed from the password.
        A mismatch means the peer does not know the stored key. }
      if not FHaveServerSignature then
      begin
        AErr := 'the server sent a SCRAM final message before the client-final';
        FFailed := True;
        Exit(arFailed);
      end;
      Text := SliceText(Msg.Data);
      if not AttrValue(Text, 'v', SaltB64) then
      begin
        AErr := 'the SCRAM server-final message has no verifier';
        FFailed := True;
        Exit(arFailed);
      end;
      if not Base64Decode(SaltB64, Salt) then
      begin
        AErr := 'the SCRAM server verifier is not valid base64';
        FFailed := True;
        Exit(arFailed);
      end;
      if (Length(Salt) <> SizeOf(FServerSignature)) or
         (not HashEqual(@Salt[0], @FServerSignature[0], SizeOf(FServerSignature))) then
      begin
        AErr := 'the SCRAM server signature does not verify';
        FFailed := True;
        Exit(arFailed);
      end;
      { Verified. NOTHING TO SEND: the client has already sent its
        client-final, and the only message left is the server's
        AuthenticationOk. Returning arNeedReply here made the caller frame an
        empty 'p' message, which a live server rejected. }
      Exit(arAwaitOk);
    end;
  end;

  AErr := 'unhandled authentication message';
  Exit(arFailed);
end;

function PgNewNonce: string;
var
  Raw: array[0..17] of Byte;
  Fd: LongInt;
  N, I: Integer;
  U: QWord;
begin
  { 18 bytes -> 24 base64 characters with no '=' padding, which is the RFC's
    own nonce shape. Prefer the OS CSPRNG: a nonce is a SECRET here (it is part
    of what the proof is computed over), unlike the WebSocket handshake key. }
  Fd := fpOpen('/dev/urandom', O_RDONLY);
  if Fd >= 0 then
  begin
    N := fpRead(Fd, Raw[0], SizeOf(Raw));
    fpClose(Fd);
    if N <> SizeOf(Raw) then
      N := -1;
  end
  else
    N := -1;

  if N < 0 then
  begin
    { FALLBACK, and a stated ceiling: this is correlated, not unpredictable.
      It exists so a test or a container without /dev/urandom is not dead; the
      comment is the upgrade path (read getrandom(2)). }
    U := QWord(GetTickCount64) xor (QWord(fpGetPid) shl 16);
    for I := 0 to 17 do
    begin
      Raw[I] := Byte(U and $FF);
      U := (U shr 8) xor (U shl 7);
    end;
  end;

  Result := Base64Encode(@Raw[0], SizeOf(Raw));
end;

end.
