program transcode_bench;
{$mode delphi}{$H+}
{ DOES SKIPPING THE VALUE MODEL PAY? Three arms on the same JSON document.

  THE QUESTION. Our codecs decode bytes into a TSerializable graph and encode the
  graph back. For a payload that is only PASSING THROUGH - a JSON request body
  answered with JSON - the graph is built and thrown away. What would a fused
  text-to-text pass buy, which walks the grammar and copies payload spans
  verbatim, with no value model, no arena and no graph at all?

  THE THREE ARMS, same input, same output bytes:

    1. DECODE+ENCODE   the current path: JsonDecode into TSerializable, then
                       JsonEncode back out. This is what /json does today.
    2. FUSED           validate the grammar and copy the token spans: no arena,
                       no TSerializable, no chunk chain. Whitespace is dropped,
                       so the output is COMPACT - which is the one honest
                       difference in the bytes, stated rather than hidden.
    3. MEMCPY          the floor: copying the bytes and doing nothing else. A
                       fused pass cannot beat this, so it says how much of the
                       saving is still on the table.

  PREVIOUS EVIDENCE this leans on (docs/research/):
    - codec-cost-and-asm.md: RESP decode is 670-840 ns PER COMMAND and a
      4096-byte value decodes in the same time as a 1-byte one - "the fixed
      overhead dominates" and "the saving is structural, not instruction-level".
    - resp-vs-json-measured.md: the FORMAT effect (RESP vs JSON, same impl) is
      1.01-1.04x; the IMPLEMENTATION effect is 2-4x. So the lever is per-value
      work, not bytes.

  USAGE: transcode_bench [iterations] }

uses
  {$ifdef unix}cthreads, cwstring, BaseUnix,{$endif}
  SysUtils, ctypes, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;

function clock_gettime(clk_id: TClockId; tp: PTimeSpec): cint; cdecl;
  external 'c' name 'clock_gettime';

{ NANOSECONDS, from clock_gettime. GetTickCount64 only moves in whole
  milliseconds, which cannot measure a pass that takes well under one - the
  first run of this bench reported 0.000 us for every arm. }
function NowNs: Int64;
var
  Ts: TTimeSpec;
begin
  if clock_gettime(CLOCK_MONOTONIC, @Ts) <> 0 then
    Exit(Int64(GetTickCount64) * 1000000);
  Result := Ts.tv_sec * 1000000000 + Ts.tv_nsec;
end;

const
  DefaultIters = 20000;

type
  { A token-span copier: walks the JSON grammar, copies each literal span into
    the output and drops inter-token whitespace. No allocation, no graph. }
  TFused = class
  public
    Src: PByte;
    SrcLen: PtrUInt;
    Pos: PtrUInt;
    Dst: PByte;
    DstCap: PtrUInt;
    DstLen: PtrUInt;
    Ok: Boolean;
    procedure Fail;
    procedure SkipWs;
    procedure CopyByte;
    procedure CopySpan(AFrom, ATo: PtrUInt);
    procedure Value(ADepth: Integer);
    procedure JsonString;
    procedure Number;
    procedure Literal(const AWord: AnsiString);
    procedure Run;
  end;

procedure TFused.Fail;
begin
  Ok := False;
end;

procedure TFused.SkipWs;
begin
  while (Pos < SrcLen) and (Src[Pos] in [32, 9, 10, 13]) do
    Inc(Pos);
end;

procedure TFused.CopyByte;
begin
  if DstLen >= DstCap then
  begin
    Ok := False;
    Exit;
  end;
  Dst[DstLen] := Src[Pos];
  Inc(DstLen);
end;

procedure TFused.CopySpan(AFrom, ATo: PtrUInt);
var
  N: PtrUInt;
begin
  N := ATo - AFrom;
  if DstLen + N > DstCap then
  begin
    Ok := False;
    Exit;
  end;
  Move(Src[AFrom], Dst[DstLen], N);
  Inc(DstLen, N);
end;

{ A string: copy from the opening quote through the closing one, VERBATIM.
  The escape bytes are already legal JSON, so the spelling needs no work - only
  the scan has to be correct about what ends the string. }
