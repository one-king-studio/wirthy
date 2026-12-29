unit Wirthy.Crypto;
{ The crypto primitives a session id, a JWT or an OAuth flow needs - at the LEAF,
  where src/session (14), src/auth (15) and src/http (17) can all reach them.

  WHY HERE, not src/net. The only CSPRNG in the tree was NetTlsCert's (mbedTLS
  ctr_drbg) and `src/session` is index 14 while `src/net` is index 2 - the
  one-way rule forbids that edge. Support is the shelf every library may use.

  WHY mbedTLS. It is already vendored (deps/mbedtls-3.6.7, libmbedcrypto.a with
  gcm.o, hkdf.o, ecdsa.o) and the tree already links it by a linklib directive.
  No new dependency, and no hand-written crypto.

  FAIL CLOSED on randomness: /dev/urandom, or FAIL. Never a clock/pid fallback -
  a silently weak session id is worse than an error. (FPC binds no getrandom in
  baseunix.ppu - verified - so /dev/urandom is the source.)

  THE NONCE IS GENERATED INSIDE SEAL. A caller-supplied nonce is the
  reused-nonce bug, and it is not a bug a caller can be trusted not to write.

  HMAC/HKDF are built on Wirthy.Hash's own primitives (RFC 2104 / RFC 5869) so
  this unit binds only mbedTLS's GCM and ECDSA. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Wirthy.Hash;

type
  { A key, a message, an IV - bytes plus length, never a managed type. }
  TCryptoKey = record
    Data: PByte;
    Len: PtrUInt;
  end;

