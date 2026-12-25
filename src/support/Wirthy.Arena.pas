unit Wirthy.Arena;
{ TArena: a bump allocator with O(1) bulk reset.

  Two consumers, one mechanism:

  - the per-request arena: every allocation a request makes dies together when
    the response is produced, so N individual frees become one pointer reset;
  - the reactor's per-connection state: 10,000 connections served from one
    contiguous block measured 2.3 MiB, versus 2.7 MiB allocated individually
    (see docs/research/memory-per-connection.md).

  POD BY DESIGN. A TArena holds no managed field, so it carries no hidden
  refcount traffic and can be copied as a value or handed to another thread with
  a single Move. It is a HANDLE, not a reference type: exactly one live copy may
  own the block. That is the same rule as a connection buffer - pooled, never
  concurrently owned. The rule is documented rather than enforced: this unit is
  used by framework code we write, not handed to library consumers.

  There is deliberately no individual free. That is the whole point.

  See docs/features/Arena_Allocator/. }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

const
  { Every pointer Alloc returns is aligned to this, which holds any scalar FPC
    produces on the targets we build for without a split access. }
  ArenaAlignment = 16;

  { A single block may not exceed this. A larger request risks wrapping PtrUInt
    arithmetic for the end-of-block comparison on a 32-bit build, and no request
    arena should ever be this big anyway. }
  MaxArenaCapacity = Int64(2) * 1024 * 1024 * 1024;

