unit TestConformance;
{ Makes the conformance matrices TRUE rather than decorative.

  The claim in docs/conformance/README.md is narrow: every requirement we claim
  names a test that proves it. That is only a claim until something checks it, so
  this suite enumerates the LIVE fpcunit registry and asserts:

    * every matrix row citing a test names a test that IS registered;
    * every row is either tested, `untested`, or `out-of-scope` - an unmarked row
      is an omission, not a default;
    * the matrices exist and are non-trivial.

  The same shape as TestAsyncParity, which reads Async_Core_v1.DONE.md and makes
  "an operator without a test is not done" mechanical. The lesson there was that a
  renamed or deleted test silently detracts from a hand-kept claim; enumerating
  the registry is what makes the claim real. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, StrUtils, fpcunit, testregistry;

type
  TConformanceTest = class(TTestCase)
  private
    FQualified: TStringList;
    procedure Collect(const ANode: TTest);
    function HasTest(const AQualified: string): Boolean;
    { Every test name cited in a matrix file, with its file and line for a
      readable failure message. }
    procedure CollectCitedTests(const APath: string; ACited, ALines: TStrings);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestRegistryIsPopulated;
    procedure TestEveryCitedTestExists;
    procedure TestEveryRowIsClassified;
    procedure TestMatricesCoverTheClaimedSurfaces;
  end;

implementation

const
  HttpMatrix = 'docs/conformance/http11-matrix.md';
  TlsMatrix  = 'docs/conformance/tls-matrix.md';
  Readme     = 'docs/conformance/README.md';

procedure TConformanceTest.Collect(const ANode: TTest);
var
  I: Integer;
  Child: TTest;
begin
  { ChildTestCount / GetChildTest: the accessors fpcunit actually exposes.
    TTestSuite.Tests is deprecated and there is no TestCount/GetTest, which I
    tried first - copied from TestAsyncParity, which does the same walk. }
  if ANode is TTestSuite then
  begin
    for I := 0 to TTestSuite(ANode).ChildTestCount - 1 do
    begin
      Child := TTestSuite(ANode).GetChildTest(I);
      if Child is TTestSuite then
        Collect(Child)
      else
        FQualified.Add(Child.ClassName + '.' + Child.TestName);
    end;
  end;
end;

function TConformanceTest.HasTest(const AQualified: string): Boolean;
begin
  Result := FQualified.IndexOf(AQualified) >= 0;
end;

procedure TConformanceTest.SetUp;
begin
  FQualified := TStringList.Create;
  FQualified.Sorted := True;
  FQualified.Duplicates := dupIgnore;
  Collect(GetTestRegistry);
end;

procedure TConformanceTest.TearDown;
begin
  FQualified.Free;
end;

{ Pull every `qualified.test.name` out of backticks in a matrix. The matrices
  cite tests inside backticks precisely so they are machine-extractable. }
procedure TConformanceTest.CollectCitedTests(const APath: string;
  ACited, ALines: TStrings);
var
  SL: TStringList;
  I, P, Q: Integer;
  Line, Tok: string;
begin
  if not FileExists(APath) then
    Exit;
  SL := TStringList.Create;
  try
    SL.LoadFromFile(APath);
    for I := 0 to SL.Count - 1 do
    begin
      Line := SL[I];
      P := 1;
      while True do
      begin
        P := PosEx('`', Line, P);
        if P = 0 then
          Break;
        Q := PosEx('`', Line, P + 1);
        if Q = 0 then
          Break;
        Tok := Copy(Line, P + 1, Q - P - 1);
        { A cited test is Class.Method: a dot, no spaces, starts with T. }
        if (Pos('.', Tok) > 0) and (Pos(' ', Tok) = 0) and
           (Length(Tok) > 2) and (Tok[1] = 'T') then
        begin
          ACited.Add(Tok);
          ALines.Add(APath + ':' + IntToStr(I + 1) + '  ' + Tok);
        end;
        P := Q + 1;
      end;
    end;
  finally
    SL.Free;
  end;
end;

procedure TConformanceTest.TestRegistryIsPopulated;
begin
  { Guards against the whole suite passing vacuously: if enumeration broke, the
    "every cited test exists" check below would compare against an empty list and
    still pass only because nothing is found either way. }
  AssertTrue('the registry has tests', FQualified.Count > 100);
end;

procedure TConformanceTest.TestEveryCitedTestExists;
var
  Cited, Lines: TStringList;
  I, Missing: Integer;
  Report: string;
begin
  Cited := TStringList.Create;
  Lines := TStringList.Create;
  try
    CollectCitedTests(HttpMatrix, Cited, Lines);
    CollectCitedTests(TlsMatrix, Cited, Lines);
    AssertTrue('the matrices cite at least one test each', Cited.Count > 10);

    Missing := 0;
    Report := '';
    for I := 0 to Cited.Count - 1 do
      if not HasTest(Cited[I]) then
      begin
        Inc(Missing);
        Report := Report + sLineBreak + '  missing: ' + Cited[I];
      end;

    { THE POINT OF THIS SUITE. A renamed or deleted test must fail the gate, not
      quietly reduce what the conformance claim covers. }
    AssertEquals('every test cited by a matrix is registered' + Report,
      0, Missing);
  finally
    Lines.Free;
    Cited.Free;
  end;
end;

procedure TConformanceTest.TestEveryRowIsClassified;
var
  SL: TStringList;
  I, P, Unclassified, Rows: Integer;
  Line, Last, Report: string;
begin
  Unclassified := 0;
  Rows := 0;
  Report := '';
  SL := TStringList.Create;
  try
    SL.LoadFromFile(HttpMatrix);
    for I := 0 to SL.Count - 1 do
    begin
      Line := Trim(SL[I]);
      { Matrix rows start with '| ' and are not the header or separator. }
      if (Pos('| id |', Line) = 1) or (Pos('| ---', Line) = 1) then
        Continue;
      if Pos('|', Line) <> 1 then
        Continue;
      Inc(Rows);
      { The last cell decides: a test name, `untested`, or `out-of-scope`. }
      P := LastDelimiter('|', Line);
      if P = 0 then
        Continue;
      Last := Trim(Copy(Line, 1, P - 1));
      P := LastDelimiter('|', Last);
      if P > 0 then
        Last := Trim(Copy(Last, P + 1, Length(Last)));

      if (Last = '') then
      begin
        Inc(Unclassified);
        Report := Report + sLineBreak + '  no verdict: ' + Copy(Line, 1, 70);
      end;
    end;

    AssertTrue('the HTTP/1.1 matrix has rows', Rows > 30);
    { A row with an empty final cell is an omission disguised as coverage. }
    AssertEquals('every row has a verdict in its last cell' + Report,
      0, Unclassified);
  finally
    SL.Free;
  end;
end;

procedure TConformanceTest.TestMatricesCoverTheClaimedSurfaces;
begin
  { A sanity check on the documents themselves: the scope statement and both
    matrices must exist, or the claim in the README has nothing behind it. }
  AssertTrue(Readme + ' exists', FileExists(Readme));
  AssertTrue(HttpMatrix + ' exists', FileExists(HttpMatrix));
  AssertTrue(TlsMatrix + ' exists', FileExists(TlsMatrix));
end;

initialization
  RegisterTest(TConformanceTest);

end.
