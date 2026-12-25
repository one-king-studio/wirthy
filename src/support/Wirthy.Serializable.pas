unit Wirthy.Serializable;
{ TSerializable: a typed value that both a RESP3 codec and a JSON codec can encode and
  decode, without either knowing about the other.

  WHY A SHARED MODEL. Two independent parse trees would drift: a value read from a
  RESP client must be writeable as JSON, or the abstraction bought nothing. One
  model, two codecs, and the cross-codec round-trip is an acceptance criterion.

  POD BY CONSTRUCTION, NOT BY CONVENTION. Every field is a scalar, a pointer or a
  sub-range of itself; there is no string, no interface, no dynamic array. That is
  what lets a TSerializable sit inside the reactor's FillChar'd and Move'd state, which
  docs/guidelines/fpc-gotchas.md forbids for managed records. SizeOf(TSerializable) is
  pinned by a test so a future managed field fails loudly instead of silently
  corrupting connection state.

  ARENA-OWNED. Everything a value points at is allocated from a caller-supplied
  TArena. There is no refcount, so there are no cycles to break and no hidden
  lifetime: Reset on the arena frees the whole graph in O(1). A TSerializable does NOT
  remember its arena, so a value must not outlive it - the one rule a POD value
  cannot enforce.

  AGGREGATES ARE CHAINS, NOT ARRAYS. An arena cannot realloc and a streamed RESP3
  aggregate has no known length up front, so a list is a chain of chunks that grow
  geometrically (4, 8, 16, ...). Sequential traversal is O(1) per item; random
  access is O(n) and deliberately absent.

  Measured: SizeOf(TSerializable) = 24, every arm 8-byte aligned, chunk header 40 bytes.
  See docs/features/Serialization/Serialization_v1.SPEC.md ("Measured layout"),
  including why fixed 8-item chunks were rejected - 208 bytes for a one-item
  aggregate, which is the common case for an event. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Arena;

const
  { First chunk holds 4 items; each subsequent chunk doubles. Chosen by
    measurement, not taste: a smaller first chunk is what keeps a one-item
    aggregate cheap, which is the common case. }
  ValueFirstCapacity = 4;

type
  TSerializableKind = (
    vkNull,
    vkBool,
    vkInt64,
    vkDouble,
    { String-shaped kinds. All share one variant arm. }
    vkBytes,          { RESP3 $ blob string; also an assembled $? stream }
    vkSimpleString,   { + }
    vkSimpleError,    { - }
    vkBlobError,      { ! }
    vkVerbatim,       { = : Data begins with a 3-byte format tag then ':' }
    vkBignum,         { ( : arbitrary precision, kept as text so no precision is lost }
    { Aggregate kinds. All share one variant arm. }
    vkArray,          { * and *? }
    vkSet,            { ~ and ~? }
    vkMap,            { % and %? : even Total, key at even index }
    vkPush);          { > : array-shaped, out of band }

  PSerializableChunk = ^TSerializableChunk;
  PSerializable = ^TSerializable;

  TSerializable = record
    Kind: TSerializableKind;
    case TSerializableKind of
      vkNull:    ();
      vkBool:    (BoolVal: Boolean);
      vkInt64:   (Int64Val: Int64);
      vkDouble:  (DoubleVal: Double);
      { ONE arm for six kinds: multi-label variant arms are legal in delphi mode
        and verified to compile. An arm per kind would duplicate Data/DataLen six
        times and make every Kind check a chance to read the wrong one. }
      vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
                 (Data: PByte; DataLen: PtrUInt);
      { Likewise one arm for the four aggregate kinds. }
      vkArray, vkSet, vkMap, vkPush:
                 (Head: PSerializableChunk; Total: Integer);
  end;

  { A block of values. Cap grows geometrically across the chain. Items is
    declared with one element and Cap entries actually follow inline, so
    SizeOf(TSerializableChunk) is the header plus Items[0]. }
  TSerializableChunk = record
    Count: Integer;                  { items used in this chunk }
    Cap: Integer;                    { entries this chunk can hold; 4, 8, 16, ... }
    Next: PSerializableChunk;               { nil when last }
    Items: array[0..0] of TSerializable;    { Cap entries follow }
  end;

  { Raised when an operation that needs an aggregate is handed a scalar. }
  EValueNotAggregate = class(Exception);

  { Arena bytes for one chunk of ACap items. Items[0] is inside SizeOf, so the
    extra is (ACap - 1). Getting this wrong under-allocates by one value. }
  function ChunkBytes(ACap: Integer): PtrUInt;

  { Bounds-safe access to the Nth item of a chunk.

    REQUIRED, not stylistic: Items is declared array[0..0] so that SizeOf is the
    header plus one value, which makes any literal Items[1] a RANGE CHECK ERROR
    under the test build. Pointer arithmetic past the first element is the
    standard idiom for a variable-length record tail, and routing every access
    through here means the trick appears once. }
  function ChunkItem(AChunk: PSerializableChunk; AIndex: Integer): PSerializable;

  { How many bytes ACap values occupy, for a caller sizing an arena. }
  function ValueChainBytes(ACap: Integer): PtrUInt;

  { ---- construction. Every one allocates from AArena. ---- }
  function ValueNull: TSerializable;
  function ValueBool(AB: Boolean): TSerializable;
  function ValueInt64(AI: Int64): TSerializable;
  function ValueDouble(AD: Double): TSerializable;
  { Copies AData into the arena: the source may be freed or reused afterwards. }
  function ValueBytes(AArena: PArena; AData: PByte; ALen: PtrUInt): TSerializable;
  { A NON-COPYING view of caller-owned bytes.

    The same record with Data pointing at AData and no arena touched at all -
    which is what lets a cache GET hit answer without memcpy'ing every value: a
    32 KiB value would otherwise be 32 KiB of copy per read, the single most
    expensive thing the hot path could do. The encoder only READS Data/DataLen
    and ValueAppend copies the record BY VALUE, so nothing here owns the memory.

    LIFETIME IS THE CALLER'S: the value must not outlive AData. The store's
    guarantee is exactly that - its bytes live until the next mutation, and the
    driver encodes within the same call. }
  function ValueBytesView(AData: PByte; ALen: PtrUInt): TSerializable;
  function ValueBytesOf(AArena: PArena; const AText: AnsiString): TSerializable;
  { A plain `string` is UTF-8 in this build, so this is a byte copy. }
  function ValueString(AArena: PArena; const AText: string): TSerializable;
  { ACopy is NOT optional in spirit: ALen bytes are copied from AData. }
  function ValueKindOf(AArena: PArena; AKind: TSerializableKind;
    AData: PByte; ALen: PtrUInt): TSerializable;
  { A verbatim string: three format bytes then ':', then the data. Stored as-is
    so the encoder round-trips it byte for byte. }
  function ValueVerbatim(AArena: PArena; const AFmt: AnsiString;
    AData: PByte; ALen: PtrUInt): TSerializable;
  function ValueBignum(AArena: PArena; const ADigits: AnsiString): TSerializable;

  { An empty aggregate of the given kind. Only array/set/map/push are valid. }
  function ValueAggregate(AKind: TSerializableKind): TSerializable;

  { Pre-size a COUNTED aggregate so its items land in ONE chunk.

    V8's "allocate the final shape once" idea, applied where the count is
    actually known: RESP's *N header states the element count before any element
    arrives. One chunk large enough for every item means ValueAppend never walks
    the chain (Head^.Next stays nil) and never allocates a second chunk. Measured
    need: Append costs 24 ns/item against a 53.9 ns/element decode floor.

    Appending MORE than ACount still works - it just grows geometrically as
    before - so this is an optimisation, not a contract. ACount of 0 or less is a
    no-op. }
  procedure ValueReserve(AArena: PArena; var AList: TSerializable; ACount: Integer);

  { Append one item. The item is COPIED by value, but anything it points at must
    already be arena-owned (which it is, if it came from these constructors).
    Raises EValueNotAggregate if AList is not an aggregate. }
  procedure ValueAppend(AArena: PArena; var AList: TSerializable; const AItem: TSerializable);

  { Sequential traversal. AState is nil and AIndex 0 to start; both are in/out.
    Returns False when the list is exhausted. }
  function ValueNext(const AList: TSerializable; var AState: PSerializableChunk;
    var AIndex: Integer; out AItem: TSerializable): Boolean;

  { The item at APos, or False when out of range. O(n): the chain has no index. }
  function ValueAt(const AList: TSerializable; APos: Integer; out AItem: TSerializable): Boolean;

  { A DEEP COPY of AValue into AArena.

    A scalar copies by value. A string-shaped value copies its BYTES (a view,
    made by ValueBytesView, therefore becomes owned). An aggregate copies its
    whole chunk chain and then every item in it - recursively - so a nested map
    of arrays of strings is a genuine second copy, not a shared graph.

    WHY IT EXISTS. TArena is bulk-free: a value built in one arena cannot outlive
    it. Anything that OWNS values it did not build - a data frame fed from a
    query's arena, a cache of decoded documents - has to move them, and there was
    no way to do that: `ValueBytes` copies one string, nothing copied a graph.

    A VIEW IS COPIED TOO, deliberately: a vkBytes whose Data points at a caller's
    buffer becomes a value that owns its bytes. That is what makes it safe to copy
    a row out of the frame the row came from.

    The copy is a plain recursion with no depth guard: the value model has no
    cycles (there are no refcounts, and no constructor can build one), so the only
    bound is how deep the caller built the value. That is the same bet ValueNext
    and the codecs make. }
  function ValueCopy(AArena: PArena; const AValue: TSerializable): TSerializable;

  { True for the four aggregate kinds. }
  function ValueIsAggregate(AKind: TSerializableKind): Boolean;
  { True for the six string-shaped kinds. }
  function ValueIsStringKind(AKind: TSerializableKind): Boolean;

  { A stable, human-readable name for a kind. Used in error Detail and in tests;
    deliberately not the wire prefix, because those differ between RESP2 and 3. }
  function ValueKindName(AKind: TSerializableKind): string;

implementation

function ChunkBytes(ACap: Integer): PtrUInt;
begin
  if ACap <= 0 then
    Exit(0);
  Result := SizeOf(TSerializableChunk) + PtrUInt(ACap - 1) * SizeOf(TSerializable);
end;

function ValueChainBytes(ACap: Integer): PtrUInt;
var
  Remaining, Cap: Integer;
begin
  Result := 0;
  Remaining := ACap;
  Cap := ValueFirstCapacity;
  { NO CLAMPING. ValueAppend always allocates a chunk at its FULL capacity, so
    the last chunk holds 4/8/16 slots even when one is used. Clamping here would
    under-report and make a caller size an arena too small. }
  while Remaining > 0 do
  begin
    Inc(Result, ChunkBytes(Cap));
    Dec(Remaining, Cap);
    Cap := Cap * 2;
  end;
end;

function ChunkItem(AChunk: PSerializableChunk; AIndex: Integer): PSerializable;
begin
  { Items is array[0..0], so this walks the tail by pointer arithmetic. Doing it
    in one place is why every other access stays readable. }
  Result := PSerializable(PByte(@AChunk^.Items[0]) + PtrUInt(AIndex) * SizeOf(TSerializable));
end;

function ValueNull: TSerializable;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := vkNull;
end;

function ValueBool(AB: Boolean): TSerializable;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := vkBool;
  Result.BoolVal := AB;
end;

function ValueInt64(AI: Int64): TSerializable;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := vkInt64;
  Result.Int64Val := AI;
end;

function ValueDouble(AD: Double): TSerializable;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := vkDouble;
  Result.DoubleVal := AD;
end;

function ValueKindOf(AArena: PArena; AKind: TSerializableKind;
  AData: PByte; ALen: PtrUInt): TSerializable;
var
  Dst: PByte;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := AKind;
  Result.DataLen := ALen;
  if ALen = 0 then
  begin
    { A zero-length string still distinguishes itself from null by Kind, so no
      allocation is needed - and allocating zero bytes would be wasteful. }
    Result.Data := nil;
    Exit;
  end;
  Dst := AArena^.Alloc(ALen);
  Move(AData^, Dst^, ALen);
  Result.Data := Dst;
end;

function ValueBytes(AArena: PArena; AData: PByte; ALen: PtrUInt): TSerializable;
begin
  Result := ValueKindOf(AArena, vkBytes, AData, ALen);
end;

function ValueBytesView(AData: PByte; ALen: PtrUInt): TSerializable;
begin
  { NO ARENA, NO ALLOCATION. The record points straight at the caller's bytes.
    Everything that reads a bytes value (the encoder, IsBytes, DataLen) only
    reads through the pointer, so a view is indistinguishable from a copy except
    that it is cheaper - and that its lifetime is the caller's, which is stated
    on the declaration. }
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := vkBytes;
  Result.DataLen := ALen;
  if ALen = 0 then
    Result.Data := nil      { same convention as ValueKindOf for zero bytes }
  else
    Result.Data := AData;
end;

function ValueBytesOf(AArena: PArena; const AText: AnsiString): TSerializable;
begin
  if Length(AText) = 0 then
    Result := ValueKindOf(AArena, vkBytes, nil, 0)
  else
    Result := ValueKindOf(AArena, vkBytes, PByte(@AText[1]), PtrUInt(Length(AText)));
end;

function ValueString(AArena: PArena; const AText: string): TSerializable;
var
  B: AnsiString;
begin
  { A plain string is UTF-8 in this build (see fpc-gotchas.md: cwstring plus
    explicit encoding at boundaries), so a byte copy preserves it. }
  B := AnsiString(AText);
  if Length(B) = 0 then
    Result := ValueKindOf(AArena, vkSimpleString, nil, 0)
  else
    Result := ValueKindOf(AArena, vkSimpleString,
      PByte(@B[1]), PtrUInt(Length(B)));
end;

function ValueVerbatim(AArena: PArena; const AFmt: AnsiString;
  AData: PByte; ALen: PtrUInt): TSerializable;
var
  FmtLen: Integer;
  Total: PtrUInt;
  Dst: PByte;
begin
  FmtLen := Length(AFmt);
  if FmtLen <> 3 then
    raise Exception.CreateFmt('ValueVerbatim: format tag must be 3 bytes, got %d',
      [FmtLen]);
  { Stored WITH its 'fmt:' prefix so the encoder is a straight copy and cannot
    disagree with the decoder about what is included. }
  Total := PtrUInt(FmtLen) + 1 + ALen;
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := vkVerbatim;
  Result.DataLen := Total;
  Dst := AArena^.Alloc(Total);
  Move(AFmt[1], Dst^, FmtLen);
  (Dst + FmtLen)^ := Ord(':');
  if ALen > 0 then
    Move(AData^, (Dst + FmtLen + 1)^, ALen);
  Result.Data := Dst;
end;

function ValueBignum(AArena: PArena; const ADigits: AnsiString): TSerializable;
begin
  if Length(ADigits) = 0 then
    Result := ValueKindOf(AArena, vkBignum, nil, 0)
  else
    Result := ValueKindOf(AArena, vkBignum,
      PByte(@ADigits[1]), PtrUInt(Length(ADigits)));
end;

function ValueAggregate(AKind: TSerializableKind): TSerializable;
begin
  if not ValueIsAggregate(AKind) then
    raise EValueNotAggregate.CreateFmt(
      'ValueAggregate: %s is not an aggregate kind', [ValueKindName(AKind)]);
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := AKind;
  Result.Head := nil;
  Result.Total := 0;
end;

procedure ValueReserve(AArena: PArena; var AList: TSerializable; ACount: Integer);
var
  Fresh: PSerializableChunk;
begin
  if (ACount <= 0) or (not ValueIsAggregate(AList.Kind)) then
    Exit;
  if AList.Head <> nil then
    Exit;   { already started; growth stays geometric }
  Fresh := PSerializableChunk(AArena^.AllocZeroed(ChunkBytes(ACount)));
  Fresh^.Cap := ACount;
  Fresh^.Count := 0;
  Fresh^.Next := nil;
  AList.Head := Fresh;
end;

procedure ValueAppend(AArena: PArena; var AList: TSerializable; const AItem: TSerializable);
var
  Cur, Fresh: PSerializableChunk;
  Bytes: PtrUInt;
begin
  if not ValueIsAggregate(AList.Kind) then
    raise EValueNotAggregate.CreateFmt(
      'ValueAppend: %s is not an aggregate kind', [ValueKindName(AList.Kind)]);

  if AList.Head = nil then
  begin
    Bytes := ChunkBytes(ValueFirstCapacity);
    Fresh := PSerializableChunk(AArena^.AllocZeroed(Bytes));
    Fresh^.Cap := ValueFirstCapacity;
    Fresh^.Count := 0;
    Fresh^.Next := nil;
    AList.Head := Fresh;
  end;

  Cur := AList.Head;
  while Cur^.Next <> nil do
    Cur := Cur^.Next;

  if Cur^.Count >= Cur^.Cap then
  begin
    Bytes := ChunkBytes(Cur^.Cap * 2);
    Fresh := PSerializableChunk(AArena^.AllocZeroed(Bytes));
    Fresh^.Cap := Cur^.Cap * 2;
    Fresh^.Count := 0;
    Fresh^.Next := nil;
    Cur^.Next := Fresh;
    Cur := Fresh;
  end;

  ChunkItem(Cur, Cur^.Count)^ := AItem;
  Inc(Cur^.Count);
  Inc(AList.Total);
end;

function ValueNext(const AList: TSerializable; var AState: PSerializableChunk;
  var AIndex: Integer; out AItem: TSerializable): Boolean;
begin
  Result := False;
  FillChar(AItem, SizeOf(AItem), 0);
  if not ValueIsAggregate(AList.Kind) then
    Exit;
  if AState = nil then
  begin
    AState := AList.Head;
    AIndex := 0;
  end
  else
  begin
    Inc(AIndex);
    while (AState <> nil) and (AIndex >= AState^.Count) do
    begin
      AState := AState^.Next;
      AIndex := 0;
    end;
  end;
  while (AState <> nil) and (AState^.Count = 0) do
  begin
    AState := AState^.Next;
    AIndex := 0;
  end;
  if AState = nil then
    Exit;
  if AIndex >= AState^.Count then
    Exit;
  AItem := ChunkItem(AState, AIndex)^;
  Result := True;
end;

function ValueAt(const AList: TSerializable; APos: Integer; out AItem: TSerializable): Boolean;
var
  State: PSerializableChunk;
  Idx, Seen: Integer;
  V: TSerializable;
begin
  FillChar(AItem, SizeOf(AItem), 0);
  Result := False;
  if APos < 0 then
    Exit;
  State := nil;
  Idx := 0;
  Seen := 0;
  while ValueNext(AList, State, Idx, V) do
  begin
    if Seen = APos then
    begin
      AItem := V;
      Exit(True);
    end;
    Inc(Seen);
  end;
end;

function ValueCopy(AArena: PArena; const AValue: TSerializable): TSerializable;
var
  State: PSerializableChunk;
  Idx: Integer;
  Item, Copied: TSerializable;
begin
  { SCALARS COPY BY VALUE: the record has no pointer in those arms. }
  case AValue.Kind of
    vkNull, vkBool, vkInt64, vkDouble:
      Exit(AValue);

    vkBytes, vkSimpleString, vkSimpleError, vkBlobError, vkVerbatim, vkBignum:
      { A string-shaped value copies its bytes - including a VIEW, so the copy
        owns them. ValueKindOf allocates nothing for a zero length and returns
        the same kind, which is exactly the behaviour wanted here. }
      Exit(ValueKindOf(AArena, AValue.Kind, AValue.Data, AValue.DataLen));

    vkArray, vkSet, vkMap, vkPush:
      ;
  end;

  { AN AGGREGATE copies its chain item by item, recursively. The shape is
    rebuilt by appending, so a copied aggregate has the same kind and the same
    Total - and its chunks land in the DESTINATION arena, never shared. }
  Result := ValueAggregate(AValue.Kind);
  if AValue.Head = nil then
    Exit;
  State := nil;
  Idx := 0;
  while ValueNext(AValue, State, Idx, Item) do
  begin
    Copied := ValueCopy(AArena, Item);
    ValueAppend(AArena, Result, Copied);
  end;
end;

function ValueIsAggregate(AKind: TSerializableKind): Boolean;
begin
  Result := AKind in [vkArray, vkSet, vkMap, vkPush];
end;

function ValueIsStringKind(AKind: TSerializableKind): Boolean;
begin
  Result := AKind in [vkBytes, vkSimpleString, vkSimpleError, vkBlobError,
    vkVerbatim, vkBignum];
end;

function ValueKindName(AKind: TSerializableKind): string;
begin
  { `case` in Pascal is a STATEMENT, not an expression: each arm must assign. }
  case AKind of
    vkNull: Result := 'null';
    vkBool: Result := 'bool';
    vkInt64: Result := 'int64';
    vkDouble: Result := 'double';
    vkBytes: Result := 'bytes';
    vkSimpleString: Result := 'simple-string';
    vkSimpleError: Result := 'simple-error';
    vkBlobError: Result := 'blob-error';
    vkVerbatim: Result := 'verbatim';
    vkBignum: Result := 'bignum';
    vkArray: Result := 'array';
    vkSet: Result := 'set';
    vkMap: Result := 'map';
    vkPush: Result := 'push';
  end;
end;

end.