type
  { Raised when a fixed-capacity arena cannot satisfy a request. Not a fatal
    condition: it means the arena was sized wrong, and the message carries the
    numbers needed to fix it. }
  EArenaExhausted = class(Exception);

  { One block of a growable arena's chain.

    THE HEADER LIVES IN THE ALLOCATION, so the data that follows is aligned as a
    bare GetMem block would be: ArenaAlignment is 16 and SizeOf(TArenaBlock) is
    32 on a 64-bit target, so the data start stays 16-aligned. }
  PArenaBlock = ^TArenaBlock;
  TArenaBlock = record
    Next: PArenaBlock;   { the next block in the chain, nil on the last }
    Data: PtrUInt;       { the first usable byte }
    Cur: PtrUInt;        { the bump pointer within this block }
    Limit: PtrUInt;      { one past the last usable byte }
  end;

  { A bump allocator: one block until it fills, then (if GROWABLE) a chain.

    GROWTH NEVER MOVES WHAT IT HAS ALREADY HANDED OUT. It used to: a growable
    arena allocated a bigger block, copied the live prefix and FREED the old
    one, so every pointer a caller held into it dangled - the unit's own `Base`
    note said so. That is not a theoretical hazard. A `TSerializable` aggregate
    is a chain of arena-allocated chunks, and a result set that outgrew its
    arena therefore lost every row it had collected before the growth (an access
    violation in `ValueNext`, reproduced in Wirthy.PgQuery.Test). Chaining
    blocks makes growth ADDITIVE - nothing moves - which is the same rule
    `TSerializable` already applies to its own chunks.

    The chain is KEPT across Reset (each block's cursor restarts at its data),
    so a query that grew once does not grow again on the next statement. }
  TArena = record
  private
    FBase: PtrUInt;
    FCur: PtrUInt;
    FBlock: PArenaBlock;
    FFirst: PArenaBlock;
    FCapacity: PtrUInt;
    FUsed: PtrUInt;
    FHighWater: PtrUInt;
    FGrowable: Boolean;
    { False after Init fails or Done runs, so a double-Done is harmless. }
    FOwned: Boolean;
    { Round ASize up to the alignment. Never returns 0 for a non-zero input. }
    function AlignUp(ASize: PtrUInt): PtrUInt;
    { Make room for ANeed more bytes, growing if allowed. Raises otherwise. }
    procedure Ensure(ANeed: PtrUInt);
    { Advance to a block that fits ANeed, adding one (doubled) when the chain
      has none. Never relocates an existing block. }
    procedure Grow(AMinFree: PtrUInt);
    { One block of ADataBytes usable bytes, header included in the allocation. }
    function MakeBlock(ADataBytes: PtrUInt): PArenaBlock;
    { Shared precondition for Alloc and AllocZeroed. }
    procedure CheckReady(const AWho: string; ASize: PtrUInt);
  public
    { Reserve ACapacity bytes of usable space. AGrowable ADDS blocks instead of
      raising, and never relocates what it has handed out. }
    procedure Init(ACapacity: Int64; AGrowable: Boolean = False);
    { Release every block. Safe to call twice. }
    procedure Done;

    { A naturally-aligned block of at least ASize bytes, or raise. }
    function Alloc(ASize: PtrUInt): Pointer;
    { The same, zero-initialised. Use for a POD record with padding. }
    function AllocZeroed(ASize: PtrUInt): Pointer;

    { Reclaim everything in O(1). Does NOT free the blocks. Keeps HighWater. }
    procedure Reset;

    { The start of the FIRST block. Growth no longer moves it - it adds a
      block - so a pointer taken from Alloc stays valid for the arena's life
      (and across Reset, until the memory is handed out again). The accessor
      remains because callers that record an OFFSET are still the portable
      habit, and because a walk of the chain starts here. }
    function Base: Pointer;

    { Bytes handed out since the last Reset. }
    function Used: PtrUInt;
    { Total usable bytes across every block. }
    function Capacity: PtrUInt;
    { The largest Used since Init - size a fixed arena by this. }
    function HighWater: PtrUInt;
  end;

  { A pointer to an arena, for callers that do not own it. The response stores
    one so it can copy header text in without owning a string. }
  PArena = ^TArena;

implementation

function TArena.AlignUp(ASize: PtrUInt): PtrUInt;
begin
  { The classic round-up: add one less than the alignment, then mask off the low
    bits. Safe for size 1; Alloc rejects 0 before reaching here. }
  Result := (ASize + (ArenaAlignment - 1)) and not PtrUInt(ArenaAlignment - 1);
end;

procedure TArena.Init(ACapacity: Int64; AGrowable: Boolean);
var
  Fresh: PArenaBlock;
begin
  if ACapacity <= 0 then
    raise EArgumentException.CreateFmt(
      'TArena.Init: capacity must be positive, got %d', [ACapacity]);
  if ACapacity > MaxArenaCapacity then
    raise EArgumentException.CreateFmt(
      'TArena.Init: capacity %d exceeds the %d ceiling',
      [ACapacity, MaxArenaCapacity]);

  Fresh := MakeBlock(PtrUInt(ACapacity));
  FFirst := Fresh;
  FBlock := Fresh;
  FCapacity := PtrUInt(ACapacity);
  FUsed := 0;
  FHighWater := 0;
  FGrowable := AGrowable;
  FOwned := True;
end;

function TArena.MakeBlock(ADataBytes: PtrUInt): PArenaBlock;
var
  Total: PtrUInt;
begin
  if ADataBytes = 0 then
    ADataBytes := ArenaAlignment;
  { The header is INSIDE the allocation, so the usable area starts at a
    16-byte boundary as it did when Init handed a bare block to the bump
    pointer. SizeOf(TArenaBlock) is 32 on a 64-bit target. }
  if ADataBytes > PtrUInt(MaxArenaCapacity) then
    raise EArenaExhausted.CreateFmt(
      'TArena: a %d-byte block exceeds the %d ceiling',
      [ADataBytes, MaxArenaCapacity]);
  Total := SizeOf(TArenaBlock) + ADataBytes;
  Result := PArenaBlock(GetMem(Total));
  if Result = nil then
    raise EArenaExhausted.CreateFmt(
      'TArena: the system allocator could not supply %d bytes', [Total]);
  Result^.Next := nil;
  Result^.Data := PtrUInt(Result) + SizeOf(TArenaBlock);
  Result^.Cur := Result^.Data;
  Result^.Limit := Result^.Data + ADataBytes;
end;

procedure TArena.Done;
var
  B, Next: PArenaBlock;
begin
  if FOwned then
  begin
    B := FFirst;
    while B <> nil do
    begin
      Next := B^.Next;
      FreeMem(B);
      B := Next;
    end;
  end;
  FFirst := nil;
  FBlock := nil;
  FCapacity := 0;
  FUsed := 0;
  FHighWater := 0;
  FGrowable := False;
  FOwned := False;
end;

{ Find room without moving anything. Growth ADDS a block; the blocks already
  handed out are never freed or copied. }
procedure TArena.Grow(AMinFree: PtrUInt);
var
  B, Tail: PArenaBlock;
  TailBytes, NewBytes: PtrUInt;
begin
  { An earlier block may still have room - a Reset makes ALL of them empty
    again, and a small allocation can land in a gap a larger one skipped. }
  B := FFirst;
  while B <> nil do
  begin
    if B^.Limit - B^.Cur >= AMinFree then
    begin
      FBlock := B;
      Exit;
    end;
    B := B^.Next;
  end;

  { No block fits: append one, doubled from the tail. }
  Tail := FFirst;
  while Tail^.Next <> nil do
    Tail := Tail^.Next;
  TailBytes := Tail^.Limit - Tail^.Data;
  if TailBytes > PtrUInt(MaxArenaCapacity) div 2 then
    NewBytes := PtrUInt(MaxArenaCapacity)
  else
    NewBytes := TailBytes * 2;
  if NewBytes < AMinFree then
    NewBytes := AMinFree;
  if NewBytes > PtrUInt(MaxArenaCapacity) then
    NewBytes := PtrUInt(MaxArenaCapacity);
  if NewBytes < AMinFree then
    raise EArenaExhausted.CreateFmt(
      'TArena.Grow: need %d bytes but the %d ceiling cannot hold it',
      [AMinFree, MaxArenaCapacity]);

  Tail^.Next := MakeBlock(NewBytes);
  Inc(FCapacity, NewBytes);
  FBlock := Tail^.Next;
end;

procedure TArena.Ensure(ANeed: PtrUInt);
begin
  if FBlock^.Limit - FBlock^.Cur >= ANeed then
    Exit;
  if FGrowable then
  begin
    Grow(ANeed);
    Exit;
  end;
  raise EArenaExhausted.CreateFmt(
    'TArena: exhausted - requested %d bytes, used %d, capacity %d. ' +
    'Size the arena by HighWater, or Init it growable.',
    [ANeed, FUsed, FCapacity]);
end;

procedure TArena.CheckReady(const AWho: string; ASize: PtrUInt);
begin
  if not FOwned then
    raise EArgumentException.CreateFmt(
      'TArena.%s: the arena is not initialised', [AWho]);
  if ASize = 0 then
    raise EArgumentException.CreateFmt(
      'TArena.%s: a zero-size allocation would alias the previous record', [AWho]);
end;

function TArena.Alloc(ASize: PtrUInt): Pointer;
var
  Rounded: PtrUInt;
  ResultPtr: PtrUInt;
begin
  CheckReady('Alloc', ASize);

  Rounded := AlignUp(ASize);
  Ensure(Rounded);

  ResultPtr := FBlock^.Cur;
  Inc(FBlock^.Cur, Rounded);
  Inc(FUsed, Rounded);
  if FUsed > FHighWater then
    FHighWater := FUsed;
  Result := Pointer(ResultPtr);
end;

function TArena.AllocZeroed(ASize: PtrUInt): Pointer;
var
  Rounded: PtrUInt;
begin
  CheckReady('AllocZeroed', ASize);

  { Zero the full rounded block, so a caller that copies a record by SizeOf
    cannot read stale bytes from the alignment padding. }
  Rounded := AlignUp(ASize);
  Result := Alloc(ASize);
  FillChar(Result^, Rounded, 0);
end;

procedure TArena.Reset;
var
  B: PArenaBlock;
begin
  { Every block starts empty again - the chain is KEPT, so an arena that grew
    once does not grow again on the next use. }
  B := FFirst;
  while B <> nil do
  begin
    B^.Cur := B^.Data;
    B := B^.Next;
  end;
  FBlock := FFirst;
  FUsed := 0;
end;

function TArena.Base: Pointer;
begin
  { The first block's data. Growth no longer moves it, so a pointer derived
    from Base stays valid - but offsets are still the portable habit. }
  Result := Pointer(FFirst^.Data);
end;

function TArena.Used: PtrUInt;
begin
  Result := FUsed;
end;

function TArena.Capacity: PtrUInt;
begin
  Result := FCapacity;
end;

function TArena.HighWater: PtrUInt;
begin
  Result := FHighWater;
end;

end.