procedure TFused.JsonString;
begin
  CopyByte;
  Inc(Pos);
  while (Pos < SrcLen) and Ok do
  begin
    if Src[Pos] = Ord('\') then
    begin
      CopyByte;
      Inc(Pos);
      if Pos >= SrcLen then
        begin Fail; Exit; end;
      CopyByte;
      Inc(Pos);
      Continue;
    end;
    if Src[Pos] = Ord('"') then
    begin
      CopyByte;
      Inc(Pos);
      Exit;
    end;
    CopyByte;
    Inc(Pos);
  end;
  if Pos >= SrcLen then
    Fail;
end;

{ A number: copy the literal span. Whatever it is - int, fraction, exponent -
  it is already a legal JSON number on the way out. }
procedure TFused.Number;
var
  Start: PtrUInt;
begin
  Start := Pos;
  if (Pos < SrcLen) and (Src[Pos] = Ord('-')) then
    Inc(Pos);
  while (Pos < SrcLen) and (Src[Pos] in [Ord('0')..Ord('9')]) do
    Inc(Pos);
  if (Pos < SrcLen) and (Src[Pos] = Ord('.')) then
  begin
    Inc(Pos);
    while (Pos < SrcLen) and (Src[Pos] in [Ord('0')..Ord('9')]) do
      Inc(Pos);
  end;
  if (Pos < SrcLen) and (Src[Pos] in [Ord('e'), Ord('E')]) then
  begin
    Inc(Pos);
    if (Pos < SrcLen) and (Src[Pos] in [Ord('+'), Ord('-')]) then
      Inc(Pos);
    while (Pos < SrcLen) and (Src[Pos] in [Ord('0')..Ord('9')]) do
      Inc(Pos);
  end;
  if Pos = Start then
    begin Fail; Exit; end;
  CopySpan(Start, Pos);
end;

procedure TFused.Literal(const AWord: AnsiString);
var
  I: Integer;
begin
  if Pos + PtrUInt(Length(AWord)) > SrcLen then
    begin Fail; Exit; end;
  for I := 1 to Length(AWord) do
    if Src[Pos + PtrUInt(I - 1)] <> Byte(AWord[I]) then
      begin Fail; Exit; end;
  CopySpan(Pos, Pos + PtrUInt(Length(AWord)));
  Inc(Pos, PtrUInt(Length(AWord)));
end;

procedure TFused.Value(ADepth: Integer);
begin
  if not Ok then
    Exit;
  if ADepth > 64 then
    begin Fail; Exit; end;
  SkipWs;
  if Pos >= SrcLen then
    begin Fail; Exit; end;
  case Src[Pos] of
    Ord('"'):
      JsonString;
    Ord('{'):
      begin
        CopyByte;
        Inc(Pos);
        SkipWs;
        if (Pos < SrcLen) and (Src[Pos] = Ord('}')) then
        begin
          CopyByte;
          Inc(Pos);
          Exit;
        end;
        while Ok do
        begin
          SkipWs;
          if (Pos >= SrcLen) or (Src[Pos] <> Ord('"')) then
            begin Fail; Exit; end;
          JsonString;
          SkipWs;
          if (Pos >= SrcLen) or (Src[Pos] <> Ord(':')) then
            begin Fail; Exit; end;
          CopyByte;
          Inc(Pos);
          Value(ADepth + 1);
          SkipWs;
          if Pos >= SrcLen then
            begin Fail; Exit; end;
          if Src[Pos] = Ord(',') then
          begin
            CopyByte;
            Inc(Pos);
            Continue;
          end;
          if Src[Pos] = Ord('}') then
          begin
            CopyByte;
            Inc(Pos);
            Exit;
          end;
          begin Fail; Exit; end;
        end;
      end;
    Ord('['):
      begin
        CopyByte;
        Inc(Pos);
        SkipWs;
        if (Pos < SrcLen) and (Src[Pos] = Ord(']')) then
        begin
          CopyByte;
          Inc(Pos);
          Exit;
        end;
        while Ok do
        begin
          Value(ADepth + 1);
          SkipWs;
          if Pos >= SrcLen then
            begin Fail; Exit; end;
          if Src[Pos] = Ord(',') then
          begin
            CopyByte;
            Inc(Pos);
            Continue;
          end;
          if Src[Pos] = Ord(']') then
          begin
            CopyByte;
            Inc(Pos);
            Exit;
          end;
          begin Fail; Exit; end;
        end;
      end;
    Ord('t'):
      Literal('true');
    Ord('f'):
      Literal('false');
    Ord('n'):
      Literal('null');
  else
    Number;
  end;
end;

procedure TFused.Run;
begin
  Ok := True;
  Pos := 0;
  { DstLen MUST be reset per pass: without this the second iteration appends to
    the first one's output and overflows the buffer on iteration 2 - which is
    exactly how this failed the first time it ran. }
  DstLen := 0;
  SkipWs;
  Value(0);
  if Ok then
  begin
    SkipWs;
    if Pos <> SrcLen then
      Fail;
  end;
end;

var
  Src: array of Byte;
  OutBuf: array of Byte;
  OutLen: PtrUInt;
  Iters, I: Integer;
  T0, T1: Int64;
  FusedUs, ModelUs, CopyUs: Double;
  Alt: TArena;
  Val: TSerializable;
  Consumed: PtrUInt;
  JE: TJsonError;
  F: TFused;
  Doc: string;
  J: Integer;


procedure BuildDoc(AFanout, AStrLen: Integer);
var
  I2, J2: Integer;
  P: string;
begin
  SetLength(P, AStrLen);
  for I2 := 1 to AStrLen do
    P[I2] := Chr(Ord('a') + (I2 mod 26));
  Doc := '[';
  for I2 := 1 to AFanout do
  begin
    if I2 > 1 then
      Doc := Doc + ',';
    Doc := Doc + '{"id":' + IntToStr(I2) + ',"ok":true,"ratio":' +
      FloatToStrF(1.5 + I2, ffFixed, 8, 3) + ',"name":"' + P + '","tags":[1,2,3]}';
  end;
  Doc := Doc + ']';
end;

begin
  Iters := StrToIntDef(ParamStr(1), DefaultIters);
  if Iters < 1 then
    Iters := 1;

  BuildDoc(400, 40);
  SetLength(Src, Length(Doc));
  Move(Doc[1], Src[0], Length(Doc));
  SetLength(OutBuf, Length(Doc) + 1024);

  WriteLn('transcode_bench  source=', Length(Doc), ' B  iterations=', Iters);
  WriteLn;

  { ---- ARM 1: decode into the value model, encode back out ------------- }
  Alt.Init(64 * 1024 * 1024, True);
  T0 := NowNs;
  for I := 1 to Iters do
  begin
    Alt.Reset;
    if JsonDecode(SliceOf(@Src[0], Length(Doc)), @Alt, DefaultJsonLimits,
      Val, Consumed, JE) <> jrComplete then
    begin
      WriteLn('decode failed: ', JE.Detail);
      Halt(1);
    end;
    if not JsonEncode(TJsonValue(Val), @OutBuf[0], Length(OutBuf), OutLen, JE)
    then
    begin
      WriteLn('encode failed: ', JE.Detail);
      Halt(1);
    end;
  end;
  T1 := NowNs;
  ModelUs := (T1 - T0) / Iters / 1000;   { ns -> us }
  Alt.Done;
  WriteLn(Format('  decode+encode   %8.3f us   (%d B out)', [ModelUs, OutLen]));

  { ---- ARM 2: the fused span copier ------------------------------------- }
  F := TFused.Create;
  T0 := NowNs;
  for I := 1 to Iters do
  begin
    F.Src := @Src[0];
    F.SrcLen := Length(Doc);
    F.Dst := @OutBuf[0];
    F.DstCap := Length(OutBuf);
    F.Run;
    if not F.Ok then
    begin
      WriteLn('fused failed');
      Halt(1);
    end;
  end;
  T1 := NowNs;
  FusedUs := (T1 - T0) / Iters / 1000;   { ns -> us }
  WriteLn(Format('  fused           %8.3f us   (%d B out, compact)',
    [FusedUs, F.DstLen]));
  F.Free;

  { ---- ARM 3: the floor - copy the bytes and do nothing ----------------- }
  T0 := NowNs;
  for I := 1 to Iters do
    Move(Src[0], OutBuf[0], Length(Doc));
  T1 := NowNs;
  CopyUs := (T1 - T0) / Iters / 1000;   { ns -> us }
  WriteLn(Format('  memcpy floor    %8.3f us', [CopyUs]));

  WriteLn;
  WriteLn(Format('fused is %.2fx faster than the value-model path', [ModelUs / FusedUs]));
  WriteLn(Format('  the fused arm is %.2fx the memcpy floor (%.2f us of work left)',
    [FusedUs / CopyUs, FusedUs - CopyUs]));
end.
