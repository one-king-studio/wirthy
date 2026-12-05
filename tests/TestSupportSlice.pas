unit TestSupportSlice;
{ Tests for TSlice (docs/features/Http_Foundation/).

  Slices are the primitive the whole zero-copy design rests on: every request
  component is one. Their compare functions run on the parse hot path, so a
  wrong length check here is a correctness bug everywhere. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  SupportSlice;

type
  TSupportSliceTest = class(TTestCase)
  published
    procedure SliceEqMatchesExactBytes;
    procedure SliceEqRejectsDifferentLength;
    procedure SliceEqRejectsDifferentBytes;
    procedure SliceEqNoCaseIgnoresAsciiCase;
    procedure SliceSameComparesTwoSlices;
    procedure SliceSameNoCaseIgnoresCase;
    procedure EmptySliceIsEmpty;
    procedure NonEmptySliceIsNotEmpty;
    procedure SliceTextCopiesTheBytes;
    procedure SliceHasCRLFDetectsCR;
    procedure SliceHasCRLFDetectsLF;
    procedure SliceHasCRLFAcceptsCleanText;
    procedure SliceEqMatchesTheWholeSliceOnly;
  end;

implementation

{ A view over a const AnsiString's own storage. The caller's variable keeps the
  bytes alive, which is exactly the lifetime contract a slice has. }
function ViewOf(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Exit(SliceEmpty);
  Result.P := PByte(PAnsiChar(S));
  Result.Len := PtrUInt(Length(S));
end;

procedure TSupportSliceTest.SliceEqMatchesExactBytes;
begin
  AssertTrue(SliceEq(ViewOf('hello'), 'hello'));
end;

procedure TSupportSliceTest.SliceEqRejectsDifferentLength;
begin
  { The short-circuit that matters: a prefix must not match. }
  AssertFalse('prefix must not match', SliceEq(ViewOf('hell'), 'hello'));
  AssertFalse('extension must not match', SliceEq(ViewOf('hello!'), 'hello'));
  AssertFalse('empty must not match non-empty', SliceEq(SliceEmpty, 'hello'));
end;

procedure TSupportSliceTest.SliceEqRejectsDifferentBytes;
begin
  AssertFalse(SliceEq(ViewOf('Hello'), 'hello'));
end;

procedure TSupportSliceTest.SliceEqNoCaseIgnoresAsciiCase;
begin
  AssertTrue(SliceEqNoCase(ViewOf('HOST'), 'host'));
  AssertTrue(SliceEqNoCase(ViewOf('host'), 'HOST'));
  AssertTrue(SliceEqNoCase(ViewOf('HoSt'), 'hOsT'));
  AssertFalse('different letters still differ', SliceEqNoCase(ViewOf('hostx'), 'host'));
end;

procedure TSupportSliceTest.SliceSameComparesTwoSlices;
begin
  AssertTrue(SliceSame(ViewOf('abc'), ViewOf('abc')));
  AssertFalse(SliceSame(ViewOf('abc'), ViewOf('abd')));
  AssertFalse(SliceSame(ViewOf('abc'), ViewOf('ab')));
  AssertTrue('two empty slices are the same', SliceSame(SliceEmpty, SliceEmpty));
end;

procedure TSupportSliceTest.SliceSameNoCaseIgnoresCase;
begin
  AssertTrue(SliceSameNoCase(ViewOf('Content-Length'), ViewOf('content-length')));
  AssertFalse(SliceSameNoCase(ViewOf('abc'), ViewOf('abd')));
end;

procedure TSupportSliceTest.EmptySliceIsEmpty;
begin
  AssertTrue(SliceIsEmpty(SliceEmpty));
end;

procedure TSupportSliceTest.NonEmptySliceIsNotEmpty;
begin
  AssertFalse(SliceIsEmpty(ViewOf('x')));
end;

procedure TSupportSliceTest.SliceTextCopiesTheBytes;
var
  S: AnsiString;
  V: TSlice;
begin
  S := 'copied';
  V := ViewOf(S);
  { Mutating the source must not change the copy - SliceText allocates. }
  S := 'changed';
  AssertEquals('copied', SliceText(V));
end;

procedure TSupportSliceTest.SliceHasCRLFDetectsCR;
begin
  AssertTrue(SliceHasCRLF(ViewOf('a'#13'b')));
end;

procedure TSupportSliceTest.SliceHasCRLFDetectsLF;
begin
  AssertTrue(SliceHasCRLF(ViewOf('a'#10'b')));
end;

procedure TSupportSliceTest.SliceHasCRLFAcceptsCleanText;
begin
  AssertFalse(SliceHasCRLF(ViewOf('text/plain; charset=utf-8')));
  AssertFalse('empty has no CRLF', SliceHasCRLF(SliceEmpty));
end;

procedure TSupportSliceTest.SliceEqMatchesTheWholeSliceOnly;
var
  Buf: AnsiString;
  V: TSlice;
begin
  { A slice that is a window into a longer buffer: only the window counts. }
  Buf := 'xxGETxx';
  V.P := PByte(PAnsiChar(Buf)) + 2;
  V.Len := 3;
  AssertTrue('window matches GET', SliceEq(V, 'GET'));
  AssertFalse('window is not the whole buffer', SliceEq(V, 'xxGETxx'));
end;

initialization
  RegisterTest(TSupportSliceTest);

end.
