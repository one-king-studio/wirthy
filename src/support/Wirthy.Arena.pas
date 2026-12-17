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

  { A bump allocator over one contiguous block. }
  TArena = record
  private
    FBase: PtrUInt;
    FCur: PtrUInt;
    FCapacity: PtrUInt;
    FHighWater: PtrUInt;
    FGrowable: Boolean;
    { False after Init fails or Done runs, so a double-Done is harmless. }
    FOwned: Boolean;
    { Round ASize up to the alignment. Never returns 0 for a non-zero input. }
    function AlignUp(ASize: PtrUInt): PtrUInt;
    { Make room for ANeed more bytes, growing if allowed. Raises otherwise. }
    procedure Ensure(ANeed: PtrUInt);
    { Double the block, copy the used prefix, free the old one. }
    procedure Grow(AMinFree: PtrUInt);
    { Shared precondition for Alloc and AllocZeroed. }
    procedure CheckReady(const AWho: string; ASize: PtrUInt);
  public
    { Reserve ACapacity bytes. AGrowable doubles instead of raising. }
    procedure Init(ACapacity: Int64; AGrowable: Boolean = False);
    { Release the block. Safe to call twice. }
    procedure Done;

    { A naturally-aligned block of at least ASize bytes, or raise. }
    function Alloc(ASize: PtrUInt): Pointer;
    { The same, zero-initialised. Use for a POD record with padding. }
    function AllocZeroed(ASize: PtrUInt): Pointer;

    { Reclaim everything in O(1). Does NOT free the block. Keeps HighWater. }
    procedure Reset;

    { The start of the block. Growth RELOCATES the block, so any pointer taken
      from Alloc dangles afterwards: a growable arena's caller must record an
      OFFSET (PtrUInt(P) - PtrUInt(Base)) and re-derive as Base + offset after
      any allocation that could grow. Exposing Base is what makes that rule
      followable instead of merely stated. }
    function Base: Pointer;

    { Bytes handed out since the last Reset. }
    function Used: PtrUInt;
    { The block's current size. }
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
  Base: Pointer;
begin
  if ACapacity <= 0 then
    raise EArgumentException.CreateFmt(
      'TArena.Init: capacity must be positive, got %d', [ACapacity]);
  if ACapacity > MaxArenaCapacity then
    raise EArgumentException.CreateFmt(
      'TArena.Init: capacity %d exceeds the %d ceiling',
      [ACapacity, MaxArenaCapacity]);

  Base := GetMem(PtrUInt(ACapacity));
  if Base = nil then
    raise EArenaExhausted.CreateFmt(
      'TArena.Init: the system allocator could not supply %d bytes', [ACapacity]);

  FBase := PtrUInt(Base);
  FCur := FBase;
  FCapacity := PtrUInt(ACapacity);
  FHighWater := 0;
  FGrowable := AGrowable;
  FOwned := True;
end;

procedure TArena.Done;
begin
  if FOwned then
    FreeMem(Pointer(FBase));
  FBase := 0;
  FCur := 0;
  FCapacity := 0;
  FHighWater := 0;
  FGrowable := False;
  FOwned := False;
end;

procedure TArena.Grow(AMinFree: PtrUInt);
var
  NewCap, Needed, UsedNow: PtrUInt;
  NewBase: Pointer;
begin
  UsedNow := FCur - FBase;
  Needed := UsedNow + AMinFree;

  NewCap := FCapacity;
  { Double until it fits. A loop, not a shift-and-compare: it also handles an
    arena initialised to an awkward size. }
  while NewCap < Needed do
  begin
    if NewCap > PtrUInt(MaxArenaCapacity) div 2 then
    begin
      NewCap := PtrUInt(MaxArenaCapacity);
      Break;
    end;
    NewCap := NewCap * 2;
  end;
  if NewCap < Needed then
    raise EArenaExhausted.CreateFmt(
      'TArena.Grow: need %d bytes but the %d ceiling cannot hold it',
      [Needed, MaxArenaCapacity]);

  NewBase := GetMem(NewCap);
  if NewBase = nil then
    raise EArenaExhausted.CreateFmt(
      'TArena.Grow: the system allocator could not supply %d bytes', [NewCap]);

  { Copy the live prefix, then release the old block. }
  if UsedNow > 0 then
    Move(PByte(FBase)^, PByte(NewBase)^, UsedNow);
  FreeMem(Pointer(FBase));

  FBase := PtrUInt(NewBase);
  FCur := FBase + UsedNow;
  FCapacity := NewCap;
end;

procedure TArena.Ensure(ANeed: PtrUInt);
begin
  if FCur + ANeed <= FBase + FCapacity then
    Exit;
  if FGrowable then
  begin
    Grow(ANeed);
    Exit;
  end;
  raise EArenaExhausted.CreateFmt(
    'TArena: exhausted - requested %d bytes, used %d, capacity %d. ' +
    'Size the arena by HighWater, or Init it growable.',
    [ANeed, FCur - FBase, FCapacity]);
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

  ResultPtr := FCur;
  Inc(FCur, Rounded);
  if FCur - FBase > FHighWater then
    FHighWater := FCur - FBase;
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
begin
  FCur := FBase;
end;

function TArena.Base: Pointer;
begin
  Result := Pointer(FBase);
end;

function TArena.Used: PtrUInt;
begin
  Result := FCur - FBase;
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
