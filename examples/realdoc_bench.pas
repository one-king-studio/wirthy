program realdoc_bench;
{$mode delphi}{$H+}
{ Parse the three standard JSON benchmark documents and report throughput.

  These are the de facto community corpus (nativejson-benchmark / serde-rs):
  canada, citm_catalog, twitter. They matter because each stresses a DIFFERENT
  bottleneck, and my earlier synthetic documents were all one shape:

    canada.json        ~111,000 floats   -> number parsing
    citm_catalog.json  ~26,000 members   -> object construction, integers, nulls
    twitter.json       ~16% non-ASCII    -> strings + UTF-8, nesting

  Throughput is MB/s of INPUT consumed, which is the standard way these are
  reported and the only figure comparable across documents of different size.

  Also runs fcl-json on the same bytes, so the "my implementation versus the
  reference implementation" gap is measured on realistic data rather than on a
  document I designed. }

uses
  cthreads, SysUtils, fpjson, jsonparser,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json;

type
  TStat = record
    Ok: Boolean;
    Ms: Double;
    MBS: Double;
    Errors: Integer;
    Note: string;
  end;

function LoadFile(const APath: string): AnsiString;
var
  F: file;
  N: Int64;
begin
  Result := '';
  AssignFile(F, APath);
  {$I-} Reset(F, 1); {$I+}
  if IOResult <> 0 then
    Exit;
  try
    N := FileSize(F);
    SetLength(Result, N);
    if N > 0 then
      BlockRead(F, Result[1], N);
  finally
    CloseFile(F);
  end;
end;

function BenchOurs(const AText: AnsiString; AIters: Integer): TStat;
var
  A: TArena;
  V: TSerializable;
  C: PtrUInt;
  E: TJsonError;
  R: TJsonResult;
  I: Integer;
  T0, T1: Int64;
begin
  Result.Ok := False;
  Result.Errors := 0;
  A.Init(Int64(Length(AText)) * 8 + (64 * 1024 * 1024), True);
  try
    T0 := Int64(GetTickCount64);
    for I := 1 to AIters do
    begin
      A.Reset;
      R := JsonDecode(SliceOf(@AText[1], PtrUInt(Length(AText))), @A,
        DefaultJsonLimits, V, C, E);
      if R <> jrComplete then
      begin
        Inc(Result.Errors);
        if Result.Note = '' then
          Result.Note := Format('decode failed at offset %d: %s', [E.Offset, E.Detail]);
        Break;
      end;
      if C <> PtrUInt(Length(AText)) then
      begin
        Inc(Result.Errors);
        if Result.Note = '' then
          Result.Note := Format('trailing bytes: consumed %d of %d', [C, Length(AText)]);
        Break;
      end;
    end;
    T1 := Int64(GetTickCount64);
    Result.Ms := (T1 - T0) / AIters;
    if Result.Ms <= 0 then
      Result.Ms := 0.001;
    Result.MBS := (Length(AText) / 1048576.0) / (Result.Ms / 1000.0);
    Result.Ok := Result.Errors = 0;
  finally
    A.Done;
  end;
end;

function BenchFcl(const AText: AnsiString; AIters: Integer): TStat;
var
  I: Integer;
  T0, T1: Int64;
  D: TJSONData;
  S: string;
begin
  Result.Ok := False;
  Result.Errors := 0;
  Result.Note := '';
  S := string(AText);
  T0 := Int64(GetTickCount64);
  for I := 1 to AIters do
  begin
    D := GetJSON(S);
    if D = nil then
    begin
      Inc(Result.Errors);
      if Result.Note = '' then
        Result.Note := 'fcl GetJSON returned nil';
      Break;
    end;
    D.Free;
  end;
  T1 := Int64(GetTickCount64);
  Result.Ms := (T1 - T0) / AIters;
  if Result.Ms <= 0 then
    Result.Ms := 0.001;
  Result.MBS := (Length(AText) / 1048576.0) / (Result.Ms / 1000.0);
  Result.Ok := Result.Errors = 0;
end;

procedure RunOne(const AName, APath: string; AIters: Integer);
var
  Text: AnsiString;
  O, F: TStat;
begin
  Text := LoadFile(APath);
  WriteLn('--- ', AName, '  (', Length(Text), ' bytes, ', AIters, ' iterations)');
  if Length(Text) = 0 then
  begin
    WriteLn('    could not read ', APath);
    Exit;
  end;

  O := BenchOurs(Text, AIters);
  if O.Ok then
    WriteLn(Format('    ours      %8.1f ms   %6.1f MB/s', [O.Ms, O.MBS]))
  else
    WriteLn('    ours      FAILED: ', O.Note, ' (', O.Errors, ' errors)');

  F := BenchFcl(Text, AIters);
  if F.Ok then
    WriteLn(Format('    fcl-json  %8.1f ms   %6.1f MB/s', [F.Ms, F.MBS]))
  else
    WriteLn('    fcl-json  FAILED: ', F.Note, ' (', F.Errors, ' errors)');

  if O.Ok and F.Ok then
    WriteLn(Format('    speedup   %8.2fx', [F.Ms / O.Ms]));
  WriteLn;
end;

const
  DataDir = 'build/bench/json/';

begin
  WriteLn('Real-world JSON documents (nativejson-benchmark corpus)');
  WriteLn;
  RunOne('canada.json (floats)', DataDir + 'canada.json', 5);
  RunOne('citm_catalog.json (objects/ints)', DataDir + 'citm_catalog.json', 5);
  RunOne('twitter.json (strings/UTF-8)', DataDir + 'twitter.json', 5);
end.
