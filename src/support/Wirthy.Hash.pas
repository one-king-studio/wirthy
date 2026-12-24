unit Wirthy.Hash;
{ One-way hashing: SHA-256, SHA-1, MD5, HMAC-SHA-256, PBKDF2-HMAC-SHA-256.

  WHY IT IS HERE. A hash is a specified function with published test vectors,
  not an interface to a changing world - so it is ours, written plainly, with
  nothing bound. That is the operator's position and it is also the only option
  that works: the FPC RTL's `hash` package has sha1, md5 and hmac but NO
  SHA-256, and Postgres's modern authentication (SCRAM-SHA-256) needs it.
  mbedTLS has one but lives in `deps/`, which is gitignored and optional; a
  database driver that cannot build without `make tls-deps` breaks the
  "one binary, no installer" promise.

  WHAT IS NOT HERE, ON PURPOSE. No cipher, no key exchange, no TLS, no
  randomness - mbedTLS owns those (src/net/Wirthy.NetTls*.pas). This unit is
  the one-way primitive only: bytes in, bytes out.

  SHA-1 AND MD5 ARE FOR COMPATIBILITY, NOT FOR SECURITY. RFC 6455 names SHA-1
  for the WebSocket accept key (a correlation check, not a signature) and
  Postgres names MD5 for its legacy AuthenticationMD5Password. New password
  storage uses Pbkdf2HmacSha256. A reader finding MD5 in a TLS-era codebase
  deserves to know why it is present, so the comment is beside each one.

  CONTEXTS ARE POD. No managed fields: a context is a stack local or a field of
  a connection record, FillChar-safe, and an array of them is legal (the
  fpc-gotchas rule against managed records in flat arrays).

  THE ARITHMETIC WRAPS BY DEFINITION. SHA-256's 32-bit additions and rotations
  are modular; the build's -Crtio raises ERangeError on every one of them, so
  the compression functions are wrapped in a PUSH/POP bracket that turns the
  overflow and range checks off - the same pattern Wirthy.CacheStore and
  Wirthy.HttpRouter use for FNV-1a. The guard is around the transforms, not the
  whole unit, so a real index bug elsewhere still traps.

  NO ERRORS ARE RAISED. Every length is the caller's; a zero-length input, key
  or salt is legal and is a specified case. }

{$mode delphi}{$H+}
{$POINTERMATH ON}

interface

uses
  SysUtils;

type
  TSha256Digest = array[0..31] of Byte;
  TSha1Digest   = array[0..19] of Byte;
  TMd5Digest    = array[0..15] of Byte;

  { POD: a fixed state, a 64-byte partial block, the count of bytes in it, and
    the total consumed. No string, no dynamic array. }
  TSha256Context = record
    State: array[0..7] of LongWord;
    Buffer: array[0..63] of Byte;
    BufLen: PtrUInt;      { bytes currently in Buffer, 0..63 }
    TotalBytes: QWord;    { every byte handed to Update so far }
  end;

  TSha1Context = record
    State: array[0..4] of LongWord;
    Buffer: array[0..63] of Byte;
    BufLen: PtrUInt;
    TotalBytes: QWord;
  end;

  TMd5Context = record
    State: array[0..3] of LongWord;
    Buffer: array[0..63] of Byte;
    BufLen: PtrUInt;
    TotalBytes: QWord;
  end;

{ ---- SHA-256 (FIPS 180-4) ---- }
procedure Sha256Init(out ACtx: TSha256Context);
procedure Sha256Update(var ACtx: TSha256Context; AData: PByte; ALen: PtrUInt);
procedure Sha256Final(var ACtx: TSha256Context; out ADigest: TSha256Digest);
function Sha256Of(AData: PByte; ALen: PtrUInt): TSha256Digest;

{ ---- SHA-1 (FIPS 180-4) - COMPATIBILITY ONLY (WebSocket accept key) ---- }
procedure Sha1Init(out ACtx: TSha1Context);
procedure Sha1Update(var ACtx: TSha1Context; AData: PByte; ALen: PtrUInt);
procedure Sha1Final(var ACtx: TSha1Context; out ADigest: TSha1Digest);
function Sha1Of(AData: PByte; ALen: PtrUInt): TSha1Digest;

