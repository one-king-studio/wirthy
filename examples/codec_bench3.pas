program codec_bench3;
{$mode delphi}{$H+}
{ RESP vs JSON, with THREE implementations rather than two.

  The earlier comparison was my RESP codec against MY JSON codec. That measured
  our arena model against itself, which tells you nothing about the FORMAT. This
  adds fcl-json - the reference JSON implementation a Pascal developer would
  actually reach for - so the two effects separate:

    RESP (ours)      format: RESP3      impl: arena, no heap
    JSON (ours)      format: JSON       impl: arena, no heap
    JSON (fcl-json)  format: JSON       impl: heap objects, TJSONData

      ours-vs-fcl     = IMPLEMENTATION effect (arena vs heap objects)
      ours-JSON-vs-RESP = FORMAT effect, implementation held constant

  ONLY the second column answers "is RESP faster than JSON". The first answers
  "is our codec faster than fcl-json", which is an implementation question and a
  much less interesting one.

  FAIRNESS NOTE ON ENCODE. fcl-json's natural encode is TJSONData -> text, but if
  you are starting from our TSerializable you must first BUILD a TJSONData tree. Its
  number therefore includes tree construction, because that is what using it
  looks like. Recorded rather than hidden. }

uses
  cthreads, SysUtils, fpjson, jsonparser,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Resp, Wirthy.Json;

const
  Iters1K = 20000;
  Iters100K = 400;

var
  GEnc: array[0..8 * 1024 * 1024 - 1] of Byte;
  GDec: array[0..8 * 1024 * 1024 - 1] of Byte;

type
  TStats = record
    Bytes: PtrUInt;
    EncUs: Double;
    DecUs: Double;
    Ok: Boolean;
    Note: string;
  end;

function NowUs: Int64; inline;
begin
  Result := Int64(GetTickCount64) * 1000;
end;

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
    Inner := ValueAggregate(vkArray);
    for J := 1 to 3 do
      ValueAppend(A, Inner, ValueInt64(J * I));
    ValueAppend(A, Rec, ValueString(A, 'tags'));
    ValueAppend(A, Rec, Inner);
    ValueAppend(A, Result, Rec);
  end;
end;

{ --- our RESP --- }
function BenchResp(const V: TSerializable; N: Integer; out S: TStats): Boolean;
var
  I: Integer;
  W: PtrUInt;
  E: TCodecError;
  T0, T1: Int64;
  A2: TArena;
  OutV: TSerializable;
  Consumed: PtrUInt;
  R: TDecodeResult;
begin
  Result := False;
  S := Default(TStats);
  if not RespEncode(V, DefaultEncodeOptions, @GEnc[0], SizeOf(GEnc), W, E) then
  begin S.Note := 'enc: ' + E.Detail; Exit; end;
  S.Bytes := W;
  T0 := NowUs;
  for I := 1 to N do
    RespEncode(V, DefaultEncodeOptions, @GEnc[0], SizeOf(GEnc), W, E);
  T1 := NowUs;
  S.EncUs := (T1 - T0) / N;
  if W > SizeOf(GDec) then Exit;
  Move(GEnc[0], GDec[0], W);
  A2.Init(128 * 1024 * 1024, True);
  T0 := NowUs;
  for I := 1 to N do
  begin
    A2.Reset;
    R := DecodeResp3(SliceOf(@GDec[0], W), @A2, DefaultDecodeLimits, OutV, Consumed, E);
    if R <> drComplete then
    begin A2.Done; S.Note := 'dec'; Exit; end;
  end;
  T1 := NowUs;
  S.DecUs := (T1 - T0) / N;
  A2.Done;
  S.Ok := True;
  Result := True;
end;

{ --- our JSON --- }
function BenchJsonOurs(const V: TSerializable; N: Integer; out S: TStats): Boolean;
var
  I: Integer;
  W: PtrUInt;
  E: TJsonError;
  T0, T1: Int64;
  A2: TArena;
  OutV: TSerializable;
  Consumed: PtrUInt;
  R: TJsonResult;
begin
  Result := False;
  S := Default(TStats);
  if not JsonEncode(TJsonValue(V), @GEnc[0], SizeOf(GEnc), W, E) then
  begin S.Note := 'enc: ' + E.Detail; Exit; end;
  S.Bytes := W;
  T0 := NowUs;
  for I := 1 to N do
    JsonEncode(TJsonValue(V), @GEnc[0], SizeOf(GEnc), W, E);
  T1 := NowUs;
  S.EncUs := (T1 - T0) / N;
  if W > SizeOf(GDec) then Exit;
  Move(GEnc[0], GDec[0], W);
  A2.Init(128 * 1024 * 1024, True);
  T0 := NowUs;
  for I := 1 to N do
  begin
    A2.Reset;
    R := JsonDecode(SliceOf(@GDec[0], W), @A2, DefaultJsonLimits, OutV, Consumed, E);
    if R <> jrComplete then
    begin A2.Done; S.Note := 'dec: ' + E.Detail; Exit; end;
  end;
  T1 := NowUs;
  S.DecUs := (T1 - T0) / N;
  A2.Done;
  S.Ok := True;
  Result := True;
end;

