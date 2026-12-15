program codec_bench;
{$mode delphi}{$H+}
{ Does RESP beat JSON on serialization, and by how much?

  Tests specific claims: ~7x at 1 KB, ~7-11x at 100 KB, advantage GROWING with
  size.

  THE HONESTY PROBLEM, stated before the numbers. The JSON codec is
  Json.pas - a straightforward recursive-descent parser written in one
  session. The RESP codec is the same vintage but genuinely simpler to parse,
  because length prefixes remove the scanning. So this comparison is fair in
  ORIGIN but not in TUNING: neither is optimised, but JSON has far more to
  optimise (string escaping, number parsing, delimiter scanning). If RESP wins
  here, the direction is trustworthy; the MAGNITUDE overstates what a mature JSON
  library would lose. fcl-json is not available in this toolchain, so there is no
  third-party baseline to use instead.

  METHOD. Build one nested structure, encode it with each codec, decode it back.
  Time N iterations, report microseconds per operation. Structures are built to
  hit roughly 1 KB and 100 KB of ENCODED output, because that is the axis the
  claims are stated on.

  No timing of value construction: only encode and decode, matching the claims. }

uses
  cthreads, SysUtils, DateUtils, BaseUnix,
  Slice, Arena, Serializable, Resp, Json;

const
  Iters1K = 20000;
  Iters100K = 500;

var
  GEnc: array[0..8 * 1024 * 1024 - 1] of Byte;
  GDec: array[0..8 * 1024 * 1024 - 1] of Byte;

type
  TCodecStats = record
    EncodedBytes: PtrUInt;
    EncodeUs: Double;
    DecodeUs: Double;
    Ok: Boolean;
    Note: string;
  end;

function NowUs: Int64;
begin
  Result := Int64(GetTickCount64) * 1000;
end;

{ A nested structure: an object/array of records, each with mixed scalars and a
  string, which is what "nested objects" in the claims means. ADepth controls
  how large it gets. }
function BuildDoc(A: PArena; AFanout, AStrLen: Integer): TSerializable;
var
  I, J: Integer;
  Item, Rec, Inner: TSerializable;
  Payload: AnsiString;
begin
  SetLength(Payload, AStrLen);
  for I := 1 to AStrLen do
    Payload[I] := Chr(Ord('a') + (I mod 26));

  Result := ValueAggregate(vkArray);
  for I := 1 to AFanout do
  begin
    Rec := ValueAggregate(vkMap);
    ValueAppend(A, Rec, ValueString(A, 'id'));
    ValueAppend(A, Rec, ValueInt64(I));
    ValueAppend(A, Rec, ValueString(A, 'ok'));
    ValueAppend(A, Rec, ValueBool(True));
    ValueAppend(A, Rec, ValueString(A, 'ratio'));
    ValueAppend(A, Rec, ValueDouble(1.5 + I));
    ValueAppend(A, Rec, ValueString(A, 'name'));
    ValueAppend(A, Rec, ValueBytesOf(A, Payload));
    { A small nested array, so the parse is not a flat scan. }
    Inner := ValueAggregate(vkArray);
    for J := 1 to 3 do
      ValueAppend(A, Inner, ValueInt64(J * I));
    ValueAppend(A, Rec, ValueString(A, 'tags'));
    ValueAppend(A, Rec, Inner);
    ValueAppend(A, Result, Rec);
  end;
end;

function BenchResp(const V: TSerializable; AIterations: Integer; out S: TCodecStats): Boolean;
var
  I: Integer;
  N: PtrUInt;
  E: TCodecError;
  T0, T1: Int64;
  A2: TArena;
  Out: TSerializable;
  Consumed: PtrUInt;
  R: TDecodeResult;
