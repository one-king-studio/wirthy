program numcost_bench;
{$mode delphi}{$H+}
uses SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json;
var
  A: TArena; D: array[0..3] of AnsiString; V: TSerializable; C: PtrUInt;
  E: TJsonError; R: TJsonResult; I, J, K: Integer; T0, T1: Int64; US: array[0..3] of Double;
begin
  A.Init(256*1024*1024, True);
  { Four documents, SAME element count (12000), different payload work. }
  D[0] := '[';
  for I := 1 to 12000 do begin D[0] := D[0] + 'true'; if I < 12000 then D[0] := D[0] + ','; end;
  D[0] := D[0] + ']';

  D[1] := '[';
  for I := 1 to 12000 do begin D[1] := D[1] + '1'; if I < 12000 then D[1] := D[1] + ','; end;
  D[1] := D[1] + ']';

  D[2] := '[';
  for I := 1 to 12000 do begin D[2] := D[2] + IntToStr(I*7); if I < 12000 then D[2] := D[2] + ','; end;
  D[2] := D[2] + ']';

  D[3] := '[';
  for I := 1 to 12000 do begin D[3] := D[3] + '"abcdef"'; if I < 12000 then D[3] := D[3] + ','; end;
  D[3] := D[3] + ']';

  K := 300;
  for I := 0 to 3 do
  begin
    T0 := Int64(GetTickCount64)*1000;
    for J := 1 to K do begin A.Reset; R := JsonDecode(SliceOf(@D[I][1], PtrUInt(Length(D[I]))), @A, DefaultJsonLimits, V, C, E); end;
    T1 := Int64(GetTickCount64)*1000;
    US[I] := (T1-T0)/K;
  end;

  WriteLn('doc                     bytes   total us   ns/element');
  WriteLn(Format('%-22s %7d %9.1f %9.1f', ['booleans (no conv)', Length(D[0]), US[0], US[0]*1000/12000]));
  WriteLn(Format('%-22s %7d %9.1f %9.1f', ['single digits', Length(D[1]), US[1], US[1]*1000/12000]));
  WriteLn(Format('%-22s %7d %9.1f %9.1f', ['multi-digit ints', Length(D[2]), US[2], US[2]*1000/12000]));
  WriteLn(Format('%-22s %7d %9.1f %9.1f', ['6-char strings', Length(D[3]), US[3], US[3]*1000/12000]));
  WriteLn;
  WriteLn(Format('number conversion costs %.1f ns/element over booleans', [(US[2]-US[0])*1000/12000]));
  WriteLn(Format('that is %.0f%% of a multi-digit decode', [(US[2]-US[0])/US[2]*100]));
  A.Done;
end.
