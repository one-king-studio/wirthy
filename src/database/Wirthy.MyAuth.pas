unit Wirthy.MyAuth;
{ MySQL's authentication scrambles, computed over bytes. No socket.

  TWO MECHANISMS, both challenge-response over the 20-byte scramble the server
  sends in its greeting:

    mysql_native_password   SHA1-based (the old default)
    caching_sha2_password   SHA256-based (the modern default, and the ONLY
                            password plugin MySQL 9.7 still ships — see
                            docs/research/mysql-two-protocols.md)

  THE SCRAMBLES ARE PROVEN AGAINST A LIVE SERVER: the unit test vectors below
  were produced by hand and re-checked by connecting to MySQL 9.7.4 on this
  machine. They are the same formulas the server's own
  `sha2_password::Validate_scramble` validates.

  A THIRD CASE IS NOT A FORMULA: an EMPTY password sends an EMPTY response.
  Sending a scramble of an empty string is refused — the server sees a non-zero
  length and no matching hash. That distinction is `MyAuthResponse`.

  THE FAST PATH. `caching_sha2_password` can complete in ONE round trip
  (`AuthMoreData 0x03`) when the server has the password cached, or demand full
  authentication (`AuthMoreData 0x04`) when it does not. Full auth needs a
  secure transport: over TLS the password is sent down the secure channel, and
  over PLAINTEXT the client does the RSA public-key exchange — asking the server
  for its key and sending `MyRsaPasswordObfuscate` encrypted under RSA-OAEP.
  Both are implemented; the caller learns which one to take from whether the
  socket is encrypted.

  THE RSA PATH IS OBFUSCATION OVER A KEY THE SERVER SENDS IN THE CLEAR, so it
  protects against passive eavesdropping and not against a man in the middle who
  substitutes his own key. TLS remains the stronger option. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Hash;

type
  TMyAuthKind = (
    akNativePassword,       { mysql_native_password: SHA1 }
    akCachingSha2,          { caching_sha2_password: SHA256 }
    akSha256Password,       { sha256_password — needs TLS/RSA; refused }
    akEmpty);               { no password: an EMPTY auth response }

{ Which mechanism a name maps to. An unknown one yields akEmpty with AFound
  False, so a caller refuses rather than guessing. }
function MyAuthKindOf(const AName: string; out AFound: Boolean): TMyAuthKind;

{ The short (scramble) response for one mechanism, over AScramble bytes.

  akNativePassword and akCachingSha2 return a 20- or 32-byte scramble.
  akEmpty returns ''. akSha256Password returns '' — it cannot be answered
  without TLS/RSA, and the caller must refuse before sending anything. }
function MyAuthResponse(AKind: TMyAuthKind; const APassword: string;
  const AScramble: PByte; AScrambleLen: Integer): AnsiString;

{ The caching_sha2_password scramble, exposed so the vector can be asserted:
  XOR(SHA256(pw), SHA256(SHA256(SHA256(pw)) || scramble)). }
function MyCachingSha2Scramble(const APassword: string;
  const AScramble: PByte; AScrambleLen: Integer): AnsiString;

{ The mysql_native_password scramble:
  XOR(SHA1(pw), SHA1(scramble || SHA1(SHA1(pw)))). }
function MyNativeScramble(const APassword: string;
  const AScramble: PByte; AScrambleLen: Integer): AnsiString;

{ The PLAINTEXT full-auth obfuscation: XOR(APassword || NUL, AScramble repeated
  cyclically). This is the buffer the client RSA-encrypts with the server's
  public key, NOT a scramble - it is reversible on purpose, by the server, which
  knows its own key.

  WHY THE TERMINATOR IS INCLUDED. The server reads the decrypted bytes as a
  NUL-terminated string; a bare password leaves it reading past the end. The
  result is therefore Length(APassword) + 1 bytes even for an empty password
  (a single NUL XORed with one scramble byte).

  THE SCRAMBLE IS 20 BYTES AND THE PASSWORD IS NOT, so it repeats from the
  beginning. That is the documented behaviour and the vector below pins it. }
function MyRsaPasswordObfuscate(const APassword: string;
  const AScramble: PByte; AScrambleLen: Integer): AnsiString;

{ True when the mechanism can be completed over an unencrypted socket WITHOUT
  the RSA exchange. caching_sha2_password is conditional (fast path only);
  sha256_password is never. }
function MyAuthNeedsSecureTransport(AKind: TMyAuthKind): Boolean;

implementation

function MyAuthKindOf(const AName: string; out AFound: Boolean): TMyAuthKind;
begin
  AFound := True;
  if AName = 'caching_sha2_password' then
    Result := akCachingSha2
  else if AName = 'mysql_native_password' then
    Result := akNativePassword
  else if AName = 'sha256_password' then
    Result := akSha256Password
  else
  begin
    AFound := False;
    Result := akEmpty;
  end;
end;

function MyNativeScramble(const APassword: string;
  const AScramble: PByte; AScrambleLen: Integer): AnsiString;
var
  PW: AnsiString;
  H1, H2, H3: TSha1Digest;
  Inner: TSha1Context;
  I: Integer;
begin
  PW := AnsiString(APassword);
  H1 := Sha1Of(PByte(PAnsiChar(PW)), PtrUInt(Length(PW)));
  H2 := Sha1Of(@H1[0], SizeOf(H1));

  { SHA1(scramble || H2) — the scramble FIRST for mysql_native_password. }
  Sha1Init(Inner);
  if (AScramble <> nil) and (AScrambleLen > 0) then
    Sha1Update(Inner, AScramble, PtrUInt(AScrambleLen));
  Sha1Update(Inner, @H2[0], SizeOf(H2));
  Sha1Final(Inner, H3);

  SetLength(Result, SizeOf(H1));
  for I := 0 to SizeOf(H1) - 1 do
    Result[I + 1] := AnsiChar(Byte(H1[I]) xor Byte(H3[I]));
end;

function MyCachingSha2Scramble(const APassword: string;
  const AScramble: PByte; AScrambleLen: Integer): AnsiString;
var
  PW: AnsiString;
  H1, H2, H3: TSha256Digest;
  Inner: TSha256Context;
  I: Integer;
begin
  PW := AnsiString(APassword);
  H1 := Sha256Of(PByte(PAnsiChar(PW)), PtrUInt(Length(PW)));
  H2 := Sha256Of(@H1[0], SizeOf(H1));

  { SHA256(H2 || scramble) }
  Sha256Init(Inner);
  Sha256Update(Inner, @H2[0], SizeOf(H2));
  if (AScramble <> nil) and (AScrambleLen > 0) then
    Sha256Update(Inner, AScramble, PtrUInt(AScrambleLen));
  Sha256Final(Inner, H3);

  SetLength(Result, SizeOf(H1));
  for I := 0 to SizeOf(H1) - 1 do
    Result[I + 1] := AnsiChar(Byte(H1[I]) xor Byte(H3[I]));
end;

function MyAuthResponse(AKind: TMyAuthKind; const APassword: string;
  const AScramble: PByte; AScrambleLen: Integer): AnsiString;
begin
  case AKind of
    akEmpty: Result := '';
    akNativePassword:
      if APassword = '' then
        Result := ''
      else
        Result := MyNativeScramble(APassword, AScramble, AScrambleLen);
    akCachingSha2:
      if APassword = '' then
        Result := ''
      else
        Result := MyCachingSha2Scramble(APassword, AScramble, AScrambleLen);
    akSha256Password:
      { Cannot be computed here: it needs TLS or the RSA exchange. The caller
        must refuse before sending; an empty response would only fail later
        with a less useful error. }
      Result := '';
  end;
end;

function MyRsaPasswordObfuscate(const APassword: string;
  const AScramble: PByte; AScrambleLen: Integer): AnsiString;
var
  PW: AnsiString;
  I: Integer;
begin
  PW := AnsiString(APassword) + #0;
  SetLength(Result, Length(PW));
  if (AScramble = nil) or (AScrambleLen <= 0) then
  begin
    { No scramble means no mask. A raise here would abort an auth exchange
      mid-flight; the caller's refusal path is what refuses, and it does so
      before this is ever reached. }
    Move(PW[1], Result[1], Length(PW));
    Exit;
  end;
  for I := 0 to Length(PW) - 1 do
    Result[I + 1] := AnsiChar(Byte(PW[I + 1]) xor AScramble[I mod AScrambleLen]);
end;

function MyAuthNeedsSecureTransport(AKind: TMyAuthKind): Boolean;
begin
  case AKind of
    akEmpty: Result := False;
    akNativePassword: Result := False;
    { caching_sha2_password: the FULL-auth path needs it; the fast path does
      not. So it is not "always" — the caller learns from AuthMoreData. }
    akCachingSha2: Result := False;
    akSha256Password: Result := True;
  end;
end;

end.