{ ---- MD5 (RFC 1321) - COMPATIBILITY ONLY (Postgres legacy auth) ---- }
procedure Md5Init(out ACtx: TMd5Context);
procedure Md5Update(var ACtx: TMd5Context; AData: PByte; ALen: PtrUInt);
procedure Md5Final(var ACtx: TMd5Context; out ADigest: TMd5Digest);
function Md5Of(AData: PByte; ALen: PtrUInt): TMd5Digest;

{ ---- HMAC-SHA-256 (RFC 2104) ----
  AKeyLen > 64 hashes the key first (a key is never truncated: two long keys
  sharing a prefix must not agree). A nil/zero key and nil/zero data are both
  legal. }
function HmacSha256(AKey: PByte; AKeyLen: PtrUInt;
  AData: PByte; ALen: PtrUInt): TSha256Digest;

{ ---- PBKDF2-HMAC-SHA-256 (RFC 8018 section 5.2) ----
  AOut is caller-owned and exactly AOutLen bytes; the function never allocates.
  AIterations <= 0 is treated as 1 iteration (the standard's minimum: c is a
  positive integer) rather than an infinite loop.
  The POLICY - salt length, iteration count, rehash-on-login - belongs to Auth,
  not here. }
procedure Pbkdf2HmacSha256(APassword: PByte; APasswordLen: PtrUInt;
  ASalt: PByte; ASaltLen: PtrUInt; AIterations: Integer;
  AOut: PByte; AOutLen: PtrUInt);

{ ---- helpers ---- }

{ Lower-case, zero-padded hex: 2 * ALen characters. }
function HashHex(ADigest: PByte; ALen: PtrUInt): string;

{ Compare two digests WITHOUT an early exit. A verifier that returns at the
  first differing byte is an oracle; this one always reads all ALen bytes. It
  is still a correct compare - the tests assert it finds a difference in the
  first, middle and last byte. }
function HashEqual(ADigestA, ADigestB: PByte; ALen: PtrUInt): Boolean;

implementation

const
  BlockSize = 64;   { all three algorithms use a 64-byte compression block }

{ ---- shared rotations ---- }

function Rotl32(AValue: LongWord; ABits: Integer): LongWord; inline;
begin
  Result := (AValue shl ABits) or (AValue shr (32 - ABits));
end;

function Rotr32(AValue: LongWord; ABits: Integer): LongWord; inline;
begin
  Result := (AValue shr ABits) or (AValue shl (32 - ABits));
end;

{ ---- big-endian helpers for SHA-1 and SHA-256 ---- }

function ReadBE32(P: PByte): LongWord; inline;
begin
  Result := (LongWord(P[0]) shl 24) or (LongWord(P[1]) shl 16) or
            (LongWord(P[2]) shl 8) or LongWord(P[3]);
end;

procedure WriteBE32(P: PByte; AValue: LongWord); inline;
begin
  P[0] := Byte((AValue shr 24) and $FF);
  P[1] := Byte((AValue shr 16) and $FF);
  P[2] := Byte((AValue shr 8) and $FF);
  P[3] := Byte(AValue and $FF);
end;

{ ---- little-endian helpers for MD5 ---- }

function ReadLE32(P: PByte): LongWord; inline;
begin
  Result := LongWord(P[0]) or (LongWord(P[1]) shl 8) or
            (LongWord(P[2]) shl 16) or (LongWord(P[3]) shl 24);
end;

procedure WriteLE32(P: PByte; AValue: LongWord); inline;
begin
  P[0] := Byte(AValue and $FF);
  P[1] := Byte((AValue shr 8) and $FF);
  P[2] := Byte((AValue shr 16) and $FF);
  P[3] := Byte((AValue shr 24) and $FF);
end;

{ THE THREE Update FUNCTIONS SHARE ONE SHAPE, written out three times rather
  than factored through a callback: fill the partial block, transform whole
  blocks in place from the caller's buffer (no copy), retain the tail. A
  function-pointer per 64 bytes would cost more than the duplication, and the
  duplication is three short functions in one readable unit.

  ===== SHA-256 ===== }

