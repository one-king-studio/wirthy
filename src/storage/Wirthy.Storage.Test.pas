unit Wirthy.Storage.Test;
{ Storage v2 — the local driver against the SPEC's contract.

  HERMETIC: every test makes its own root under the system temp directory and
  removes it in TearDown. The root is the whole attack surface (v1 decisions
  1-3), so the path tests come first. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Wirthy.Storage;

type
  TStorageTest = class(TTestCase)
  private
    FRootPath: string;
    FS: IStorage;
    procedure RemoveTree(const APath: string);
    function MakeRoot: TStorageRoot;
    function NewDriver: IStorage;
    function AsList(const S: IStorage): IStorageList;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure AnEmptyKeyIsRefused;
    procedure AnAbsolutePathIsRefused;
    procedure ADotDotPathIsRefused;
    procedure ASymlinkLeavingTheRootIsRefused;
    procedure AFileInsideTheRootRoundTrips;
    procedure AMissingFileIsAValueNotAnException;
    procedure AWriteIsAtomic;
    procedure ModeIsSetAtCreateOnly;
    procedure AppendAddsToTheEnd;
    procedure DeleteRemovesAKeyAndReportsIt;
    procedure RenameMovesAKey;
    procedure EnsureDirectoryIsIdempotent;
    procedure TheBoundedReaderNeverExceedsMax;
    procedure ABlobReportsWhyAPullFailed;
    procedure MaterializeIsRefusedOverTheCapNamingTheLimit;
    procedure AStreamedWriteCommitsOrAborts;
    procedure ListReturnsSortedNames;
    procedure GlobMatchesKeys;
    procedure StatReportsTheContentTypeTheDriverKnows;
    procedure TheExactKeyLockIsPerKey;
    procedure CapabilitiesMatchTheDriver;
  end;

type
  TSqliteStorageTest = class(TTestCase)
  private
    FPath: string;
    FS: IStorage;
    procedure RemoveDb;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure ASqliteRoundTrip;
    procedure ASqliteGlob;
    procedure ASqliteStatMetadata;
    procedure ASqliteAbortLeavesThePriorBytes;
    procedure ASqliteAppendRoundTripsNulBytes;
    procedure ASqliteBlobReadsInChunks;
    procedure ASqliteMissingKeyIsAValue;
  end;


implementation

procedure TStorageTest.RemoveTree(const APath: string);
var
  R: TSearchRec;
  Full: string;
begin
  if FindFirst(APath + '/*', faAnyFile, R) = 0 then
  begin
    repeat
      if (R.Name <> '.') and (R.Name <> '..') then
      begin
        Full := APath + '/' + R.Name;
        if (R.Attr and faDirectory) <> 0 then
          RemoveTree(Full)
        else
          fpUnlink(Full);
      end;
    until FindNext(R) <> 0;
    FindClose(R);
  end;
  fpRmdir(APath);
end;

procedure TStorageTest.SetUp;
begin
  FRootPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-storage-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000));
  fpMkdir(FRootPath, &755);
  FS := NewDriver;
end;

procedure TStorageTest.TearDown;
begin
  FS := nil;
  RemoveTree(FRootPath);
end;

function TStorageTest.MakeRoot: TStorageRoot;
begin
  Result.Path := FRootPath;
  Result.AllowNoRoot := False;
end;

function TStorageTest.NewDriver: IStorage;
begin
  Result := LocalStorage(MakeRoot);
end;

function TStorageTest.AsList(const S: IStorage): IStorageList;
begin
  Result := nil;
  if not Supports(S, IStorageList, Result) then
    Result := nil;
end;

procedure TStorageTest.AnEmptyKeyIsRefused;
begin
  AssertTrue('an empty key is refused', FS.Refuse('') <> '');
end;

procedure TStorageTest.AnAbsolutePathIsRefused;
begin
  AssertTrue('an absolute key is refused', FS.Refuse('/etc/passwd') <> '');
end;

procedure TStorageTest.ADotDotPathIsRefused;
begin
  AssertTrue('a .. key is refused', FS.Refuse('a/../../b') <> '');
  AssertEquals('a plain key is accepted', '', FS.Refuse('a/b.txt'));
end;

procedure TStorageTest.ASymlinkLeavingTheRootIsRefused;
var
  Err, Data: string;
  Target, LinkPath: PAnsiChar;
  LinkStr: string;
