unit SupportSlice;
{ TSlice: a byte view over storage owned by someone else.

  Lives in src/support (leaf) because validation, routing and session all need a
  text view, and none of them may depend on src/http (the one-way rule).

  ABSOLUTE (P + Len), not base-relative: the request arena is fixed-size and
  never relocates during a request, so a pointer is safe and a self-contained
  slice removes the whole class of base-threading bugs.

  LIFETIME: the bytes must outlive the slice. A request handed to another thread
  carries its buffer's ownership with it; a slice alone is not enough. }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

type
  TSlice = record
    P: PByte;
    Len: PtrUInt;
  end;

function SliceOf(APtr: Pointer; ALen: PtrUInt): TSlice;
function SliceEmpty: TSlice;
function SliceIsEmpty(const S: TSlice): Boolean;

{ Case-sensitive / case-insensitive comparison against a Pascal string. ASCII
  folding only - HTTP token and header names are ASCII. }
function SliceEq(const S: TSlice; const AText: string): Boolean;
function SliceEqNoCase(const S: TSlice; const AText: string): Boolean;

{ Compare two slices byte-for-byte. }
function SliceSame(const A, B: TSlice): Boolean;
function SliceSameNoCase(const A, B: TSlice): Boolean;

{ Allocates a string - OPT-IN only, never called on the parse path. }
function SliceText(const S: TSlice): string;

{ True when the slice contains CR or LF: the header-injection check. }
function SliceHasCRLF(const S: TSlice): Boolean;

implementation

function SliceOf(APtr: Pointer; ALen: PtrUInt): TSlice;
begin
  Result.P := PByte(APtr);
  Result.Len := ALen;
end;

function SliceEmpty: TSlice;
begin
  Result.P := nil;
  Result.Len := 0;
end;

function SliceIsEmpty(const S: TSlice): Boolean;
begin
  Result := S.Len = 0;
end;

{ ASCII case fold. Deliberately not Unicode: a header name is an RFC token. }
function FoldByte(B: Byte): Byte; inline;
begin
  if (B >= Byte('A')) and (B <= Byte('Z')) then
    Result := B + 32
  else
    Result := B;
end;

function SliceEq(const S: TSlice; const AText: string): Boolean;
var
  I: PtrUInt;
begin
  Result := False;
  if S.Len <> PtrUInt(Length(AText)) then
    Exit;
  I := 0;
  while I < S.Len do
  begin
    if S.P[I] <> Byte(AText[I + 1]) then
      Exit;
    Inc(I);
  end;
  Result := True;
end;

function SliceEqNoCase(const S: TSlice; const AText: string): Boolean;
var
  I: PtrUInt;
begin
  Result := False;
  if S.Len <> PtrUInt(Length(AText)) then
    Exit;
  I := 0;
  while I < S.Len do
  begin
    if FoldByte(S.P[I]) <> FoldByte(Byte(AText[I + 1])) then
      Exit;
    Inc(I);
  end;
  Result := True;
end;

function SliceSame(const A, B: TSlice): Boolean;
var
  I: PtrUInt;
begin
  Result := False;
  if A.Len <> B.Len then
    Exit;
  I := 0;
  while I < A.Len do
  begin
    if A.P[I] <> B.P[I] then
      Exit;
    Inc(I);
  end;
  Result := True;
end;

function SliceSameNoCase(const A, B: TSlice): Boolean;
var
  I: PtrUInt;
begin
  Result := False;
  if A.Len <> B.Len then
    Exit;
  I := 0;
  while I < A.Len do
  begin
    if FoldByte(A.P[I]) <> FoldByte(B.P[I]) then
      Exit;
    Inc(I);
  end;
  Result := True;
end;

function SliceText(const S: TSlice): string;
begin
  SetLength(Result, S.Len);
  if S.Len > 0 then
    Move(S.P^, Result[1], S.Len);
end;

function SliceHasCRLF(const S: TSlice): Boolean;
var
  I: PtrUInt;
begin
  Result := False;
  I := 0;
  while I < S.Len do
  begin
    if (S.P[I] = 13) or (S.P[I] = 10) then
      Exit(True);
    Inc(I);
  end;
end;

end.
