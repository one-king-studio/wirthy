unit Wirthy.MyAuth.Test;
{ The MySQL authentication scrambles, against vectors generated independently.

  NO SOCKET. A scramble is a pure function of (password, scramble), so a test
  is a hex string compared with a value computed by hand from the Python
  reference. The caching_sha2_password vector was ALSO checked against the live
  MySQL 9.7.4 on this machine — it is the value the server accepts. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, Wirthy.Hash, Wirthy.MyAuth;

type
  TMyAuthTest = class(TTestCase)
  private
    function ScrambleBytes: TBytes;
    function Hex(const AData: AnsiString): string;
  published
    procedure NativeScrambleMatchesTheVector;
    procedure CachingSha2ScrambleMatchesTheVector;
    procedure AnEmptyPasswordYieldsAnEmptyResponse;
    procedure Sha256PasswordIsRefusedAsUnsupported;
    procedure AnUnknownMechanismIsNotFound;
    procedure AuthKindsMapByName;
    procedure NativeAndCachingDifferForTheSameInput;
    procedure RsaObfuscationMatchesTheVector;
    procedure RsaObfuscationIncludesTheTerminator;
    procedure RsaObfuscationRepeatsAShortScramble;
  end;

implementation

function TMyAuthTest.ScrambleBytes: TBytes;
var
  I: Integer;
begin
  Result := nil;
  SetLength(Result, 20);
  for I := 0 to 19 do
    Result[I] := Byte(I + 1);   { 01..14 hex — the vector's scramble }
end;

function TMyAuthTest.Hex(const AData: AnsiString): string;
var
  I: Integer;
const
  H: array[0..15] of AnsiChar = '0123456789abcdef';
begin
  Result := '';
  for I := 1 to Length(AData) do
    Result := Result + H[Byte(AData[I]) shr 4] + H[Byte(AData[I]) and $0F];
end;

procedure TMyAuthTest.NativeScrambleMatchesTheVector;
var
  S: TBytes;
  R: AnsiString;
begin
  S := ScrambleBytes;
  R := MyNativeScramble('pencil', @S[0], Length(S));
  { SHA1, 20 bytes: XOR(SHA1(pw), SHA1(scramble || SHA1(SHA1(pw)))) }
  AssertEquals('native vector', 20, Length(R));
  AssertEquals('the vector',
    'cf61fc4b84338d2884baac2131c29caedc133246', Hex(R));
end;

procedure TMyAuthTest.CachingSha2ScrambleMatchesTheVector;
var
  S: TBytes;
  R: AnsiString;
begin
  S := ScrambleBytes;
  R := MyCachingSha2Scramble('pencil', @S[0], Length(S));
  { SHA256, 32 bytes: XOR(SHA256(pw), SHA256(SHA256(SHA256(pw)) || scramble)) }
  AssertEquals('32 bytes', 32, Length(R));
  AssertEquals('the vector',
    '804b188f4565dae5617113370e156183c91cfef6dd4714585f8d465f2150b271', Hex(R));
end;

procedure TMyAuthTest.AnEmptyPasswordYieldsAnEmptyResponse;
var
  S: TBytes;
begin
  S := ScrambleBytes;
  { AN EMPTY RESPONSE, not a scramble of the empty string. The server sees a
    non-zero length and looks for a hash of '' — which does not exist. }
  AssertEquals('caching_sha2 empty pw', '',
    MyAuthResponse(akCachingSha2, '', @S[0], Length(S)));
  AssertEquals('native empty pw', '',
    MyAuthResponse(akNativePassword, '', @S[0], Length(S)));
  AssertEquals('akEmpty', '',
    MyAuthResponse(akEmpty, 'pencil', @S[0], Length(S)));
end;

procedure TMyAuthTest.Sha256PasswordIsRefusedAsUnsupported;
var
  S: TBytes;
begin
  { sha256_password needs TLS or the RSA public-key exchange: it is NOT
    computable here, so the response is empty and the caller must refuse. }
  S := ScrambleBytes;
  AssertEquals('no response computable', '',
    MyAuthResponse(akSha256Password, 'pencil', @S[0], Length(S)));
  AssertTrue('needs a secure transport', MyAuthNeedsSecureTransport(akSha256Password));
  AssertFalse('native does not', MyAuthNeedsSecureTransport(akNativePassword));
end;

procedure TMyAuthTest.AnUnknownMechanismIsNotFound;
var
  Found: Boolean;
  K: TMyAuthKind;
begin
  K := MyAuthKindOf('auth_socket', Found);
  AssertFalse('unknown mechanism is refused, not guessed', Found);
  AssertEquals('and defaults to empty', Ord(akEmpty), Ord(K));
end;

procedure TMyAuthTest.AuthKindsMapByName;
var
  Found: Boolean;
begin
  AssertEquals('caching_sha2_password', Ord(akCachingSha2),
    Ord(MyAuthKindOf('caching_sha2_password', Found)));
  AssertTrue('found', Found);
  AssertEquals('mysql_native_password', Ord(akNativePassword),
    Ord(MyAuthKindOf('mysql_native_password', Found)));
  AssertTrue('found', Found);
  AssertEquals('sha256_password', Ord(akSha256Password),
    Ord(MyAuthKindOf('sha256_password', Found)));
  AssertTrue('found', Found);
end;

procedure TMyAuthTest.NativeAndCachingDifferForTheSameInput;
var
  S: TBytes;
begin
  S := ScrambleBytes;
  AssertTrue('different lengths',
    Length(MyNativeScramble('pencil', @S[0], Length(S))) <>
    Length(MyCachingSha2Scramble('pencil', @S[0], Length(S))));
end;

procedure TMyAuthTest.RsaObfuscationMatchesTheVector;
var
  S: TBytes;
  R: AnsiString;
begin
  S := ScrambleBytes;
  R := MyRsaPasswordObfuscate('pencil', @S[0], Length(S));
  { XOR(password || NUL, scramble repeated). The vector was computed by hand
    from the definition, and the live MySQL 9.7.4 accepted a buffer built this
    way and decrypted it under OAEP. }
  AssertEquals('the vector', '71676d676c6a07', Hex(R));
end;

procedure TMyAuthTest.RsaObfuscationIncludesTheTerminator;
var
  S: TBytes;
begin
  S := ScrambleBytes;
  { ONE MORE BYTE THAN THE PASSWORD: the server reads a C string, so a bare
    password would have it reading past the end of the plaintext. }
  AssertEquals('pencil + NUL', 7,
    Length(MyRsaPasswordObfuscate('pencil', @S[0], Length(S))));
  AssertEquals('an empty password is ONE byte', 1,
    Length(MyRsaPasswordObfuscate('', @S[0], Length(S))));
  { A single NUL XORed with the scramble's first byte. }
  AssertEquals('the empty password masks to scramble[0]', '01',
    Hex(MyRsaPasswordObfuscate('', @S[0], Length(S))));
end;

procedure TMyAuthTest.RsaObfuscationRepeatsAShortScramble;
var
  S: TBytes;
  Sc: array[0..1] of Byte;
  R: AnsiString;
begin
  { The scramble is 20 bytes and a password is not, so it repeats from the
    beginning. Pinned with a 2-byte scramble so the wrap is unambiguous. }
  Sc[0] := $10;
  Sc[1] := $01;
  R := MyRsaPasswordObfuscate('abc', @Sc[0], 2);
  { 'a'^10, 'b'^01, 'c'^10, NUL^01 }
  AssertEquals('wraps', '71637301', Hex(R));
  S := ScrambleBytes;
  AssertEquals('and a full-length scramble is the vector again', '71676d676c6a07',
    Hex(MyRsaPasswordObfuscate('pencil', @S[0], Length(S))));
end;

initialization
  RegisterTest(TMyAuthTest);
end.
