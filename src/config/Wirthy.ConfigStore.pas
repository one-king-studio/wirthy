unit Wirthy.ConfigStore;
{ A layered, typed configuration store: defaults, a flat file, the environment,
  and an explicit override.

  WHY THIS IS GENERIC. `src/config` is index 4 in the one-way order, so it may
  not know that HTTP, TLS or a reactor exist - the same rule that made the
  container's scopes generic (`slScoped`, not `slRequestScoped`). This unit
  therefore resolves STRINGS by KEY, and knows nothing about what any key means.
  The concrete keys live in `apps/server` and, later, in `Server_Kernel`.

  WHY NOT TStringList.Values. It exists, and it is wrong here for two reasons:
  it cannot distinguish "absent" from "present and empty" (both return ''), and
  a malformed line silently never matches instead of being reported. A silent
  no-op is the exact failure class this feature exists to remove, so the file
  layer is an explicit loop that can say which LINE was wrong. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes;

type
  { How a setting's text becomes a value. Declared rather than inferred, so an
    undeclared key is a programming error instead of a silent 0 / False. }
  TConfigKind = (ckString, ckInteger, ckBoolean);

  { Where a resolved value came from. Reported in errors, and the reason a
    layered store is worth having: "it is set somewhere" is not a diagnostic. }
  TConfigLayer = (clDefault, clFile, clEnvironment, clOverride);

  TConfigDefinition = record
    Name: string;
    Kind: TConfigKind;
    { Text form. '' with Required=True means "must be supplied". }
    Default: string;
    Required: Boolean;
    Description: string;
  end;

  { A resolved value with its provenance, kept together because a value without
    its layer cannot explain itself. }
  TConfigValue = record
    Text: string;
    Layer: TConfigLayer;
  end;

  { Environment access, injected so a test never mutates the real environment. }
  TConfigEnvSource = function(const AName: string): string of object;

  EConfigError = class(Exception);
  { Reading before Boot. A separate class because it is a programming error, not
    an operator mistake, and the entrypoint treats the two differently. }
  EConfigNotReady = class(EConfigError);

  TConfigStore = class
  private
    FNames: TStringList;
    FDefs: array of TConfigDefinition;
    FFileValues: TStringList;      { key -> text, from LoadFile }
    FOverrides: TStringList;       { key -> text, from SetOverride }
    FResolved: array of TConfigValue;
    FEnv: TConfigEnvSource;
    FBooted: Boolean;
    function IndexOfName(const AName: string): Integer;
    function Lookup(const AList: TStringList; const AName: string;
      out AText: string): Boolean;
    procedure ParseFileLine(const ALine: string; ALineNo: Integer);
    function Convert(const AName, AText: string; AKind: TConfigKind;
      const ALayer: TConfigLayer): string;
    { Which layer supplies AName, or False when none does. }
    function Resolve(const AName: string; out AText: string;
      out ALayer: TConfigLayer): Boolean;
    function EnvNameFor(const AName: string): string;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Declare(const ADef: TConfigDefinition);
    procedure LoadFile(const APath: string);
    procedure SetEnvironmentSource(const ASource: TConfigEnvSource);
    procedure SetOverride(const AName, AValue: string);
    { Resolve every declared key, or raise. Called once; reading before it
      raises. A failed Boot leaves the store not-booted, so nothing reads a
      half-resolved table. }
    procedure Boot;
    function AsString(const AName: string): string;
    function AsInteger(const AName: string): Integer;
    function AsBoolean(const AName: string): Boolean;
    function LayerOf(const AName: string): TConfigLayer;
    function IsDeclared(const AName: string): Boolean;
    function IsBooted: Boolean;
  end;

{ `server.port` -> `WIRTHY_SERVER_PORT`. Upper-cased; dots and dashes become
  underscores. Exposed because the mapping is a documented contract, and a test
  should be able to assert it without declaring a key. }
function EnvNameForSetting(const AName: string): string;

implementation

const
  EnvPrefix = 'WIRTHY_';

function EnvNameForSetting(const AName: string): string;
var
  I: Integer;
  C: Char;
begin
  Result := EnvPrefix;
  for I := 1 to Length(AName) do
  begin
    C := AName[I];
    if (C = '.') or (C = '-') then
      Result := Result + '_'
    else
      Result := Result + UpCase(C);
  end;
end;

constructor TConfigStore.Create;
begin
  inherited Create;
  FNames := TStringList.Create;
  { Sorted + Duplicates=dupError is not used: duplicate DECLARATIONS must raise
    with a message naming the key, and TStringList's own error does not. }
  FFileValues := TStringList.Create;
  FOverrides := TStringList.Create;
  FEnv := nil;
  FBooted := False;
end;

destructor TConfigStore.Destroy;
begin
  FOverrides.Free;
  FFileValues.Free;
  FNames.Free;
  inherited Destroy;
end;

function TConfigStore.IndexOfName(const AName: string): Integer;
var
  I: Integer;
begin
  Result := -1;
  for I := 0 to FNames.Count - 1 do
    if FNames[I] = AName then
      Exit(I);
end;

function TConfigStore.IsDeclared(const AName: string): Boolean;
begin
  Result := IndexOfName(AName) >= 0;
end;

function TConfigStore.IsBooted: Boolean;
begin
  Result := FBooted;
end;

procedure TConfigStore.Declare(const ADef: TConfigDefinition);
begin
  if FBooted then
    raise EConfigError.CreateFmt(
      'ConfigStore: cannot declare "%s" after Boot', [ADef.Name]);
  if Trim(ADef.Name) = '' then
    raise EConfigError.Create('ConfigStore: a setting name cannot be blank');
  { Whitespace in a key is always a mistake, and it makes the environment
    mapping ambiguous besides. }
  if Pos(' ', ADef.Name) > 0 then
    raise EConfigError.CreateFmt(
      'ConfigStore: setting name "%s" contains whitespace', [ADef.Name]);
  if IsDeclared(ADef.Name) then
    raise EConfigError.CreateFmt(
      'ConfigStore: "%s" is already declared; one key has one owner',
      [ADef.Name]);
  FNames.Add(ADef.Name);
  SetLength(FDefs, Length(FDefs) + 1);
  FDefs[High(FDefs)] := ADef;
end;

function TConfigStore.EnvNameFor(const AName: string): string;
begin
  Result := EnvNameForSetting(AName);
end;

procedure TConfigStore.SetEnvironmentSource(const ASource: TConfigEnvSource);
begin
  if FBooted then
    raise EConfigError.Create(
      'ConfigStore: cannot change the environment source after Boot');
  FEnv := ASource;
end;

procedure TConfigStore.SetOverride(const AName, AValue: string);
var
  I: Integer;
begin
  if FBooted then
    raise EConfigError.Create(
      'ConfigStore: cannot set an override after Boot');
  { An override for an undeclared key is a typo in someone's deployment script.
    Reported, not ignored. }
  if not IsDeclared(AName) then
    raise EConfigError.CreateFmt(
      'ConfigStore: override for undeclared setting "%s"', [AName]);
  I := FOverrides.IndexOfName(AName);
  if I < 0 then
    FOverrides.Add(AName + '=' + AValue)
  else
    FOverrides[I] := AName + '=' + AValue;
end;

procedure TConfigStore.ParseFileLine(const ALine: string; ALineNo: Integer);
var
  Eq: Integer;
  Key, Val: string;
begin
  Eq := Pos('=', ALine);
  if Eq = 0 then
    raise EConfigError.CreateFmt(
      'ConfigStore: line %d is not "key = value": [%s]', [ALineNo, ALine]);
  Key := Trim(Copy(ALine, 1, Eq - 1));
  Val := Trim(Copy(ALine, Eq + 1, Length(ALine)));
  if Key = '' then
    raise EConfigError.CreateFmt(
      'ConfigStore: line %d has an empty key: [%s]', [ALineNo, ALine]);
  { Last one wins, which is what an operator editing a file expects. }
  if FFileValues.IndexOfName(Key) < 0 then
    FFileValues.Add(Key + '=' + Val)
  else
    FFileValues.Values[Key] := Val;
end;

procedure TConfigStore.LoadFile(const APath: string);
var
  Lines: TStringList;
  I: Integer;
  L: string;
begin
  if FBooted then
    raise EConfigError.Create('ConfigStore: cannot load a file after Boot');
  { A missing file is NOT an error: the layer is simply empty. Making it fatal
    would mean a deployment without a config file cannot start, which is the
    normal case for a container. }
  if not FileExists(APath) then
    Exit;
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(APath);
    for I := 0 to Lines.Count - 1 do
    begin
      L := Trim(Lines[I]);
      if (L = '') or (L[1] = '#') then
        Continue;
      ParseFileLine(L, I + 1);
    end;
  finally
    Lines.Free;
  end;
end;

function TConfigStore.Lookup(const AList: TStringList; const AName: string;
  out AText: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  AText := '';
  I := AList.IndexOfName(AName);
  if I >= 0 then
  begin
    AText := AList.ValueFromIndex[I];
    Result := True;
  end;
end;

function TConfigStore.Resolve(const AName: string; out AText: string;
  out ALayer: TConfigLayer): Boolean;
var
  I: Integer;
  E: string;
begin
  { Last layer wins, so the search runs from highest precedence down. }
  if Lookup(FOverrides, AName, AText) then
  begin
    ALayer := clOverride;
    Exit(True);
  end;
  if Assigned(FEnv) then
  begin
    E := FEnv(EnvNameFor(AName));
    if E <> '' then
    begin
      AText := E;
      ALayer := clEnvironment;
      Exit(True);
    end;
  end;
  if Lookup(FFileValues, AName, AText) then
  begin
    ALayer := clFile;
    Exit(True);
  end;
  I := IndexOfName(AName);
  if (I >= 0) and (FDefs[I].Default <> '') then
  begin
    AText := FDefs[I].Default;
    ALayer := clDefault;
    Exit(True);
  end;
  AText := '';
  ALayer := clDefault;
  Result := False;
end;

function TConfigStore.Convert(const AName, AText: string; AKind: TConfigKind;
  const ALayer: TConfigLayer): string;
const
  LayerName: array[TConfigLayer] of string =
    ('default', 'file', 'environment', 'override');
var
  N: Integer;
  S: string;
begin
  Result := AText;
  case AKind of
    ckString:
      ;   { anything is valid text }
    ckInteger:
      if not TryStrToInt(AText, N) then
        { The LAYER is named, never the value: a value may be a key or a
          password, and an error message is the last place it should appear. }
        raise EConfigError.CreateFmt(
          'ConfigStore: "%s" is not an integer (from the %s layer)',
          [AName, LayerName[ALayer]]);
    ckBoolean:
      begin
        S := LowerCase(AText);
        if (S = 'true') or (S = '1') or (S = 'yes') then
          Result := 'true'
        else if (S = 'false') or (S = '0') or (S = 'no') then
          Result := 'false'
        else
          raise EConfigError.CreateFmt(
            'ConfigStore: "%s" is not a boolean (from the %s layer); ' +
            'use true/false, 1/0, yes/no', [AName, LayerName[ALayer]]);
      end;
  end;
end;

procedure TConfigStore.Boot;
var
  I: Integer;
  Txt: string;
  Lay: TConfigLayer;
  Missing: string;
begin
  if FBooted then
    raise EConfigError.Create('ConfigStore: Boot called twice');
  SetLength(FResolved, Length(FDefs));
  Missing := '';
  for I := 0 to High(FDefs) do
  begin
    if not Resolve(FDefs[I].Name, Txt, Lay) then
    begin
      if FDefs[I].Required then
        { Collected, not raised here: an operator with three missing keys should
          learn that in ONE restart. }
        Missing := Missing + #10'  ' + FDefs[I].Name
      else
      begin
        FResolved[I].Text := '';
        FResolved[I].Layer := clDefault;
        Continue;
      end;
    end;
    if Missing = '' then
    begin
      FResolved[I].Text := Convert(FDefs[I].Name, Txt, FDefs[I].Kind, Lay);
      FResolved[I].Layer := Lay;
    end;
  end;
  if Missing <> '' then
    raise EConfigError.Create(
      'ConfigStore: missing required setting(s):' + Missing);
  FBooted := True;
end;

function TConfigStore.AsString(const AName: string): string;
var
  I: Integer;
begin
  if not FBooted then
    raise EConfigNotReady.Create(
      'ConfigStore: read "' + AName + '" before Boot');
  I := IndexOfName(AName);
  if I < 0 then
    raise EConfigError.CreateFmt(
      'ConfigStore: "%s" is not declared; reading it is a programming error',
      [AName]);
  Result := FResolved[I].Text;
end;

function TConfigStore.AsInteger(const AName: string): Integer;
begin
  { After Boot the text has already parsed, so this cannot fail. Conversion
    errors surface at Boot, the only place an operator can act on them. }
  Result := StrToInt(AsString(AName));
end;

function TConfigStore.AsBoolean(const AName: string): Boolean;
begin
  Result := AsString(AName) = 'true';
end;

function TConfigStore.LayerOf(const AName: string): TConfigLayer;
var
  I: Integer;
begin
  if not FBooted then
    raise EConfigNotReady.Create(
      'ConfigStore: LayerOf "' + AName + '" before Boot');
  I := IndexOfName(AName);
  if I < 0 then
    raise EConfigError.CreateFmt(
      'ConfigStore: "%s" is not declared', [AName]);
  Result := FResolved[I].Layer;
end;

end.
