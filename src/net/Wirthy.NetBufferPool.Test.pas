unit Wirthy.NetBufferPool.Test;
{ Tests for TBufferPool (docs/design/design-gap-analysis.md, G-14 adjacent).

  The pool is what turns the measured 96 MB at 10,000 connections into something
  proportional to demand. Its failure modes are therefore memory failures: a
  block returned twice, a block leaked, or a size class that silently hands back
  less than asked. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.NetBufferPool;

type
  TNetBufferPoolTest = class(TTestCase)
  published
    procedure AcquireReturnsAtLeastTheRequestedSize;
    procedure AcquireRoundsUpToAClass;
    procedure AcquireRefusesBeyondTheLargestClass;
    procedure ReleaseThenAcquireReusesTheBlock;
    procedure OutstandingTracksAcquiredBytes;
    procedure OutstandingReturnsToZeroAfterReleasingEverything;
    procedure FreeListIsBounded;
    procedure BlocksLiveCountsOwnedBlocks;
    procedure ReleaseNilIsHarmless;
    procedure FreeingThePoolReleasesFreeLists;
  end;

implementation

procedure TNetBufferPoolTest.AcquireReturnsAtLeastTheRequestedSize;
var
  Pool: TBufferPool;
  P: Pointer;
begin
  Pool := TBufferPool.Create;
  try
    P := Pool.Acquire(900);
    AssertTrue('acquired something', P <> nil);
    AssertTrue('the class is at least the request',
      Pool.ClassSize(900) >= 900);
    Pool.Release(P, Pool.ClassSize(900));
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.AcquireRoundsUpToAClass;
var
  Pool: TBufferPool;
begin
  Pool := TBufferPool.Create;
  try
    AssertEquals('tiny rounds to the small class', BufClassSmall, Pool.ClassSize(1));
    AssertEquals('exactly small', BufClassSmall, Pool.ClassSize(BufClassSmall));
    AssertEquals('just over small rounds to medium',
      BufClassMedium, Pool.ClassSize(BufClassSmall + 1));
    AssertEquals('just over medium rounds to large',
      BufClassLarge, Pool.ClassSize(BufClassMedium + 1));
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.AcquireRefusesBeyondTheLargestClass;
var
  Pool: TBufferPool;
begin
  Pool := TBufferPool.Create;
  try
    { Refusing is the fail-closed behaviour: the caller answers 413/431 rather
      than taking an unbounded allocation. }
    AssertTrue('no class beyond the ceiling', Pool.Acquire(BufClassLarge + 1) = nil);
    AssertEquals('class size is 0 for an over-size request',
      0, Pool.ClassSize(BufClassLarge + 1));
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.ReleaseThenAcquireReusesTheBlock;
var
  Pool: TBufferPool;
  A, B: Pointer;
  Cap: Integer;
begin
  Pool := TBufferPool.Create;
  try
    Cap := Pool.ClassSize(BufClassSmall);
    A := Pool.Acquire(BufClassSmall);
    Pool.Release(A, Cap);
    B := Pool.Acquire(BufClassSmall);
    AssertEquals('the same block comes back', PtrUInt(A), PtrUInt(B));
    AssertEquals('and it was counted as a reuse', 1, Pool.ReuseCount);
    Pool.Release(B, Cap);
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.OutstandingTracksAcquiredBytes;
var
  Pool: TBufferPool;
  P1, P2: Pointer;
  Cap: Integer;
begin
  Pool := TBufferPool.Create;
  try
    Cap := Pool.ClassSize(BufClassSmall);
    AssertEquals('nothing out', Int64(0), Pool.Outstanding);
    P1 := Pool.Acquire(BufClassSmall);
    AssertEquals('one block out', Int64(Cap), Pool.Outstanding);
    P2 := Pool.Acquire(BufClassSmall);
    AssertEquals('two blocks out', Int64(Cap) * 2, Pool.Outstanding);
    Pool.Release(P1, Cap);
    Pool.Release(P2, Cap);
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.OutstandingReturnsToZeroAfterReleasingEverything;
var
  Pool: TBufferPool;
  P: Pointer;
  Cap: Integer;
  I: Integer;
begin
  Pool := TBufferPool.Create;
  try
    Cap := Pool.ClassSize(BufClassMedium);
    for I := 1 to 50 do
    begin
      P := Pool.Acquire(BufClassMedium);
      Pool.Release(P, Cap);
    end;
    AssertEquals('a balanced acquire/release leaves nothing out',
      Int64(0), Pool.Outstanding);
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.FreeListIsBounded;
var
  Pool: TBufferPool;
  Ptrs: array of Pointer;
  Cap, I: Integer;
  Before: Integer;
begin
  Pool := TBufferPool.Create;
  try
    Cap := Pool.ClassSize(BufClassSmall);
    { Acquire more than the free-list ceiling, then release them all. The pool
      must cap its free list rather than hoarding every block. }
    SetLength(Ptrs, BufClassMaxFree + 32);
    for I := 0 to High(Ptrs) do
      Ptrs[I] := Pool.Acquire(BufClassSmall);
    for I := 0 to High(Ptrs) do
      Pool.Release(Ptrs[I], Cap);

    Before := Pool.BlocksLive;
    AssertTrue('the pool did not hoard every block', Before <= BufClassMaxFree);
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.BlocksLiveCountsOwnedBlocks;
var
  Pool: TBufferPool;
  P: Pointer;
  Cap: Integer;
begin
  Pool := TBufferPool.Create;
  try
    AssertEquals('empty pool owns nothing', 0, Pool.BlocksLive);
    Cap := Pool.ClassSize(BufClassSmall);
    P := Pool.Acquire(BufClassSmall);
    AssertEquals('one block made', 1, Pool.BlocksLive);
    Pool.Release(P, Cap);
    AssertEquals('a released block is still owned (on the free list)',
      1, Pool.BlocksLive);
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.ReleaseNilIsHarmless;
var
  Pool: TBufferPool;
begin
  Pool := TBufferPool.Create;
  try
    Pool.Release(nil, BufClassSmall);
    AssertEquals('nothing changed', Int64(0), Pool.Outstanding);
  finally
    Pool.Free;
  end;
end;

procedure TNetBufferPoolTest.FreeingThePoolReleasesFreeLists;
var
  Pool: TBufferPool;
  P: Pointer;
  Cap: Integer;
begin
  { A pool destroyed with blocks on its free list must free them, or the leak
    gate catches it. This test exists so that happens under `make test-leak`. }
  Pool := TBufferPool.Create;
  Cap := Pool.ClassSize(BufClassSmall);
  P := Pool.Acquire(BufClassSmall);
  Pool.Release(P, Cap);
  Pool.Free;
  AssertTrue('reaching here means the free list was released', True);
end;

initialization
  RegisterTest(TNetBufferPoolTest);

end.