begin
  LinkStr := FRootPath + '/escape';
  Target := '/etc/hosts';
  LinkPath := PAnsiChar(LinkStr);
  AssertTrue('symlink', fpSymlink(Target, LinkPath) = 0);
  AssertFalse('ReadAll refuses the symlink', FS.ReadAll('escape', Data, Err));
  AssertTrue('and names the root', Pos('root', LowerCase(Err)) > 0);
end;

procedure TStorageTest.AFileInsideTheRootRoundTrips;
var
  Err, Data: string;
begin
  AssertTrue('a directory', FS.EnsureDirectory('dir', Err));
  AssertTrue('write', FS.WriteAll('dir/a.txt', 'hello', 0, Err));
  AssertTrue('read', FS.ReadAll('dir/a.txt', Data, Err));
  AssertEquals('the bytes come back', 'hello', Data);
end;

procedure TStorageTest.AMissingFileIsAValueNotAnException;
var
  Err, Data: string;
begin
  AssertFalse('a missing file is False', FS.ReadAll('nope.txt', Data, Err));
  AssertTrue('with a reason', Err <> '');
  AssertTrue('naming the key', Pos('nope.txt', Err) > 0);
end;

procedure TStorageTest.AWriteIsAtomic;
var
  Err, Data: string;
  R: TSearchRec;
  Found: Boolean;
begin
  AssertTrue('first write', FS.WriteAll('a.txt', 'old', 0, Err));
  AssertTrue('second write', FS.WriteAll('a.txt', 'new', 0, Err));
  AssertTrue('read', FS.ReadAll('a.txt', Data, Err));
  AssertEquals('the new bytes landed', 'new', Data);
  Found := False;
  if FindFirst(FRootPath + '/*', faAnyFile, R) = 0 then
  begin
    repeat
      if Pos('.tmp.', R.Name) > 0 then
        Found := True;
    until FindNext(R) <> 0;
    FindClose(R);
  end;
  AssertFalse('no temp file survives', Found);
end;

procedure TStorageTest.ModeIsSetAtCreateOnly;
var
  Err: string;
  St: Stat;
  Mode: Cardinal;
begin
  AssertTrue('create', FS.WriteAll('m.txt', 'x', &600, Err));
  AssertEquals('fstat', 0, fpStat(FRootPath + '/m.txt', St));
  AssertEquals('the create mode is honoured', Cardinal(&600), St.st_mode and &777);
  AssertTrue('rewrite', FS.WriteAll('m.txt', 'y', &644, Err));
  AssertEquals('fstat again', 0, fpStat(FRootPath + '/m.txt', St));
  Mode := St.st_mode and &777;
  AssertEquals('the mode is unchanged by a rewrite', Cardinal(&600), Mode);
end;

procedure TStorageTest.AppendAddsToTheEnd;
var
  Err, Data: string;
begin
  AssertTrue('append creates', FS.Append('log.txt', 'one', Err));
  AssertTrue('append again', FS.Append('log.txt', 'two', Err));
  AssertTrue('read', FS.ReadAll('log.txt', Data, Err));
  AssertEquals('appended at the end', 'onetwo', Data);
end;

procedure TStorageTest.DeleteRemovesAKeyAndReportsIt;
var
  Err: string;
begin
  AssertTrue('write', FS.WriteAll('d.txt', 'x', 0, Err));
  AssertTrue('exists', FS.Exists('d.txt'));
  AssertTrue('delete', FS.Delete('d.txt', Err));
  AssertFalse('gone', FS.Exists('d.txt'));
end;

procedure TStorageTest.RenameMovesAKey;
var
  Err, Data: string;
begin
  AssertTrue('write', FS.WriteAll('r1.txt', 'body', 0, Err));
  AssertTrue('rename', FS.Rename('r1.txt', 'r2.txt', Err));
  AssertFalse('the old key is gone', FS.Exists('r1.txt'));
  AssertTrue('read the new key', FS.ReadAll('r2.txt', Data, Err));
  AssertEquals('the bytes moved', 'body', Data);
end;

procedure TStorageTest.EnsureDirectoryIsIdempotent;
var
  Err: string;
begin
  AssertTrue('first', FS.EnsureDirectory('a/b', Err));
  AssertTrue('second', FS.EnsureDirectory('a/b', Err));
  AssertTrue('write inside it', FS.WriteAll('a/b/f.txt', 'z', 0, Err));
end;

procedure TStorageTest.TheBoundedReaderNeverExceedsMax;
var
  Err, Whole, Assembled: string;
  I: Integer;
  B: TBlob;
  Buf: array[0..4095] of Byte;
  N: Integer;
  St: TBlobState;
