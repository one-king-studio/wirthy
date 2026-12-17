program mem_probe;
{ Per-connection memory calibration probe (Linux x86-64).

  The Io_Reactor feature promises 10,000 concurrent connections per thread.
  That is a MEMORY question before it is a throughput question, and the answer
  depends entirely on how a connection's state and buffers are allocated. This
  probe measures the realistic strategies at 10,000 connections so the SPEC can
  carry measured numbers instead of a guess.

  Run one strategy per process (allocator retention makes in-process deltas
  dishonest):
      ./mem-probe baseline
      ./mem-probe contig      one block, 10k records
      ./mem-probe indiv       10k separate GetMem records
      ./mem-probe buffers     10k separate GetMem 8 KiB buffers
      ./mem-probe objects     10k TObject with a managed string field

  Each prints the process RSS in KiB. See docs/research/memory-per-connection.md. }

{$mode delphi}{$H+}

uses
  {$ifdef unix}cthreads,{$endif}
  SysUtils, Classes, Wirthy.Arena;

const
  { The connection count the reactor must hold per thread. }
  N = 10000;
  { x86-64 Linux page size. This probe is deliberately Linux-only. }
  PageSize = 4096;
  { A realistic 8 KiB read buffer - Laravel's default, and the number a naive
    server pays per connection whether or not data ever arrives. }
  BufSize = 8192;

type
  { A realistic per-connection fixed state: fd, state machine, counters, the
    peer's textual address, and a small tag area. No buffers - those are the
    separate question this probe isolates. }
  TConnRec = record
    Fd: Integer;
    State: Integer;
    Flags: LongWord;
    ReadLen: Integer;
    WriteLen: Integer;
    LastActive: Int64;
    Pending: Integer;
    Peer: array[0..63] of AnsiChar;
    Tag: array[0..127] of Byte;
  end;

  { The naive shape: a class per connection, with a managed string. This is what
    an object-oriented server writes first, and what the arena is designed to
    avoid. }
  TConnObj = class
  public
    Fd: Integer;
    State: Integer;
    Flags: LongWord;
    ReadLen: Integer;
    WriteLen: Integer;
    LastActive: Int64;
    Pending: Integer;
    Peer: string;
    Tag: array[0..127] of Byte;
  end;

{ Resident set size in KiB, from /proc/self/statm (field 2, in pages). }
function RssKiB: Int64;
var
  F: TextFile;
  Line, Field: string;
  I, Which: Integer;
begin
  Result := 0;
  AssignFile(F, '/proc/self/statm');
  Reset(F);
  try
    ReadLn(F, Line);
  finally
    CloseFile(F);
  end;
  { Fields are space-separated: size resident shared text lib data dt. }
  Which := 0;
  Field := '';
  for I := 1 to Length(Line) do
  begin
    if Line[I] = ' ' then
    begin
      Inc(Which);
      if Which = 2 then
      begin
        Result := StrToInt64(Field) * PageSize;
        Exit;
      end;
      Field := '';
    end
    else
      Field := Field + Line[I];
  end;
end;

procedure Touch(P: Pointer; ASize: IntPtr);
begin
  { Force page residency: RSS only counts pages actually written. }
  FillChar(P^, ASize, 0);
end;

var
  Base, After: Int64;
  Mode: string;
  Block: Pointer;
  Blocks: array of Pointer;
  Objs: array of TConnObj;
  Arena: TArena;
  Recs: array of Pointer;
  BlockBytes: PtrUInt;
  I: Integer;

begin
  Base := RssKiB;
  Mode := 'baseline';
  if ParamCount >= 1 then
    Mode := ParamStr(1);

  if Mode = 'arena' then
  begin
    { The REAL path: a TArena allocates the connection table. This is the mode
      the Arena_Allocator feature is accountable for - `contig` takes the same
      shape but bypasses the unit, so it cannot catch a regression in it.

      NOTE the sizing: size by the ALIGNED block size, not SizeOf. 232 bytes
      rounds up to 240, so N * SizeOf under-sizes by 3.4% and the arena
      correctly refuses rather than overrunning. This is the mistake the
      exhaustion message exists to name - in production, size by HighWater. }
    BlockBytes := (SizeOf(TConnRec) + ArenaAlignment - 1)
      and not PtrUInt(ArenaAlignment - 1);
    Arena.Init(Int64(N) * Int64(BlockBytes));
    SetLength(Recs, N);
    for I := 0 to N - 1 do
    begin
      Recs[I] := Arena.AllocZeroed(SizeOf(TConnRec));
      PByte(Recs[I])^ := 1;
    end;
  end
  else if Mode = 'contig' then
  begin
    { One slab for all connections. This is the arena shape. }
    Block := GetMem(N * SizeOf(TConnRec));
    Touch(Block, N * SizeOf(TConnRec));
  end
  else if Mode = 'indiv' then
  begin
    { One GetMem per connection: the allocator's per-block overhead becomes
      visible against the contiguous case. }
    SetLength(Blocks, N);
    for I := 0 to N - 1 do
    begin
      Blocks[I] := GetMem(SizeOf(TConnRec));
      Touch(Blocks[I], SizeOf(TConnRec));
    end;
  end
  else if Mode = 'buffers' then
  begin
    { The number that kills a naive server: an 8 KiB buffer per connection. }
    SetLength(Blocks, N);
    for I := 0 to N - 1 do
    begin
      Blocks[I] := GetMem(BufSize);
      Touch(Blocks[I], BufSize);
    end;
  end
  else if Mode = 'objects' then
  begin
    { The object-oriented default: a class and a managed string per connection. }
    SetLength(Objs, N);
    for I := 0 to N - 1 do
    begin
      Objs[I] := TConnObj.Create;
      Objs[I].Peer := '127.0.0.1:65535';
      Objs[I].Tag[0] := 1;
    end;
  end;

  After := RssKiB;
  WriteLn(Format('%-9s rss=%7.1f MiB  delta=%7.1f MiB  per-conn=%7.1f B',
    [Mode, After / (1024 * 1024), (After - Base) / (1024 * 1024),
     (After - Base) / N]));

  { Leak deliberately: the process exits and the measurement stands. Freeing
    would only test the allocator, not the footprint. }
  Halt(0);
end.