const
  Sha256K: array[0..63] of LongWord = (
    $428a2f98, $71374491, $b5c0fbcf, $e9b5dba5, $3956c25b, $59f111f1,
    $923f82a4, $ab1c5ed5, $d807aa98, $12835b01, $243185be, $550c7dc3,
    $72be5d74, $80deb1fe, $9bdc06a7, $c19bf174, $e49b69c1, $efbe4786,
    $0fc19dc6, $240ca1cc, $2de92c6f, $4a7484aa, $5cb0a9dc, $76f988da,
    $983e5152, $a831c66d, $b00327c8, $bf597fc7, $c6e00bf3, $d5a79147,
    $06ca6351, $14292967, $27b70a85, $2e1b2138, $4d2c6dfc, $53380d13,
    $650a7354, $766a0abb, $81c2c92e, $92722c85, $a2bfe8a1, $a81a664b,
    $c24b8b70, $c76c51a3, $d192e819, $d6990624, $f40e3585, $106aa070,
    $19a4c116, $1e376c08, $2748774c, $34b0bcb5, $391c0cb3, $4ed8aa4a,
    $5b9cca4f, $682e6ff3, $748f82ee, $78a5636f, $84c87814, $8cc70208,
    $90befffa, $a4506ceb, $bef9a3f7, $c67178f2);

{$PUSH}{$Q-}{$R-}
{ ONE BLOCK, 64 ROUNDS. Every add here is modular by definition, which is what
  the guard pair is for. }
procedure Sha256Transform(var ACtx: TSha256Context; ABlock: PByte);
var
  W: array[0..63] of LongWord;
  A, B, C, D, E, F, G, H: LongWord;
  S0, S1, Ch, Maj, Temp1, Temp2: LongWord;
  I: Integer;
begin
  for I := 0 to 15 do
    W[I] := ReadBE32(ABlock + 4 * I);
  for I := 16 to 63 do
  begin
    S0 := Rotr32(W[I - 15], 7) xor Rotr32(W[I - 15], 18) xor (W[I - 15] shr 3);
    S1 := Rotr32(W[I - 2], 17) xor Rotr32(W[I - 2], 19) xor (W[I - 2] shr 10);
    W[I] := W[I - 16] + S0 + W[I - 7] + S1;
  end;

  A := ACtx.State[0];
  B := ACtx.State[1];
  C := ACtx.State[2];
  D := ACtx.State[3];
  E := ACtx.State[4];
  F := ACtx.State[5];
  G := ACtx.State[6];
  H := ACtx.State[7];

  for I := 0 to 63 do
  begin
    S1 := Rotr32(E, 6) xor Rotr32(E, 11) xor Rotr32(E, 25);
    Ch := (E and F) xor ((not E) and G);
    Temp1 := H + S1 + Ch + Sha256K[I] + W[I];
    S0 := Rotr32(A, 2) xor Rotr32(A, 13) xor Rotr32(A, 22);
    Maj := (A and B) xor (A and C) xor (B and C);
    Temp2 := S0 + Maj;

    H := G;
    G := F;
    F := E;
    E := D + Temp1;
    D := C;
    C := B;
    B := A;
    A := Temp1 + Temp2;
  end;

  ACtx.State[0] := ACtx.State[0] + A;
  ACtx.State[1] := ACtx.State[1] + B;
  ACtx.State[2] := ACtx.State[2] + C;
  ACtx.State[3] := ACtx.State[3] + D;
  ACtx.State[4] := ACtx.State[4] + E;
  ACtx.State[5] := ACtx.State[5] + F;
  ACtx.State[6] := ACtx.State[6] + G;
  ACtx.State[7] := ACtx.State[7] + H;
end;
{$POP}

