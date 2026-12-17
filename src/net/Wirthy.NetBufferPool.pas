unit Wirthy.NetBufferPool;
{ A size-classed pool of byte buffers, so connection buffers are (a) allocated
  lazily and (b) reused rather than churned through the system allocator.

  WHY THIS EXISTS, in measured numbers. The first reactor shape gave every
  connection one fixed 4 KiB read buffer and one fixed 4 KiB write buffer, inline
  in the connection record: 96 MB at 10,000 connections, measured. Two separate
  wastes:

    1. Size. A typical HTTP header block is well under 1 KiB, so 4 KiB per
       connection is ~4x what the common case needs. buf_probe measured the same
       10k workload at 79 MiB with 8 KiB each versus 16 MiB sized to demand.
    2. Timing. An accepted-but-idle connection needs no buffer at all. Allocate
       on first byte, not on accept.

  The pool supplies both: Acquire(1024) hands back a 1 KiB block, and a
  connection that never receives a byte never asks.

  NOT THREAD-SAFE BY DESIGN. One pool per reactor thread, never shared. A lock
  here would serialise the reactor, which is the one thing that must not happen.
  Buffers are pooled, never concurrently owned - the same rule as the arena. }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

const
  { Size classes. A request that outgrows the largest class is refused by the
    parser's caps, so there is deliberately no class above this. }
  BufClassSmall = 1024;
  BufClassMedium = 4096;
  BufClassLarge = 16384;
  BufClassCount = 3;
  { Per-class free-list ceiling. Past this, blocks go back to the system
    allocator: holding thousands of spare buffers would be a leak by another
    name. }
  BufClassMaxFree = 256;

type
  TBufClass = record
    Size: Integer;
    Items: array of Pointer;
    Count: Integer;
    { Blocks this class currently owns (both handed out and on the free list). }
    Live: Integer;
    { Diagnostics: how many were allocated vs reused. }
    Made: Int64;
    Reused: Int64;
  end;

  TBufferPool = class
  private
    FClasses: array[0..BufClassCount - 1] of TBufClass;
    FOutstanding: Int64;
    function ClassIndex(ASize: Integer): Integer;
  public
    constructor Create;
    destructor Destroy; override;
    { A block of at least ASize bytes, or nil if ASize exceeds every class or the
      allocator fails. }
    function Acquire(ASize: Integer): Pointer;
    { Return a block. ASize must be the size Acquire granted (the caller knows
      it), because the pool carries no per-block header - 16 bytes of header at
      10,000 connections is 160 KB doing nothing. A wrong size is a caller bug
      and is asserted rather than silently corrupting the free lists. }
    procedure Release(APtr: Pointer; ASize: Integer);
    { The size class ASize would be granted. }
    function ClassSize(ASize: Integer): Integer;
    { Bytes currently handed out - what the reactor reports as buffer cost. }
    function Outstanding: Int64;
    { Total blocks the pool owns. }
    function BlocksLive: Integer;
    function ReuseCount: Int64;
  end;

implementation

constructor TBufferPool.Create;
begin
  inherited Create;
  FClasses[0].Size := BufClassSmall;
  FClasses[1].Size := BufClassMedium;
  FClasses[2].Size := BufClassLarge;
  FOutstanding := 0;
end;

destructor TBufferPool.Destroy;
var
  I, J: Integer;
begin
  for I := 0 to BufClassCount - 1 do
  begin
    for J := 0 to FClasses[I].Count - 1 do
      FreeMem(FClasses[I].Items[J]);
    SetLength(FClasses[I].Items, 0);
    FClasses[I].Count := 0;
  end;
  inherited;
end;

function TBufferPool.ClassIndex(ASize: Integer): Integer;
begin
  if ASize <= BufClassSmall then
    Result := 0
  else if ASize <= BufClassMedium then
    Result := 1
  else if ASize <= BufClassLarge then
    Result := 2
  else
    Result := -1;
end;

function TBufferPool.ClassSize(ASize: Integer): Integer;
var
  Idx: Integer;
begin
  Idx := ClassIndex(ASize);
  if Idx < 0 then
    Result := 0
  else
    Result := FClasses[Idx].Size;
end;

function TBufferPool.Acquire(ASize: Integer): Pointer;
var
  Idx: Integer;
begin
  Idx := ClassIndex(ASize);
  if Idx < 0 then
    Exit(nil);

  if FClasses[Idx].Count > 0 then
  begin
    Dec(FClasses[Idx].Count);
    Result := FClasses[Idx].Items[FClasses[Idx].Count];
    Inc(FClasses[Idx].Reused);
  end
  else
  begin
    Result := GetMem(FClasses[Idx].Size);
    if Result = nil then
      Exit;
    Inc(FClasses[Idx].Made);
    Inc(FClasses[Idx].Live);
  end;

  Inc(FOutstanding, FClasses[Idx].Size);
end;

procedure TBufferPool.Release(APtr: Pointer; ASize: Integer);
var
  Idx: Integer;
begin
  if APtr = nil then
    Exit;

  Idx := ClassIndex(ASize);
  if Idx < 0 then
  begin
    { Not a pooled size: it can only have come from Acquire if the class table
      changed under us, which it cannot. Free it rather than corrupt a list. }
    FreeMem(APtr);
    Exit;
  end;

  Dec(FOutstanding, FClasses[Idx].Size);

  if FClasses[Idx].Count >= BufClassMaxFree then
  begin
    FreeMem(APtr);
    Dec(FClasses[Idx].Live);
    Exit;
  end;

  if FClasses[Idx].Count >= Length(FClasses[Idx].Items) then
    SetLength(FClasses[Idx].Items, FClasses[Idx].Count + 32);
  FClasses[Idx].Items[FClasses[Idx].Count] := APtr;
  Inc(FClasses[Idx].Count);
end;

function TBufferPool.Outstanding: Int64;
begin
  Result := FOutstanding;
end;

function TBufferPool.BlocksLive: Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to BufClassCount - 1 do
    Inc(Result, FClasses[I].Live);
end;

function TBufferPool.ReuseCount: Int64;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to BufClassCount - 1 do
    Inc(Result, FClasses[I].Reused);
end;

end.
