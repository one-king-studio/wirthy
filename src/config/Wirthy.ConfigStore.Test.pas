unit Wirthy.ConfigStore.Test;
{ The config store, asserted without touching the process environment.

  Environment access is INJECTED (`TConfigEnvSource`), so every test that cares
  about the environment layer supplies its own function. A test suite that set
  real environment variables would leak state between tests and could not run
  twice in a row - the intra-process pollution `docs/guidelines/testing.md`
  warns about. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.ConfigStore;

type
  { Supplies a fixed environment for a test. }
  TFakeEnv = class
  private
    FValues: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Set_(const AName, AValue: string);
    function Lookup(const AName: string): string;
  end;

  TConfigStoreTest = class(TTestCase)
  private
    FStore: TConfigStore;
    FEnv: TFakeEnv;
    FTempFile: string;
    function Decl(AKind: TConfigKind; const AName, ADefault: string;
      ARequired: Boolean = False): TConfigDefinition;
    procedure WriteFile(const AContent: string);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure ResolvesDefaultWhenNothingElseSetsIt;
    procedure UndeclaredKeyRaises;
    procedure ReadingBeforeBootRaises;
    procedure DeclaringAfterBootRaises;
    procedure DuplicateDeclarationRaises;
    procedure DeclaringABlankNameRaises;
    procedure FileLayerBeatsTheDefault;
    procedure EnvironmentBeatsTheFile;
    { Precedence AND provenance are one claim: a value is only explainable with
      the layer it came from, so this sets one key at all four layers. }
    procedure OverrideBeatsEverything;
    procedure EnvironmentNameIsDerivedFromTheKey;
    procedure CommentAndBlankLinesAreIgnored;
    procedure MalformedFileLineIsRejectedWithItsLineNumber;
    procedure MissingRequiredKeyIsReportedAtBoot;
    procedure AllMissingRequiredKeysAreReportedTogether;
    procedure BadIntegerIsReportedWithItsLayer;
    procedure BooleanAcceptsTheDocumentedForms;
    procedure BooleanRejectsAnythingElse;
    procedure MissingFileIsNotAnError;
  end;

implementation

constructor TFakeEnv.Create;
begin
  inherited Create;
  FValues := TStringList.Create;
end;

destructor TFakeEnv.Destroy;
begin
  FValues.Free;
  inherited Destroy;
end;

procedure TFakeEnv.Set_(const AName, AValue: string);
var
  I: Integer;
begin
  I := FValues.IndexOfName(AName);
  if I < 0 then
    FValues.Add(AName + '=' + AValue)
  else
    FValues[I] := AName + '=' + AValue;
end;

function TFakeEnv.Lookup(const AName: string): string;
var
  I: Integer;
begin
  Result := '';
  I := FValues.IndexOfName(AName);
  if I >= 0 then
    Result := FValues.ValueFromIndex[I];
end;

procedure TConfigStoreTest.SetUp;
begin
  FStore := TConfigStore.Create;
  FEnv := TFakeEnv.Create;
  { Every test gets the fake environment unless it says otherwise. }
  FStore.SetEnvironmentSource(FEnv.Lookup);
  FTempFile := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-config-test.conf';
end;

procedure TConfigStoreTest.TearDown;
begin
  if FileExists(FTempFile) then
    DeleteFile(FTempFile);
  FreeAndNil(FStore);
  FreeAndNil(FEnv);
  inherited TearDown;
end;

function TConfigStoreTest.Decl(AKind: TConfigKind; const AName, ADefault: string;
  ARequired: Boolean): TConfigDefinition;
begin
  Result := Default(TConfigDefinition);
  Result.Name := AName;
  Result.Kind := AKind;
  Result.Default := ADefault;
  Result.Required := ARequired;
end;

procedure TConfigStoreTest.WriteFile(const AContent: string);
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    L.Text := AContent;
    L.SaveToFile(FTempFile);
  finally
    L.Free;
  end;
end;

procedure TConfigStoreTest.ResolvesDefaultWhenNothingElseSetsIt;
begin
  FStore.Declare(Decl(ckInteger, 'server.port', '8080'));
  FStore.Boot;
  AssertEquals('the default is used', 8080, FStore.AsInteger('server.port'));
  AssertTrue('and it is labelled as a default',
    FStore.LayerOf('server.port') = clDefault);
end;

procedure TConfigStoreTest.UndeclaredKeyRaises;
var
  Raised: Boolean;
begin
  FStore.Boot;
  Raised := False;
  try
    FStore.AsString('never.declared');
  except
    on E: EConfigError do
      Raised := True;
  end;
  AssertTrue('reading an undeclared key is a programming error', Raised);
end;

procedure TConfigStoreTest.ReadingBeforeBootRaises;
var
  Raised: Boolean;
begin
  FStore.Declare(Decl(ckString, 'app.name', 'wirthy'));
  Raised := False;
  try
    FStore.AsString('app.name');
  except
    on E: EConfigNotReady do
      Raised := True;
  end;
  AssertTrue('reading before Boot raises, and says so specifically', Raised);
end;

procedure TConfigStoreTest.DeclaringAfterBootRaises;
var
  Raised: Boolean;
begin
  FStore.Declare(Decl(ckString, 'app.name', 'wirthy'));
  FStore.Boot;
  Raised := False;
  try
    FStore.Declare(Decl(ckString, 'late.key', 'x'));
  except
    on E: EConfigError do
      Raised := True;
  end;
  AssertTrue('a definition table is read-only after Boot', Raised);
end;

procedure TConfigStoreTest.DuplicateDeclarationRaises;
var
  Raised: Boolean;
begin
  FStore.Declare(Decl(ckString, 'app.name', 'wirthy'));
  Raised := False;
  try
    FStore.Declare(Decl(ckString, 'app.name', 'other'));
  except
    on E: EConfigError do
      Raised := True;
  end;
  AssertTrue('one key has one owner', Raised);
end;

procedure TConfigStoreTest.DeclaringABlankNameRaises;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    FStore.Declare(Decl(ckString, '   ', 'x'));
  except
    on E: EConfigError do
      Raised := True;
  end;
  AssertTrue('a blank setting name is refused', Raised);
end;

procedure TConfigStoreTest.FileLayerBeatsTheDefault;
begin
  FStore.Declare(Decl(ckInteger, 'server.port', '8080'));
  WriteFile('server.port = 9090'#10);
  FStore.LoadFile(FTempFile);
  FStore.Boot;
  AssertEquals('the file wins over the default', 9090,
    FStore.AsInteger('server.port'));
  AssertTrue('and the provenance says so', FStore.LayerOf('server.port') = clFile);
end;

procedure TConfigStoreTest.EnvironmentBeatsTheFile;
begin
  FStore.Declare(Decl(ckInteger, 'server.port', '8080'));
  WriteFile('server.port = 9090'#10);
  FStore.LoadFile(FTempFile);
  FEnv.Set_('WIRTHY_SERVER_PORT', '7070');
  FStore.Boot;
  AssertEquals('the environment wins over the file', 7070,
    FStore.AsInteger('server.port'));
  AssertTrue('and the provenance says so',
    FStore.LayerOf('server.port') = clEnvironment);
end;

procedure TConfigStoreTest.OverrideBeatsEverything;
begin
  { One key, all four layers. The VALUE proves the order; LayerOf proves the
    store knows where the answer came from, which is the diagnostic half of the
    same claim. }
  FStore.Declare(Decl(ckInteger, 'server.port', '8080'));
  WriteFile('server.port = 9090'#10);
  FStore.LoadFile(FTempFile);
  FEnv.Set_('WIRTHY_SERVER_PORT', '7070');
  FStore.SetOverride('server.port', '6060');
  FStore.Boot;
  AssertEquals('the override wins', 6060, FStore.AsInteger('server.port'));
  AssertTrue('provenance is the override',
    FStore.LayerOf('server.port') = clOverride);
end;

procedure TConfigStoreTest.EnvironmentNameIsDerivedFromTheKey;
begin
  { The mapping is part of the contract, so it is asserted directly rather than
    only through a key that happens to work. }
  AssertEquals('dots become underscores and the name is upcased',
    'WIRTHY_SERVER_PORT', EnvNameForSetting('server.port'));
  AssertEquals('dashes too', 'WIRTHY_TLS_CERT_FILE',
    EnvNameForSetting('tls.cert-file'));
end;

procedure TConfigStoreTest.CommentAndBlankLinesAreIgnored;
begin
  FStore.Declare(Decl(ckInteger, 'server.port', '8080'));
  WriteFile('# a comment'#10 +
    #10 +
    '   '#10 +
    '   # indented comment'#10 +
    'server.port = 9090'#10);
  FStore.LoadFile(FTempFile);
  FStore.Boot;
  AssertEquals('comments and blank lines are skipped', 9090,
    FStore.AsInteger('server.port'));
end;

procedure TConfigStoreTest.MalformedFileLineIsRejectedWithItsLineNumber;
var
  Raised: Boolean;
  Msg: string;
begin
  FStore.Declare(Decl(ckString, 'app.name', 'wirthy'));
  WriteFile('# comment'#10 +
    'good = 1'#10 +
    'this line has no equals'#10);
  Raised := False;
  Msg := '';
  try
    FStore.LoadFile(FTempFile);
  except
    on E: EConfigError do
    begin
      Raised := True;
      Msg := E.Message;
    end;
  end;
  AssertTrue('a malformed line is refused', Raised);
  { The NUMBER is the point: "a line was wrong" is not actionable in a file with
    a hundred settings. }
  AssertTrue('and the message names the line number: ' + Msg, Pos('3', Msg) > 0);
end;

procedure TConfigStoreTest.MissingRequiredKeyIsReportedAtBoot;
var
  Raised: Boolean;
  Msg: string;
begin
  FStore.Declare(Decl(ckString, 'tls.cert', '', True));
  Raised := False;
  Msg := '';
  try
    FStore.Boot;
  except
    on E: EConfigError do
    begin
      Raised := True;
      Msg := E.Message;
    end;
  end;
  AssertTrue('a missing required key fails at Boot', Raised);
  AssertTrue('and the message names the key: ' + Msg, Pos('tls.cert', Msg) > 0);
end;

procedure TConfigStoreTest.AllMissingRequiredKeysAreReportedTogether;
var
  Msg: string;
begin
  FStore.Declare(Decl(ckString, 'tls.cert', '', True));
  FStore.Declare(Decl(ckString, 'tls.key', '', True));
  FStore.Declare(Decl(ckString, 'db.host', '', True));
  Msg := '';
  try
    FStore.Boot;
    Fail('Boot must raise when required keys are missing');
  except
    on E: EConfigError do
      Msg := E.Message;
  end;
  { One restart per missing key is a bad operator experience, so all three are
    named at once. }
  AssertTrue('tls.cert named: ' + Msg, Pos('tls.cert', Msg) > 0);
  AssertTrue('tls.key named: ' + Msg, Pos('tls.key', Msg) > 0);
  AssertTrue('db.host named: ' + Msg, Pos('db.host', Msg) > 0);
end;

procedure TConfigStoreTest.BadIntegerIsReportedWithItsLayer;
var
  Msg: string;
begin
  FStore.Declare(Decl(ckInteger, 'server.port', '8080'));
  WriteFile('server.port = not-a-number'#10);
  FStore.LoadFile(FTempFile);
  Msg := '';
  try
    FStore.Boot;
    Fail('Boot must raise on an unconvertible value');
  except
    on E: EConfigError do
      Msg := E.Message;
  end;
  AssertTrue('the key is named: ' + Msg, Pos('server.port', Msg) > 0);
  { The LAYER is named; the VALUE is deliberately not echoed, because a config
    value can be a key or a password. }
  AssertTrue('the layer is named: ' + Msg, Pos('file', Msg) > 0);
end;

procedure TConfigStoreTest.BooleanAcceptsTheDocumentedForms;
var
  Forms: array[0..5] of string;
  I: Integer;
begin
  Forms[0] := 'true';  Forms[1] := 'TRUE';  Forms[2] := '1';
  Forms[3] := 'yes';   Forms[4] := 'false'; Forms[5] := '0';
  for I := 0 to High(Forms) do
  begin
    FreeAndNil(FStore);
    FStore := TConfigStore.Create;
    FStore.Declare(Decl(ckBoolean, 'app.debug', 'false'));
    FStore.SetOverride('app.debug', Forms[I]);
    FStore.Boot;
    if (Forms[I] = 'false') or (Forms[I] = '0') then
      AssertFalse('"' + Forms[I] + '" is false', FStore.AsBoolean('app.debug'))
    else
      AssertTrue('"' + Forms[I] + '" is true', FStore.AsBoolean('app.debug'));
  end;
end;

procedure TConfigStoreTest.BooleanRejectsAnythingElse;
var
  Raised: Boolean;
begin
  FStore.Declare(Decl(ckBoolean, 'app.debug', 'false'));
  FStore.SetOverride('app.debug', 'maybe');
  Raised := False;
  try
    FStore.Boot;
  except
    on E: EConfigError do
      Raised := True;
  end;
  AssertTrue('an unknown boolean is refused, not guessed at', Raised);
end;

procedure TConfigStoreTest.MissingFileIsNotAnError;
begin
  FStore.Declare(Decl(ckInteger, 'server.port', '8080'));
  { A container without a config file is the normal case. }
  FStore.LoadFile('/nonexistent/wirthy/no-such-file.conf');
  FStore.Boot;
  AssertEquals('the default still applies', 8080, FStore.AsInteger('server.port'));
end;

initialization
  RegisterTest(TConfigStoreTest);

end.
