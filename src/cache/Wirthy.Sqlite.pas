unit Wirthy.Sqlite;
{ A DIRECT BINDING to the vendored SQLite 3, and nothing more.

  WHY A BINDING AND NOT A WRAPPER. Cache_v1.SPEC decision 17: disk mode links a
  VENDORED amalgamation (scripts/fetch-sqlite.sh, pinned + checksummed), compiled
  to a static archive, and declares the functions it uses as `external 'sqlite3'`.
  No SQLDB, no dlopen, no runtime .so - so the version of SQLite, the WAL
  behaviour and the on-disk format are the ones we pinned.

  THE LINK LINE IS TWO FLAGS, and both are needed: -Fl<dir> so `external
  'sqlite3'` resolves against our archive rather than the host's, and
  -k<dir>/libsqlite3.a to actually link it.

  WHY IT LIVES IN src/cache: the one-way rule (docs/guidelines/architecture.md)
  says a library may use only the ones ABOVE it. The cache is index 9 and
  storage/database are below it, so a binding the cache and the queue both need
  belongs here. The queue (index 10) may then use it.

  WHAT IS DECLARED IS WHAT IS USED: the eighteen functions below are the disk
  store's minimum - open/close, prepare/bind/step/column, exec, the error text
  and the two counters. A function nobody calls is a function nobody tests. }

{$mode delphi}{$H+}

interface

uses
  ctypes;

type
  Psqlite3 = Pointer;
  PPsqlite3 = ^Psqlite3;
  Psqlite3_stmt = Pointer;
  PPsqlite3_stmt = ^Psqlite3_stmt;
  sqlite3_int64 = Int64;

const
  SQLITE_OK = 0;
  SQLITE_ROW = 100;
  SQLITE_DONE = 101;

  SQLITE_OPEN_READWRITE = $00000002;
  SQLITE_OPEN_CREATE = $00000004;
  SQLITE_OPEN_FULLMUTEX = $00010000;

  { sqlite3_column_type results }
  SQLITE_INTEGER = 1;
  SQLITE_FLOAT = 2;
  SQLITE_TEXT = 3;
  SQLITE_BLOB = 4;
  SQLITE_NULL = 5;

{ THE DESTRUCTOR SENTINEL. SQLITE_TRANSIENT is (void*)-1: pass it to make
  SQLite COPY the bound bytes, so the caller's buffer may die after the bind. }
function SQLiteTransient: Pointer;

function sqlite3_open(filename: PAnsiChar; ppDb: PPsqlite3): cint;
  cdecl; external 'sqlite3';
function sqlite3_close(db: Psqlite3): cint; cdecl; external 'sqlite3';
function sqlite3_errmsg(db: Psqlite3): PAnsiChar; cdecl; external 'sqlite3';
function sqlite3_exec(db: Psqlite3; sql: PAnsiChar; callback: Pointer;
  arg: Pointer; errmsg: PPAnsiChar): cint; cdecl; external 'sqlite3';
procedure sqlite3_free(p: Pointer); cdecl; external 'sqlite3';
function sqlite3_prepare_v2(db: Psqlite3; sql: PAnsiChar; nByte: cint;
  ppStmt: PPsqlite3_stmt; pzTail: PPAnsiChar): cint; cdecl; external 'sqlite3';
function sqlite3_finalize(stmt: Psqlite3_stmt): cint; cdecl; external 'sqlite3';
function sqlite3_step(stmt: Psqlite3_stmt): cint; cdecl; external 'sqlite3';
function sqlite3_reset(stmt: Psqlite3_stmt): cint; cdecl; external 'sqlite3';
{ Reset every binding to NULL. A reused statement keeps its old bindings
  otherwise, so a cache MUST clear them between uses. }
function sqlite3_clear_bindings(stmt: Psqlite3_stmt): cint;
  cdecl; external 'sqlite3';
function sqlite3_bind_text(stmt: Psqlite3_stmt; idx: cint; value: PAnsiChar;
  n: cint; destructor_: Pointer): cint; cdecl; external 'sqlite3';
function sqlite3_bind_blob(stmt: Psqlite3_stmt; idx: cint; value: Pointer;
  n: cint; destructor_: Pointer): cint; cdecl; external 'sqlite3';
function sqlite3_bind_int64(stmt: Psqlite3_stmt; idx: cint;
  value: sqlite3_int64): cint; cdecl; external 'sqlite3';
function sqlite3_bind_null(stmt: Psqlite3_stmt; idx: cint): cint;
  cdecl; external 'sqlite3';
function sqlite3_column_blob(stmt: Psqlite3_stmt; idx: cint): Pointer;
  cdecl; external 'sqlite3';
function sqlite3_column_bytes(stmt: Psqlite3_stmt; idx: cint): cint;
  cdecl; external 'sqlite3';
function sqlite3_column_type(stmt: Psqlite3_stmt; idx: cint): cint;
  cdecl; external 'sqlite3';
function sqlite3_column_int64(stmt: Psqlite3_stmt; idx: cint): sqlite3_int64;
  cdecl; external 'sqlite3';
function sqlite3_busy_timeout(db: Psqlite3; ms: cint): cint;
  cdecl; external 'sqlite3';
function sqlite3_libversion: PAnsiChar; cdecl; external 'sqlite3';
function sqlite3_changes(db: Psqlite3): cint; cdecl; external 'sqlite3';
{ The rowid of the row the last INSERT made. The queue needs it to report the
  id a producer's job was given, without a second query. }
function sqlite3_last_insert_rowid(db: Psqlite3): sqlite3_int64;
  cdecl; external 'sqlite3';

{ THE LINK. The external 'sqlite3' declarations make FPC emit -lsqlite3, so the
  archive is found through -Fl<dir> (wirthy.mk adds it when deps/sqlite3
  exists). The linklib directives below pull the archive itself into the link,
  the same way NetTls does for mbedTLS, and for the same reason: a bare -k
  before the object file leaves the archive member unpulled.

  libc is REQUIRED, not decoration: SQLite's archive calls memcpy, memset,
  strlen and strcmp, and FPC does not pull libc on its own when those are the
  only things asking for it. pthread is referenced because the amalgamation is
  compiled with SQLITE_THREADSAFE=1 (scripts/fetch-sqlite.sh). Order matters:
  libc after its consumer. libm too: SQLite calls log(). }
{$linklib sqlite3}
{$linklib c}
{$linklib m}
{$linklib pthread}

implementation

function SQLiteTransient: Pointer;
begin
  Result := Pointer(-1);
end;

end.