begin
  SetLength(Whole, 64 * 1024);
  for I := 1 to Length(Whole) do
    Whole[I] := Chr(65 + (I mod 26));
  AssertTrue('write', FS.WriteAll('big.bin', Whole, 0, Err));
  B := FS.OpenBlob('big.bin');
  try
    Assembled := '';
    repeat
      St := B.Produce(@Buf[0], SizeOf(Buf), N);
      AssertTrue('never more than the buffer', N <= SizeOf(Buf));
      if N > 0 then
      begin
        SetLength(Assembled, Length(Assembled) + N);
        Move(Buf[0], Assembled[Length(Assembled) - N + 1], N);
      end;
    until St <> sbMore;
    AssertEquals('the pull ended cleanly', Ord(sbDone), Ord(St));
    AssertEquals('the bytes match', Length(Whole), Length(Assembled));
    AssertTrue('content matches', Assembled = Whole);
  finally
    B.Free;
  end;
end;

procedure TStorageTest.ABlobReportsWhyAPullFailed;
var
  B: TBlob;
  Buf: array[0..63] of Byte;
  N: Integer;
begin
  B := FS.OpenBlob('missing.bin');
  AssertTrue('a handle is returned', B <> nil);
  try
    AssertEquals('the first Produce fails', Ord(sbError), Ord(B.Produce(@Buf[0], 64, N)));
    AssertTrue('and the reason names the key', Pos('missing.bin', B.Error) > 0);
  finally
    B.Free;
  end;
end;

procedure TStorageTest.MaterializeIsRefusedOverTheCapNamingTheLimit;
var
  Err, Big: string;
  W: TBlobWriter;
  I: Integer;
  Chunk: TBytes;
begin
  SetLength(Chunk, 64 * 1024);
  FillChar(Chunk[0], Length(Chunk), 7);
  W := FS.OpenWrite('huge.bin', 0);
  AssertTrue('a writer', W <> nil);
  try
    for I := 1 to 130 do   { 130 x 64 KiB = ~8.1 MiB, over the 8 MiB cap }
      AssertTrue('write chunk', W.Write(@Chunk[0], Length(Chunk), Err));
    AssertTrue('commit', W.Commit(Err));
  finally
    W.Free;
  end;
  AssertFalse('Materialize refuses over the cap', FS.ReadAll('huge.bin', Big, Err));
  AssertTrue('and names the limit', Pos('read limit', Err) > 0);
end;

procedure TStorageTest.AStreamedWriteCommitsOrAborts;
var
  Err, Data: string;
  W: TBlobWriter;
  B: TBytes;
begin
  SetLength(B, 5);
  Move('hello'[1], B[0], 5);
  W := FS.OpenWrite('s.txt', 0);
  try
    AssertTrue('write', W.Write(@B[0], 5, Err));
    AssertTrue('commit', W.Commit(Err));
  finally
    W.Free;
  end;
  AssertTrue('read back', FS.ReadAll('s.txt', Data, Err));
  AssertEquals('the bytes', 'hello', Data);

  W := FS.OpenWrite('s.txt', 0);
  try
    Move('bye!!'[1], B[0], 5);
    AssertTrue('write', W.Write(@B[0], 5, Err));
    W.Abort;
  finally
    W.Free;
  end;
  AssertTrue('read after abort', FS.ReadAll('s.txt', Data, Err));
  AssertEquals('abort leaves the prior bytes', 'hello', Data);
end;

procedure TStorageTest.ListReturnsSortedNames;
var
  Err: string;
  Keys: TStringArray;
  L: IStorageList;
begin
  AssertTrue('a directory', FS.EnsureDirectory('d', Err));
  AssertTrue('w1', FS.WriteAll('d/b.txt', '1', 0, Err));
  AssertTrue('w2', FS.WriteAll('d/a.txt', '2', 0, Err));
  L := AsList(FS);
  AssertTrue('the driver lists', L <> nil);
  AssertTrue('list', L.List('d', Keys, Err));
  AssertEquals('two keys', 2, Length(Keys));
  { KEYS, not bare names: List(APrefix) returns AKeys, so a caller can hand one
    straight back to ReadAll. A bare name would need the prefix re-attached. }
  AssertEquals('sorted first', 'd/a.txt', Keys[0]);
  AssertEquals('sorted second', 'd/b.txt', Keys[1]);
end;

procedure TStorageTest.GlobMatchesKeys;
var
  Err: string;
  Keys: TStringArray;
  L: IStorageList;
