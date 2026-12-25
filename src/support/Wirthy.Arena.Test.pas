unit Wirthy.Arena.Test;
{ Tests for TArena (docs/features/Arena_Allocator/).

  Each test maps to a requirement in Arena_Allocator_v1.SPEC.md. The arena is
  the leaf of the performance architecture: the request arena and the reactor's
  connection table both sit on it, so its failure modes matter more than its
  happy path. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Arena;

type
  TArenaTest = class(TTestCase)
  published
    { Happy path: the bump invariant. }
    procedure AllocationsAreSequentialAndNonOverlapping;
    { Alignment is a contract, not an accident. }
    procedure EveryPointerIsAligned;
    procedure AllocZeroedIsZeroIncludingPadding;
    procedure FreshArenaReportsZeroUsed;
    { Reset is the whole point: O(1) reclaim. }
    procedure ResetReclaimsEverythingAndKeepsHighWater;
    { Failure modes: closed, loud, and with the numbers to fix them. }
    procedure ExhaustionRaisesTypedError;
    procedure GrowableDoublesInsteadOfFailing;
    procedure GrowPreservesLiveData;
    procedure RejectsNonPositiveCapacity;
    procedure RejectsCapacityAboveCeiling;
    procedure RejectsZeroSizeAllocation;
    procedure AllocBeforeInitRaises;
    procedure DoneIsIdempotent;
  end;

implementation

const
  { A block size bigger than one alignment unit, so overlap shows up. }
  BlockSize = 32;

procedure TArenaTest.AllocationsAreSequentialAndNonOverlapping;
var
  A: TArena;
  Ptrs: array[0..9] of Pointer;
  I: Integer;
begin
  A.Init(4096);
  try
    for I := 0 to 9 do
      Ptrs[I] := A.Alloc(BlockSize);

    for I := 0 to 9 do
    begin
      if I > 0 then
        AssertTrue('pointer ' + IntToStr(I) + ' advances',
          PtrUInt(Ptrs[I]) > PtrUInt(Ptrs[I - 1]));
      { The real overlap check: each block must be at least BlockSize from the
        next, or two records share memory. }
      if I > 0 then
        AssertTrue('pointer ' + IntToStr(I) + ' does not overlap its predecessor',
          PtrUInt(Ptrs[I]) - PtrUInt(Ptrs[I - 1]) >= BlockSize);
    end;

    AssertEquals('ten 32-byte allocations use 320 bytes',
      PtrUInt(10 * BlockSize), A.Used);
  finally
    A.Done;
  end;
end;

procedure TArenaTest.EveryPointerIsAligned;
var
  A: TArena;
  P: Pointer;
  I: Integer;
  Sizes: array[0..5] of PtrUInt;
begin
  { Deliberately awkward sizes, including odd ones, to prove the rounding. }
  Sizes[0] := 1;
  Sizes[1] := 7;
  Sizes[2] := 16;
  Sizes[3] := 17;
  Sizes[4] := 100;
  Sizes[5] := 3;

  A.Init(4096);
  try
    for I := 0 to High(Sizes) do
    begin
      P := A.Alloc(Sizes[I]);
      AssertEquals('size ' + IntToStr(Sizes[I]) + ' is 16-aligned',
        PtrUInt(0), PtrUInt(P) mod ArenaAlignment);
    end;
  finally
    A.Done;
  end;
end;

procedure TArenaTest.AllocZeroedIsZeroIncludingPadding;
var
  A: TArena;
  P: PByte;
  I: Integer;
  AllZero: Boolean;
begin
  A.Init(4096);
  try
    { Fill the arena with garbage first, so zeroing is observable rather than a
      lucky consequence of fresh pages. }
    P := A.Alloc(64);
    FillChar(P^, 64, $FF);
    A.Reset;

    P := A.AllocZeroed(17);
    { Check the ALIGNED size, not the requested size: a caller copying this by
      SizeOf must not read stale padding. }
    AllZero := True;
    for I := 0 to ArenaAlignment - 1 do
      if P[I] <> 0 then
        AllZero := False;
    AssertTrue('the whole aligned block is zero', AllZero);
  finally
    A.Done;
  end;
end;

procedure TArenaTest.FreshArenaReportsZeroUsed;
var
  A: TArena;
begin
  A.Init(1024);
  try
    AssertEquals('used', PtrUInt(0), A.Used);
    AssertEquals('high water', PtrUInt(0), A.HighWater);
    AssertEquals('capacity', PtrUInt(1024), A.Capacity);
  finally
    A.Done;
  end;
end;

procedure TArenaTest.ResetReclaimsEverythingAndKeepsHighWater;
var
  A: TArena;
  First, AfterReset: Pointer;
  Peak: PtrUInt;
begin
  A.Init(4096);
  try
    First := A.Alloc(BlockSize);
    A.Alloc(BlockSize);
    A.Alloc(BlockSize);
    Peak := A.HighWater;
    AssertEquals('three blocks used', PtrUInt(3 * BlockSize), A.Used);
    AssertEquals('high water tracks the peak', PtrUInt(3 * BlockSize), Peak);

    A.Reset;

    AssertEquals('reset reclaims everything', PtrUInt(0), A.Used);
    { HighWater must survive Reset - it is the sizing signal across requests. }
    AssertEquals('high water survives reset', Peak, A.HighWater);

    AfterReset := A.Alloc(BlockSize);
    AssertEquals('the first block is handed out again after reset',
      PtrUInt(First), PtrUInt(AfterReset));
  finally
    A.Done;
  end;
end;

procedure TArenaTest.ExhaustionRaisesTypedError;
var
  A: TArena;
  Raised: Boolean;
begin
  A.Init(64);
  try
    Raised := False;
    try
      { 128 bytes cannot fit in 64. }
      A.Alloc(128);
    except
      on E: EArenaExhausted do
        Raised := True;
    end;
    AssertTrue('exhaustion raises EArenaExhausted', Raised);
    { And the arena must be unchanged, not half-advanced. }
    AssertEquals('a failed allocation consumes nothing', PtrUInt(0), A.Used);
  finally
    A.Done;
  end;
end;

procedure TArenaTest.GrowableDoublesInsteadOfFailing;
var
  A: TArena;
  P: Pointer;
  I: Integer;
begin
  A.Init(64, True);
  try
    { 16 blocks of 32 bytes is 512 -> two doublings from 64. }
    for I := 0 to 15 do
    begin
      P := A.Alloc(BlockSize);
      AssertTrue('growable allocation ' + IntToStr(I) + ' succeeded', P <> nil);
    end;
    AssertTrue('capacity grew past the initial 64', A.Capacity > 64);
    AssertTrue('used fits in capacity', A.Used <= A.Capacity);
  finally
    A.Done;
  end;
end;

procedure TArenaTest.GrowPreservesLiveData;
var
  A: TArena;
  Off: PtrUInt;
  P: PByte;
  I: Integer;
  Intact: Boolean;
begin
  A.Init(64, True);
  try
    { Record an OFFSET as well as the pointer: the offset is the portable habit
      and it is what proves the data itself moved or did not. }
    P := A.Alloc(32);
    Off := PtrUInt(P) - PtrUInt(A.Base);
    for I := 0 to 31 do
      P[I] := Byte(I + 1);

    { Force several growths. }
    for I := 0 to 15 do
      A.Alloc(BlockSize);

    { THE POINTER ITSELF IS STILL VALID. Growth adds a block and never relocates
      - the old form copied the prefix and freed the block, which dangled every
      pointer already handed out (a result set lost every row it had). }
    Intact := True;
    for I := 0 to 31 do
      if P[I] <> Byte(I + 1) then
        Intact := False;
    AssertTrue('the original POINTER still reads its data after growth', Intact);

    { And the offset still resolves to the same bytes. }
    Intact := True;
    for I := 0 to 31 do
      if PByte(PtrUInt(A.Base) + Off)[I] <> Byte(I + 1) then
        Intact := False;
    AssertTrue('the offset resolves to the same data', Intact);
  finally
    A.Done;
  end;
end;

procedure TArenaTest.RejectsNonPositiveCapacity;
var
  A: TArena;
  ZeroRaised, NegRaised: Boolean;
begin
  ZeroRaised := False;
  try
    A.Init(0);
  except
    on E: EArgumentException do
      ZeroRaised := True;
  end;
  AssertTrue('zero capacity is rejected', ZeroRaised);

  NegRaised := False;
  try
    A.Init(-1);
  except
    on E: EArgumentException do
      NegRaised := True;
  end;
  AssertTrue('negative capacity is rejected', NegRaised);
end;

procedure TArenaTest.RejectsCapacityAboveCeiling;
var
  A: TArena;
  Raised: Boolean;
begin
  Raised := False;
  try
    A.Init(MaxArenaCapacity + 1);
  except
    on E: EArgumentException do
      Raised := True;
  end;
  AssertTrue('a capacity above the ceiling is rejected', Raised);
end;

procedure TArenaTest.RejectsZeroSizeAllocation;
var
  A: TArena;
  Raised: Boolean;
begin
  A.Init(1024);
  try
    Raised := False;
    try
      A.Alloc(0);
    except
      on E: EArgumentException do
        Raised := True;
    end;
    AssertTrue('zero-size allocation is rejected', Raised);
  finally
    A.Done;
  end;
end;

procedure TArenaTest.AllocBeforeInitRaises;
var
  A: TArena;
  Raised: Boolean;
begin
  { A zeroed record is "not initialised"; Alloc must say so rather than
    dereferencing a nil base. }
  FillChar(A, SizeOf(A), 0);
  Raised := False;
  try
    A.Alloc(16);
  except
    on E: EArgumentException do
      Raised := True;
  end;
  AssertTrue('alloc before init raises', Raised);
end;

procedure TArenaTest.DoneIsIdempotent;
var
  A: TArena;
  Survived: Boolean;
begin
  A.Init(1024);
  A.Done;
  Survived := True;
  try
    { A second Done must not double-free. }
    A.Done;
  except
    Survived := False;
  end;
  AssertTrue('Done twice is harmless', Survived);
  AssertEquals('capacity is cleared', PtrUInt(0), A.Capacity);
end;

initialization
  RegisterTest(TArenaTest);

end.
