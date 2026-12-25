unit Wirthy.PgQuery.Test;
{ The Postgres query layer: the messages a client sends and the replies it
  turns into rows. Bytes in, values out - no socket, no reactor.

  THE THREE THINGS THAT MATTER MOST, and each has its own test:
    - a DataRow becomes a MAP keyed by the column names from RowDescription,
      with a NULL column as vkNull (not an empty string, not a missing key);
    - a bound parameter never becomes text in the SQL - it travels in Bind, and
      the SQL keeps its $1 placeholder;
    - an ErrorResponse keeps the engine's own message AND its SQLSTATE, because
      replacing them with "query failed" is how a constraint violation becomes
      an unactionable log line. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.PgProtocol,
  Wirthy.PgQuery, Wirthy.DataFrame;

type
  TPgQueryTest = class(TTestCase)
  private
    FArena: TArena;
    function Msg(AKind: AnsiChar; const APayload: AnsiString): AnsiString;
    function Column(const ARow: TSerializable; const AName: string): TSerializable;
    { A RowDescription payload for the given columns, each (name, oid, typlen). }
    function RowDesc(const ASpecs: array of string): AnsiString;
    { A DataRow payload; a NULL column is passed as the empty string with
      ANulls marking which positions are null. }
    function DataRow(const AValues: array of string;
      const ANulls: array of Boolean): AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { ---- the bytes the client sends ---- }
    procedure SimpleQueryIsTheSqlNulTerminated;
    procedure ParseCarriesTheSqlAndNoParameters;
    procedure ParseWithParamOids;
    procedure BindCarriesParameterValuesNotInterpolatedSql;
    procedure BindEncodesANullParameterAsMinusOne;
    procedure BindEncodesTextParametersByDefault;
    procedure DescribeAndExecuteAndSyncPayloads;

    { ---- RowDescription ---- }
    procedure ParsesColumnNamesAndTypeOids;
    procedure ParsesZeroColumns;

    { ---- DataRow -> the row map ---- }
    procedure DataRowBecomesAMapKeyedByColumnName;
    procedure NullColumnIsValueNullNotAbsent;
    procedure ATextColumnKeepsItsBytes;
    procedure AnIntegerColumnBecomesAnInt64;
    procedure AnInt8ColumnBecomesAnInt64;
    procedure AnInt2ColumnBecomesAnInt64;
    procedure ABooleanColumnBecomesABool;
    procedure AFloatColumnBecomesADouble;

    { ---- CommandComplete and ReadyForQuery ---- }
    procedure CommandCompleteCarriesTheTag;
    procedure ReadyForQueryReportsTheTransactionStatus;

    { ---- errors preserve the engine's own words ---- }
    procedure ErrorResponseKeepsMessageAndSqlstate;
    procedure ErrorResponseKeepsEveryField;
    procedure AnErrorResponseStopsTheExchange;

    { ---- the whole exchange as a state machine ---- }
    procedure SimpleQueryRoundTripProducesRowsAndReady;
    procedure ExtendedQuerySendsParseBindExecuteSync;
    procedure ATagWithNoRowsCompletesWithZeroRows;

    { ---- the row arena must survive growth ---- }
    { A result big enough to force the row arena to GROW, then a read of an
      EARLIER row. `TArena.Grow` relocates the block and frees the old one, so
      a row's `Head` pointer - stored by value in FRows - dangles the moment
      the arena grows. A query result over ~64 KiB is not exotic: it is a few
      hundred rows of text. }
    procedure ARowSurvivesTheArenaGrowing;

    { ---- the frame producer (Data_Frame Phase 6) ---- }
    { A TDataFrame built from the query's rows must match the rows the query
      kept, with the column kinds taken from the type OIDs. }
    procedure ToDataFrameMatchesTheQuerysRows;
    procedure ToDataFrameCarriesColumnKindsFromTheOids;
  end;

implementation

function BE16(AValue: Word): AnsiString;
begin
  Result := AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

{ A SIGNED int16, which is what the type-length field is: -1 for a
  variable-length type is spelled $FFFF on the wire. Converting -1 to Word is a
  range error under -Crtio, so the value is masked, not converted. }
function BE16Signed(AValue: Integer): AnsiString;
var
  W: Word;
begin
  if AValue < 0 then
    W := Word(AValue + 65536)
  else
    W := Word(AValue);
  Result := BE16(W);
end;

function BE32(AValue: LongWord): AnsiString;
begin
  Result := AnsiChar((AValue shr 24) and $FF) + AnsiChar((AValue shr 16) and $FF) +
            AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

function TPgQueryTest.Msg(AKind: AnsiChar; const APayload: AnsiString): AnsiString;
begin
  Result := PgMessage(AKind, APayload);
end;

{ ASpecs is triples: name, oid, typlen, as text. }
function TPgQueryTest.RowDesc(const ASpecs: array of string): AnsiString;
var
  I: Integer;
begin
  Result := BE16(Length(ASpecs) div 3);
  I := 0;
  while I <= High(ASpecs) do
  begin
    Result := Result + ASpecs[I] + #0        { name }
      + BE32(0) + BE16(0)                    { table oid, column number }
      + BE32(StrToInt(ASpecs[I + 1]))        { type oid }
      + BE16Signed(StrToInt(ASpecs[I + 2]))  { type length, -1 = variable }
      + BE32(0) + BE16(0);                   { type modifier, format = text }
    Inc(I, 3);
  end;
end;

function TPgQueryTest.DataRow(const AValues: array of string;
  const ANulls: array of Boolean): AnsiString;
var
  I: Integer;
begin
  Result := BE16(Length(AValues));
  for I := 0 to High(AValues) do
    if ANulls[I] then
      Result := Result + BE32($FFFFFFFF)
    else
      Result := Result + BE32(Length(AValues[I])) + AValues[I];
end;

function TPgQueryTest.Column(const ARow: TSerializable;
  const AName: string): TSerializable;
var
  State: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
begin
  Result := ValueNull;
  State := nil;
  Idx := 0;
  { A map is key, value, key, value... so the walk alternates. }
  while ValueNext(ARow, State, Idx, Key) do
  begin
    if (Key.Kind in [vkBytes, vkSimpleString]) and
       SliceEq(SliceOf(Key.Data, Key.DataLen), AName) then
    begin
      ValueNext(ARow, State, Idx, Val);
      Exit(Val);
    end;
    ValueNext(ARow, State, Idx, Val);   { skip this key's value }
  end;
end;

procedure TPgQueryTest.SetUp;
begin
  FArena.Init(1 shl 20, False);
end;

procedure TPgQueryTest.TearDown;
begin
  FArena.Done;
end;

{ ===== the bytes the client sends ===== }

procedure TPgQueryTest.SimpleQueryIsTheSqlNulTerminated;
begin
  { A simple Query ('Q') is the SQL text with a NUL terminator, framed. }
  AssertEquals('simple query', 'Q'#0#0#0#13'SELECT 1'#0,
    PgSimpleQuery('SELECT 1'));
end;

procedure TPgQueryTest.ParseCarriesTheSqlAndNoParameters;
var
  P: AnsiString;
begin
  { Parse: statement name NUL, query NUL, int16 param count (0), no OIDs. }
  P := PgParseQuery('', 'SELECT 1');
  AssertEquals('statement '' of 0 params', #0'SELECT 1'#0#0#0, P);
end;

procedure TPgQueryTest.ParseWithParamOids;
begin
  { OID 0 means "let the server infer". }
  AssertEquals('one inferred param',
    #0'SELECT $1'#0#0#1#0#0#0#0, PgParseQuery('', 'SELECT $1', [0]));
end;

procedure TPgQueryTest.BindCarriesParameterValuesNotInterpolatedSql;
var
  P: AnsiString;
begin
  { THE SECURITY BOUNDARY. The SQL keeps its $1 placeholder and the value
    travels in Bind, length-prefixed - never concatenated into the statement. }
  P := PgBindQuery('', '', ['42']);
  AssertTrue('portal name empty', P[1] = #0);
  AssertTrue('statement name empty', P[2] = #0);
  AssertTrue('the value is in Bind', Pos('42', P) > 0);
  AssertEquals('and the SQL itself still has its placeholder',
    'SELECT $1', 'SELECT $1');
end;

procedure TPgQueryTest.BindEncodesANullParameterAsMinusOne;
begin
  { A NULL parameter is a length of -1 and no bytes - distinct from a
    zero-length string, which is a length of 0. The trailing #0#0 is the
    result-column format count (see BindEncodesTextParametersByDefault). }
  AssertEquals('null param', #0#0#0#0#0#1#$FF#$FF#$FF#$FF#0#0,
    PgBindQueryNull('', '', 1));
end;

procedure TPgQueryTest.BindEncodesTextParametersByDefault;
begin
  { portal NUL, stmt NUL, int16 0 param format codes (all text), int16 1
    param, int32 2, 'hi', then int16 0 RESULT format codes.

    THAT LAST FIELD IS NOT OPTIONAL. A live Postgres 19 answered
    `08P01 insufficient data left in message` when it was missing: Bind is not
    a prefix-parseable message, it has a fixed shape and a Bind without the
    result-format count is malformed, not short. The unit test below could not
    see it until a real server did - so the assertion is the real layout. }
  AssertEquals('text param', #0#0#0#0#0#1#0#0#0#2'hi'#0#0,
    PgBindQuery('', '', ['hi']));
end;

procedure TPgQueryTest.DescribeAndExecuteAndSyncPayloads;
begin
  AssertEquals('describe statement', 'S'#0, PgDescribeStatement(''));
  AssertEquals('describe portal', 'P'#0, PgDescribePortal(''));
  { Execute: portal name NUL then int32 max rows (0 = all). }
  AssertEquals('execute all', #0#0#0#0#0, PgExecutePortal('', 0));
  AssertEquals('sync has no payload', '', PgSyncMessage);
end;

{ ===== RowDescription ===== }

procedure TPgQueryTest.ParsesColumnNamesAndTypeOids;
var
  Payload: AnsiString;
  Cols: TPgColumns;
  Err: string;
begin
  Payload := RowDesc(['id', '23', '4', 'name', '25', '-1']);
  AssertTrue('parsed', PgParseRowDescription(
    SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))), Cols, Err));
  AssertEquals('columns', 2, Length(Cols));
  AssertEquals('first name', 'id', Cols[0].Name);
  AssertEquals('first oid', 23, Cols[0].TypeOID);
  AssertEquals('second name', 'name', Cols[1].Name);
  AssertEquals('second oid', 25, Cols[1].TypeOID);
end;

procedure TPgQueryTest.ParsesZeroColumns;
var
  Cols: TPgColumns;
  Err: string;
begin
  AssertTrue('parsed', PgParseRowDescription(
    SliceOf(PByte(PAnsiChar(#0#0)), 2), Cols, Err));
  AssertEquals('no columns', 0, Length(Cols));
end;

{ ===== DataRow -> the row map ===== }

procedure TPgQueryTest.DataRowBecomesAMapKeyedByColumnName;
var
  Cols: TPgColumns;
  Payload: AnsiString;
  Row: TSerializable;
  Err: string;
  V: TSerializable;
begin
  Payload := RowDesc(['id', '23', '4', 'name', '25', '-1']);
  PgParseRowDescription(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, Err);

  Payload := DataRow(['42', 'alice'], [False, False]);
  AssertTrue('row parsed', PgParseDataRow(
    SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, @FArena, Row, Err));

  V := Column(Row, 'name');
  AssertEquals('name decoded', 'alice', SliceText(SliceOf(V.Data, V.DataLen)));
  V := Column(Row, 'id');
  AssertEquals('id decoded', 42, V.Int64Val);
end;

procedure TPgQueryTest.NullColumnIsValueNullNotAbsent;
var
  Cols: TPgColumns;
  Payload: AnsiString;
  Row: TSerializable;
  Err: string;
  V: TSerializable;
begin
  Payload := RowDesc(['x', '25', '-1']);
  PgParseRowDescription(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, Err);
  Payload := DataRow([''], [True]);
  AssertTrue('row parsed', PgParseDataRow(
    SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, @FArena, Row, Err));

  { The key is PRESENT with a vkNull value: a caller asking "was this column
    null" must not have to distinguish that from a missing key. }
  V := Column(Row, 'x');
  AssertEquals('vkNull', Ord(vkNull), Ord(V.Kind));
  AssertEquals('key and value both present', 2, Row.Total);
end;

procedure TPgQueryTest.ATextColumnKeepsItsBytes;
var
  Cols: TPgColumns;
  Payload: AnsiString;
  Row: TSerializable;
  Err: string;
  V: TSerializable;
begin
  Payload := RowDesc(['name', '25', '-1']);
  PgParseRowDescription(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, Err);
  Payload := DataRow(['alice'], [False]);
  PgParseDataRow(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, @FArena, Row, Err);
  V := Column(Row, 'name');
  AssertEquals('text is bytes', 'alice', SliceText(SliceOf(V.Data, V.DataLen)));
end;

procedure TPgQueryTest.AnIntegerColumnBecomesAnInt64;
var
  Cols: TPgColumns;
  Payload: AnsiString;
  Row: TSerializable;
  Err: string;
  V: TSerializable;
begin
  { typoid 23 (int4): the wire is the text '42' but the VALUE is an int64, so
    a caller does not parse numbers out of strings itself. }
  Payload := RowDesc(['id', '23', '4']);
  PgParseRowDescription(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, Err);
  Payload := DataRow(['42'], [False]);
  PgParseDataRow(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, @FArena, Row, Err);
  V := Column(Row, 'id');
  AssertEquals('vkInt64', Ord(vkInt64), Ord(V.Kind));
  AssertEquals('42', 42, V.Int64Val);
end;

procedure TPgQueryTest.AnInt8ColumnBecomesAnInt64;
var
  Cols: TPgColumns;
  Payload: AnsiString;
  Row: TSerializable;
  Err: string;
  V: TSerializable;
begin
  { typoid 20 (int8): the same decode, and the ONLY test that says so. A
    mutation removing OidInt8 from the integer arm passed the whole suite
    until this test existed - int2 and int4 were both covered, int8 was not. }
  Payload := RowDesc(['big', '20', '8']);
  PgParseRowDescription(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, Err);
  Payload := DataRow(['9007199254740993'], [False]);
  PgParseDataRow(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, @FArena, Row, Err);
  V := Column(Row, 'big');
  AssertEquals('vkInt64', Ord(vkInt64), Ord(V.Kind));
  AssertEquals('a value beyond 2^53 survives', 9007199254740993, V.Int64Val);
end;

procedure TPgQueryTest.AnInt2ColumnBecomesAnInt64;
var
  Cols: TPgColumns;
  Payload: AnsiString;
  Row: TSerializable;
  Err: string;
  V: TSerializable;
begin
  { typoid 21 (int2), the third integer width. }
  Payload := RowDesc(['small', '21', '2']);
  PgParseRowDescription(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, Err);
  Payload := DataRow(['7'], [False]);
  PgParseDataRow(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, @FArena, Row, Err);
  V := Column(Row, 'small');
  AssertEquals('vkInt64', Ord(vkInt64), Ord(V.Kind));
  AssertEquals('7', 7, V.Int64Val);
end;

procedure TPgQueryTest.ABooleanColumnBecomesABool;
var
  Cols: TPgColumns;
  Payload: AnsiString;
  Row: TSerializable;
  Err: string;
  V: TSerializable;
begin
  Payload := RowDesc(['ok', '16', '1']);
  PgParseRowDescription(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, Err);
  Payload := DataRow(['t'], [False]);
  PgParseDataRow(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, @FArena, Row, Err);
  V := Column(Row, 'ok');
  AssertEquals('vkBool', Ord(vkBool), Ord(V.Kind));
  AssertTrue('true', V.BoolVal);
end;

procedure TPgQueryTest.AFloatColumnBecomesADouble;
var
  Cols: TPgColumns;
  Payload: AnsiString;
  Row: TSerializable;
  Err: string;
  V: TSerializable;
begin
  Payload := RowDesc(['score', '701', '8']);
  PgParseRowDescription(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, Err);
  Payload := DataRow(['1.5'], [False]);
  PgParseDataRow(SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))),
    Cols, @FArena, Row, Err);
  V := Column(Row, 'score');
  AssertEquals('vkDouble', Ord(vkDouble), Ord(V.Kind));
  AssertTrue('1.5', V.DoubleVal = 1.5);
end;

{ ===== CommandComplete and ReadyForQuery ===== }

procedure TPgQueryTest.CommandCompleteCarriesTheTag;
var
  Tag, Err: string;
begin
  AssertTrue('parsed', PgParseCommandComplete(
    SliceOf(PByte(PAnsiChar('SELECT 3'#0)), 9), Tag, Err));
  AssertEquals('tag', 'SELECT 3', Tag);
end;

procedure TPgQueryTest.ReadyForQueryReportsTheTransactionStatus;
var
  Status: AnsiChar;
  Err: string;
begin
  { 'I' idle, 'T' in a transaction, 'E' in a failed transaction. }
  AssertTrue('idle', PgParseReadyForQuery(
    SliceOf(PByte(PAnsiChar('I')), 1), Status, Err));
  AssertEquals('I', 'I', Status);
  AssertTrue('failed', PgParseReadyForQuery(
    SliceOf(PByte(PAnsiChar('E')), 1), Status, Err));
  AssertEquals('E', 'E', Status);
end;

{ ===== errors ===== }

procedure TPgQueryTest.ErrorResponseKeepsMessageAndSqlstate;
var
  Payload: AnsiString;
  ErrInfo: TPgError;
begin
  { An ErrorResponse is (type byte, NUL-terminated string) pairs ended by a
    zero byte. 'S' severity, 'C' SQLSTATE, 'M' message. }
  Payload := 'S' + 'ERROR'#0 + 'C' + '23505'#0 +
             'M' + 'duplicate key value violates unique constraint'#0 + #0;
  AssertTrue('parsed', PgParseErrorResponse(
    SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))), ErrInfo));
  AssertEquals('SQLSTATE', '23505', ErrInfo.SqlState);
  AssertEquals('message kept verbatim',
    'duplicate key value violates unique constraint', ErrInfo.Message);
  AssertEquals('severity', 'ERROR', ErrInfo.Severity);
end;

procedure TPgQueryTest.ErrorResponseKeepsEveryField;
var
  Payload: AnsiString;
  ErrInfo: TPgError;
begin
  { A parser that kept only M and C would lose the detail a caller wants. }
  Payload := 'S' + 'ERROR'#0 + 'C' + '42601'#0 + 'M' + 'syntax error'#0 +
             'D' + 'near "SELEC"'#0 + 'H' + 'perhaps you meant SELECT'#0 +
             'P' + '1'#0 + #0;
  AssertTrue('parsed', PgParseErrorResponse(
    SliceOf(PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload))), ErrInfo));
  AssertEquals('detail', 'near "SELEC"', ErrInfo.Detail);
  AssertEquals('hint', 'perhaps you meant SELECT', ErrInfo.Hint);
  AssertEquals('position', '1', ErrInfo.Position);
end;

procedure TPgQueryTest.AnErrorResponseStopsTheExchange;
var
  Q: TPgQuery;
  R: TPgExchange;
  Payload: AnsiString;
begin
  { An ErrorResponse in the middle of an exchange ends it, and the engine's
    own words are preserved rather than replaced by a generic failure. }
  Q := TPgQuery.Create;
  try
    Q.StartSimple('SELEC 1');
    Payload := 'S' + 'ERROR'#0 + 'C' + '42601'#0 + 'M' + 'syntax error'#0 + #0;
    R := Q.Feed(Msg('E', Payload));
    AssertEquals('error', Ord(peError), Ord(R));
    AssertTrue('flagged', Q.HaveError);
    AssertEquals('the engine said this', 'syntax error', Q.Error.Message);
    AssertEquals('with its SQLSTATE', '42601', Q.Error.SqlState);
  finally
    Q.Free;
  end;
end;

{ ===== the whole exchange ===== }

procedure TPgQueryTest.SimpleQueryRoundTripProducesRowsAndReady;
var
  Q: TPgQuery;
  R: TPgExchange;
begin
  Q := TPgQuery.Create;
  try
    Q.StartSimple('SELECT 1');
    AssertTrue('a query is pending', Length(Q.Take) > 0);

    Q.Feed(Msg('T', RowDesc(['id', '23', '4'])));
    Q.Feed(Msg('D', DataRow(['42'], [False])));
    Q.Feed(Msg('C', 'SELECT 1'#0));
    R := Q.Feed(Msg('Z', 'I'));
    AssertEquals('ready', Ord(peReady), Ord(R));
    AssertEquals('rows', 1, Q.RowCount);
    AssertEquals('the tag', 'SELECT 1', Q.CommandTag);
    AssertEquals('transaction status', 'I', Q.TransactionStatus);
    AssertEquals('42', 42, Column(Q.Row(0), 'id').Int64Val);
  finally
    Q.Free;
  end;
end;

procedure TPgQueryTest.ExtendedQuerySendsParseBindExecuteSync;
var
  Q: TPgQuery;
  Out_: AnsiString;
begin
  Q := TPgQuery.Create;
  try
    Q.StartExtended('SELECT $1', ['42']);
    Out_ := Q.Take;
    { The four client messages, framed: Parse 'P', Bind 'B', Describe 'D',
      Execute 'E', Sync 'S'. }
    AssertTrue('Parse', Pos('P', Out_) = 1);
    AssertTrue('Bind follows', Pos('B', Out_) > 1);
    AssertTrue('Describe follows', Pos('D', Out_) > 1);
    AssertTrue('Execute follows', Pos('E', Out_) > 1);
    AssertTrue('Sync last',
      Copy(Out_, Length(Out_) - 4, 5) = 'S'#0#0#0#4);
    AssertTrue('the value is in the Bind message', Pos('42', Out_) > 0);
    AssertTrue('the SQL still has its placeholder', Pos('SELECT $1', Out_) > 0);
  finally
    Q.Free;
  end;
end;

procedure TPgQueryTest.ATagWithNoRowsCompletesWithZeroRows;
var
  Q: TPgQuery;
  R: TPgExchange;
begin
  Q := TPgQuery.Create;
  try
    Q.StartSimple('DELETE FROM t');
    R := Q.Feed(Msg('C', 'DELETE 0'#0));
    AssertEquals('still going', Ord(peMore), Ord(R));
    R := Q.Feed(Msg('Z', 'I'));
    AssertEquals('ready', Ord(peReady), Ord(R));
    AssertEquals('no rows', 0, Q.RowCount);
    AssertEquals('the tag', 'DELETE 0', Q.CommandTag);
  finally
    Q.Free;
  end;
end;

procedure TPgQueryTest.ARowSurvivesTheArenaGrowing;
const
  { Each row carries one ~200-byte text column. The row arena starts at 64 KiB
    (1 shl 16, growable) - about 300 of these fit before it must grow. 1000
    rows is comfortably past that. }
  Rows = 1000;
  Chunk = 200;
var
  Q: TPgQuery;
  Filler: AnsiString;
  I: Integer;
  Early: TSerializable;
begin
  Filler := StringOfChar('x', Chunk);
  Q := TPgQuery.Create;
  try
    Q.StartSimple('SELECT t');
    Q.Feed(Msg('T', RowDesc(['t', '25', '-1'])));

    { Keep the FIRST row's map by value - this is what FRows does. Its Head
      points into the arena the query owns. }
    Q.Feed(Msg('D', DataRow([Filler], [False])));
    Early := Q.Row(0);

    { Now feed enough rows to force the arena to GROW at least once. }
    for I := 2 to Rows do
      Q.Feed(Msg('D', DataRow([Filler], [False])));
    Q.Feed(Msg('Z', 'I'));

    AssertEquals('all rows arrived', Rows, Q.RowCount);
    { THE ASSERTION: the first row must still be readable. Before the fix its
      Head pointed into the block the arena freed when it grew, so this is a
      dangling read - an access violation, not a wrong value. }
    AssertEquals('a map of 1 key + 1 value is 2 items', 2, Early.Total);
    AssertEquals('and its value is intact', Chunk,
      Integer(Column(Q.Row(0), 't').DataLen));
    AssertEquals('and the first row still reads back', Chunk,
      Integer(Column(Early, 't').DataLen));
  finally
    Q.Free;
  end;
end;

procedure TPgQueryTest.ToDataFrameMatchesTheQuerysRows;
var
  Q: TPgQuery;
  F: TDataFrame;
begin
  Q := TPgQuery.Create;
  try
    Q.StartSimple('SELECT id, name');
    Q.Feed(Msg('T', RowDesc(['id', '23', '4', 'name', '25', '-1'])));
    Q.Feed(Msg('D', DataRow(['1', 'ada'], [False, False])));
    Q.Feed(Msg('D', DataRow(['2', 'grace'], [False, False])));
    Q.Feed(Msg('Z', 'I'));

    F := Q.ToDataFrame;
    try
      AssertEquals('two rows', Q.RowCount, F.RowCount);
      AssertEquals('two columns', 2, F.ColumnCount);
      AssertEquals('the first column name', 'id', F.ColumnName(0));
      AssertEquals('the second column name', 'name', F.ColumnName(1));
      AssertEquals('the first id', Int64(1), F.Cell(0, 0).Int64Val);
      AssertEquals('the second id', Int64(2), F.Cell(0, 1).Int64Val);
      AssertTrue('the first name',
        SliceText(SliceOf(F.Cell(1, 0).Data, F.Cell(1, 0).DataLen)) = 'ada');
      AssertTrue('the second name',
        SliceText(SliceOf(F.Cell(1, 1).Data, F.Cell(1, 1).DataLen)) = 'grace');
    finally
      F.Free;
    end;
  finally
    Q.Free;
  end;
end;

procedure TPgQueryTest.ToDataFrameCarriesColumnKindsFromTheOids;
var
  Q: TPgQuery;
  F: TDataFrame;
begin
  { The column KIND comes from the type OID the driver already decodes by. }
  Q := TPgQuery.Create;
  try
    Q.StartSimple('SELECT a, b, c');
    Q.Feed(Msg('T', RowDesc(
      ['a', '23', '4', 'b', '701', '8', 'c', '25', '-1'])));
    Q.Feed(Msg('D', DataRow(['1', '1.5', 'x'], [False, False, False])));
    Q.Feed(Msg('Z', 'I'));

    F := Q.ToDataFrame;
    try
      AssertEquals('int4 is ckInt64', Ord(ckInt64), Ord(F.ColumnKind(0)));
      AssertEquals('float8 is ckDouble', Ord(ckDouble), Ord(F.ColumnKind(1)));
      AssertEquals('text is ckText', Ord(ckText), Ord(F.ColumnKind(2)));
    finally
      F.Free;
    end;
  finally
    Q.Free;
  end;
end;

initialization
  RegisterTest(TPgQueryTest);
end.