procedure Sha256Init(out ACtx: TSha256Context);
begin
  FillChar(ACtx, SizeOf(ACtx), 0);
  ACtx.State[0] := $6a09e667;
  ACtx.State[1] := $bb67ae85;
  ACtx.State[2] := $3c6ef372;
  ACtx.State[3] := $a54ff53a;
  ACtx.State[4] := $510e527f;
  ACtx.State[5] := $9b05688c;
  ACtx.State[6] := $1f83d9ab;
  ACtx.State[7] := $5be0cd19;
end;

procedure Sha256Update(var ACtx: TSha256Context; AData: PByte; ALen: PtrUInt);
var
  I, Take: PtrUInt;
begin
  if ALen = 0 then
    Exit;
  Inc(ACtx.TotalBytes, ALen);
  I := 0;

  { Complete a partial block before touching whole ones. }
  if ACtx.BufLen > 0 then
  begin
    Take := BlockSize - ACtx.BufLen;
    if Take > ALen then
      Take := ALen;
    Move(AData^, ACtx.Buffer[ACtx.BufLen], Take);
    Inc(ACtx.BufLen, Take);
    Inc(I, Take);
    if ACtx.BufLen = BlockSize then
    begin
      Sha256Transform(ACtx, @ACtx.Buffer[0]);
      ACtx.BufLen := 0;
    end;
  end;

  { Whole blocks straight out of the caller's buffer - no copy. }
  while I + BlockSize <= ALen do
  begin
    Sha256Transform(ACtx, AData + I);
    Inc(I, BlockSize);
  end;

  { The tail. }
  if I < ALen then
  begin
    Take := ALen - I;
    Move((AData + I)^, ACtx.Buffer[0], Take);
    ACtx.BufLen := Take;
  end;
end;

procedure Sha256Final(var ACtx: TSha256Context; out ADigest: TSha256Digest);
var
  Bits: QWord;
  I: Integer;
begin
  { FIPS 180-4 padding: a 0x80 byte, zeros, then the message's BIT length as a
    big-endian 64-bit integer. If the 0x80 leaves fewer than 8 bytes before the
    end of the block (BufLen > 56) the length needs a second block. }
  Bits := ACtx.TotalBytes * 8;
  ACtx.Buffer[ACtx.BufLen] := $80;
  Inc(ACtx.BufLen);
  if ACtx.BufLen > 56 then
  begin
    while ACtx.BufLen < BlockSize do
    begin
      ACtx.Buffer[ACtx.BufLen] := 0;
      Inc(ACtx.BufLen);
    end;
    Sha256Transform(ACtx, @ACtx.Buffer[0]);
    ACtx.BufLen := 0;
  end;
  while ACtx.BufLen < 56 do
  begin
    ACtx.Buffer[ACtx.BufLen] := 0;
    Inc(ACtx.BufLen);
  end;
  for I := 0 to 7 do
    ACtx.Buffer[56 + I] := Byte((Bits shr (56 - 8 * I)) and $FF);
  Sha256Transform(ACtx, @ACtx.Buffer[0]);

  for I := 0 to 7 do
    WriteBE32(@ADigest[4 * I], ACtx.State[I]);
end;

function Sha256Of(AData: PByte; ALen: PtrUInt): TSha256Digest;
var
  Ctx: TSha256Context;
begin
  Sha256Init(Ctx);
  Sha256Update(Ctx, AData, ALen);
  Sha256Final(Ctx, Result);
end;

{ ===== SHA-1 (COMPATIBILITY ONLY - WebSocket accept key) ===== }

{$PUSH}{$Q-}{$R-}
procedure Sha1Transform(var ACtx: TSha1Context; ABlock: PByte);
var
  W: array[0..79] of LongWord;
  A, B, C, D, E, F, K, Temp: LongWord;
  I: Integer;
begin
  for I := 0 to 15 do
    W[I] := ReadBE32(ABlock + 4 * I);
  for I := 16 to 79 do
    W[I] := Rotl32(W[I - 3] xor W[I - 8] xor W[I - 14] xor W[I - 16], 1);

  A := ACtx.State[0];
  B := ACtx.State[1];
  C := ACtx.State[2];
  D := ACtx.State[3];
  E := ACtx.State[4];

  for I := 0 to 79 do
  begin
    if I < 20 then
    begin
      F := (B and C) or ((not B) and D);
      K := $5a827999;
    end
    else if I < 40 then
    begin
      F := B xor C xor D;
      K := $6ed9eba1;
    end
    else if I < 60 then
    begin
      F := (B and C) or (B and D) or (C and D);
      K := $8f1bbcdc;
    end
    else
    begin
      F := B xor C xor D;
      K := $ca62c1d6;
    end;
    Temp := Rotl32(A, 5) + F + E + K + W[I];
    E := D;
    D := C;
    C := Rotl32(B, 30);
    B := A;
    A := Temp;
  end;

  ACtx.State[0] := ACtx.State[0] + A;
  ACtx.State[1] := ACtx.State[1] + B;
  ACtx.State[2] := ACtx.State[2] + C;
  ACtx.State[3] := ACtx.State[3] + D;
  ACtx.State[4] := ACtx.State[4] + E;
end;
{$POP}

procedure Sha1Init(out ACtx: TSha1Context);
begin
  FillChar(ACtx, SizeOf(ACtx), 0);
  ACtx.State[0] := $67452301;
  ACtx.State[1] := $efcdab89;
  ACtx.State[2] := $98badcfe;
  ACtx.State[3] := $10325476;
  ACtx.State[4] := $c3d2e1f0;
end;

procedure Sha1Update(var ACtx: TSha1Context; AData: PByte; ALen: PtrUInt);
var
  I, Take: PtrUInt;
begin
  if ALen = 0 then
    Exit;
  Inc(ACtx.TotalBytes, ALen);
  I := 0;
  if ACtx.BufLen > 0 then
  begin
    Take := BlockSize - ACtx.BufLen;
    if Take > ALen then
      Take := ALen;
    Move(AData^, ACtx.Buffer[ACtx.BufLen], Take);
    Inc(ACtx.BufLen, Take);
    Inc(I, Take);
    if ACtx.BufLen = BlockSize then
    begin
      Sha1Transform(ACtx, @ACtx.Buffer[0]);
      ACtx.BufLen := 0;
    end;
  end;
  while I + BlockSize <= ALen do
  begin
    Sha1Transform(ACtx, AData + I);
    Inc(I, BlockSize);
  end;
  if I < ALen then
  begin
    Take := ALen - I;
    Move((AData + I)^, ACtx.Buffer[0], Take);
    ACtx.BufLen := Take;
  end;
end;

procedure Sha1Final(var ACtx: TSha1Context; out ADigest: TSha1Digest);
var
  Bits: QWord;
  I: Integer;
begin
  Bits := ACtx.TotalBytes * 8;
  ACtx.Buffer[ACtx.BufLen] := $80;
  Inc(ACtx.BufLen);
  if ACtx.BufLen > 56 then
  begin
    while ACtx.BufLen < BlockSize do
    begin
      ACtx.Buffer[ACtx.BufLen] := 0;
      Inc(ACtx.BufLen);
    end;
    Sha1Transform(ACtx, @ACtx.Buffer[0]);
    ACtx.BufLen := 0;
  end;
  while ACtx.BufLen < 56 do
  begin
    ACtx.Buffer[ACtx.BufLen] := 0;
    Inc(ACtx.BufLen);
  end;
  for I := 0 to 7 do
    ACtx.Buffer[56 + I] := Byte((Bits shr (56 - 8 * I)) and $FF);
  Sha1Transform(ACtx, @ACtx.Buffer[0]);

  for I := 0 to 4 do
    WriteBE32(@ADigest[4 * I], ACtx.State[I]);
end;

function Sha1Of(AData: PByte; ALen: PtrUInt): TSha1Digest;
var
  Ctx: TSha1Context;
begin
  Sha1Init(Ctx);
  Sha1Update(Ctx, AData, ALen);
  Sha1Final(Ctx, Result);
end;

{ ===== MD5 (RFC 1321) - COMPATIBILITY ONLY ===== }

const
  Md5K: array[0..63] of LongWord = (
    $d76aa478, $e8c7b756, $242070db, $c1bdceee, $f57c0faf, $4787c62a,
    $a8304613, $fd469501, $698098d8, $8b44f7af, $ffff5bb1, $895cd7be,
    $6b901122, $fd987193, $a679438e, $49b40821, $f61e2562, $c040b340,
    $265e5a51, $e9b6c7aa, $d62f105d, $02441453, $d8a1e681, $e7d3fbc8,
    $21e1cde6, $c33707d6, $f4d50d87, $455a14ed, $a9e3e905, $fcefa3f8,
    $676f02d9, $8d2a4c8a, $fffa3942, $8771f681, $6d9d6122, $fde5380c,
    $a4beea44, $4bdecfa9, $f6bb4b60, $bebfbc70, $289b7ec6, $eaa127fa,
    $d4ef3085, $04881d05, $d9d4d039, $e6db99e5, $1fa27cf8, $c4ac5665,
    $f4292244, $432aff97, $ab9423a7, $fc93a039, $655b59c3, $8f0ccc92,
    $ffeff47d, $85845dd1, $6fa87e4f, $fe2ce6e0, $a3014314, $4e0811a1,
    $f7537e82, $bd3af235, $2ad7d2bb, $eb86d391);

  Md5Shifts: array[0..63] of Byte = (
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21);

{$PUSH}{$Q-}{$R-}
procedure Md5Transform(var ACtx: TMd5Context; ABlock: PByte);
var
  M: array[0..15] of LongWord;
  A, B, C, D, F, G, Temp: LongWord;
  I: Integer;
begin
  for I := 0 to 15 do
    M[I] := ReadLE32(ABlock + 4 * I);

  A := ACtx.State[0];
  B := ACtx.State[1];
  C := ACtx.State[2];
  D := ACtx.State[3];

  for I := 0 to 63 do
  begin
    if I < 16 then
    begin
      F := (B and C) or ((not B) and D);
      G := LongWord(I);
    end
    else if I < 32 then
    begin
      F := (D and B) or ((not D) and C);
      G := LongWord((5 * I + 1) mod 16);
    end
    else if I < 48 then
    begin
      F := B xor C xor D;
      G := LongWord((3 * I + 5) mod 16);
    end
    else
    begin
      F := C xor (B or (not D));
      G := LongWord((7 * I) mod 16);
    end;

    Temp := D;
    D := C;
    C := B;
    B := B + Rotl32(A + F + Md5K[I] + M[G], Md5Shifts[I]);
    A := Temp;
  end;

  ACtx.State[0] := ACtx.State[0] + A;
  ACtx.State[1] := ACtx.State[1] + B;
  ACtx.State[2] := ACtx.State[2] + C;
  ACtx.State[3] := ACtx.State[3] + D;
end;
{$POP}

procedure Md5Init(out ACtx: TMd5Context);
begin
  FillChar(ACtx, SizeOf(ACtx), 0);
  ACtx.State[0] := $67452301;
  ACtx.State[1] := $efcdab89;
  ACtx.State[2] := $98badcfe;
  ACtx.State[3] := $10325476;
end;

procedure Md5Update(var ACtx: TMd5Context; AData: PByte; ALen: PtrUInt);
var
  I, Take: PtrUInt;
begin
  if ALen = 0 then
    Exit;
  Inc(ACtx.TotalBytes, ALen);
  I := 0;
  if ACtx.BufLen > 0 then
  begin
    Take := BlockSize - ACtx.BufLen;
    if Take > ALen then
      Take := ALen;
    Move(AData^, ACtx.Buffer[ACtx.BufLen], Take);
    Inc(ACtx.BufLen, Take);
    Inc(I, Take);
    if ACtx.BufLen = BlockSize then
    begin
      Md5Transform(ACtx, @ACtx.Buffer[0]);
      ACtx.BufLen := 0;
    end;
  end;
  while I + BlockSize <= ALen do
  begin
    Md5Transform(ACtx, AData + I);
    Inc(I, BlockSize);
  end;
  if I < ALen then
  begin
    Take := ALen - I;
    Move((AData + I)^, ACtx.Buffer[0], Take);
    ACtx.BufLen := Take;
  end;
end;

procedure Md5Final(var ACtx: TMd5Context; out ADigest: TMd5Digest);
var
  Bits: QWord;
  I: Integer;
begin
  { MD5 pads like SHA but writes the bit length LITTLE-endian - the one place
    the two families differ, and a copy-paste from the SHA code gets it wrong. }
  Bits := ACtx.TotalBytes * 8;
  ACtx.Buffer[ACtx.BufLen] := $80;
  Inc(ACtx.BufLen);
  if ACtx.BufLen > 56 then
  begin
    while ACtx.BufLen < BlockSize do
    begin
      ACtx.Buffer[ACtx.BufLen] := 0;
      Inc(ACtx.BufLen);
    end;
    Md5Transform(ACtx, @ACtx.Buffer[0]);
    ACtx.BufLen := 0;
  end;
  while ACtx.BufLen < 56 do
  begin
    ACtx.Buffer[ACtx.BufLen] := 0;
    Inc(ACtx.BufLen);
  end;
  for I := 0 to 7 do
    ACtx.Buffer[56 + I] := Byte((Bits shr (8 * I)) and $FF);
  Md5Transform(ACtx, @ACtx.Buffer[0]);

  for I := 0 to 3 do
    WriteLE32(@ADigest[4 * I], ACtx.State[I]);
end;

function Md5Of(AData: PByte; ALen: PtrUInt): TMd5Digest;
var
  Ctx: TMd5Context;
begin
  Md5Init(Ctx);
  Md5Update(Ctx, AData, ALen);
  Md5Final(Ctx, Result);
end;

{ ===== HMAC-SHA-256 (RFC 2104) ===== }

{ Build the two keyed contexts (ipad and opad already absorbed), so HMAC over
  several messages with one key - which is exactly PBKDF2 - pays the key setup
  once. AKeyLen > 64 is HASHED first: truncating instead would make two long
  keys that share a prefix agree. }
procedure HmacSha256InitKeyed(out AInner, AOuter: TSha256Context;
  AKey: PByte; AKeyLen: PtrUInt);
var
  KeyBlock, Pad: array[0..BlockSize - 1] of Byte;
  Hashed: TSha256Digest;
  I: Integer;
begin
  FillChar(KeyBlock, SizeOf(KeyBlock), 0);
  if AKeyLen > BlockSize then
  begin
    Hashed := Sha256Of(AKey, AKeyLen);
    Move(Hashed[0], KeyBlock[0], SizeOf(Hashed));
  end
  else if AKeyLen > 0 then
    Move(AKey^, KeyBlock[0], AKeyLen);

  for I := 0 to BlockSize - 1 do
    Pad[I] := KeyBlock[I] xor $36;
  Sha256Init(AInner);
  Sha256Update(AInner, @Pad[0], BlockSize);

  for I := 0 to BlockSize - 1 do
    Pad[I] := KeyBlock[I] xor $5C;
  Sha256Init(AOuter);
  Sha256Update(AOuter, @Pad[0], BlockSize);
end;

{ Finish an HMAC: AInner has already absorbed the message; this closes it,
  hashes the inner digest under the outer pad, and returns the result.

  THIS CONSUMES BOTH CONTEXTS. A caller that wants to reuse the keyed setup
  (PBKDF2 does, for every round) must hand in a COPY of its base contexts -
  passing the base itself makes every subsequent round continue from the
  previous round's state, which produces a plausible-looking wrong digest. }
procedure HmacSha256Finish(var AInner, AOuter: TSha256Context;
  out ADigest: TSha256Digest);
var
  InnerDigest: TSha256Digest;
begin
  Sha256Final(AInner, InnerDigest);
  Sha256Update(AOuter, @InnerDigest[0], SizeOf(InnerDigest));
  Sha256Final(AOuter, ADigest);
end;

function HmacSha256(AKey: PByte; AKeyLen: PtrUInt;
  AData: PByte; ALen: PtrUInt): TSha256Digest;
var
  Inner, Outer: TSha256Context;
begin
  HmacSha256InitKeyed(Inner, Outer, AKey, AKeyLen);
  Sha256Update(Inner, AData, ALen);
  HmacSha256Finish(Inner, Outer, Result);
end;

{ ===== PBKDF2-HMAC-SHA-256 (RFC 8018 section 5.2) ===== }

procedure Pbkdf2HmacSha256(APassword: PByte; APasswordLen: PtrUInt;
  ASalt: PByte; ASaltLen: PtrUInt; AIterations: Integer;
  AOut: PByte; AOutLen: PtrUInt);
var
  InnerBase, OuterBase, Inner, Outer: TSha256Context;
  U, Acc, InnerDigest: TSha256Digest;
  BlockIndex: LongWord;
  OutPos: PtrUInt;
  Copies, J, K: Integer;
  Counter: array[0..3] of Byte;
  Rounds: Integer;
begin
  if (AOutLen = 0) or (AOut = nil) then
    Exit;
  { c is a positive integer in the standard; a caller passing 0 or less gets
    one iteration rather than an infinite loop or an empty result. }
  if AIterations < 1 then
    Rounds := 1
  else
    Rounds := AIterations;

  HmacSha256InitKeyed(InnerBase, OuterBase, APassword, APasswordLen);

  OutPos := 0;
  BlockIndex := 1;
  while OutPos < AOutLen do
  begin
    { U_1 = PRF(P, S || INT_32_BE(BlockIndex))

      BOTH CONTEXTS ARE COPIES OF THE BASE. HmacSha256Finish consumes them
      (it finalises the inner and folds the digest into the outer), so handing
      it the keyed base would leave every later round continuing from the
      previous round's state - a wrong digest that looks entirely plausible. }
    Inner := InnerBase;
    Outer := OuterBase;
    Sha256Update(Inner, ASalt, ASaltLen);
    Counter[0] := Byte((BlockIndex shr 24) and $FF);
    Counter[1] := Byte((BlockIndex shr 16) and $FF);
    Counter[2] := Byte((BlockIndex shr 8) and $FF);
    Counter[3] := Byte(BlockIndex and $FF);
    Sha256Update(Inner, @Counter[0], SizeOf(Counter));
    HmacSha256Finish(Inner, Outer, U);

    { T_i = U_1 xor U_2 xor ... xor U_c, where each U after the first is
      PRF(P, the previous U). }
    Acc := U;
    for J := 2 to Rounds do
    begin
      Inner := InnerBase;
      Outer := OuterBase;
      Sha256Update(Inner, @U[0], SizeOf(U));
      HmacSha256Finish(Inner, Outer, U);
      for K := 0 to 31 do
        Acc[K] := Acc[K] xor U[K];
    end;

    { Copy min(32, remaining) bytes: the last block is usually partial. }
    Copies := 32;
    if PtrUInt(Copies) > AOutLen - OutPos then
      Copies := Integer(AOutLen - OutPos);
    Move(Acc[0], AOut[OutPos], Copies);
    Inc(OutPos, Copies);
    Inc(BlockIndex);
  end;
end;

{ ===== helpers ===== }

const
  HexDigits: array[0..15] of AnsiChar = '0123456789abcdef';

function HashHex(ADigest: PByte; ALen: PtrUInt): string;
var
  I: PtrUInt;
  Out_: AnsiString;
begin
  SetLength(Out_, ALen * 2);
  for I := 0 to ALen - 1 do
  begin
    Out_[2 * I + 1] := HexDigits[ADigest[I] shr 4];
    Out_[2 * I + 2] := HexDigits[ADigest[I] and $0F];
  end;
  Result := string(Out_);
end;

function HashEqual(ADigestA, ADigestB: PByte; ALen: PtrUInt): Boolean;
var
  I: PtrUInt;
  Diff: Byte;
begin
  { NO EARLY EXIT. The loop always reads every byte, so the time taken does
    not depend on where the first difference is. A compare that returned at
    the first mismatch is an oracle an attacker can query byte by byte. }
  Diff := 0;
  for I := 0 to ALen - 1 do
    Diff := Diff or (ADigestA[I] xor ADigestB[I]);
  Result := Diff = 0;
end;

end.