const
  CryptoGcmNonceLen = 12;
  CryptoGcmTagLen = 16;
  { ECDSA P-256 as raw r||s (JOSE's ES256 shape), and the public key as an
    uncompressed SEC1 point (0x04 || X || Y). }
  CryptoP256SigLen = 64;
  CryptoP256PubLen = 65;
  CryptoP256PrivLen = 32;

{ ---- randomness (fail-closed) ---- }
function RandomBytes(ABuf: PByte; ALen: PtrUInt; out AError: string): Boolean;
{ base64url of ANBytes fresh bytes; '' when no entropy source exists. }
function RandomToken(ANBytes: Integer): string;

{ ---- hashing ---- }
function HmacSha256(const AKey, AData: TCryptoKey): TBytes;
{ RFC 5869. AOut is caller-owned and exactly ALen bytes. }
function HkdfSha256(const AIkm, ASalt, AInfo: TCryptoKey; ALen: PtrUInt;
  AOut: PByte): Boolean;
{ No early exit: reads every byte. }
function ConstantTimeEqual(const A, B: PByte; ALen: PtrUInt): Boolean;

{ ---- AEAD: AES-256-GCM ---- }
{ ANonce is an OUTPUT (12 bytes) generated inside; the caller stores it with the
  ciphertext. ACipher receives ciphertext || tag (ACipherLen = plain + 16). }
function AeadSeal(const AKey: TCryptoKey; const APlain, AAad: TCryptoKey;
  ACipher: PByte; ACap: PtrUInt; ANonce: PByte;
  out ACipherLen: PtrUInt; out AError: string): Boolean;
{ ACipher is ciphertext || tag, ANonce the 12 bytes Seal produced. }
function AeadOpen(const AKey: TCryptoKey; const ANonce, ACipher,
  AAad: TCryptoKey; APlain: PByte; ACap: PtrUInt;
  out APlainLen: PtrUInt; out AError: string): Boolean;

{ ---- ECDSA P-256 ---- }
{ APrivKey is the 32-byte private scalar; ASignature receives 64 bytes (r||s). }
function EcdsaSignP256(const APrivKey: TCryptoKey; const AMessage: TCryptoKey;
  ASignature: PByte; ACap: PtrUInt; out ASigLen: PtrUInt;
  out AError: string): Boolean;
{ APubKey is an uncompressed point (65 bytes, 0x04 || X || Y). }
function EcdsaVerifyP256(const APubKey, AMessage, ASignature: TCryptoKey;
  out AError: string): Boolean;

{ ---- base64url (RFC 4648 section 5, unpadded) ---- }
function Base64UrlEncode(ABytes: PByte; ALen: PtrUInt): string;
function Base64UrlDecode(const AText: string; out ABytes: TBytes): Boolean;

implementation

const
  { Measured with sizeof() against mbedTLS 3.6.7 x86-64 (see the SPEC). }
  GcmCtxSize = 424;
  EcpGroupSize = 192;
  EcpPointSize = 48;
  MpiSize = 16;

  MBEDTLS_CIPHER_ID_AES = 2;
  MBEDTLS_GCM_ENCRYPT = 1;
  MBEDTLS_GCM_DECRYPT = 0;
  MBEDTLS_ECP_DP_SECP256R1 = 3;
  MBEDTLS_MD_SHA256 = 9;

{ Aligned wrappers: a bare byte array has alignment 1 and mbedTLS reaches into
  these through 64-bit loads (the reason NetTlsCert's contexts are wrapped the
  same way). }
{$ALIGN 16}
type
  TGcmCtx = record
    Align: PtrUInt;
    Data: array[0..GcmCtxSize - 1] of Byte;
  end;
  TEcpGroup = record
    Align: PtrUInt;
    Data: array[0..EcpGroupSize - 1] of Byte;
  end;
  TEcpPoint = record
    Align: PtrUInt;
    Data: array[0..EcpPointSize - 1] of Byte;
  end;
  TMpi = record
    Align: PtrUInt;
    Data: array[0..MpiSize - 1] of Byte;
  end;
{$ALIGN ON}

{ mbedtls_f_rng_t: the blinding callback sign_det_ext REQUIRES (it returns
  MBEDTLS_ERR_ECP_BAD_INPUT_DATA when f_rng_blind is nil). }
function MbedRng(p_rng: Pointer; output: PByte; output_size: PtrUInt): cint; cdecl;
var
  Err: string;
begin
  if RandomBytes(output, output_size, Err) then
    Result := 0
  else
    Result := -1;
end;

procedure mbedtls_gcm_init(ctx: Pointer); cdecl; external;
function mbedtls_gcm_setkey(ctx: Pointer; cipher: cint; key: PByte;
  keybits: cuint): cint; cdecl; external;
function mbedtls_gcm_crypt_and_tag(ctx: Pointer; mode: cint; length: PtrUInt;
  iv: PByte; iv_len: PtrUInt; add: PByte; add_len: PtrUInt;
  input: PByte; output: PByte; tag_len: PtrUInt; tag: PByte): cint; cdecl; external;
function mbedtls_gcm_auth_decrypt(ctx: Pointer; length: PtrUInt;
  iv: PByte; iv_len: PtrUInt; add: PByte; add_len: PtrUInt;
  tag: PByte; tag_len: PtrUInt; input: PByte; output: PByte): cint; cdecl; external;
procedure mbedtls_gcm_free(ctx: Pointer); cdecl; external;

procedure mbedtls_ecp_group_init(grp: Pointer); cdecl; external;
function mbedtls_ecp_group_load(grp: Pointer; id: cint): cint; cdecl; external;
procedure mbedtls_ecp_group_free(grp: Pointer); cdecl; external;
procedure mbedtls_ecp_point_init(pt: Pointer); cdecl; external;
procedure mbedtls_ecp_point_free(pt: Pointer); cdecl; external;
function mbedtls_ecp_point_read_binary(grp: Pointer; pt: Pointer;
  buf: PByte; ilen: PtrUInt): cint; cdecl; external;
procedure mbedtls_mpi_init(X: Pointer); cdecl; external;
procedure mbedtls_mpi_free(X: Pointer); cdecl; external;
function mbedtls_mpi_read_binary(X: Pointer; buf: PByte; buflen: PtrUInt): cint; cdecl; external;
function mbedtls_mpi_write_binary(X: Pointer; buf: PByte; buflen: PtrUInt): cint; cdecl; external;
function mbedtls_ecdsa_sign_det_ext(grp, r, s, d: Pointer; buf: PByte; blen: PtrUInt;
  md_alg: cint; f_rng_blind: Pointer; p_rng_blind: Pointer): cint; cdecl; external;
function mbedtls_ecdsa_verify(grp: Pointer; buf: PByte; blen: PtrUInt;
  Q, r, s: Pointer): cint; cdecl; external;

{ THE ARCHIVE ORDER IS LOAD-BEARING, and not the obvious one. FPC DEDUPES
  linklib entries, keeping the FIRST occurrence - and src/support compiles
  before src/net, so whatever order is declared here wins for the whole link.
  Registering mbedcrypto first put -lmbedcrypto before -lmbedtls and the link
  failed on mbedtls_dhm_* undefined references (dhm.o is in libmbedcrypto.a).
  So declare them in the order the consumers need: mbedtls, then mbedx509,
  then mbedcrypto last - the same order NetTls uses. }
{$linklib mbedtls}
{$linklib mbedx509}
{$linklib mbedcrypto}
{ libc after its consumers, libgcc last - the order NetTls and Sqlite already
  prove (mbedTLS's bignum references __udivti3). }
{$linklib c}
{$linklib gcc}

{ ---- randomness ---- }

function RandomBytes(ABuf: PByte; ALen: PtrUInt; out AError: string): Boolean;
var
  Fd: cint;
  Got: PtrInt;
  Total: PtrUInt;
begin
  AError := '';
  Result := False;
  if ALen = 0 then
    Exit(True);
  Fd := fpOpen('/dev/urandom', O_RDONLY);
  if Fd < 0 then
  begin
    AError := 'no entropy source: /dev/urandom cannot be opened (errno ' +
      IntToStr(fpgeterrno) + ')';
    Exit;
  end;
  Total := 0;
  try
    while Total < ALen do
    begin
      Got := fpRead(Fd, ABuf[Total], ALen - Total);
      if Got <= 0 then
      begin
        AError := 'entropy read failed (errno ' + IntToStr(fpgeterrno) + ')';
        Exit;
      end;
      Inc(Total, PtrUInt(Got));
    end;
  finally
    fpClose(Fd);
  end;
  Result := True;
end;

function RandomToken(ANBytes: Integer): string;
var
  Buf: array of Byte;
  Err: string;
begin
  Result := '';
  if ANBytes <= 0 then
    Exit;
  SetLength(Buf, ANBytes);
  if not RandomBytes(@Buf[0], ANBytes, Err) then
    Exit;
  Result := Base64UrlEncode(@Buf[0], ANBytes);
end;

{ ---- hashing ---- }

function HmacSha256(const AKey, AData: TCryptoKey): TBytes;
var
  D: TSha256Digest;
begin
  Result := nil;
  D := Wirthy.Hash.HmacSha256(AKey.Data, AKey.Len, AData.Data, AData.Len);
  SetLength(Result, 32);
  Move(D[0], Result[0], 32);
end;

function HkdfSha256(const AIkm, ASalt, AInfo: TCryptoKey; ALen: PtrUInt;
  AOut: PByte): Boolean;
{ RFC 5869 section 2.2 over HmacSha256: extract, then expand. }
var
  Prk: TBytes;
  T, Prev, Block: TBytes;
  Counter: Byte;
  Have, Take: PtrUInt;
  Key, Data: TCryptoKey;
  I: Integer;
begin
  Result := False;
  if ALen = 0 then
    Exit(True);
  if AOut = nil then
    Exit;
  if ALen > 255 * 32 then
    Exit;                                   { the L bound in the RFC }
  Key.Data := ASalt.Data;
  Key.Len := ASalt.Len;
  Data.Data := AIkm.Data;
  Data.Len := AIkm.Len;
  Prk := HmacSha256(Key, Data);             { PRK = HMAC(salt, IKM) }

  SetLength(Prev, 0);
  Have := 0;
  Counter := 0;
  Key.Data := @Prk[0];
  Key.Len := 32;
  while Have < ALen do
  begin
    Inc(Counter);
    { T(i) = HMAC(PRK, T(i-1) || info || i) }
    SetLength(Block, Length(Prev) + Integer(AInfo.Len) + 1);
    if Length(Prev) > 0 then
      Move(Prev[0], Block[0], Length(Prev));
    if AInfo.Len > 0 then
      Move(AInfo.Data^, Block[Length(Prev)], AInfo.Len);
    Block[Length(Block) - 1] := Counter;
    Data.Data := @Block[0];
    Data.Len := Length(Block);
    T := HmacSha256(Key, Data);
    Prev := T;
    Take := ALen - Have;
    if Take > 32 then
      Take := 32;
    for I := 0 to Integer(Take) - 1 do
      AOut[Have + PtrUInt(I)] := T[I];
    Inc(Have, Take);
  end;
  Result := True;
end;

function ConstantTimeEqual(const A, B: PByte; ALen: PtrUInt): Boolean;
var
  I: PtrUInt;
  Diff: Byte;
begin
  Diff := 0;
  I := 0;
  while I < ALen do
  begin
    Diff := Diff or (A[I] xor B[I]);
    Inc(I);
  end;
  Result := Diff = 0;
end;

{ ---- AEAD: AES-256-GCM ---- }

function AeadSeal(const AKey: TCryptoKey; const APlain, AAad: TCryptoKey;
  ACipher: PByte; ACap: PtrUInt; ANonce: PByte;
  out ACipherLen: PtrUInt; out AError: string): Boolean;
var
  Ctx: TGcmCtx;
  Rc: cint;
  CipherLen: PtrUInt;
begin
  AError := '';
  ACipherLen := 0;
  Result := False;
  if (AKey.Len <> 32) or (ANonce = nil) then
  begin
    AError := 'aead seal: a 32-byte key is required';
    Exit;
  end;
  CipherLen := APlain.Len;
  if ACap < CipherLen + CryptoGcmTagLen then
  begin
    AError := 'aead seal: output buffer too small';
    Exit;
  end;
  if not RandomBytes(ANonce, CryptoGcmNonceLen, AError) then
    Exit;
  FillChar(Ctx, SizeOf(Ctx), 0);
  mbedtls_gcm_init(@Ctx);
  try
    Rc := mbedtls_gcm_setkey(@Ctx, MBEDTLS_CIPHER_ID_AES, AKey.Data, 256);
    if Rc <> 0 then
    begin
      AError := 'aead seal: setkey failed (' + IntToStr(Rc) + ')';
      Exit;
    end;
    Rc := mbedtls_gcm_crypt_and_tag(@Ctx, MBEDTLS_GCM_ENCRYPT, CipherLen,
      ANonce, CryptoGcmNonceLen, AAad.Data, AAad.Len, APlain.Data, ACipher,
      CryptoGcmTagLen, @ACipher[CipherLen]);
    if Rc <> 0 then
    begin
      AError := 'aead seal: encrypt failed (' + IntToStr(Rc) + ')';
      Exit;
    end;
    ACipherLen := CipherLen + CryptoGcmTagLen;
    Result := True;
  finally
    mbedtls_gcm_free(@Ctx);
  end;
end;

function AeadOpen(const AKey: TCryptoKey; const ANonce, ACipher,
  AAad: TCryptoKey; APlain: PByte; ACap: PtrUInt;
  out APlainLen: PtrUInt; out AError: string): Boolean;
var
  Ctx: TGcmCtx;
  Rc: cint;
  PlainLen: PtrUInt;
begin
  AError := '';
  APlainLen := 0;
  Result := False;
  if AKey.Len <> 32 then
  begin
    AError := 'aead open: a 32-byte key is required';
    Exit;
  end;
  if (ANonce.Data = nil) or (ANonce.Len <> CryptoGcmNonceLen) then
  begin
    AError := 'aead open: a 12-byte nonce is required';
    Exit;
  end;
  if ACipher.Len < CryptoGcmTagLen then
  begin
    AError := 'aead open: ciphertext shorter than the tag';
    Exit;
  end;
  PlainLen := ACipher.Len - CryptoGcmTagLen;
  if ACap < PlainLen then
  begin
    AError := 'aead open: output buffer too small';
    Exit;
  end;
  FillChar(Ctx, SizeOf(Ctx), 0);
  mbedtls_gcm_init(@Ctx);
  try
    Rc := mbedtls_gcm_setkey(@Ctx, MBEDTLS_CIPHER_ID_AES, AKey.Data, 256);
    if Rc <> 0 then
    begin
      AError := 'aead open: setkey failed (' + IntToStr(Rc) + ')';
      Exit;
    end;
    Rc := mbedtls_gcm_auth_decrypt(@Ctx, PlainLen, ANonce.Data, ANonce.Len,
      AAad.Data, AAad.Len, @ACipher.Data[PlainLen], CryptoGcmTagLen,
      ACipher.Data, APlain);
    if Rc <> 0 then
    begin
      AError := 'aead open: tag mismatch';
      Exit;
    end;
    APlainLen := PlainLen;
    Result := True;
  finally
    mbedtls_gcm_free(@Ctx);
  end;
end;

{ ---- ECDSA P-256 ---- }

function EcdsaSignP256(const APrivKey: TCryptoKey; const AMessage: TCryptoKey;
  ASignature: PByte; ACap: PtrUInt; out ASigLen: PtrUInt;
  out AError: string): Boolean;
var
  Grp: TEcpGroup;
  R, S, D: TMpi;
  Rc: cint;
  Digest: TSha256Digest;
  Rb, Sb: array[0..31] of Byte;
begin
  AError := '';
  ASigLen := 0;
  Result := False;
  if APrivKey.Len <> CryptoP256PrivLen then
  begin
    AError := 'ecdsa sign: a 32-byte private key is required';
    Exit;
  end;
  if ACap < CryptoP256SigLen then
  begin
    AError := 'ecdsa sign: signature buffer too small';
    Exit;
  end;
  FillChar(Grp, SizeOf(Grp), 0);
  FillChar(R, SizeOf(R), 0);
  FillChar(S, SizeOf(S), 0);
  FillChar(D, SizeOf(D), 0);
  mbedtls_ecp_group_init(@Grp);
  mbedtls_mpi_init(@R);
  mbedtls_mpi_init(@S);
  mbedtls_mpi_init(@D);
  try
    Rc := mbedtls_ecp_group_load(@Grp, MBEDTLS_ECP_DP_SECP256R1);
    if Rc <> 0 then
    begin
      AError := 'ecdsa sign: group load failed (' + IntToStr(Rc) + ')';
      Exit;
    end;
    Rc := mbedtls_mpi_read_binary(@D, APrivKey.Data, APrivKey.Len);
    if Rc <> 0 then
    begin
      AError := 'ecdsa sign: bad private key (' + IntToStr(Rc) + ')';
      Exit;
    end;
    { ES256 = ECDSA P-256 over SHA-256. Hash the message here: mbedTLS signs a
      hash, and taking a message is the contract a caller expects. Deterministic
      (RFC 6979) so no RNG is needed, with SHA-256 named for the nonce derivation. }
    Digest := Sha256Of(AMessage.Data, AMessage.Len);
    Rc := mbedtls_ecdsa_sign_det_ext(@Grp, @R, @S, @D, @Digest[0],
      SizeOf(Digest), MBEDTLS_MD_SHA256, @MbedRng, nil);
    if Rc <> 0 then
    begin
      AError := 'ecdsa sign: failed (' + IntToStr(Rc) + ')';
      Exit;
    end;
    Rc := mbedtls_mpi_write_binary(@R, @Rb[0], 32);
    if Rc <> 0 then
    begin
      AError := 'ecdsa sign: r too large';
      Exit;
    end;
    Rc := mbedtls_mpi_write_binary(@S, @Sb[0], 32);
    if Rc <> 0 then
    begin
      AError := 'ecdsa sign: s too large';
      Exit;
    end;
    Move(Rb[0], ASignature[0], 32);
    Move(Sb[0], ASignature[32], 32);
    ASigLen := CryptoP256SigLen;
    Result := True;
  finally
    mbedtls_mpi_free(@D);
    mbedtls_mpi_free(@S);
    mbedtls_mpi_free(@R);
    mbedtls_ecp_group_free(@Grp);
  end;
end;

function EcdsaVerifyP256(const APubKey, AMessage, ASignature: TCryptoKey;
  out AError: string): Boolean;
var
  Grp: TEcpGroup;
  Q: TEcpPoint;
  R, S: TMpi;
  Rc: cint;
  DigestV: TSha256Digest;
begin
  AError := '';
  Result := False;
  if APubKey.Len <> CryptoP256PubLen then
  begin
    AError := 'ecdsa verify: a 65-byte uncompressed point is required';
    Exit;
  end;
  if ASignature.Len <> CryptoP256SigLen then
  begin
    AError := 'ecdsa verify: a 64-byte r||s signature is required';
    Exit;
  end;
  FillChar(Grp, SizeOf(Grp), 0);
  FillChar(Q, SizeOf(Q), 0);
  FillChar(R, SizeOf(R), 0);
  FillChar(S, SizeOf(S), 0);
  mbedtls_ecp_group_init(@Grp);
  mbedtls_ecp_point_init(@Q);
  mbedtls_mpi_init(@R);
  mbedtls_mpi_init(@S);
  try
    Rc := mbedtls_ecp_group_load(@Grp, MBEDTLS_ECP_DP_SECP256R1);
    if Rc <> 0 then
    begin
      AError := 'ecdsa verify: group load failed (' + IntToStr(Rc) + ')';
      Exit;
    end;
    Rc := mbedtls_ecp_point_read_binary(@Grp, @Q, APubKey.Data, APubKey.Len);
    if Rc <> 0 then
    begin
      AError := 'ecdsa verify: bad public key (' + IntToStr(Rc) + ')';
      Exit;
    end;
    Rc := mbedtls_mpi_read_binary(@R, ASignature.Data, 32);
    if Rc = 0 then
      Rc := mbedtls_mpi_read_binary(@S, @ASignature.Data[32], 32);
    if Rc <> 0 then
    begin
      AError := 'ecdsa verify: bad signature encoding';
      Exit;
    end;
    DigestV := Sha256Of(AMessage.Data, AMessage.Len);
    Rc := mbedtls_ecdsa_verify(@Grp, @DigestV[0], SizeOf(DigestV), @Q, @R, @S);
    if Rc <> 0 then
    begin
      AError := 'signature invalid';
      Exit;
    end;
    Result := True;
  finally
    mbedtls_mpi_free(@S);
    mbedtls_mpi_free(@R);
    mbedtls_ecp_point_free(@Q);
    mbedtls_ecp_group_free(@Grp);
  end;
end;

{ ---- base64url ---- }

const
  Base64UrlAlphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';

function Base64UrlEncode(ABytes: PByte; ALen: PtrUInt): string;
var
  I: PtrUInt;
  B0, B1, B2: Byte;
  V: Cardinal;
begin
  Result := '';
  if (ALen = 0) or (ABytes = nil) then
    Exit;
  I := 0;
  while I + 3 <= ALen do
  begin
    B0 := ABytes[I];
    B1 := ABytes[I + 1];
    B2 := ABytes[I + 2];
    V := (Cardinal(B0) shl 16) or (Cardinal(B1) shl 8) or B2;
    Result := Result + Base64UrlAlphabet[(V shr 18) and 63 + 1]
      + Base64UrlAlphabet[(V shr 12) and 63 + 1]
      + Base64UrlAlphabet[(V shr 6) and 63 + 1]
      + Base64UrlAlphabet[V and 63 + 1];
    Inc(I, 3);
  end;
  if ALen - I = 1 then
  begin
    B0 := ABytes[I];
    V := Cardinal(B0) shl 16;
    Result := Result + Base64UrlAlphabet[(V shr 18) and 63 + 1]
      + Base64UrlAlphabet[(V shr 12) and 63 + 1];
  end
  else if ALen - I = 2 then
  begin
    B0 := ABytes[I];
    B1 := ABytes[I + 1];
    V := (Cardinal(B0) shl 16) or (Cardinal(B1) shl 8);
    Result := Result + Base64UrlAlphabet[(V shr 18) and 63 + 1]
      + Base64UrlAlphabet[(V shr 12) and 63 + 1]
      + Base64UrlAlphabet[(V shr 6) and 63 + 1];
  end;
end;

function Base64UrlDecode(const AText: string; out ABytes: TBytes): Boolean;
var
  I, N, Bits: Integer;
  Acc: Cardinal;
  C: AnsiChar;
  V: Integer;
begin
  Result := False;
  SetLength(ABytes, 0);
  if AText = '' then
    Exit(True);
  SetLength(ABytes, (Length(AText) * 3) div 4 + 3);
  N := 0;
  Acc := 0;
  Bits := 0;
  for I := 1 to Length(AText) do
  begin
    C := AText[I];
    case C of
      'A'..'Z': V := Ord(C) - Ord('A');
      'a'..'z': V := Ord(C) - Ord('a') + 26;
      '0'..'9': V := Ord(C) - Ord('0') + 52;
      '-': V := 62;
      '_': V := 63;
    else
      Exit(False);                        { standard base64 (+ / =) is refused }
    end;
    Acc := (Acc shl 6) or Cardinal(V);
    Inc(Bits, 6);
    if Bits >= 8 then
    begin
      Dec(Bits, 8);
      ABytes[N] := Byte((Acc shr Bits) and $FF);
      Inc(N);
    end;
  end;
  SetLength(ABytes, N);
  Result := True;
end;

end.
