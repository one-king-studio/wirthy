unit TestArchitecture;
{ Enforces the one-way library dependency rule (docs/guidelines/architecture.md).

  The COMPILER cannot express direction: every library root is on one search
  path, so any library can resolve any other. That catches "not listed" but not
  "the wrong way round". So this test reads the source instead: it parses each
  unit's interface-section `uses` clause and asserts every cross-library edge
  points UP the order table below.

  The table is the source of truth. It also checks the table against the
  directories actually on disk, so adding `src/something/` without registering
  it here is a failure rather than a silent hole. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry;

type
  TArchitectureTest = class(TTestCase)
  published
    { The vendored Async Core stays a leaf: it must never `uses` a wirthy unit. }
    procedure AsyncCoreUsesNothingOfOurs;
    { No library uses a library below it. }
    procedure LibrariesDependOnlyUpward;
    { The same rule, for the uses clause AFTER `implementation`. It was
      unchecked, so an upward edge there would have passed the gate silently. }
    procedure ImplementationUsesAlsoPointUpward;
    { Every src/ library directory is registered in the order table, and the
      table names no directory that does not exist. }
    procedure LibOrderMatchesTheDirectories;
    { Spot-check that the parser actually parsed something, so the checks above
      cannot pass vacuously. }
    procedure ParserReadsTheKnownUsesClause;
    { The leaf-most and top-most ends are what the docs claim. }
    procedure OrderEndpointsAreAsyncAndServer;
  end;

implementation

uses
  StrUtils;

const
  { Dependency order, leaf-most first. Index 0 may use nothing of ours; the
    last index may use anything above it. Must match AGENTS.md and
    docs/guidelines/architecture.md.

    'net' sits directly above 'support': a connection needs an arena and a
    slice, and nothing else. It is below 'http' deliberately - HTTP is a tenant
    of the connection layer, not its landlord (docs/design/connection-layers.md). }
  LibOrder: array[0..16] of string = (
    'async', 'support', 'net', 'container', 'config', 'log', 'events', 'cache',
    'queue', 'storage', 'database', 'validation', 'session', 'auth', 'view',
    'http', 'server');

  SrcRoot = 'src';

function IsWordChar(AChar: Char): Boolean;
begin
  Result := (AChar in ['a'..'z', 'A'..'Z', '0'..'9', '_']) or (AChar = '.');
end;

{ Unit tests are COLOCATED beside the unit they test: `src/support/Arena.Test.pas`
  next to `Arena.pas`, with a dotted unit name. They are TEST code, not library
  code: they use fpcunit, they may use anything the library itself may use, and
  the one-way rule is about the shipped units. So they are skipped here. }
function IsTestUnit(const AFileName: string): Boolean;
begin
  Result := False;
  if Length(AFileName) < Length('.Test.pas') then
    Exit;
  Result := AnsiCompareText(Copy(AFileName, Length(AFileName) - Length('.Test.pas') + 1,
    Length('.Test.pas')), '.Test.pas') = 0;
end;

{ Find AWord as a whole word at or after AFrom (1-based). 0 when absent. }
function FindWord(const S: string; AFrom: Integer; const AWord: string): Integer;
var
  I, Start: Integer;
  Before, After: Boolean;
begin
  Result := 0;
  if AFrom < 1 then
    AFrom := 1;
  I := AFrom;
  while I <= Length(S) - Length(AWord) + 1 do
  begin
    if AnsiCompareText(Copy(S, I, Length(AWord)), AWord) = 0 then
    begin
      Start := I;
      Before := (Start = 1) or (not IsWordChar(S[Start - 1]));
      After := (Start + Length(AWord) > Length(S))
        or (not IsWordChar(S[Start + Length(AWord)]));
      if Before and After then
      begin
        Result := Start;
        Exit;
      end;
    end;
    Inc(I);
  end;
end;

{ Remove brace comments, paren-star comments and //-to-EOL so directives and
  comments cannot inject fake identifiers. A conditional directive such as
  ifdef-unix is stripped, leaving `cthreads,` which is what we want to read. }
function StripCommentsAndDirectives(const S: string): string;
var
  I, N: Integer;
  InBrace, InParen: Boolean;
begin
  Result := '';
  I := 1;
  N := Length(S);
  InBrace := False;
  InParen := False;
  while I <= N do
  begin
    if InBrace then
    begin
      if S[I] = '}' then
      begin
        InBrace := False;
        Result := Result + ' ';
      end;
      Inc(I);
      Continue;
    end;
    if InParen then
    begin
      if (S[I] = '*') and (I < N) and (S[I + 1] = ')') then
      begin
        InParen := False;
        Inc(I, 2);
        Result := Result + ' ';
        Continue;
      end;
      Inc(I);
      Continue;
    end;
    if (S[I] = '{') then
    begin
      InBrace := True;
      Inc(I);
      Continue;
    end;
    if (S[I] = '(') and (I < N) and (S[I + 1] = '*') then
    begin
      InParen := True;
      Inc(I, 2);
      Continue;
    end;
    if (S[I] = '/') and (I < N) and (S[I + 1] = '/') then
    begin
      while (I <= N) and (S[I] <> #10) do
        Inc(I);
      Result := Result + ' ';
      Continue;
    end;
    Result := Result + S[I];
    Inc(I);
  end;
end;

function ReadUnitText(const APath: string): string;
var
  Lines: TStringList;
begin
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(APath);
    Result := Lines.Text;
  finally
    Lines.Free;
  end;
end;

{ A path that exists, given an unprefixed one: `Unit.pas` or `Wirthy.Unit.pas`.

  The units are being renamed into the Wirthy. namespace one library at a time,
  so a test that hard-codes a path is broken by each rename it has not caught up
  with yet. This resolves either spelling, which keeps the checks below honest
  through every batch. }
function UnitPath(const APath: string): string;
var
  Dir, Name: string;
begin
  if FileExists(APath) then
    Exit(APath);
  Dir := ExtractFilePath(APath);
  Name := ExtractFileName(APath);
  Result := Dir + 'Wirthy.' + Name;
  if FileExists(Result) then
    Exit;
  Result := APath;        { neither exists: the caller's own error will say so }
end;

{ The identifiers named by the first `uses` clause after `interface`. }
function InterfaceUses(const APath: string): TStringArray;
var
  Text, Clause: string;
  Impl, Limit: Integer;
  P, Q, I, Count: Integer;
  Start: Integer;
  Tokens: TStringArray;
  Raw: string;
begin
  Result := nil;
  SetLength(Result, 0);
  Text := StripCommentsAndDirectives(ReadUnitText(APath));

  P := FindWord(Text, 1, 'interface');
  if P = 0 then
    Exit;
  { Bound the search at `implementation`, or an implementation-section uses
    clause would be read as if it were the interface's. Version has no
    interface uses at all, and must report 0. }
  Impl := FindWord(Text, P, 'implementation');
  if Impl > 0 then
    Limit := Impl - 1
  else
    Limit := Length(Text);
  Q := FindWord(Text, P, 'uses');
  if (Q = 0) or (Q > Limit) then
    Exit;
  { Read to the terminating semicolon. }
  I := Q + Length('uses');
  Start := I;
  while (I <= Length(Text)) and (Text[I] <> ';') do
    Inc(I);
  Clause := Copy(Text, Start, I - Start);

  { Split on commas, trim, drop empties. }
  Count := 0;
  Tokens := Clause.Split([',']);
  for I := 0 to High(Tokens) do
  begin
    Raw := Trim(Tokens[I]);
    if Raw = '' then
      Continue;
    SetLength(Result, Count + 1);
    Result[Count] := Raw;
    Inc(Count);
  end;
  if Count > 0 then
    SetLength(Result, Count);
end;

{ The identifiers named by the first `uses` clause AFTER `implementation`.

  This existed but was unchecked: InterfaceUses bounds its search at
  `implementation`, so an implementation-section uses clause was invisible to the
  one-way check. Four units have one (sha1 twice, BaseUnix/Sockets/SyncObjs,
  SysUtils). None violates the rule today - they are RTL and vendored - but an
  implementation edge pointing UP would have passed the gate silently, which
  defeats the point of having a gate. }
function ImplementationUses(const APath: string): TStringArray;
var
  Text, Clause: string;
  P, Q, I, Count, Start: Integer;
  Tokens: TStringArray;
  Raw: string;
begin
  Result := nil;
  SetLength(Result, 0);
  Text := StripCommentsAndDirectives(ReadUnitText(APath));

  P := FindWord(Text, 1, 'implementation');
  if P = 0 then
    Exit;
  Q := FindWord(Text, P, 'uses');
  if Q = 0 then
    Exit;
  I := Q + Length('uses');
  Start := I;
  while (I <= Length(Text)) and (Text[I] <> ';') do
    Inc(I);
  Clause := Copy(Text, Start, I - Start);

  Count := 0;
  Tokens := Clause.Split([',']);
  for I := 0 to High(Tokens) do
  begin
    Raw := Trim(Tokens[I]);
    if Raw = '' then
      Continue;
    SetLength(Result, Count + 1);
    Result[Count] := Raw;
    Inc(Count);
  end;
  if Count > 0 then
    SetLength(Result, Count);
end;

function LibIndexByName(const AName: string): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to High(LibOrder) do
    if LibOrder[I] = AName then
      Exit(I);
end;

{ Map every unit name in the tree to its library index, in one pass. }
function BuildUnitIndex: TStringList;
var
  I: Integer;
  LibDir, Path: string;
  SR: TSearchRec;
  Text, UnitName: string;
  P, Q: Integer;
begin
  { name=value pairs: unit name -> library index, as text. }
  Result := TStringList.Create;
  Result.Delimiter := '=';
  for I := 0 to High(LibOrder) do
  begin
    LibDir := IncludeTrailingPathDelimiter(SrcRoot) + LibOrder[I];
    if not DirectoryExists(LibDir) then
      Continue;
    if FindFirst(LibDir + PathDelim + '*.pas', faAnyFile, SR) = 0 then
    begin
      try
        repeat
          if (SR.Name = '') or (SR.Name[1] = '.') then
            Continue;
          if IsTestUnit(SR.Name) then
            Continue;
          Path := LibDir + PathDelim + SR.Name;
          Text := StripCommentsAndDirectives(ReadUnitText(Path));
          P := FindWord(Text, 1, 'unit');
          if P = 0 then
            Continue;
          Q := P + Length('unit');
          while (Q <= Length(Text)) and (Text[Q] in [' ', #9, #10, #13]) do
            Inc(Q);
          { A unit name is DOTTED now (`Wirthy.Arena`, `Wirthy.Arena.Test`), so
            the dot is part of it. Stopping at the dot read `Wirthy` for every
            one of them - a single shared name, so the index collapsed to one
            entry and the one-way check would pass vacuously for the whole tree. }
          UnitName := '';
          while (Q <= Length(Text)) and IsWordChar(Text[Q]) do
          begin
            UnitName := UnitName + Text[Q];
            Inc(Q);
          end;
          if UnitName <> '' then
            Result.Add(LowerCase(UnitName) + '=' + IntToStr(I));
        until FindNext(SR) <> 0;
      finally
        FindClose(SR);
      end;
    end;
  end;
end;

function IndexLookup(const AIndex: TStringList; const AUnit: string): Integer;
var
  Idx: Integer;
begin
  Result := -1;
  Idx := AIndex.IndexOfName(LowerCase(AUnit));
  if Idx >= 0 then
    Result := StrToIntDef(AIndex.ValueFromIndex[Idx], -1);
end;

{ Every .pas under src/, with the library index that owns it. }
function AllUnits: TStringList;
var
  I: Integer;
  LibDir, Path: string;
  SR: TSearchRec;
begin
  Result := TStringList.Create;
  Result.Delimiter := '=';
  for I := 0 to High(LibOrder) do
  begin
    LibDir := IncludeTrailingPathDelimiter(SrcRoot) + LibOrder[I];
    if not DirectoryExists(LibDir) then
      Continue;
    if FindFirst(LibDir + PathDelim + '*.pas', faAnyFile, SR) = 0 then
    begin
      try
        repeat
          if (SR.Name = '') or (SR.Name[1] = '.') then
            Continue;
          if IsTestUnit(SR.Name) then
            Continue;
          Path := LibDir + PathDelim + SR.Name;
          Result.Add(Path + '=' + IntToStr(I));
        until FindNext(SR) <> 0;
      finally
        FindClose(SR);
      end;
    end;
  end;
end;

procedure TArchitectureTest.ParserReadsTheKnownUsesClause;
var
  UsesList: TStringArray;
  Found: Boolean;
  U: string;
begin
  { Version declares `uses SysUtils` only in the implementation, so its
    interface clause is empty - that is the honest expected answer, and it
    proves the parser is not matching the implementation clause. }
  UsesList := InterfaceUses(UnitPath('src/support/Version.pas'));
  AssertEquals('Version has no interface uses', 0, Length(UsesList));

  { AsyncTimers really does use AsyncBase, AsyncContext and AsyncScheduler, so
    it proves the parser found a clause and split it. }
  UsesList := InterfaceUses(UnitPath('src/async/AsyncTimers.pas'));
  AssertTrue('AsyncTimers has a uses clause', Length(UsesList) > 0);
  Found := False;
  for U in UsesList do
    if (AnsiCompareText(U, 'AsyncBase') = 0)
      or (AnsiCompareText(U, 'Wirthy.AsyncBase') = 0) then
      Found := True;
  AssertTrue('AsyncTimers must use AsyncBase', Found);
end;

procedure TArchitectureTest.OrderEndpointsAreAsyncAndServer;
begin
  AssertEquals('async is leaf-most', 0, LibIndexByName('async'));
  AssertEquals('server is top-most', High(LibOrder), LibIndexByName('server'));
end;

procedure TArchitectureTest.LibOrderMatchesTheDirectories;
var
  SR: TSearchRec;
  Sub: TSearchRec;
  InTable: TStringList;
  I: Integer;
  Name: string;
  HasUnits: Boolean;
begin
  InTable := TStringList.Create;
  try
    for I := 0 to High(LibOrder) do
    begin
      InTable.Add(LibOrder[I]);
      { A table entry with no directory is a typo in the order table. }
      AssertTrue('LibOrder names src/' + LibOrder[I] +
        ' but the directory does not exist',
        DirectoryExists(SrcRoot + PathDelim + LibOrder[I]));
    end;

    { Every directory that HAS units must be registered. The reverse is not
      required: the table names libraries planned but not yet written, so the
      skeleton's -Fu list is stable as they arrive. }
    if FindFirst(SrcRoot + PathDelim + '*', faDirectory, SR) = 0 then
    begin
      try
        repeat
          if (SR.Attr and faDirectory) = 0 then
            Continue;
          if (SR.Name = '') or (SR.Name[1] = '.') then
            Continue;
          if IsTestUnit(SR.Name) then
            Continue;
          HasUnits := False;
          if FindFirst(SrcRoot + PathDelim + SR.Name + PathDelim + '*.pas',
            faAnyFile, Sub) = 0 then
          begin
            HasUnits := (Sub.Name <> '') and (Sub.Name[1] <> '.');
            FindClose(Sub);
          end;
          if HasUnits then
          begin
            Name := SR.Name;
            AssertTrue('src/' + Name + ' has units but is missing from LibOrder',
              InTable.IndexOf(Name) >= 0);
          end;
        until FindNext(SR) <> 0;
      finally
        FindClose(SR);
      end;
    end;
  finally
    InTable.Free;
  end;
end;

procedure TArchitectureTest.AsyncCoreUsesNothingOfOurs;
var
  Units, UnitIndex: TStringList;
  I: Integer;
  Path: string;
  UsesList: TStringArray;
  U: string;
  Target: Integer;
  Violations: string;
begin
  Units := AllUnits;
  UnitIndex := BuildUnitIndex;
  try
    Violations := '';
    for I := 0 to Units.Count - 1 do
    begin
      Path := Units.Names[I];
      if Pos(PathDelim + 'async' + PathDelim, Path) = 0 then
        Continue;
      UsesList := InterfaceUses(Path);
      for U in UsesList do
      begin
        Target := IndexLookup(UnitIndex, U);
        { -1 means an RTL/FCL unit (SysUtils, Classes, ...) - always allowed.
          Anything >= 0 is one of ours. Intra-library uses are fine; the rule is
          about crossing libraries, in one direction only. }
        if (Target >= 0) and (Target <> LibIndexByName('async')) then
          Violations := Violations + Path + ' uses ' + U + LineEnding;
      end;
    end;
    AssertEquals('Async Core must stay a leaf:' + LineEnding + Violations,
      '', Violations);
  finally
    UnitIndex.Free;
    Units.Free;
  end;
end;

procedure TArchitectureTest.LibrariesDependOnlyUpward;
var
  Units, UnitIndex: TStringList;
  I: Integer;
  Path: string;
  Own, Target: Integer;
  UsesList: TStringArray;
  U: string;
  Violations: string;
begin
  Units := AllUnits;
  UnitIndex := BuildUnitIndex;
  try
    Violations := '';
    for I := 0 to Units.Count - 1 do
    begin
      Path := Units.Names[I];
      Own := StrToIntDef(Units.ValueFromIndex[I], -1);
      if Own < 0 then
        Continue;
      UsesList := InterfaceUses(Path);
      for U in UsesList do
      begin
        Target := IndexLookup(UnitIndex, U);
        if Target < 0 then
          Continue;
        { A library may use libraries ABOVE it: a LOWER index. Using something
          at or below its own index is a cycle or an upward-only violation. }
        if Target > Own then
          Violations := Violations + Format('%s (index %d) uses %s (index %d)%s',
            [Path, Own, U, Target, LineEnding]);
      end;
    end;
    AssertEquals('one-way rule violations:' + LineEnding + Violations,
      '', Violations);
  finally
    UnitIndex.Free;
    Units.Free;
  end;
end;

procedure TArchitectureTest.ImplementationUsesAlsoPointUpward;
var
  Units, UnitIndex: TStringList;
  I: Integer;
  Path: string;
  Own, Target: Integer;
  UsesList: TStringArray;
  U: string;
  Violations: string;
begin
  { THE SAME RULE, for the clause after `implementation`. InterfaceUses bounds
    its search at `implementation`, so an edge there was invisible: four units
    have one (sha1 twice, BaseUnix/Sockets/SyncObjs, SysUtils) and none violates
    the rule - but an upward edge would have passed the gate silently. }
  Units := AllUnits;
  UnitIndex := BuildUnitIndex;
  try
    Violations := '';
    for I := 0 to Units.Count - 1 do
    begin
      Path := Units.Names[I];
      Own := StrToIntDef(Units.ValueFromIndex[I], -1);
      if Own < 0 then
        Continue;
      UsesList := ImplementationUses(Path);
      for U in UsesList do
      begin
        Target := IndexLookup(UnitIndex, U);
        if Target < 0 then
          Continue;                { RTL/FCL: always allowed }
        if Target > Own then
          Violations := Violations + Format(
            '%s (index %d) uses %s (index %d) in its IMPLEMENTATION section%s',
            [Path, Own, U, Target, LineEnding]);
      end;
    end;
    AssertEquals('implementation-section one-way violations:' + LineEnding
      + Violations, '', Violations);
  finally
    UnitIndex.Free;
    Units.Free;
  end;
end;

initialization
  RegisterTest(TArchitectureTest);

end.