begin
  AssertTrue('a directory', FS.EnsureDirectory('g', Err));
  AssertTrue('w1', FS.WriteAll('g/a.txt', '1', 0, Err));
  AssertTrue('w2', FS.WriteAll('g/a.bin', '2', 0, Err));
  L := AsList(FS);
  AssertTrue('the driver globs', L <> nil);
  AssertTrue('glob', L.Glob('g/*.txt', Keys, Err));
  AssertEquals('one match', 1, Length(Keys));
  AssertEquals('the txt key', 'g/a.txt', Keys[0]);
end;

procedure TStorageTest.StatReportsTheContentTypeTheDriverKnows;
var
  Err: string;
  M: TStorageMeta;
  SM: IStorageMeta;
begin
  AssertTrue('write', FS.WriteAll('page.html', '<html>', 0, Err));
  AssertTrue('the driver stats', Supports(FS, IStorageMeta, SM));
  AssertTrue('stat', SM.Stat('page.html', M, Err));
  AssertEquals('the local FS knows no MIME and guesses none', '', M.ContentType);
  AssertEquals('the size is reported', Int64(6), M.Size);
end;

procedure TStorageTest.TheExactKeyLockIsPerKey;
var
  Err: string;
  SL: IStorageLock;
begin
  AssertTrue('the driver locks', Supports(FS, IStorageLock, SL));
  AssertTrue('lock a', SL.Acquire('a', 0, Err));
  AssertTrue('a lock on b is not blocked by a', SL.Acquire('b', 0, Err));
  AssertFalse('a second lock on a is refused', SL.Acquire('a', 0, Err));
  SL.Release('a');
  AssertTrue('after release a is free', SL.Acquire('a', 0, Err));
  SL.Release('a');
  SL.Release('b');
end;

procedure TStorageTest.CapabilitiesMatchTheDriver;
var
  C: TStorageCapabilities;
begin
  C := FS.Capabilities;
  AssertTrue('reads', scRead in C);
  AssertTrue('writes', scWrite in C);
  AssertTrue('streams writes', scStreamWrite in C);
  AssertTrue('atomic write', scAtomicWrite in C);
  AssertTrue('atomic rename', scAtomicRename in C);
  AssertTrue('no compression claim', not (scCompression in C));
  AssertTrue('no search claim', not (scSearch in C));
end;

{ ==========================================================================
  THE SQLITE DRIVER: one temp file is the store, the same contract as the
  local one. The four the TODO names, plus APPEND WITH NUL BYTES - the probe
  that decided the append implementation (SQLite's `||` truncates a BLOB at its
  first NUL, so Append is a read-concat-write). }


procedure TSqliteStorageTest.SetUp;
begin
  FPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-storage-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  FS := SqliteStorage(FPath);
end;

procedure TSqliteStorageTest.RemoveDb;
begin
  if FPath = '' then
    Exit;
  DeleteFile(FPath);
  DeleteFile(FPath + '-wal');
  DeleteFile(FPath + '-shm');
  DeleteFile(FPath + '-journal');
  FPath := '';
end;

procedure TSqliteStorageTest.TearDown;
begin
  FS := nil;
  RemoveDb;
end;

procedure TSqliteStorageTest.ASqliteRoundTrip;
var
  Err, Data: string;
  Sz: Int64;
begin
  AssertTrue('write', FS.WriteAll('a.txt', 'hello', 0, Err));
  AssertTrue('exists', FS.Exists('a.txt'));
  AssertTrue('read', FS.ReadAll('a.txt', Data, Err));
  AssertEquals('the bytes come back', 'hello', Data);
  AssertTrue('size', FS.SizeOf('a.txt', Sz, Err));
  AssertEquals('the size is 5', Int64(5), Sz);
end;

procedure TSqliteStorageTest.ASqliteGlob;
var
  Err: string;
  Keys: TStringArray;
  L: IStorageList;
begin
  AssertTrue('w1', FS.WriteAll('g/a.txt', '1', 0, Err));
  AssertTrue('w2', FS.WriteAll('g/a.bin', '2', 0, Err));
  AssertTrue('the driver globs', Supports(FS, IStorageList, L));
  AssertTrue('glob', L.Glob('g/*.txt', Keys, Err));
  AssertEquals('one match', 1, Length(Keys));
  AssertEquals('the txt key', 'g/a.txt', Keys[0]);
  AssertTrue('list', L.List('g', Keys, Err));
  AssertEquals('two keys', 2, Length(Keys));
  AssertEquals('sorted first', 'g/a.bin', Keys[0]);
  AssertEquals('sorted second', 'g/a.txt', Keys[1]);
end;

