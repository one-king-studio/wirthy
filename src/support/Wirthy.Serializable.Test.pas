unit Wirthy.Serializable.Test;
{ Tests for TSerializable (docs/features/Serialization/).

  THE SIZE TEST IS THE IMPORTANT ONE. TSerializable is used inside the reactor's
  FillChar'd and Move'd connection state, and docs/guidelines/fpc-gotchas.md
  forbids a managed record anywhere near that. Adding a `string` field would make
  the record managed and silently corrupt connection state, so its size is pinned
  here: a change fails this test rather than appearing as an access violation in
  the reactor months later. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Resp;

type
  TSerializableTest = class(TTestCase)
  private
    FArena: TArena;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { POD by construction. }
    procedure SizeOfIsTwentyFour;
    procedure FillCharLeavesAReusableValue;
    procedure KindSurvivesAFillCharReset;

    { Scalar construction. }
    procedure Int64RoundTrips;
    procedure DoubleRoundTrips;
    procedure BoolRoundTrips;
    procedure NullIsNotNullableByAccident;
    procedure DoubleNegativesAreAligned;

    { Strings copy into the arena. }
    procedure BytesAreCopiedIntoTheArena;
    { P4: a NON-COPYING view of caller-owned bytes - the arena must not grow, and
      the bytes must still encode correctly. }
    procedure ValueBytesViewDoesNotAllocate;
    procedure EmptyStringIsNotNil;
    procedure EmbeddedNULSurvives;
    procedure VerbatimKeepsItsFormatTag;
    procedure VerbatimRejectsAWrongLengthTag;
    procedure BignumKeepsItsDigits;

    { Aggregate chaining: the measured design decision. }
    procedure AppendGrowsGeometrically;
    procedure TraversalYieldsItemsInOrder;
    procedure TraversalCrossesChunkBoundaries;
    procedure EmptyAggregateYieldsNothing;
    procedure ValueAtIsCorrectAcrossChunks;
    procedure ValueAtOutOfRangeIsFalse;
    procedure AppendToAScalarRaises;

    { The arena accounting the SPEC publishes. }
    procedure ChunkBytesAccountsForTheInlineFirstItem;
    procedure ValueChainBytesMatchesGeometricGrowth;

    { ValueCopy: the deep copy a frame that OWNS values needs. }
    procedure ValueCopyCopiesAScalar;
    procedure ValueCopyCopiesBytesIntoTheDestination;
    procedure ValueCopyCopiesAViewIntoOwnedBytes;
    procedure ValueCopyCopiesANestedAggregate;
    procedure ValueCopySurvivesTheSourceArenaBeingReset;
    procedure ValueCopyOfAnEmptyAggregateKeepsItsKind;
  end;

implementation

procedure TSerializableTest.SetUp;
begin
  FArena.Init(1 shl 20, False);
end;

procedure TSerializableTest.TearDown;
begin
  FArena.Done;
end;

procedure TSerializableTest.SizeOfIsTwentyFour;
begin
  { Pinned deliberately. A managed field changes this, and the change is what we
    want to fail rather than the corruption it would cause downstream. }
  AssertEquals('TSerializable is 24 bytes', 24, SizeOf(TSerializable));
  AssertEquals('kind is one byte', 1, SizeOf(TSerializableKind));
end;

procedure TSerializableTest.FillCharLeavesAReusableValue;
var
  V: TSerializable;
begin
  { FillChar must be safe: this is what the reactor does to connection state. }
  V := ValueInt64(42);
  AssertEquals('before', 42, V.Int64Val);
  FillChar(V, SizeOf(V), 0);
  AssertEquals('zeroed kind', Ord(vkNull), Ord(V.Kind));
  { And a value constructed after a FillChar is still correct, which is what
    "reusable" means here. }
  V := ValueInt64(7);
  AssertEquals('after', 7, V.Int64Val);
  AssertEquals('kind after', Ord(vkInt64), Ord(V.Kind));
end;

procedure TSerializableTest.KindSurvivesAFillCharReset;
var
  A, B: TSerializable;
begin
  A := ValueBool(True);
  B := A;
  FillChar(A, SizeOf(A), 0);
  { B is unaffected: an unmanaged record copies by value with no aliasing. If
    TSerializable ever gained a managed field, B would share and this would double-free
    or read freed memory. }
  AssertTrue('the copy still holds its value', B.BoolVal);
  AssertEquals('and its kind', Ord(vkBool), Ord(B.Kind));
end;

procedure TSerializableTest.Int64RoundTrips;
var
  V: TSerializable;
begin
  V := ValueInt64(0);
  AssertEquals('zero', 0, V.Int64Val);
  V := ValueInt64(-1);
  AssertEquals('minus one', -1, V.Int64Val);
  V := ValueInt64(Low(Int64));
  AssertEquals('minimum', Low(Int64), V.Int64Val);
  V := ValueInt64(High(Int64));
  AssertEquals('maximum', High(Int64), V.Int64Val);
end;

procedure TSerializableTest.DoubleRoundTrips;
var
  V: TSerializable;
  D: Double;
begin
  V := ValueDouble(1.5);
  AssertTrue('1.5', V.DoubleVal = 1.5);
  V := ValueDouble(-0.0);
  AssertTrue('negative zero', Abs(V.DoubleVal) = 0.0);
  { Via a VARIABLE, not a literal: FPC evaluates an out-of-range literal at
    extended precision, so `V.DoubleVal = 1.0e300` is False even when the value
    round-tripped exactly. A variable forces both sides through Double. }
  D := 1.0e300;
  V := ValueDouble(D);
  AssertTrue('large', V.DoubleVal = D);
end;

procedure TSerializableTest.BoolRoundTrips;
var
  V: TSerializable;
begin
  V := ValueBool(True);
  AssertTrue('true', V.BoolVal);
  V := ValueBool(False);
  AssertFalse('false', V.BoolVal);
end;

procedure TSerializableTest.NullIsNotNullableByAccident;
begin
  { Null is its own kind, not a nil-data string. The distinction matters on the
    wire: RESP3 `_` is not `$0`. }
  AssertEquals('null kind', Ord(vkNull), Ord(ValueNull.Kind));
  AssertEquals('empty bytes kind', Ord(vkBytes),
    Ord(ValueKindOf(@FArena, vkBytes, nil, 0).Kind));
end;

procedure TSerializableTest.DoubleNegativesAreAligned;
var
  V: TSerializable;
begin
  { The union arm must sit on an 8-byte boundary or a Double/Int64 access is a
    split load. Measured in the SPEC; re-checked here so a layout change trips a
    test rather than a benchmark. }
  FillChar(V, SizeOf(V), 0);
  AssertEquals('Int64Val aligned', 0, PtrUInt(@V.Int64Val) mod 8);
  AssertEquals('DoubleVal aligned', 0, PtrUInt(@V.DoubleVal) mod 8);
  AssertEquals('Data aligned', 0, PtrUInt(@V.Data) mod 8);
end;

procedure TSerializableTest.BytesAreCopiedIntoTheArena;
var
  Src: array[0..3] of Byte = (1, 2, 3, 4);
  V: TSerializable;
begin
  V := ValueBytes(@FArena, @Src[0], 4);
  Src[0] := 99;
  Src[1] := 99;
  { The value must not alias the source: a caller reuses its buffer immediately. }
  AssertEquals('length', PtrUInt(4), V.DataLen);
  AssertEquals('byte 0 copied', 1, V.Data[0]);
  AssertEquals('byte 1 copied', 2, V.Data[1]);
end;

procedure TSerializableTest.ValueBytesViewDoesNotAllocate;
var
  Src: array[0..3] of Byte = (1, 2, 3, 4);
  View, Copied: TSerializable;
  UsedBefore: PtrUInt;
  BufA, BufB: array[0..63] of Byte;
  WA, WB: PtrUInt;
  Err: TCodecError;
  Opts: TEncodeOptions;
begin
  UsedBefore := FArena.Used;
  View := ValueBytesView(@Src[0], 4);
  { THE POINT: a GET hit must not memcpy its value, so the arena must not move. }
  AssertEquals('the arena did not grow', UsedBefore, FArena.Used);
  AssertEquals('length', PtrUInt(4), View.DataLen);
  AssertEquals('kind is bytes', Ord(vkBytes), Ord(View.Kind));
  AssertTrue('points at the caller''s bytes, not a copy', View.Data = @Src[0]);

  { And it is a real value: the encoder reads the view exactly as it reads a copy,
    byte for byte. The lifetime rule is the caller's - the view must not outlive
    Src - which is why the encode happens right here. }
  Opts := DefaultEncodeOptions;
  AssertTrue('the view encodes', RespEncode(View, Opts, @BufA[0], SizeOf(BufA), WA, Err));
  Copied := ValueBytes(@FArena, @Src[0], 4);
  AssertTrue('the copy encodes', RespEncode(Copied, Opts, @BufB[0], SizeOf(BufB), WB, Err));
  AssertEquals('same length', WB, WA);
  AssertEquals('same bytes', 0, CompareByte(BufA, BufB, WA));
end;

procedure TSerializableTest.EmptyStringIsNotNil;
var
  V: TSerializable;
begin
  { No allocation for zero bytes, but the KIND still says what it is. }
  V := ValueKindOf(@FArena, vkBytes, nil, 0);
  AssertEquals('length', 0, V.DataLen);
  AssertEquals('kind preserved', Ord(vkBytes), Ord(V.Kind));
end;

procedure TSerializableTest.EmbeddedNULSurvives;
var
  Src: array[0..4] of Byte = (Ord('a'), 0, Ord('b'), 13, 10);
  V: TSerializable;
begin
  { A blob string is binary safe. RESP3 lengths make this possible where a
    C-string would truncate at the NUL. }
  V := ValueBytes(@FArena, @Src[0], 5);
  AssertEquals('length', PtrUInt(5), V.DataLen);
  AssertEquals('NUL kept', 0, V.Data[1]);
  AssertEquals('CR kept', 13, V.Data[3]);
  AssertEquals('LF kept', 10, V.Data[4]);
end;

procedure TSerializableTest.VerbatimKeepsItsFormatTag;
var
  Data: AnsiString;
  V: TSerializable;
begin
  Data := 'hello';
  V := ValueVerbatim(@FArena, 'txt', PByte(@Data[1]), Length(Data));
  { Stored with its 'txt:' prefix so the encoder is a straight copy. }
  AssertEquals('fmt:', Ord('t'), V.Data[0]);
  AssertEquals('colon at 3', Ord(':'), V.Data[3]);
  AssertEquals('total = 3 + 1 + 5', PtrUInt(9), V.DataLen);
  AssertEquals('first data byte', Ord('h'), V.Data[4]);
end;

procedure TSerializableTest.VerbatimRejectsAWrongLengthTag;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    ValueVerbatim(@FArena, 'tx', nil, 0);
  except
    on E: Exception do
      Raised := True;
  end;
  AssertTrue('a 2-byte format tag must be refused', Raised);
end;

procedure TSerializableTest.BignumKeepsItsDigits;
var
  Digits: AnsiString;
  V: TSerializable;
begin
  { Text, not a numeric type: a bignum is larger than Int64 and JSON numbers lose
    precision, so the digits are preserved verbatim. }
  Digits := '3492890328409238509324850943850943825024385';
  V := ValueBignum(@FArena, Digits);
  AssertEquals('digit count', PtrUInt(Length(Digits)), V.DataLen);
  AssertEquals('first digit', Ord('3'), V.Data[0]);
end;

procedure TSerializableTest.AppendGrowsGeometrically;
var
  L: TSerializable;
  I: Integer;
  Caps: array of Integer;
  C: PSerializableChunk;
  Expected: array[0..3] of Integer = (4, 8, 16, 32);
begin
  L := ValueAggregate(vkArray);
  { 1 item: one chunk of capacity 4. }
  ValueAppend(@FArena, L, ValueInt64(0));
  AssertTrue('has a head', L.Head <> nil);
  AssertEquals('first chunk cap', ValueFirstCapacity, L.Head^.Cap);
  AssertEquals('total', 1, L.Total);

  { Push past 4, then past 12, and walk the chain to check the doubling. }
  for I := 1 to 20 do
    ValueAppend(@FArena, L, ValueInt64(I));

  SetLength(Caps, 0);
  C := L.Head;
  while C <> nil do
  begin
    SetLength(Caps, Length(Caps) + 1);
    Caps[High(Caps)] := C^.Cap;
    C := C^.Next;
  end;

  AssertTrue('more than one chunk', Length(Caps) > 1);
  for I := 0 to High(Caps) do
    if I <= High(Expected) then
      AssertEquals('cap sequence at ' + IntToStr(I), Expected[I], Caps[I]);

  { Every chunk except the last must be full, or the chain is wasting space. }
  C := L.Head;
  while (C <> nil) and (C^.Next <> nil) do
  begin
    AssertEquals('a non-final chunk is full', C^.Cap, C^.Count);
    C := C^.Next;
  end;
end;

procedure TSerializableTest.TraversalYieldsItemsInOrder;
var
  L: TSerializable;
  I, Idx, Seen: Integer;
  State: PSerializableChunk;
  V: TSerializable;
begin
  L := ValueAggregate(vkArray);
  for I := 0 to 3 do
    ValueAppend(@FArena, L, ValueInt64(I));

  State := nil;
  Idx := 0;
  Seen := 0;
  while ValueNext(L, State, Idx, V) do
  begin
    AssertEquals('item ' + IntToStr(Seen), Seen, V.Int64Val);
    Inc(Seen);
  end;
  AssertEquals('all four seen', 4, Seen);
end;

procedure TSerializableTest.TraversalCrossesChunkBoundaries;
var
  L: TSerializable;
  I, Idx, Seen: Integer;
  State: PSerializableChunk;
  V: TSerializable;
begin
  { 21 items forces several chunks of 4, 8, 16. Order must hold across them. }
  L := ValueAggregate(vkArray);
  for I := 0 to 20 do
    ValueAppend(@FArena, L, ValueInt64(I * 10));

  State := nil;
  Idx := 0;
  Seen := 0;
  while ValueNext(L, State, Idx, V) do
  begin
    AssertEquals('item ' + IntToStr(Seen), Seen * 10, V.Int64Val);
    Inc(Seen);
  end;
  AssertEquals('all twenty-one seen', 21, Seen);
end;

procedure TSerializableTest.EmptyAggregateYieldsNothing;
var
  L: TSerializable;
  Idx: Integer;
  State: PSerializableChunk;
  V: TSerializable;
begin
  L := ValueAggregate(vkMap);
  AssertEquals('total', 0, L.Total);
  AssertTrue('no head allocated until first append', L.Head = nil);
  State := nil;
  Idx := 0;
  AssertFalse('yields nothing', ValueNext(L, State, Idx, V));
end;

procedure TSerializableTest.ValueAtIsCorrectAcrossChunks;
var
  L: TSerializable;
  I: Integer;
  V: TSerializable;
begin
  L := ValueAggregate(vkArray);
  for I := 0 to 20 do
    ValueAppend(@FArena, L, ValueInt64(I));

  { O(n) by design, but correct: positions inside chunk 3 must resolve. }
  for I := 0 to 20 do
  begin
    AssertTrue('found ' + IntToStr(I), ValueAt(L, I, V));
    AssertEquals('value at ' + IntToStr(I), I, V.Int64Val);
  end;
end;

procedure TSerializableTest.ValueAtOutOfRangeIsFalse;
var
  L: TSerializable;
  V: TSerializable;
begin
  L := ValueAggregate(vkArray);
  ValueAppend(@FArena, L, ValueInt64(1));
  AssertFalse('position 1 of a 1-item list', ValueAt(L, 1, V));
  AssertFalse('negative position', ValueAt(L, -1, V));
end;

procedure TSerializableTest.AppendToAScalarRaises;
var
  V: TSerializable;
  Raised: Boolean;
begin
  V := ValueInt64(1);
  Raised := False;
  try
    ValueAppend(@FArena, V, ValueInt64(2));
  except
    on E: EValueNotAggregate do
      Raised := True;
  end;
  AssertTrue('appending to a scalar must raise', Raised);
end;

procedure TSerializableTest.ChunkBytesAccountsForTheInlineFirstItem;
begin
  { Items[0] lives inside SizeOf(TSerializableChunk), so a chunk of N items costs the
    header plus (N-1) values. Getting this wrong under-allocates by one value,
    which is a heap overrun rather than a visible error. }
  AssertEquals('cap 1', PtrUInt(SizeOf(TSerializableChunk)), ChunkBytes(1));
  AssertEquals('cap 4', PtrUInt(SizeOf(TSerializableChunk) + 3 * SizeOf(TSerializable)), ChunkBytes(4));
  AssertEquals('cap 0', PtrUInt(0), ChunkBytes(0));
end;

procedure TSerializableTest.ValueChainBytesMatchesGeometricGrowth;
begin
  { The published accounting: 1 item = one 4-cap chunk; 5 items = 4 then 1. }
  AssertEquals('1 item', ChunkBytes(4), ValueChainBytes(1));
  AssertEquals('4 items', ChunkBytes(4), ValueChainBytes(4));
  { Chunks are allocated at FULL capacity, so the second chunk is an 8 even
    though only one slot is used. That waste is bounded and is the price of an
    arena that cannot realloc - recorded rather than hidden. }
  AssertEquals('5 items', ChunkBytes(4) + ChunkBytes(8), ValueChainBytes(5));
  AssertEquals('13 items', ChunkBytes(4) + ChunkBytes(8) + ChunkBytes(16),
    ValueChainBytes(13));
end;

procedure TSerializableTest.ValueCopyCopiesAScalar;
var
  V, C: TSerializable;
begin
  { A scalar has no pointer in its variant arm, so the copy is the record. }
  V := ValueInt64(-77);
  C := ValueCopy(@FArena, V);
  AssertEquals('kind', Ord(vkInt64), Ord(C.Kind));
  AssertEquals('value', Int64(-77), C.Int64Val);

  V := ValueDouble(2.5);
  C := ValueCopy(@FArena, V);
  AssertEquals('double', 2.5, C.DoubleVal);

  V := ValueBool(True);
  C := ValueCopy(@FArena, V);
  AssertTrue('bool', C.BoolVal);

  C := ValueCopy(@FArena, ValueNull);
  AssertEquals('null', Ord(vkNull), Ord(C.Kind));
end;

procedure TSerializableTest.ValueCopyCopiesBytesIntoTheDestination;
var
  V, C: TSerializable;
begin
  V := ValueBytesOf(@FArena, 'pencil');
  C := ValueCopy(@FArena, V);
  AssertEquals('same kind', Ord(vkBytes), Ord(C.Kind));
  AssertEquals('same length', PtrUInt(6), C.DataLen);
  AssertTrue('the bytes are the same', SliceText(SliceOf(C.Data, C.DataLen)) = 'pencil');
  { IT IS A COPY, not the same pointer. }
  AssertTrue('a different allocation', PtrUInt(C.Data) <> PtrUInt(V.Data));
end;

procedure TSerializableTest.ValueCopyCopiesAViewIntoOwnedBytes;
var
  S: AnsiString;
  V, C: TSerializable;
begin
  { A VIEW (ValueBytesView) has no arena behind it. Copying it must make the
    copy OWN its bytes - that is what makes a row safe to move out of the frame
    it came from. }
  S := 'viewed bytes';
  V := ValueBytesView(PByte(PAnsiChar(S)), PtrUInt(Length(S)));
  C := ValueCopy(@FArena, V);
  AssertEquals('length', PtrUInt(Length(S)), C.DataLen);
  AssertTrue('same text', SliceText(SliceOf(C.Data, C.DataLen)) = 'viewed bytes');
  AssertTrue('and it is the arena copy, not the view', PtrUInt(C.Data) <> PtrUInt(V.Data));
  { Clear the source: the copy must be unaffected. }
  S := '';
  AssertTrue('still intact after the source is cleared',
    SliceText(SliceOf(C.Data, C.DataLen)) = 'viewed bytes');
end;

procedure TSerializableTest.ValueCopyCopiesANestedAggregate;
var
  Outer, Inner, C, Item: TSerializable;
  State: PSerializableChunk;
  Idx: Integer;
  N: Integer;
begin
  { A map of an array of strings: the copy must be deep - the inner aggregate
    and its strings are all in the destination. }
  Outer := ValueAggregate(vkMap);
  ValueAppend(@FArena, Outer, ValueString(@FArena, 'rows'));
  Inner := ValueAggregate(vkArray);
  ValueAppend(@FArena, Inner, ValueBytesOf(@FArena, 'a'));
  ValueAppend(@FArena, Inner, ValueBytesOf(@FArena, 'bb'));
  ValueAppend(@FArena, Outer, Inner);

  C := ValueCopy(@FArena, Outer);
  AssertEquals('kind', Ord(vkMap), Ord(C.Kind));
  AssertEquals('same item count', 2, C.Total);

  { Walk the copy: the array and its two strings must all be there. }
  State := nil; Idx := 0; N := 0;
  while ValueNext(C, State, Idx, Item) do
  begin
    Inc(N);
    if N = 2 then
    begin
      AssertEquals('the inner array survived', Ord(vkArray), Ord(Item.Kind));
      AssertEquals('with both items', 2, Item.Total);
    end;
  end;
  AssertEquals('the map has 2 items', 2, N);
end;

procedure TSerializableTest.ValueCopySurvivesTheSourceArenaBeingReset;
var
  Src: TArena;
  V, C: TSerializable;
  Item: TSerializable;
  State: PSerializableChunk;
  Idx: Integer;
begin
  { THE REASON ValueCopy EXISTS: an arena is bulk-free. After the source is
    reset - or Done - the copy in the destination must still read. }
  Src.Init(4096, False);
  try
    V := ValueAggregate(vkArray);
    ValueAppend(@Src, V, ValueBytesOf(@Src, 'first'));
    ValueAppend(@Src, V, ValueBytesOf(@Src, 'second'));

    C := ValueCopy(@FArena, V);
    Src.Reset;
    { Also scribble over the freed block so a stale pointer reads garbage. }
    FillChar(Src.Base^, 64, $FF);

    State := nil; Idx := 0;
    AssertTrue('item 1', ValueNext(C, State, Idx, Item));
    AssertTrue('first survived', SliceText(SliceOf(Item.Data, Item.DataLen)) = 'first');
    AssertTrue('item 2', ValueNext(C, State, Idx, Item));
    AssertTrue('second survived', SliceText(SliceOf(Item.Data, Item.DataLen)) = 'second');
  finally
    Src.Done;
  end;
end;

procedure TSerializableTest.ValueCopyOfAnEmptyAggregateKeepsItsKind;
var
  V, C: TSerializable;
begin
  { An empty aggregate has no chain; the copy must still be the same kind and
    empty - not nil and not something else. }
  V := ValueAggregate(vkMap);
  C := ValueCopy(@FArena, V);
  AssertEquals('kind', Ord(vkMap), Ord(C.Kind));
  AssertEquals('no items', 0, C.Total);
  AssertTrue('no chain', C.Head = nil);
end;

initialization
  RegisterTest(TSerializableTest);
end.
