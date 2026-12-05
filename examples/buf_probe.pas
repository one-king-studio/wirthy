program buf_probe;
{ Read-buffer strategy calibration (Linux x86-64).

  The Io_Reactor holds 10,000 connections per thread. Connection STATE is cheap
  (~240 B, see mem_probe.pas); the READ BUFFER is the whole cost. This probe
  compares the candidate strategies under a realistic request-size mix, so the
  SPEC can pick one on evidence.

  Run one strategy per process (allocator retention makes in-process deltas
  dishonest):
      ./buf-probe none      no buffer at all (the idle keepalive case)
      ./buf-probe fixed8k   8 KiB per connection, the nginx/FPM-style default
      ./buf-probe alloc     per-connection GetMem, size drawn from the mix
      ./buf-probe slab      per-connection slab by size class, from an arena

  See docs/research/memory-per-connection.md. }

{$mode delphi}{$H+}

uses
  {$ifdef unix}cthreads,{$endif}
  SysUtils, Classes;

const
  N = 10000;
  PageSize = 4096;

  { A realistic HTTP/1.1 request-size mix. Most requests are small; a tail is
    large because of cookies, auth headers and form posts. Weights sum to 100. }
  ClassCount = 3;
  ClassBytes: array[0..ClassCount - 1] of Integer = (1024, 4096, 32768);
  ClassWeight: array[0..ClassCount - 1] of Integer = (90, 9, 1);

type
  TSlab = record
    Base: Pointer;
    { Bump pointer: hand out the next block. }
    Next: PtrUInt;
    Limit: PtrUInt;
    BlockSize: PtrUInt;
  end;

var
  Base, After: Int64;
  Mode: string;
  Blocks: array of Pointer;
  Slabs: array[0..ClassCount - 1] of TSlab;
  Sizes: array of Integer;
  Seed: LongWord;

function Rss: Int64;
var
  F: TextFile;
  Line: string;
  Fields: TStringArray;
begin
  AssignFile(F, '/proc/self/statm');
  Reset(F);
  try
    ReadLn(F, Line);
  finally
    CloseFile(F);
  end;
  Fields := Line.Split([' '], TStringSplitOptions.ExcludeEmpty);
  Result := StrToInt64(Fields[1]) * PageSize;
end;

{ Deterministic LCG so the mix is reproducible. }
function NextRandom: LongWord;
begin
  Seed := Seed * 1103515245 + 12345;
  Result := (Seed shr 16) and $7FFF;
end;

{ Draw a size from the weighted mix. }
function DrawSize: Integer;
var
  Roll, Acc, I: Integer;
begin
  Roll := NextRandom mod 100;
  Acc := 0;
  for I := 0 to ClassCount - 1 do
  begin
    Inc(Acc, ClassWeight[I]);
    if Roll < Acc then
      Exit(ClassBytes[I]);
  end;
  Result := ClassBytes[ClassCount - 1];
end;

function ClassOf(ASize: Integer): Integer;
var
  I: Integer;
begin
  for I := 0 to ClassCount - 1 do
    if ASize <= ClassBytes[I] then
      Exit(I);
  Result := ClassCount - 1;
end;

procedure Touch(P: Pointer; ASize: PtrUInt);
begin
  FillChar(P^, ASize, 0);
end;

var
  I, C: Integer;
  Want: Integer;
  Total: Int64;
  Slots: Integer;

begin
  Seed := 12345;
  Mode := 'none';
  if ParamCount >= 1 then
    Mode := ParamStr(1);
  Total := 0;

  Base := Rss;

  if Mode = 'fixed8k' then
  begin
    SetLength(Blocks, N);
    for I := 0 to N - 1 do
    begin
      Blocks[I] := GetMem(8192);
      Touch(Blocks[I], 8192);
    end;
    Total := N * 8192;
  end
  else if Mode = 'alloc' then
  begin
    { The naive growable design: every connection separately allocated, at
      whatever size its request happened to need. This is what per-connection
      geometric growth converges to, and it is the fragmentation case. }
    SetLength(Sizes, N);
    SetLength(Blocks, N);
    for I := 0 to N - 1 do
    begin
      Want := DrawSize;
      Sizes[I] := Want;
      Blocks[I] := GetMem(Want);
      Touch(Blocks[I], Want);
      Inc(Total, Want);
    end;
  end
  else if Mode = 'slab' then
  begin
    { Size-class arena: one contiguous region per class, sized by the EXPECTED
      count for that class - not by N. Reserving N slots in every class would
      reserve 37 KiB per connection, which is worse than an 8 KiB fixed buffer
      and is the classic way to get a slab wrong. }
    for C := 0 to ClassCount - 1 do
    begin
      Slots := (N * ClassWeight[C]) div 100;
      { Room for jitter: the mix is random, so a class can draw more than its
        mean. 25% headroom covers it for this distribution. }
      Slots := Slots + Slots div 4;
      Slabs[C].BlockSize := ClassBytes[C];
      Slabs[C].Base := GetMem(PtrUInt(Slots) * PtrUInt(ClassBytes[C]));
      Slabs[C].Next := PtrUInt(Slabs[C].Base);
      Slabs[C].Limit := PtrUInt(Slabs[C].Base)
        + PtrUInt(Slots) * PtrUInt(ClassBytes[C]);
      { Reserving is not residency; touch the region we will actually use. }
      Touch(Slabs[C].Base, PtrUInt(Slots) * PtrUInt(ClassBytes[C]));
      Total := Total + Int64(Slots) * Int64(ClassBytes[C]);
    end;
    { Now hand out from the classes per the mix. }
    SetLength(Blocks, N);
    for I := 0 to N - 1 do
    begin
      Want := DrawSize;
      C := ClassOf(Want);
      if Slabs[C].Next + Slabs[C].BlockSize <= Slabs[C].Limit then
      begin
        Blocks[I] := Pointer(Slabs[C].Next);
        Inc(Slabs[C].Next, Slabs[C].BlockSize);
      end
      else
        Blocks[I] := nil;
      Inc(Total, Int64(Slabs[C].BlockSize));
    end;
  end;

  After := Rss;
  WriteLn(Format('%-8s rss=%7.1f MiB  delta=%7.1f MiB  per-conn=%7.1f B  requested=%6.2f MiB',
    [Mode, After / (1024 * 1024), (After - Base) / (1024 * 1024),
     (After - Base) / N, Total / (1024 * 1024)]));
  Halt(0);
end.