procedure TSqliteStorageTest.ASqliteStatMetadata;
var
  Err: string;
  M: TStorageMeta;
  SM: IStorageMeta;
begin
  AssertTrue('write', FS.WriteAll('page.html', '<html>', 0, Err));
  AssertTrue('the driver stats', Supports(FS, IStorageMeta, SM));
  AssertTrue('stat', SM.Stat('page.html', M, Err));
  AssertEquals('the size is reported', Int64(6), M.Size);
  AssertEquals('the mode is reported', Cardinal(StorageDefaultMode), M.Mode);
  AssertEquals('no content type was stored', '', M.ContentType);
  AssertTrue('and an mtime was recorded', M.MtimeMs > 0);
end;

procedure TSqliteStorageTest.ASqliteAbortLeavesThePriorBytes;
var
  Err, Data: string;
  W: TBlobWriter;
  B: TBytes;
begin
  AssertTrue('first write', FS.WriteAll('s.txt', 'hello', 0, Err));
  SetLength(B, 5);
  Move('bye!!'[1], B[0], 5);
  W := FS.OpenWrite('s.txt', 0);
  try
    AssertTrue('write', W.Write(@B[0], 5, Err));
    W.Abort;
  finally
    W.Free;
  end;
  AssertTrue('read after abort', FS.ReadAll('s.txt', Data, Err));
  AssertEquals('abort leaves the prior bytes', 'hello', Data);

  W := FS.OpenWrite('s.txt', 0);
  try
    AssertTrue('write', W.Write(@B[0], 5, Err));
    AssertTrue('commit', W.Commit(Err));
  finally
    W.Free;
  end;
  AssertTrue('read after commit', FS.ReadAll('s.txt', Data, Err));
  AssertEquals('commit replaced the bytes', 'bye!!', Data);
end;

procedure TSqliteStorageTest.ASqliteAppendRoundTripsNulBytes;
var
  Err, Data, Chunk: string;
begin
  { FOUR BYTES INCLUDING TWO NULS: the reason Append is not `data || ?` — that
    truncated at the first NUL when it was probed. }
  Chunk := #1#0#2#0;
  AssertTrue('append 1', FS.Append('bin.dat', Chunk, Err));
  AssertTrue('append 2', FS.Append('bin.dat', Chunk, Err));
  AssertTrue('read', FS.ReadAll('bin.dat', Data, Err));
  AssertEquals('8 bytes, NULs intact', 8, Length(Data));
  AssertTrue('the same 8 bytes', Data = Chunk + Chunk);
end;

procedure TSqliteStorageTest.ASqliteBlobReadsInChunks;
var
  Err, Whole, Assembled: string;
  I: Integer;
  B: TBlob;
  Buf: array[0..99] of Byte;
  N: Integer;
  St: TBlobState;
begin
  SetLength(Whole, 1000);
  for I := 1 to Length(Whole) do
    Whole[I] := Chr(65 + (I mod 26));
  AssertTrue('write', FS.WriteAll('big.bin', Whole, 0, Err));
  B := FS.OpenBlob('big.bin');
  AssertTrue('a blob', B <> nil);
  try
    Assembled := '';
    repeat
      St := B.Produce(@Buf[0], SizeOf(Buf), N);
      AssertTrue('never more than the buffer', N <= SizeOf(Buf));
      if N > 0 then
      begin
        SetLength(Assembled, Length(Assembled) + N);
        Move(Buf[0], Assembled[Length(Assembled) - N + 1], N);
      end;
    until St <> sbMore;
    AssertEquals('the pull ended cleanly', Ord(sbDone), Ord(St));
    AssertTrue('content matches', Assembled = Whole);
  finally
    B.Free;
  end;
end;

procedure TSqliteStorageTest.ASqliteMissingKeyIsAValue;
var
  Err, Data: string;
  B: TBlob;
  Buf: array[0..63] of Byte;
  N: Integer;
begin
  AssertFalse('ReadAll of a missing key', FS.ReadAll('nope.txt', Data, Err));
  AssertTrue('with a reason naming the key', Pos('nope.txt', Err) > 0);
  B := FS.OpenBlob('nope.txt');
  AssertTrue('a handle is returned', B <> nil);
  try
    AssertEquals('the first Produce fails', Ord(sbError),
      Ord(B.Produce(@Buf[0], 64, N)));
    AssertTrue('and the reason names the key', Pos('nope.txt', B.Error) > 0);
  finally
    B.Free;
  end;
end;

initialization
  RegisterTest(TStorageTest);
  RegisterTest(TSqliteStorageTest);

end.