{ Build a TJSONData tree from our TSerializable, so fcl-json has something to encode. }
function ToFcl(const V: TSerializable): TJSONData;
var
  Arr: TJSONArray;
  Obj: TJSONObject;
  State: PSerializableChunk;
  Idx: Integer;
  Item, Val: TSerializable;
  Key: AnsiString;
  J: TJSONData;
begin
  case V.Kind of
    vkNull: Result := TJSONNull.Create;
    vkBool: Result := TJSONBoolean.Create(V.BoolVal);
    vkInt64: Result := TJSONInt64Number.Create(V.Int64Val);
    vkDouble: Result := TJSONFloatNumber.Create(V.DoubleVal);
  else
    if ValueIsStringKind(V.Kind) then
    begin
      SetLength(Key, V.DataLen);
      if V.DataLen > 0 then Move(V.Data^, Key[1], V.DataLen);
      Result := TJSONString.Create(string(Key));
    end
    else if V.Kind = vkMap then
    begin
      Obj := TJSONObject.Create;
      State := nil; Idx := 0;
      while ValueNext(V, State, Idx, Item) do
      begin
        if Idx mod 2 = 0 then
        begin
          SetLength(Key, Item.DataLen);
          if Item.DataLen > 0 then Move(Item.Data^, Key[1], Item.DataLen);
          Continue;
        end;
        J := ToFcl(Item);
        Obj.Add(string(Key), J);
      end;
      Result := Obj;
    end
    else
    begin
      Arr := TJSONArray.Create;
      State := nil; Idx := 0;
      while ValueNext(V, State, Idx, Item) do
        Arr.Add(ToFcl(Item));
      Result := Arr;
    end;
  end;
end;

{ --- fcl-json --- }
function BenchFcl(const V: TSerializable; N: Integer; out S: TStats): Boolean;
var
  I: Integer;
  T0, T1: Int64;
  Tree: TJSONData;
  Text: AnsiString;
  W: PtrUInt;
begin
  Result := False;
  S := Default(TStats);

  { Encode: build the tree once to size the output, then time build+serialise
    together because that is what using fcl-json from our model actually costs. }
  Tree := ToFcl(V);
  Text := Tree.AsJSON;
  S.Bytes := PtrUInt(Length(Text));
  Tree.Free;

  T0 := NowUs;
  for I := 1 to N do
  begin
    Tree := ToFcl(V);
    Text := Tree.AsJSON;
    Tree.Free;
  end;
  T1 := NowUs;
  S.EncUs := (T1 - T0) / N;

  W := S.Bytes;
  if W > SizeOf(GDec) then Exit;
  Move(Text[1], GDec[0], W);

  T0 := NowUs;
  for I := 1 to N do
  begin
    Tree := GetJSON(string(AnsiString(PAnsiChar(@GDec[0]))));
    if Tree = nil then
    begin S.Note := 'fcl decode nil'; Exit; end;
    Tree.Free;
  end;
  T1 := NowUs;
  S.DecUs := (T1 - T0) / N;
  S.Ok := True;
  Result := True;
end;

procedure Line(const AName: string; const S: TStats);
begin
  if S.Ok then
    WriteLn(Format('  %-14s %8d B   encode %9.2f us   decode %9.2f us',
      [AName, S.Bytes, S.EncUs, S.DecUs]))
  else
    WriteLn('  ', AName, '  FAILED: ', S.Note);
end;

procedure RunCase(const ALabel: string; AFanout, AStrLen, N: Integer);
var
  A: TArena;
  Doc: TSerializable;
  SR, SJ, SF: TStats;
begin
  A.Init(128 * 1024 * 1024, True);
  Doc := BuildDoc(@A, AFanout, AStrLen);
  try
    WriteLn('--- ', ALabel);
    if not BenchResp(Doc, N, SR) then else Line('RESP (ours)', SR);
    if not BenchJsonOurs(Doc, N, SJ) then else Line('JSON (ours)', SJ);
    if not BenchFcl(Doc, N, SF) then else Line('JSON (fcl-json)', SF);
    if SR.Ok and SJ.Ok then
      WriteLn(Format('    FORMAT effect  (ours JSON / RESP):  encode %5.2fx  decode %5.2fx',
        [SJ.EncUs / SR.EncUs, SJ.DecUs / SR.DecUs]));
    if SJ.Ok and SF.Ok then
      WriteLn(Format('    IMPL effect    (fcl / ours JSON):   encode %5.2fx  decode %5.2fx',
        [SF.EncUs / SJ.EncUs, SF.DecUs / SJ.DecUs]));
    if SR.Ok and SF.Ok then
      WriteLn(Format('    RESP vs fcl-json (what you would MEASURE):  encode %5.2fx  decode %5.2fx',
        [SF.EncUs / SR.EncUs, SF.DecUs / SR.DecUs]));
    WriteLn;
  finally
    A.Done;
  end;
end;

begin
  WriteLn('RESP3 vs JSON: ours vs fcl-json');
  WriteLn('  FORMAT effect = same implementation, different format  <- answers the question');
  WriteLn('  IMPL effect   = same format, arena vs heap objects    <- answers a different one');
  WriteLn;
  RunCase('~1 KB nested, mixed', 4, 40, Iters1K);
  RunCase('~100 KB nested, mixed', 400, 40, Iters100K);
  RunCase('~100 KB, long strings', 40, 2400, Iters100K);
end.
