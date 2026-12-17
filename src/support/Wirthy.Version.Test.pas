unit Wirthy.Version.Test;
{ Tests for Version: the identity contract every other gate leans on. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Version;

type
  TVersionTest = class(TTestCase)
  published
    procedure BannerCarriesTheNameAndTheVersion;
    procedure VersionIsSemantic;
    procedure NameIsLowercase;
  end;

implementation

procedure TVersionTest.BannerCarriesTheNameAndTheVersion;
begin
  AssertEquals('banner', 'wirthy ' + WirthyVersion, VersionBanner);
end;

procedure TVersionTest.VersionIsSemantic;
var
  Parts: TStringArray;
  I, N: Integer;
begin
  { Three numeric fields. Deliberately loose about the digits so a version bump
    never needs a test edit - this catches a malformed string, not a number
    someone dislikes. }
  Parts := WirthyVersion.Split(['.']);
  AssertEquals('three fields', 3, Length(Parts));
  for I := 0 to 2 do
  begin
    N := -1;
    AssertTrue('field ' + IntToStr(I) + ' is an integer', TryStrToInt(Parts[I], N));
    AssertTrue('field ' + IntToStr(I) + ' is not negative', N >= 0);
  end;
end;

procedure TVersionTest.NameIsLowercase;
begin
  AssertEquals('name', LowerCase(WirthyName), WirthyName);
end;

initialization
  RegisterTest(TVersionTest);

end.
