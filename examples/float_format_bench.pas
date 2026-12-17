program float_format_bench;
{$mode delphi}{$H+}
{ What does float->string actually cost, and how much of an encode is it?

  Ryu exists to replace the dtoa/FloatToStrF path. Before porting it (a real
  algorithm: 128-bit multiply, precomputed tables, shortest-round-trip proof),
  measure whether the cost justifies it. }
uses SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json;
var
  A: TArena; V: TSerializable; I, K, N, R: Integer; T0, T1: Int64;
  Buf: array[0..8*1024*1024-1] of Byte; W: PtrUInt; E: TJsonError;
  S: AnsiString; D: Double; Us: Double;
  Doc: TSerializable; Rec: TSerializable;
begin
  { (a) FloatToStrF alone, 1,000,000 conversions. }
  R := 1000000;
  D := 45.1234567890123;
  T0 := Int64(GetTickCount64)*1000;
  for I := 1 to R do S := AnsiString(FloatToStrF(D, ffGeneral, 17, 0));
  T1 := Int64(GetTickCount64)*1000;
  WriteLn(Format('FloatToStrF x1e6:      %8.1f ms   %6.0f ns/call', [(T1-T0)/1000, (T1-T0)*1000/R]));

  { (b) A document whose values are ALL doubles, encoded: the shape Ryu helps. }
  A.Init(256*1024*1024, True);
  N := 12000;
  Doc := ValueAggregate(vkArray);
  for I := 1 to N do
    ValueAppend(@A, Doc, ValueDouble(I * 1.1));
  K := 200;
  T0 := Int64(GetTickCount64)*1000;
  for I := 1 to K do
    JsonEncode(TJsonValue(Doc), @Buf[0], SizeOf(Buf), W, E);
  T1 := Int64(GetTickCount64)*1000;
  Us := (T1-T0)/K;
  WriteLn(Format('encode %d doubles:   %8.1f us   %6.1f ns/value', [N, Us, Us*1000/N]));
  WriteLn(Format('  of which was the (a) cost: ~%6.1f ns/value', [(T1-T0)*1000/R * 1.0]));
  A.Done;
end.