begin
  Result := False;
  S := Default(TCodecStats);
  if not RespEncode(V, DefaultEncodeOptions, @GEnc[0], SizeOf(GEnc), N, E) then
  begin
    S.Note := 'encode failed: ' + E.Detail;
    Exit;
  end;
  S.EncodedBytes := N;

  T0 := NowUs;
  for I := 1 to AIterations do
    if not RespEncode(V, DefaultEncodeOptions, @GEnc[0], SizeOf(GEnc), N, E) then
      Exit;
  T1 := NowUs;
  S.EncodeUs := (T1 - T0) / AIterations;

  { Paste the bytes contiguously so decode can run without rebuilding a slice. }
  if N > SizeOf(GDec) then Exit;
  Move(GEnc[0], GDec[0], N);

  A2.Init(64 * 1024 * 1024, True);
  T0 := NowUs;
  for I := 1 to AIterations do
  begin
    A2.Reset;
    R := DecodeResp3(SliceOf(@GDec[0], N), @A2, DefaultDecodeLimits,
      Out, Consumed, E);
    if R <> drComplete then
    begin
      A2.Done;
      S.Note := 'decode failed at iteration ' + IntToStr(I);
      Exit;
    end;
  end;
  T1 := NowUs;
  S.DecodeUs := (T1 - T0) / AIterations;
  A2.Done;
  S.Ok := True;
  Result := True;
end;

function BenchJson(const V: TSerializable; AIterations: Integer; out S: TCodecStats): Boolean;
var
  I: Integer;
  N: PtrUInt;
  E: TJsonError;
  T0, T1: Int64;
  A2: TArena;
  Out: TSerializable;
  Consumed: PtrUInt;
  R: TJsonResult;
  Opts: TJsonOptions;
begin
  Result := False;
  S := Default(TCodecStats);
  Opts := DefaultJsonOptions;
  if not JsonEncode(V, Opts, @GEnc[0], SizeOf(GEnc), N, E) then
  begin
    S.Note := 'encode failed: ' + E.Detail;
    Exit;
  end;
  S.EncodedBytes := N;

  T0 := NowUs;
  for I := 1 to AIterations do
    if not JsonEncode(V, Opts, @GEnc[0], SizeOf(GEnc), N, E) then
      Exit;
  T1 := NowUs;
  S.EncodeUs := (T1 - T0) / AIterations;

  if N > SizeOf(GDec) then Exit;
  Move(GEnc[0], GDec[0], N);

  A2.Init(64 * 1024 * 1024, True);
  T0 := NowUs;
  for I := 1 to AIterations do
  begin
    A2.Reset;
    R := JsonDecode(SliceOf(@GDec[0], N), @A2, DefaultJsonLimits,
      Out, Consumed, E);
    if R <> jrComplete then
    begin
      A2.Done;
      S.Note := 'decode failed: ' + E.Detail + ' at ' + IntToStr(E.Offset);
      Exit;
    end;
  end;
  T1 := NowUs;
  S.DecodeUs := (T1 - T0) / AIterations;
  A2.Done;
  S.Ok := True;
  Result := True;
end;

procedure RunCase(const ALabel: string; AFanout, AStrLen, AIterations: Integer);
var
  A: TArena;
  Doc: TSerializable;
  SR, SJ: TCodecStats;
begin
  A.Init(64 * 1024 * 1024, True);
  Doc := BuildDoc(@A, AFanout, AStrLen);
  try
    WriteLn('--- ', ALabel);
    if BenchResp(Doc, AIterations, SR) then
      WriteLn(Format('  RESP  %7d B   encode %8.3f us   decode %8.3f us',
        [SR.EncodedBytes, SR.EncodeUs, SR.DecodeUs]))
    else
      WriteLn('  RESP  FAILED: ', SR.Note);

    if BenchJson(Doc, AIterations, SJ) then
      WriteLn(Format('  JSON  %7d B   encode %8.3f us   decode %8.3f us',
        [SJ.EncodedBytes, SJ.EncodeUs, SJ.DecodeUs]))
    else
      WriteLn('  JSON  FAILED: ', SJ.Note);

    if SR.Ok and SJ.Ok then
    begin
      WriteLn(Format('  ratio JSON/RESP:  encode %5.2fx   decode %5.2fx   size %5.2fx',
        [SJ.EncodeUs / SR.EncodeUs, SJ.DecodeUs / SR.DecodeUs,
         SJ.EncodedBytes / SR.EncodedBytes]));
    end;
    WriteLn;
  finally
    A.Done;
  end;
end;

begin
  WriteLn('RESP3 vs JSON: serialize and deserialize, no network');
  WriteLn('  JSON codec is UNTUNED (recursive descent, written this session).');
  WriteLn('  Read the DIRECTION as trustworthy, the magnitude as an upper bound.');
  WriteLn;
  RunCase('~1 KB nested document', 4, 40, Iters1K);
  RunCase('~100 KB nested document', 400, 40, Iters100K);
  RunCase('~100 KB, longer strings', 40, 2400, Iters100K);
end.
