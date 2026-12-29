unit Wirthy.Storage;
{ THE STORAGE CONTRACT and its local-filesystem driver
  (docs/features/Storage/Storage_v2.SPEC.md).

  ONE CONTRACT, ONE ROOT, ONE SET OF ANSWERS. Six places in the tree read and
  write files today, each with its own opinion about a missing file, a partial
  write and who closes the descriptor. This unit is the one place that answers
  all three, and the root-bounded key rule (v1 decisions 1-3) is the whole
  attack surface: `..`, absolute keys and a symlink that leaves the root are
  REFUSED, never normalised.

  BLOCKING, ON PURPOSE. A driver is a synchronous unit; a caller on the reactor
  must offload it (`src/work`). Nothing here touches a socket or a thread.

  TBlob IS A HANDLE (decision 22), the JS Blob model: no bytes, no content
  type. `Size` / `Produce` / `Materialize` / `Close`, and `Error` says why a
  pull failed because `Produce`'s signature is fixed by the shape the HTTP
  bridge mirrors. Metadata, including the content type, is `TStorageMeta`
  behind `IStorageMeta.Stat`.

  AMode IS THE CREATE-TIME PERMISSION MODE (decision 21): 0 means
  StorageDefaultMode, and an existing key keeps the mode it already had. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, BaseUnix, Wirthy.Serializable;

type
  { THE ONE STREAM STATE. sbMore: call again. sbDone: finished. sbError: stop.
    Deliberately NOT Wirthy.HttpResponse.TBodyState: src/storage is 12 and
    src/http is 17, so that edge is forbidden. }
  TBlobState = (sbMore, sbDone, sbError);

  { Pull at most AMax bytes. Same signature shape as TBodyProduce. }
  TBlobProduce = function(ABuf: PByte; AMax: Integer;
    out AWritten: Integer): TBlobState of object;

  { A programming error only - a nil root with no AllowNoRoot. Never an
    ordinary storage condition: those are False + a reason. }
  EStorageError = class(Exception);

  { THE ROOT a key is resolved against. }
  TStorageRoot = record
    Path: string;          { absolute; empty means "no root" - tests only }
    AllowNoRoot: Boolean;
  end;

  { ONE BLOB: a HANDLE to immutable bytes under one key (decision 22). }
  TBlob = class
  public
    { True when the driver knows the size - it becomes Content-Length. }
    function Size(out ALength: Int64): Boolean; virtual;
    { The bounded pull. }
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBlobState; virtual;
    function AsProduce: TBlobProduce;
    { WHY the pull failed (decision 20): '' until a Produce returns sbError,
      valid until Close. A missing key reads 'no file: <key>'. }
    function Error: string; virtual;
    { OPT-IN and CAPPED. Refused over StorageMaxReadBytes, naming the limit. }
    function Materialize(out AData: string; out AError: string): Boolean;
    procedure Close; virtual;
  end;

  { ONE STREAMED WRITE: bytes in chunks, then Commit or Abort. }
  TBlobWriter = class
  public
    function Write(const ABuf: PByte; ALen: Integer;
      out AError: string): Boolean; virtual;
    function Commit(out AError: string): Boolean; virtual;
    procedure Abort; virtual;
  end;

  TStorageCapability = (
    scRead, scWrite, scStreamWrite, scList, scGlob, scMetadata,
    scDirectories, scRename, scAtomicRename, scAtomicWrite, scAppend,
    scLock, scCompression, scSearch);
  TStorageCapabilities = set of TStorageCapability;

  TStorageMeta = record
    Size: Int64;
    MtimeMs: Int64;
    Mode: Cardinal;
    { The driver's OWN content type, when it stores one. '' when the driver has
      none - the local filesystem stores no MIME, and it is NEVER guessed from
      the key's extension (decision 22). }
    ContentType: string;
    ETag: string;
    Extra: TSerializable;
  end;

  { THE CORE. AMode is the CREATE-TIME PERMISSION MODE (decision 21). }
  IStorage = interface
    ['{B2D6E9A1-4C7F-4F30-9A18-6E5D2C3B7A90}']
    function Capabilities: TStorageCapabilities;
    function Refuse(const AKey: string): string;
    function Exists(const AKey: string): Boolean;
    function SizeOf(const AKey: string; out ASize: Int64;
      out AError: string): Boolean;
    function ReadAll(const AKey: string; out AData: string;
      out AError: string): Boolean;
    function OpenBlob(const AKey: string): TBlob;
    function OpenWrite(const AKey: string; AMode: Cardinal): TBlobWriter;
    function WriteAll(const AKey, AData: string; AMode: Cardinal;
      out AError: string): Boolean;
    function Delete(const AKey: string; out AError: string): Boolean;
    function Rename(const AFrom, ATo: string; out AError: string): Boolean;
    function EnsureDirectory(const AKey: string; out AError: string): Boolean;
    function Append(const AKey, AData: string; out AError: string): Boolean;
  end;

  { OPTIONAL CAPABILITIES - asked for with Supports(IStorageList, L). Every
    interface here carries a GUID: FPC refuses Supports on one without it. }
  IStorageList = interface
    ['{C4E7A2B3-1D58-4A69-9F03-7B2E6D1C8A44}']
    function List(const APrefix: string; out AKeys: TStringArray;
      out AError: string): Boolean;
    function Glob(const APattern: string; out AKeys: TStringArray;
      out AError: string): Boolean;
  end;

  IStorageMeta = interface
    ['{D9A1F5C7-3E42-4B8D-A61C-5F0B2E7D9C31}']
    function Stat(const AKey: string; out AMeta: TStorageMeta;
      out AError: string): Boolean;
  end;

  { EXACT-KEY LOCKING ONLY. Not a directory lock, not a prefix lock. }
  IStorageLock = interface
    ['{E2B8C6D4-7A19-4F35-8C02-9D4E1B6A7F58}']
    function Acquire(const AKey: string; AWaitMs: Integer;
      out AError: string): Boolean;
    procedure Release(const AKey: string);
  end;

  { RESERVED - tabled. Named now so the capability enum does not churn later. }
  IStorageSearch = interface
    ['{F5C3D9E1-6B27-4A84-9E15-2C7D0F3B8A62}']
    function Search(const AQuery: string; out AHits: TStringArray;
      out AError: string): Boolean;
  end;

const
  StorageMaxReadBytes = 8 * 1024 * 1024;
  StorageDefaultMode = &644;

{ THE DRIVERS (decision 18). A factory function returns the interface, so the
  caller never holds - and therefore never frees - the concrete class. }
function LocalStorage(const ARoot: TStorageRoot): IStorage;
function SqliteStorage(const APath: string): IStorage;

{ THE KEY RULE, available without a driver so a caller can ask why a key was
  refused without doing any I/O. '' when accepted. }
function StorageRefuseKey(const AKey: string): string;

implementation

const
  LocalCapabilities: TStorageCapabilities = [
    scRead, scWrite, scStreamWrite, scList, scGlob, scMetadata,
    scDirectories, scRename, scAtomicRename, scAtomicWrite, scAppend, scLock];

{ ---- the key rule ---- }

{ Insertion sort: TStringArray is a dynamic array and has no Sort method. }
procedure SortKeys(var AKeys: TStringArray);
var
  I, J: Integer;
  T: string;
begin
  for I := 1 to Length(AKeys) - 1 do
  begin
    T := AKeys[I];
    J := I - 1;
    while (J >= 0) and (AKeys[J] > T) do
    begin
      AKeys[J + 1] := AKeys[J];
      Dec(J);
    end;
    AKeys[J + 1] := T;
  end;
end;

function StorageRefuseKey(const AKey: string): string;
var
  I: Integer;
  Seg: string;
begin
  if AKey = '' then
    Exit('key is empty');
  if AKey[1] = '/' then
    Exit('key must be relative: ' + AKey);
  if Pos(#0, AKey) > 0 then
    Exit('key contains a NUL byte: ' + Copy(AKey, 1, Pos(#0, AKey) - 1));
  Seg := '';
  for I := 1 to Length(AKey) do
  begin
    if AKey[I] = '/' then
    begin
      if Seg = '..' then
        Exit('key may not contain "..": ' + AKey);
      if (Seg = '.') or (Seg = '') then
        Exit('key may not contain an empty or "." segment: ' + AKey);
      Seg := '';
    end
    else
      Seg := Seg + AKey[I];
  end;
  if Seg = '..' then
    Exit('key may not contain "..": ' + AKey);
  if (Seg = '.') or (Seg = '') then
    Exit('key may not contain an empty or "." segment: ' + AKey);
  Result := '';
end;

function WithinRoot(const ARoot, APath: string): Boolean;
begin
  Result := (Length(APath) > Length(ARoot)) and
    (Copy(APath, 1, Length(ARoot)) = ARoot) and
    (APath[Length(ARoot) + 1] = '/');
end;

{ Collapse `//` and resolve `..` inside a path we did not build (a symlink's
  target). Pure string work: no filesystem access. }
function NormalizePath(const APath: string): string;
var
  Parts: TStringArray;
  Stack: array of string;
  I, N: Integer;
begin
  Parts := APath.Split(['/']);
  SetLength(Stack, Length(Parts));
  N := 0;
  for I := 0 to Length(Parts) - 1 do
  begin
    if (Parts[I] = '') or (Parts[I] = '.') then
      Continue;
    if Parts[I] = '..' then
    begin
      if N > 0 then
        Dec(N);
      Continue;
    end;
    Stack[N] := Parts[I];
    Inc(N);
  end;
  if N = 0 then
    Exit('/');
  Result := '';
  for I := 0 to N - 1 do
    Result := Result + '/' + Stack[I];
end;

{ Resolve AKey under ARoot, refusing a symlink that leaves the root. Returns
  the resolved absolute path. }
function ResolveLocal(const ARoot, AKey: string;
  out APath, AError: string): Boolean;
var
  Parts: TStringArray;
  I: Integer;
  Cur, Next, Target, Link: string;
  St: Stat;
  N: cint;
  Buf: array[0..1023] of Char;
begin
  Result := False;
  APath := '';
  AError := '';
  Parts := AKey.Split(['/']);
  Cur := ARoot;
  for I := 0 to Length(Parts) - 1 do
  begin
    if Parts[I] = '' then
      Continue;
    Next := Cur + '/' + Parts[I];
    if fpLStat(Next, St) = 0 then
    begin
      if fpS_ISLNK(St.st_mode) then
      begin
        N := fpReadLink(PAnsiChar(Next), @Buf[0], SizeOf(Buf) - 1);
        if N < 0 then
        begin
          AError := 'cannot resolve symlink: ' + AKey;
          Exit;
        end;
        Buf[N] := #0;
        Link := string(PChar(@Buf[0]));
        if (Length(Link) > 0) and (Link[1] = '/') then
          Target := Link
        else
          Target := Cur + '/' + Link;
        Target := NormalizePath(Target);
        if not WithinRoot(ARoot, Target) then
        begin
          AError := 'path leaves the root: ' + AKey;
          Exit;
        end;
        Cur := Target;
        Continue;
      end;
    end;
    Cur := Next;
  end;
  APath := Cur;
  Result := True;
end;

function ErrNoFile(const AKey: string): string;
begin
  Result := 'no file: ' + AKey;
end;

{ The mode for a write: an existing key keeps its mode (decision 21); a new one
  gets AMode, or StorageDefaultMode when AMode = 0. }
function EffectiveMode(const APath: string; AMode: Cardinal): Cardinal;
var
  St: Stat;
begin
  if fpStat(APath, St) = 0 then
    Exit(St.st_mode and &777);
  if AMode = 0 then
    Result := StorageDefaultMode
  else
    Result := AMode;
end;

{ ---- TBlob's base half ---- }

function TBlob.AsProduce: TBlobProduce;
begin
  Result := Produce;
end;

function TBlob.Size(out ALength: Int64): Boolean;
begin
  ALength := 0;
  Result := False;
end;

function TBlob.Produce(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBlobState;
begin
  AWritten := 0;
  Result := sbError;
end;

function TBlob.Error: string;
begin
  Result := '';
end;

procedure TBlob.Close;
begin
  { Nothing to release in the base. }
end;

{ ---- TBlobWriter's base half: every driver overrides all three ---- }

function TBlobWriter.Write(const ABuf: PByte; ALen: Integer;
  out AError: string): Boolean;
begin
  AError := 'this writer does not implement Write';
  Result := False;
end;

function TBlobWriter.Commit(out AError: string): Boolean;
begin
  AError := 'this writer does not implement Commit';
  Result := False;
end;

procedure TBlobWriter.Abort;
begin
  { Nothing to discard in the base. }
end;

function TBlob.Materialize(out AData: string; out AError: string): Boolean;
var
  Chunk: array[0..16383] of Byte;
  N: Integer;
  St: TBlobState;
  Buf: string;
  Used, Cap: Integer;
  Total: Int64;
begin
  Result := False;
  AData := '';
  AError := '';
  { THE CAP, before a byte is read: the blob's own size when the driver knows
    it, else accumulated as we go (decision 5). }
  if Size(Total) and (Total > StorageMaxReadBytes) then
  begin
    AError := 'blob is ' + IntToStr(Total) + ' bytes, over the ' +
      IntToStr(StorageMaxReadBytes) + ' byte read limit';
    Exit;
  end;
  Buf := '';
  SetLength(Buf, 0);
  Used := 0;
  Cap := 0;
  repeat
    St := Produce(@Chunk[0], SizeOf(Chunk), N);
    if St = sbError then
    begin
      AError := Error;
      Exit;
    end;
    if N > 0 then
    begin
      if Int64(Used) + N > StorageMaxReadBytes then
      begin
        AError := 'blob is over the ' + IntToStr(StorageMaxReadBytes) +
          ' byte read limit';
        Exit;
      end;
      if Used + N > Cap then
      begin
        Cap := Cap * 2;
        if Cap < Used + N then
          Cap := Used + N;
        if Cap < 4096 then
          Cap := 4096;
        SetLength(Buf, Cap);
      end;
      Move(Chunk[0], Buf[Used + 1], N);
      Inc(Used, N);
    end;
  until St <> sbMore;
  SetLength(Buf, Used);
  AData := Buf;
  Result := True;
end;

{ ---- the local blob ---- }

type
  TLocalBlob = class(TBlob)
  private
    FPath: string;
    FKey: string;
    FFd: cint;
    FTotal: Int64;
    FLeft: Int64;
    FKnown: Boolean;
    FError: string;
  public
    constructor Create(const AKey, APath: string);
    destructor Destroy; override;
    function Size(out ALength: Int64): Boolean; override;
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBlobState; override;
    function Error: string; override;
    procedure Close; override;
  end;

constructor TLocalBlob.Create(const AKey, APath: string);
begin
  inherited Create;
  FKey := AKey;
  FPath := APath;
  FFd := -1;
  FTotal := 0;
  FLeft := 0;
  FKnown := False;
  FError := '';
end;

destructor TLocalBlob.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TLocalBlob.Close;
begin
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
end;

function TLocalBlob.Error: string;
begin
  Result := FError;
end;

function TLocalBlob.Size(out ALength: Int64): Boolean;
var
  St: Stat;
begin
  ALength := FTotal;
  Result := FKnown;
  if not FKnown then
  begin
    if fpStat(FPath, St) = 0 then
    begin
      FTotal := St.st_size;
      FKnown := True;
      ALength := FTotal;
      Result := True;
    end;
  end;
end;

function TLocalBlob.Produce(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBlobState;
var
  St: Stat;
  N: cint;
begin
  AWritten := 0;
  if FFd < 0 then
  begin
    if FError <> '' then
      Exit(sbError);
    FFd := fpOpen(FPath, O_RDONLY);
    if FFd < 0 then
    begin
      { A missing key is only discovered here, by contract (decision 20). }
      FError := ErrNoFile(FKey);
      Exit(sbError);
    end;
    if fpFStat(FFd, St) = 0 then
    begin
      FTotal := St.st_size;
      FLeft := FTotal;
      FKnown := True;
    end;
    if FLeft <= 0 then
    begin
      fpClose(FFd);
      FFd := -1;
      Exit(sbDone);
    end;
  end;
  if FLeft <= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
    Exit(sbDone);
  end;
  if AMax <= 0 then
    Exit(sbMore);
  if Int64(AMax) > FLeft then
    N := Integer(FLeft)
  else
    N := AMax;
  N := fpRead(FFd, ABuf^, N);
  if N < 0 then
  begin
    FError := 'read failed: ' + FKey;
    fpClose(FFd);
    FFd := -1;
    Exit(sbError);
  end;
  if N = 0 then
  begin
    { EOF before the declared length: the file shrank. }
    FError := 'unexpected end of file: ' + FKey;
    fpClose(FFd);
    FFd := -1;
    Exit(sbError);
  end;
  Dec(FLeft, N);
  AWritten := N;
  if FLeft > 0 then
    Result := sbMore
  else
  begin
    fpClose(FFd);
    FFd := -1;
    Result := sbDone;
  end;
end;

{ ---- the local writer ---- }

type
  TLocalWriter = class(TBlobWriter)
  private
    FDest: string;
    FTemp: string;
    FFd: cint;
    FKey: string;
    FDone: Boolean;
  public
    constructor Create(const AKey, ADest, ATemp: string; AMode: Cardinal);
    destructor Destroy; override;
    function Write(const ABuf: PByte; ALen: Integer;
      out AError: string): Boolean; override;
    function Commit(out AError: string): Boolean; override;
    procedure Abort; override;
  end;

constructor TLocalWriter.Create(const AKey, ADest, ATemp: string;
  AMode: Cardinal);
begin
  inherited Create;
  FKey := AKey;
  FDest := ADest;
  FTemp := ATemp;
  FDone := False;
  FFd := fpOpen(FTemp, O_WRONLY or O_CREAT or O_TRUNC, AMode);
end;

destructor TLocalWriter.Destroy;
begin
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
  if not FDone then
    fpUnlink(FTemp);
  inherited Destroy;
end;

function TLocalWriter.Write(const ABuf: PByte; ALen: Integer;
  out AError: string): Boolean;
var
  Off, N: Integer;
begin
  AError := '';
  if FDone then
  begin
    AError := 'writer is already finished: ' + FKey;
    Exit(False);
  end;
  if FFd < 0 then
  begin
    AError := 'cannot open for write: ' + FKey;
    Exit(False);
  end;
  Off := 0;
  while Off < ALen do
  begin
    N := fpWrite(FFd, (ABuf + Off)^, ALen - Off);
    if N <= 0 then
    begin
      AError := 'write failed: ' + FKey;
      Exit(False);
    end;
    Inc(Off, N);
  end;
  Result := True;
end;

function TLocalWriter.Commit(out AError: string): Boolean;
begin
  AError := '';
  if FDone then
  begin
    AError := 'writer is already finished: ' + FKey;
    Exit(False);
  end;
  if FFd >= 0 then
  begin
    if fpClose(FFd) <> 0 then
    begin
      FFd := -1;
      fpUnlink(FTemp);
      FDone := True;
      AError := 'close failed: ' + FKey;
      Exit(False);
    end;
    FFd := -1;
  end;
  if fpRename(FTemp, FDest) <> 0 then
  begin
    fpUnlink(FTemp);
    FDone := True;
    AError := 'rename failed: ' + FKey;
    Exit(False);
  end;
  FDone := True;
  Result := True;
end;

procedure TLocalWriter.Abort;
begin
  if FDone then
    Exit;
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
  fpUnlink(FTemp);
  FDone := True;
end;

{ ---- the local driver ---- }

type
  TLocalStorage = class(TInterfacedObject, IStorage, IStorageList,
    IStorageMeta, IStorageLock)
  private
    FRoot: string;
    FLocks: TStringList;
    FTempSeq: Integer;
    function ResolveKey(const AKey: string;
      out APath, AError: string): Boolean;
    function TempPath(const ADest: string): string;
  public
    constructor Create(const ARoot: TStorageRoot);
    destructor Destroy; override;
    { IStorage }
    function Capabilities: TStorageCapabilities;
    function Refuse(const AKey: string): string;
    function Exists(const AKey: string): Boolean;
    function SizeOf(const AKey: string; out ASize: Int64;
      out AError: string): Boolean;
    function ReadAll(const AKey: string; out AData: string;
      out AError: string): Boolean;
    function OpenBlob(const AKey: string): TBlob;
    function OpenWrite(const AKey: string; AMode: Cardinal): TBlobWriter;
    function WriteAll(const AKey, AData: string; AMode: Cardinal;
      out AError: string): Boolean;
    function Delete(const AKey: string; out AError: string): Boolean;
    function Rename(const AFrom, ATo: string; out AError: string): Boolean;
    function EnsureDirectory(const AKey: string; out AError: string): Boolean;
    function Append(const AKey, AData: string; out AError: string): Boolean;
    { IStorageList }
    function List(const APrefix: string; out AKeys: TStringArray;
      out AError: string): Boolean;
    function Glob(const APattern: string; out AKeys: TStringArray;
      out AError: string): Boolean;
    { IStorageMeta }
    function Stat(const AKey: string; out AMeta: TStorageMeta;
      out AError: string): Boolean;
    { IStorageLock }
    function Acquire(const AKey: string; AWaitMs: Integer;
      out AError: string): Boolean;
    procedure Release(const AKey: string);
  end;

constructor TLocalStorage.Create(const ARoot: TStorageRoot);
begin
  inherited Create;
  if (ARoot.Path = '') and (not ARoot.AllowNoRoot) then
    raise EStorageError.Create('LocalStorage: a root is required');
  FRoot := ARoot.Path;
  if (Length(FRoot) > 0) and (FRoot[Length(FRoot)] = '/') then
    FRoot := Copy(FRoot, 1, Length(FRoot) - 1);
  FLocks := TStringList.Create;
  FLocks.CaseSensitive := True;
  FLocks.Sorted := True;
  FTempSeq := 0;
end;

destructor TLocalStorage.Destroy;
begin
  FLocks.Free;
  inherited Destroy;
end;

function TLocalStorage.Refuse(const AKey: string): string;
begin
  Result := StorageRefuseKey(AKey);
end;

function TLocalStorage.ResolveKey(const AKey: string;
  out APath, AError: string): Boolean;
begin
  Result := False;
  APath := '';
  AError := StorageRefuseKey(AKey);
  if AError <> '' then
    Exit;
  if FRoot = '' then
  begin
    APath := AKey;
    Exit(True);
  end;
  Result := ResolveLocal(FRoot, AKey, APath, AError);
end;

function TLocalStorage.TempPath(const ADest: string): string;
begin
  Inc(FTempSeq);
  Result := ADest + '.tmp.' + IntToStr(GetProcessID) + '.' + IntToStr(FTempSeq);
end;

function TLocalStorage.Capabilities: TStorageCapabilities;
begin
  Result := LocalCapabilities;
end;

function TLocalStorage.Exists(const AKey: string): Boolean;
var
  Path, Err: string;
  St: Stat;
begin
  if not ResolveKey(AKey, Path, Err) then
    Exit(False);
  Result := fpStat(Path, St) = 0;
end;

function TLocalStorage.SizeOf(const AKey: string; out ASize: Int64;
  out AError: string): Boolean;
var
  Path: string;
  St: Stat;
begin
  ASize := 0;
  AError := '';
  if not ResolveKey(AKey, Path, AError) then
    Exit(False);
  if fpStat(Path, St) <> 0 then
  begin
    AError := ErrNoFile(AKey);
    Exit(False);
  end;
  ASize := St.st_size;
  Result := True;
end;

function TLocalStorage.ReadAll(const AKey: string; out AData: string;
  out AError: string): Boolean;
var
  Path: string;
  B: TBlob;
begin
  Result := False;
  AData := '';
  AError := '';
  if not ResolveKey(AKey, Path, AError) then
    Exit;
  B := TLocalBlob.Create(AKey, Path);
  try
    Result := B.Materialize(AData, AError);
  finally
    B.Free;
  end;
end;

function TLocalStorage.OpenBlob(const AKey: string): TBlob;
var
  Path, Err: string;
begin
  Result := nil;
  if Refuse(AKey) <> '' then
    Exit;
  if not ResolveKey(AKey, Path, Err) then
    Exit;
  Result := TLocalBlob.Create(AKey, Path);
end;

function TLocalStorage.OpenWrite(const AKey: string;
  AMode: Cardinal): TBlobWriter;
var
  Path, Err: string;
  Mode: Cardinal;
begin
  Result := nil;
  if not ResolveKey(AKey, Path, Err) then
    Exit;
  Mode := EffectiveMode(Path, AMode);
  Result := TLocalWriter.Create(AKey, Path, TempPath(Path), Mode);
end;

function TLocalStorage.WriteAll(const AKey, AData: string; AMode: Cardinal;
  out AError: string): Boolean;
var
  W: TBlobWriter;
begin
  Result := False;
  AError := '';
  W := OpenWrite(AKey, AMode);
  if W = nil then
  begin
    AError := Refuse(AKey);
    if AError = '' then
      AError := 'cannot write: ' + AKey;
    Exit;
  end;
  try
    if Length(AData) > 0 then
      if not W.Write(PByte(@AData[1]), Length(AData), AError) then
        Exit;
    Result := W.Commit(AError);
  finally
    W.Free;
  end;
end;

function TLocalStorage.Delete(const AKey: string; out AError: string): Boolean;
var
  Path: string;
  St: Stat;
begin
  Result := False;
  AError := '';
  if not ResolveKey(AKey, Path, AError) then
    Exit;
  if fpLStat(Path, St) <> 0 then
  begin
    AError := ErrNoFile(AKey);
    Exit;
  end;
  if fpUnlink(Path) <> 0 then
  begin
    AError := 'delete failed: ' + AKey;
    Exit;
  end;
  Result := True;
end;

function TLocalStorage.Rename(const AFrom, ATo: string;
  out AError: string): Boolean;
var
  PFrom, PTo: string;
begin
  Result := False;
  AError := '';
  if not ResolveKey(AFrom, PFrom, AError) then
    Exit;
  if not ResolveKey(ATo, PTo, AError) then
    Exit;
  if fpRename(PFrom, PTo) <> 0 then
  begin
    AError := 'rename failed: ' + AFrom + ' -> ' + ATo;
    Exit;
  end;
  Result := True;
end;

function TLocalStorage.EnsureDirectory(const AKey: string;
  out AError: string): Boolean;
var
  Path: string;
begin
  Result := False;
  AError := '';
  if not ResolveKey(AKey, Path, AError) then
    Exit;
  if DirectoryExists(Path) then
    Exit(True);
  if not ForceDirectories(Path) then
  begin
    AError := 'cannot create directory: ' + AKey;
    Exit;
  end;
  Result := True;
end;

function TLocalStorage.Append(const AKey, AData: string;
  out AError: string): Boolean;
var
  Path: string;
  Fd: cint;
  Off, N, Len: Integer;
  Mode: Cardinal;
begin
  Result := False;
  AError := '';
  if not ResolveKey(AKey, Path, AError) then
    Exit;
  Mode := EffectiveMode(Path, 0);
  Fd := fpOpen(Path, O_WRONLY or O_CREAT or O_APPEND, Mode);
  if Fd < 0 then
  begin
    AError := 'cannot append: ' + AKey;
    Exit;
  end;
  try
    Len := Length(AData);
    Off := 0;
    while Off < Len do
    begin
      N := fpWrite(Fd, PByte(@AData[1])[Off], Len - Off);
      if N <= 0 then
      begin
        AError := 'append failed: ' + AKey;
        Exit;
      end;
      Inc(Off, N);
    end;
    Result := True;
  finally
    fpClose(Fd);
  end;
end;

function TLocalStorage.List(const APrefix: string; out AKeys: TStringArray;
  out AError: string): Boolean;
var
  Path: string;
  R: TSearchRec;
begin
  Result := False;
  AKeys := nil;
  AError := '';
  if not ResolveKey(APrefix, Path, AError) then
    Exit;
  if not DirectoryExists(Path) then
  begin
    AError := 'not a directory: ' + APrefix;
    Exit;
  end;
  SetLength(AKeys, 0);
  if FindFirst(Path + '/*', faAnyFile, R) = 0 then
  begin
    try
      repeat
        if (R.Name <> '.') and (R.Name <> '..') then
        begin
          SetLength(AKeys, Length(AKeys) + 1);
          AKeys[Length(AKeys) - 1] := R.Name;
        end;
      until FindNext(R) <> 0;
    finally
      FindClose(R);
    end;
  end;
  SortKeys(AKeys);
  Result := True;
end;

{ A small bounded glob: '*' matches any run, '?' one byte. No brackets - the
  pattern language is the driver's, bounded and documented. }
function GlobMatch(const APattern, AText: string;
  APos, TPos: Integer): Boolean;
begin
  while (APos <= Length(APattern)) and (TPos <= Length(AText)) do
  begin
    if APattern[APos] = '*' then
    begin
      while (APos <= Length(APattern)) and (APattern[APos] = '*') do
        Inc(APos);
      if APos > Length(APattern) then
        Exit(True);
      while TPos <= Length(AText) do
      begin
        if GlobMatch(APattern, AText, APos, TPos) then
          Exit(True);
        Inc(TPos);
      end;
      Exit(False);
    end;
    if APattern[APos] = '?' then
    begin
      Inc(APos);
      Inc(TPos);
      Continue;
    end;
    if APattern[APos] <> AText[TPos] then
      Exit(False);
    Inc(APos);
    Inc(TPos);
  end;
  while (APos <= Length(APattern)) and (APattern[APos] = '*') do
    Inc(APos);
  Result := (APos > Length(APattern)) and (TPos > Length(AText));
end;

{ Collect every file key under ADir, prefixed by APrefix. }
procedure CollectKeys(const ADir, APrefix: string; var AKeys: TStringArray);
var
  R: TSearchRec;
  ChildKey: string;
begin
  if FindFirst(ADir + '/*', faAnyFile, R) <> 0 then
    Exit;
  try
    repeat
      if (R.Name = '.') or (R.Name = '..') then
        Continue;
      if APrefix = '' then
        ChildKey := R.Name
      else
        ChildKey := APrefix + '/' + R.Name;
      if (R.Attr and faDirectory) <> 0 then
        CollectKeys(ADir + '/' + R.Name, ChildKey, AKeys)
      else
      begin
        SetLength(AKeys, Length(AKeys) + 1);
        AKeys[Length(AKeys) - 1] := ChildKey;
      end;
    until FindNext(R) <> 0;
  finally
    FindClose(R);
  end;
end;

function TLocalStorage.Glob(const APattern: string; out AKeys: TStringArray;
  out AError: string): Boolean;
var
  All: TStringArray;
  Base: string;
  I: Integer;
begin
  Result := False;
  AKeys := nil;
  AError := StorageRefuseKey(APattern);
  if AError <> '' then
    Exit;
  SetLength(All, 0);
  if FRoot <> '' then
    Base := FRoot
  else
    Base := '.';
  CollectKeys(Base, '', All);
  for I := 0 to Length(All) - 1 do
    if GlobMatch(APattern, All[I], 1, 1) then
    begin
      SetLength(AKeys, Length(AKeys) + 1);
      AKeys[Length(AKeys) - 1] := All[I];
    end;
  SortKeys(AKeys);
  Result := True;
end;

function TLocalStorage.Stat(const AKey: string; out AMeta: TStorageMeta;
  out AError: string): Boolean;
var
  Path: string;
  St: BaseUnix.Stat;
begin
  Result := False;
  AMeta := Default(TStorageMeta);
  AError := '';
  if not ResolveKey(AKey, Path, AError) then
    Exit;
  if fpStat(Path, St) <> 0 then
  begin
    AError := ErrNoFile(AKey);
    Exit;
  end;
  AMeta.Size := St.st_size;
  AMeta.MtimeMs := Int64(St.st_mtime) * 1000;
  AMeta.Mode := St.st_mode and &777;
  { The local filesystem stores no MIME, and we do not guess one (decision 22). }
  AMeta.ContentType := '';
  AMeta.ETag := '';
  Result := True;
end;

function TLocalStorage.Acquire(const AKey: string; AWaitMs: Integer;
  out AError: string): Boolean;
begin
  Result := False;
  AError := '';
  if Refuse(AKey) <> '' then
  begin
    AError := Refuse(AKey);
    Exit;
  end;
  if AWaitMs > 0 then
  begin
    AError := 'an in-process key lock cannot wait: ' + AKey;
    Exit;
  end;
  if FLocks.IndexOf(AKey) >= 0 then
  begin
    AError := 'key is already locked: ' + AKey;
    Exit;
  end;
  FLocks.Add(AKey);
  Result := True;
end;

procedure TLocalStorage.Release(const AKey: string);
var
  I: Integer;
begin
  I := FLocks.IndexOf(AKey);
  if I >= 0 then
    FLocks.Delete(I);
end;

{ ---- the factories ---- }

function LocalStorage(const ARoot: TStorageRoot): IStorage;
begin
  Result := TLocalStorage.Create(ARoot);
end;

function SqliteStorage(const APath: string): IStorage;
begin
  { Phase 4 of the TODO: the SQLite driver. Refused by name rather than a nil
    a caller would crash on. }
  Result := nil;
  raise EStorageError.Create('SqliteStorage is not implemented yet: ' + APath);
end;

end.
