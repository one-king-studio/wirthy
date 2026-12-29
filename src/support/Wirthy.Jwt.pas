unit Wirthy.Jwt;
{ JSON Web Tokens - generate and verify (RFC 7519), the stateless credential a
  bearer guard checks and an OAuth server issues.

  AT THE LEAF (src/support): a JWT is a signed string of JSON - no HTTP, no
  storage. src/auth (15) and src/http (17) can all reach it.

  THE ALGORITHM IS A PARAMETER, NEVER FROM THE TOKEN. `Verify` takes the allowed
  algorithm set and checks the header against it; a token whose header names
  another algorithm is refused. That is the whole of the alg-confusion answer,
  and `alg: none` is refused unconditionally.

  VERIFY CHECKS CLAIMS, NOT JUST THE SIGNATURE: a valid signature over an
  expired token is not an identity. exp is required unless AllowNoExp is set -
  a token that never expires is a credential that never stops working. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Crypto, Wirthy.Json, Wirthy.Serializable, Wirthy.Slice,
  Wirthy.Arena;

type
  TJwtAlgo = (jaHS256, jaES256);

  { What Verify insists on. Every check is optional (-'' means do not check)
    except exp, which is required unless AllowNoExp waives it. }
  TJwtCheck = record
    AllowedAlgos: set of TJwtAlgo;   { REQUIRED: never read from the token }
    NowUnixSec: Int64;               { 0 = the system clock; a test pins it }
    ClockSkewSec: Integer;           { 0 = no skew allowance }
    AllowNoExp: Boolean;             { False = exp is REQUIRED (the default) }
    Issuer: string;                  { '' = unchecked }
    Audience: string;                { '' = unchecked }
  end;

  TJwtKey = record
    Algo: TJwtAlgo;
    { HS256: the shared secret. ES256: the private key (sign) or the public key
      as an uncompressed 65-byte point (verify). }
    Data: PByte;
    Len: PtrUInt;
  end;

  { Claims in, compact JWS out: header.payload.signature. }
  function JwtSign(const AClaims: TSerializable; const AKey: TJwtKey;
    out AToken: string; out AError: string): Boolean;

  { Verify the signature THEN the claims. On True AClaims is the verified claim
    map, decoded into AArena (the caller must supply one). }
  function JwtVerify(const AToken: string; const AKey: TJwtKey;
    const ACheck: TJwtCheck; AArena: PArena; out AClaims: TSerializable;
    out AError: string): Boolean;

  { FOR A TEST OR A DEBUGGER ONLY - never on an auth path. Decodes the payload
    without checking any signature. }
  function JwtDecodeUnverified(const AToken: string; AArena: PArena;
    out AClaims: TSerializable; out AError: string): Boolean;

  { Read a claim from a map. Exported so a handler reading a verified claim uses
    the same idiom. }
  function JwtClaimText(const AClaims: TSerializable; const AName: string;
    out AValue: string): Boolean;
  function JwtClaimInt(const AClaims: TSerializable; const AName: string;
    out AValue: Int64): Boolean;

  { Seconds since the Unix epoch, UTC. }
  function JwtNowUnixSec: Int64;

implementation

const
  UnixEpochDays = 25569;      { 1970-01-01 as a TDateTime day number }
  SecsPerDay = 86400;
  JwtMaxJsonBytes = 1024 * 1024;

function JwtNowUnixSec: Int64;
var
  D: TDateTime;
begin
  D := LocalTimeToUniversal(Now);
  Result := Round((D - UnixEpochDays) * SecsPerDay);
end;

{ ---- claim map access ---- }

function AsText(const V: TSerializable; out S: string): Boolean;
begin
  Result := False;
  S := '';
  case V.Kind of
    vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim:
      begin
        SetLength(S, V.DataLen);
        if V.DataLen > 0 then
          Move(V.Data^, S[1], V.DataLen);
        Result := True;
      end;
  else
    { not a text-shaped value }
  end;
end;

function MapGet(const M: TSerializable; const AName: string;
  out AValue: TSerializable): Boolean;
var
  St: PSerializableChunk;
  Idx, I: Integer;
  Item: TSerializable;
  KeyText: string;
begin
  Result := False;
  AValue := Default(TSerializable);
  if M.Kind <> vkMap then
    Exit;
  St := nil;
  Idx := 0;
  I := 0;
  while ValueNext(M, St, Idx, Item) do
  begin
    if (I mod 2) = 0 then
    begin
      { An even index is a key. }
      if AsText(Item, KeyText) and (KeyText = AName) then
      begin
        { The next item is the value. }
        if ValueNext(M, St, Idx, Item) then
        begin
          AValue := Item;
          Exit(True);
        end;
        Exit(False);
      end;
    end;
    Inc(I);
  end;
end;

function JwtClaimTextImpl(const AClaims: TSerializable; const AName: string;
  out AValue: string): Boolean;
var
  V: TSerializable;
begin
  AValue := '';
  Result := MapGet(AClaims, AName, V) and AsText(V, AValue);
end;

function JwtClaimText(const AClaims: TSerializable; const AName: string;
  out AValue: string): Boolean;
begin
  Result := JwtClaimTextImpl(AClaims, AName, AValue);
end;

function JwtClaimInt(const AClaims: TSerializable; const AName: string;
  out AValue: Int64): Boolean;
var
  V: TSerializable;
begin
  AValue := 0;
  Result := False;
  if not MapGet(AClaims, AName, V) then
    Exit;
  case V.Kind of
    vkInt64: begin AValue := V.Int64Val; Result := True; end;
    vkDouble: begin AValue := Round(V.DoubleVal); Result := True; end;
  else
    { not numeric }
  end;
end;

{ ---- encoding helpers ---- }

function AlgoName(AAlgo: TJwtAlgo): string;
begin
  case AAlgo of
    jaHS256: Result := 'HS256';
    jaES256: Result := 'ES256';
  end;
end;

function AlgoFromName(const AName: string; out AAlgo: TJwtAlgo): Boolean;
begin
  Result := False;
  if AName = 'HS256' then
  begin
    AAlgo := jaHS256;
    Result := True;
  end
  else if AName = 'ES256' then
  begin
    AAlgo := jaES256;
    Result := True;
  end;
end;

{ JSON-encode a value into a string. False when it has no JSON form or is
  larger than the cap. }
function EncodeJson(const V: TSerializable; out AText: string;
  out AError: string): Boolean;
var
  Cap: PtrUInt;
  Buf: TBytes;
  Written: PtrUInt;
  Err: TJsonError;
begin
  Result := False;
  AText := '';
  if not TJsonValue(V).IsRepresentable then
  begin
    AError := 'value has no JSON form';
    Exit;
  end;
  Cap := 4096;
  while Cap <= JwtMaxJsonBytes do
  begin
    SetLength(Buf, Cap);
    if TJsonValue(V).Serialize(@Buf[0], Cap, Written, Err) then
    begin
      SetLength(AText, Written);
      if Written > 0 then
        Move(Buf[0], AText[1], Written);
      Exit(True);
    end;
    if Err.Kind <> jeSizeExceeded then
    begin
      AError := 'json encode: ' + Err.Detail;
      Exit;
    end;
    Cap := Cap * 4;
  end;
  AError := 'json encode: value too large';
end;

function SplitToken(const AToken: string; out AHeader, APayload, ASig: string;
  out AError: string): Boolean;
var
  P1, P2: Integer;
begin
  Result := False;
  AError := '';
  P1 := Pos('.', AToken);
  if P1 = 0 then
  begin
    AError := 'malformed token';
    Exit;
  end;
  P2 := Pos('.', Copy(AToken, P1 + 1, Length(AToken)));
  if P2 = 0 then
  begin
    AError := 'malformed token';
    Exit;
  end;
  P2 := P1 + P2;
  if Pos('.', Copy(AToken, P2 + 1, Length(AToken))) <> 0 then
  begin
    AError := 'malformed token';
    Exit;
  end;
  AHeader := Copy(AToken, 1, P1 - 1);
  APayload := Copy(AToken, P1 + 1, P2 - P1 - 1);
  ASig := Copy(AToken, P2 + 1, Length(AToken));
  { AN EMPTY SIGNATURE SEGMENT IS LEGAL SHAPE: an `alg: none` token has one
    (RFC 7519), and it must be refused for BEING unsigned - by the alg check,
    with the right reason - not for being malformed. A token that names HS256
    with an empty signature is refused too, later, as 'signature invalid'. }
  if (AHeader = '') or (APayload = '') then
  begin
    AError := 'malformed token';
    Exit;
  end;
  Result := True;
end;

function DecodeJsonInto(const ABytes: TBytes; AArena: PArena;
  out AValue: TSerializable; out AError: string): Boolean;
var
  S: TSlice;
  Cons: PtrUInt;
  Err: TJsonError;
begin
  Result := False;
  AError := '';
  AValue := Default(TSerializable);
  if Length(ABytes) = 0 then
  begin
    AError := 'malformed token';
    Exit;
  end;
  S := SliceOf(@ABytes[0], Length(ABytes));
  if JsonDecode(S, AArena, DefaultJsonLimits, AValue, Cons, Err) <> jrComplete then
  begin
    AError := 'malformed token json';
    Exit;
  end;
  Result := True;
end;

{ ---- sign ---- }

function JwtSign(const AClaims: TSerializable; const AKey: TJwtKey;
  out AToken: string; out AError: string): Boolean;
var
  PayloadJson, HeaderJson, SigningInput, SigSeg: string;
  Msg: TCryptoKey;
  SigBytes, HmacOut: TBytes;
  SigLen: PtrUInt;
  Key: TCryptoKey;
begin
  Result := False;
  AToken := '';
  AError := '';
  if (AKey.Data = nil) or (AKey.Len = 0) then
  begin
    AError := 'jwt sign: a key is required';
    Exit;
  end;
  if not EncodeJson(AClaims, PayloadJson, AError) then
    Exit;
  HeaderJson := '{"alg":"' + AlgoName(AKey.Algo) + '","typ":"JWT"}';
  SigningInput := Base64UrlEncode(@HeaderJson[1], Length(HeaderJson)) + '.' +
    Base64UrlEncode(@PayloadJson[1], Length(PayloadJson));
  Msg.Data := @SigningInput[1];
  Msg.Len := Length(SigningInput);
  Key.Data := AKey.Data;
  Key.Len := AKey.Len;

  SigBytes := nil;
  SigLen := 0;
  case AKey.Algo of
    jaHS256:
      begin
        HmacOut := HmacSha256(Key, Msg);
        SetLength(SigBytes, Length(HmacOut));
        if Length(HmacOut) > 0 then
          Move(HmacOut[0], SigBytes[0], Length(HmacOut));
        SigLen := Length(SigBytes);
      end;
    jaES256:
      begin
        SetLength(SigBytes, CryptoP256SigLen);
        if not EcdsaSignP256(Key, Msg, @SigBytes[0], CryptoP256SigLen, SigLen, AError) then
          Exit;
        SetLength(SigBytes, SigLen);
      end;
  end;
  if SigLen = 0 then
  begin
    AError := 'jwt sign: no signature produced';
    Exit;
  end;
  SigSeg := Base64UrlEncode(@SigBytes[0], Length(SigBytes));
  AToken := SigningInput + '.' + SigSeg;
  Result := True;
end;

{ ---- verify ---- }

function JwtVerify(const AToken: string; const AKey: TJwtKey;
  const ACheck: TJwtCheck; AArena: PArena; out AClaims: TSerializable;
  out AError: string): Boolean;
var
  HeaderSeg, PayloadSeg, SigSeg: string;
  HeaderBytes, PayloadBytes, SigBytes: TBytes;
  HeaderVal: TSerializable;
  AlgName: string;
  Alg: TJwtAlgo;
  SigningInput: string;
  Msg, Key, Sig: TCryptoKey;
  NowSec, Exp, Nbf: Int64;
  ClaimText: string;
  HmacOut: TBytes;
begin
  Result := False;
  AClaims := Default(TSerializable);
  AError := '';
  if not SplitToken(AToken, HeaderSeg, PayloadSeg, SigSeg, AError) then
    Exit;
  if not Base64UrlDecode(HeaderSeg, HeaderBytes) then
  begin
    AError := 'malformed token';
    Exit;
  end;
  if not DecodeJsonInto(HeaderBytes, AArena, HeaderVal, AError) then
    Exit;
  if not JwtClaimTextImpl(HeaderVal, 'alg', AlgName) then
  begin
    AError := 'malformed token: no alg';
    Exit;
  end;
  if AlgName = 'none' then
  begin
    AError := 'unsigned token refused';
    Exit;
  end;
  if not AlgoFromName(AlgName, Alg) then
  begin
    AError := 'algorithm not allowed: ' + AlgName;
    Exit;
  end;
  if not (Alg in ACheck.AllowedAlgos) then
  begin
    AError := 'algorithm not allowed: ' + AlgName;
    Exit;
  end;
  if Alg <> AKey.Algo then
  begin
    { The token names one algorithm and the key is for another: refuse rather
      than verify with a mismatched primitive. }
    AError := 'algorithm not allowed: ' + AlgName;
    Exit;
  end;
  if not Base64UrlDecode(SigSeg, SigBytes) then
  begin
    AError := 'malformed token';
    Exit;
  end;
  SigningInput := HeaderSeg + '.' + PayloadSeg;
  Msg.Data := @SigningInput[1];
  Msg.Len := Length(SigningInput);
  Key.Data := AKey.Data;
  Key.Len := AKey.Len;

  case Alg of
    jaHS256:
      begin
        HmacOut := HmacSha256(Key, Msg);
        if (Length(SigBytes) <> Length(HmacOut)) or
          (not ConstantTimeEqual(@SigBytes[0], @HmacOut[0], Length(HmacOut))) then
        begin
          AError := 'signature invalid';
          Exit;
        end;
      end;
    jaES256:
      begin
        Sig.Data := nil;
        Sig.Len := 0;
        if Length(SigBytes) > 0 then
        begin
          Sig.Data := @SigBytes[0];
          Sig.Len := Length(SigBytes);
        end;
        if not EcdsaVerifyP256(Key, Msg, Sig, AError) then
        begin
          if AError = '' then
            AError := 'signature invalid';
          Exit;
        end;
      end;
  end;

  if not Base64UrlDecode(PayloadSeg, PayloadBytes) then
  begin
    AError := 'malformed token';
    Exit;
  end;
  if not DecodeJsonInto(PayloadBytes, AArena, AClaims, AError) then
    Exit;

  { ---- claims ---- }
  if ACheck.NowUnixSec <> 0 then
    NowSec := ACheck.NowUnixSec
  else
    NowSec := JwtNowUnixSec;

  if JwtClaimInt(AClaims, 'exp', Exp) then
  begin
    if NowSec > Exp + ACheck.ClockSkewSec then
    begin
      AError := 'token expired';
      Exit;
    end;
  end
  else if not ACheck.AllowNoExp then
  begin
    AError := 'token has no exp';
    Exit;
  end;

  if JwtClaimInt(AClaims, 'nbf', Nbf) then
  begin
    if NowSec < Nbf - ACheck.ClockSkewSec then
    begin
      AError := 'token not yet valid';
      Exit;
    end;
  end;

  if ACheck.Issuer <> '' then
  begin
    if (not JwtClaimText(AClaims, 'iss', ClaimText)) or (ClaimText <> ACheck.Issuer) then
    begin
      AError := 'wrong issuer';
      Exit;
    end;
  end;

  if ACheck.Audience <> '' then
  begin
    if (not JwtClaimText(AClaims, 'aud', ClaimText)) or (ClaimText <> ACheck.Audience) then
    begin
      AError := 'wrong audience';
      Exit;
    end;
  end;

  Result := True;
end;

function JwtDecodeUnverified(const AToken: string; AArena: PArena;
  out AClaims: TSerializable; out AError: string): Boolean;
var
  HeaderSeg, PayloadSeg, SigSeg: string;
  PayloadBytes: TBytes;
begin
  Result := False;
  AClaims := Default(TSerializable);
  AError := '';
  if not SplitToken(AToken, HeaderSeg, PayloadSeg, SigSeg, AError) then
    Exit;
  if not Base64UrlDecode(PayloadSeg, PayloadBytes) then
  begin
    AError := 'malformed token';
    Exit;
  end;
  Result := DecodeJsonInto(PayloadBytes, AArena, AClaims, AError);
end;

end.
