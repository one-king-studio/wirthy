unit Wirthy.PgQuery;
{ The Postgres query layer: the client messages, the reply parsers, and the
  exchange that turns a recorded server reply into rows. No socket, no reactor.

  WHY A SEPARATE UNIT FROM THE FRAMING. `Wirthy.PgProtocol` knows only how a
  message is spelled on the wire (type byte, int32 length, payload). This unit
  knows what the PAYLOADS MEAN: which bytes are a column name, what a NULL
  column is, how a text "42" in an int4 column becomes an Int64. Keeping them
  apart is what makes the framer reusable for MySQL later and the payload
  parsers testable without a server.

  BOUND PARAMETERS, NEVER INTERPOLATED. `PgBindQuery` puts the value in the
  Bind message's parameter array and `PgParseQuery` keeps the SQL's `$1`
  placeholder untouched. A string-built query is a bug (SPEC decision 6), and
  the test asserts the placeholder survives while the value travels in Bind.

  ROWS ARE `TSerializable` MAPS. A row is a vkMap of column name -> value, in
  the order RowDescription listed them. The VALUE KIND IS DECIDED BY THE
  COLUMN'S TYPE OID: int2/int4/int8 become vkInt64, bool becomes vkBool,
  float4/float8 become vkDouble, everything else stays vkBytes. A NULL column
  is a PRESENT key with a vkNull value - not a missing key - so a caller never
  has to tell "this column was null" from "this column did not exist".

  THE ENGINE'S OWN ERROR IS PRESERVED. `ErrorResponse` keeps the message, the
  SQLSTATE, the severity and the detail/hint/position fields. Replacing them
  with a generic message is how a unique-constraint violation becomes an
  unactionable log line (SPEC decision 7).

  THE EXCHANGE IS A STATE MACHINE. `TPgQuery.Feed` takes one framed server
  message and returns `peMore` / `peReady` / `peError`. `ReadyForQuery` is the
  only thing that reports `peReady` - a client must not pipeline queries before
  the server has said the exchange is over. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.PgProtocol,
  Wirthy.DataFrame;

type
  { One column of a RowDescription. }
  TPgColumn = record
    Name: string;
    TypeOID: LongWord;
    TypeLen: Integer;
    { 0 = text, 1 = binary. v1 works in text; a binary column would need a
      decoder per type, which no consumer has asked for yet. }
    Format: Word;
  end;
  TPgColumns = array of TPgColumn;

  { The fields of an ErrorResponse that a caller can act on. Severity and
    Message are always present in a real server reply; the rest are optional. }
  TPgError = record
    Severity: string;
    SqlState: string;
    Message: string;
    Detail: string;
    Hint: string;
    Position: string;
  end;

  { Where the exchange is after one message. peReady ONLY on ReadyForQuery. }
  TPgExchange = (peMore, peReady, peError);

  { ---- the messages a client sends. Each returns a PAYLOAD to be framed by
    PgMessage, except PgSimpleQuery which returns the framed message. ---- }

{ A simple Query: the SQL, NUL-terminated, framed as 'Q'. }
function PgSimpleQuery(const ASql: string): AnsiString;

{ Parse: statement name, SQL, then the parameter type OIDs (0 = infer).
  The two-argument overload declares no parameters at all - the common case,
  and one the caller should not have to spell with an empty array. }
function PgParseQuery(const AStatement, ASql: string;
  const AParamOids: array of LongWord): AnsiString; overload;
function PgParseQuery(const AStatement, ASql: string): AnsiString; overload;

{ Bind: portal name, statement name, no explicit format codes (all text), then
  the parameter values, each int32 length + bytes. }
function PgBindQuery(const APortal, AStatement: string;
  const AValues: array of string): AnsiString;

{ Bind with ANullCount NULL parameters (int32 -1, no bytes). For the common
  "bind NULL" case where a string array cannot express "null vs empty". }
function PgBindQueryNull(const APortal, AStatement: string;
  ANullCount: Integer): AnsiString;

{ Describe: 'S' statement or 'P' portal, then the name. }
function PgDescribeStatement(const AName: string): AnsiString;
function PgDescribePortal(const AName: string): AnsiString;

{ Execute: portal name then int32 max rows (0 = all). }
function PgExecutePortal(const APortal: string; AMaxRows: LongWord): AnsiString;

{ Sync: the common terminator, an EMPTY payload. }
function PgSyncMessage: AnsiString;

{ ---- the reply parsers ---- }

{ RowDescription ('T'): int16 ncols then, per column, name NUL, table oid,
  column number, type oid, type length, type modifier, format. }
function PgParseRowDescription(const APayload: TSlice; out AColumns: TPgColumns;
  out AErr: string): Boolean;

{ DataRow ('D'): int16 ncols then, per column, int32 length (-1 = NULL) and
  the bytes. The values are decoded by column type OID and written into a
  vkMap keyed by column name, allocated from AArena. }
function PgParseDataRow(const APayload: TSlice; const AColumns: TPgColumns;
  AArena: PArena; out ARow: TSerializable; out AErr: string): Boolean;

{ CommandComplete ('C'): the tag NUL-terminated ("SELECT 3", "INSERT 0 1"). }
function PgParseCommandComplete(const APayload: TSlice; out ATag: string;
  out AErr: string): Boolean;

{ ReadyForQuery ('Z'): one byte - 'I' idle, 'T' in a transaction, 'E' failed. }
function PgParseReadyForQuery(const APayload: TSlice; out AStatus: AnsiChar;
  out AErr: string): Boolean;

{ ErrorResponse ('E'): (type byte, NUL-terminated string) pairs ended by a
  zero byte. Keeps the engine's own words, never a generic replacement. }
function PgParseErrorResponse(const APayload: TSlice; out AError: TPgError): Boolean;

{ ---- the exchange ---- }

type
  { ITS OWN TYPE BLOCK: a class declaration cannot follow a procedure in the
    same type section (docs/guidelines/fpc-gotchas.md), and the compiler's
    error for it ("unknown procedure directive") names nothing useful. }
  TPgQuery = class
  private
    FArena: TArena;
    FRows: array of TSerializable;
    FColumns: TPgColumns;
    FOutput: AnsiString;
    FCommandTag: string;
    FTransactionStatus: AnsiChar;
    FError: TPgError;
    FHaveError: Boolean;
  public
    constructor Create;
    destructor Destroy; override;

    { Queue a simple query ('Q'). Clears the previous exchange. }
    procedure StartSimple(const ASql: string);

    { Queue the extended query: Parse, Bind, Describe, Execute, Sync. Clears
      the previous exchange. }
    procedure StartExtended(const ASql: string; const AParams: array of string);

    { Take the bytes to write, and clear them. }
    function Take: AnsiString;

    { Feed ONE framed server message. Never blocks. }
    function Feed(const AMessage: AnsiString): TPgExchange;

    { Rows collected so far. A row is a vkMap; its storage is in the query's
      own arena and is valid until the query is freed or restarted. }
    function RowCount: Integer;
    function Row(AIndex: Integer): TSerializable;

    { THE COLUMN LIST, reachable at last - the type OIDs are what a
      TDataFrame's column kinds come from. }
    property Columns: TPgColumns read FColumns;

    { THE FRAME PRODUCER (docs/features/Data_Frame/). A TDataFrame whose rows
      are the rows this query collected and whose column kinds come from the
      type OIDs. The caller owns the frame. }
    function ToDataFrame: TDataFrame;

    { True once an ErrorResponse arrived; the engine's own message and code
      are in Error. }
    property HaveError: Boolean read FHaveError;
    property Error: TPgError read FError;

    property CommandTag: string read FCommandTag;
    property TransactionStatus: AnsiChar read FTransactionStatus;
  end;

implementation

const
  { The type OIDs this client decodes. Everything else stays bytes - which is
    always correct, just less convenient, so an unknown type is not an error. }
  OidBool = 16;
  OidInt8 = 20;
  OidInt2 = 21;
  OidInt4 = 23;
  OidFloat4 = 700;
  OidFloat8 = 701;

function BE16(AValue: Word): AnsiString;
begin
  Result := AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

function BE32(AValue: LongWord): AnsiString;
begin
  Result := AnsiChar((AValue shr 24) and $FF) + AnsiChar((AValue shr 16) and $FF) +
            AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

{ ===== the messages a client sends ===== }

function PgSimpleQuery(const ASql: string): AnsiString;
begin
  Result := PgMessage('Q', AnsiString(ASql) + #0);
end;

function PgParseQuery(const AStatement, ASql: string;
  const AParamOids: array of LongWord): AnsiString; overload;
var
  I: Integer;
begin
  Result := AnsiString(AStatement) + #0 + AnsiString(ASql) + #0 +
    BE16(Length(AParamOids));
  for I := 0 to High(AParamOids) do
    Result := Result + BE32(AParamOids[I]);
end;

function PgParseQuery(const AStatement, ASql: string): AnsiString; overload;
begin
  Result := PgParseQuery(AStatement, ASql, []);
end;

function PgBindQuery(const APortal, AStatement: string;
  const AValues: array of string): AnsiString;
var
  I: Integer;
begin
  { No format codes: one int16 of 0 means every parameter is text, which is
    what Postgres assumes and what the OIDs in Parse leave in force. }
  Result := AnsiString(APortal) + #0 + AnsiString(AStatement) + #0 +
    BE16(0) + BE16(Length(AValues));
  for I := 0 to High(AValues) do
    Result := Result + BE32(Length(AnsiString(AValues[I]))) +
      AnsiString(AValues[I]);
  { THE RESULT-COLUMN FORMAT COUNT. Bind ends with an int16 saying how many
    result-column format codes follow; 0 means "all text". Omitting it is not a
    shorter message, it is a MALFORMED one: a live Postgres 19 answered
    `08P01 insufficient data left in message`, which a byte-layout unit test
    could not see because it only checked the prefixes it already knew about. }
  Result := Result + BE16(0);
end;

function PgBindQueryNull(const APortal, AStatement: string;
  ANullCount: Integer): AnsiString;
var
  I: Integer;
begin
  Result := AnsiString(APortal) + #0 + AnsiString(AStatement) + #0 +
    BE16(0) + BE16(ANullCount);
  for I := 0 to ANullCount - 1 do
    Result := Result + #$FF#$FF#$FF#$FF;
  { The result-format count, as in PgBindQuery. }
  Result := Result + BE16(0);
end;

function PgDescribeStatement(const AName: string): AnsiString;
begin
  Result := 'S' + AnsiString(AName) + #0;
end;

function PgDescribePortal(const AName: string): AnsiString;
begin
  Result := 'P' + AnsiString(AName) + #0;
end;

function PgExecutePortal(const APortal: string; AMaxRows: LongWord): AnsiString;
begin
  Result := AnsiString(APortal) + #0 + BE32(AMaxRows);
end;

function PgSyncMessage: AnsiString;
begin
  Result := '';
end;

{ ===== the reply parsers ===== }

function PgParseRowDescription(const APayload: TSlice; out AColumns: TPgColumns;
  out AErr: string): Boolean;
var
  Pos, NCols, I: Integer;
  NameStart: PtrUInt;
  NameLen: PtrUInt;
  WordLen: Word;

  { Read a NUL-terminated string at APos within the payload. }
  function ReadCString(out AStart: PtrUInt; out ALen: PtrUInt): Boolean;
  var
    J: PtrUInt;
  begin
    Result := False;
    AStart := Pos;
    J := PtrUInt(Pos);
    while J < APayload.Len do
    begin
      if APayload.P[J] = 0 then
      begin
        ALen := J - AStart;
        Pos := Integer(J) + 1;
        Exit(True);
      end;
      Inc(J);
    end;
    AErr := 'RowDescription: a column name is not NUL-terminated';
  end;

  function ReadBE16At(): Word;
  begin
    Result := (Word(APayload.P[Pos]) shl 8) or Word(APayload.P[Pos + 1]);
    Inc(Pos, 2);
  end;

  function ReadBE32At(): LongWord;
  begin
    Result := (LongWord(APayload.P[Pos]) shl 24) or
              (LongWord(APayload.P[Pos + 1]) shl 16) or
              (LongWord(APayload.P[Pos + 2]) shl 8) or
              LongWord(APayload.P[Pos + 3]);
    Inc(Pos, 4);
  end;

begin
  Result := False;
  AErr := '';
  SetLength(AColumns, 0);
  if (APayload.P = nil) or (APayload.Len < 2) then
  begin
    AErr := 'RowDescription is shorter than its column count';
    Exit;
  end;

  Pos := 0;
  NCols := ReadBE16At();
  SetLength(AColumns, NCols);
  for I := 0 to NCols - 1 do
  begin
    if PtrUInt(Pos) >= APayload.Len then
    begin
      AErr := 'RowDescription ended before its ' + IntToStr(NCols) + ' columns';
      SetLength(AColumns, 0);
      Exit;
    end;
    if not ReadCString(NameStart, NameLen) then
    begin
      SetLength(AColumns, 0);
      Exit;
    end;
    AColumns[I].Name := SliceText(SliceOf(@APayload.P[NameStart], NameLen));
    { table oid (4), column number (2), type oid (4), type length (2),
      type modifier (4), format (2) }
    if PtrUInt(Pos) + 18 > APayload.Len then
    begin
      AErr := 'RowDescription column entry is truncated';
      SetLength(AColumns, 0);
      Exit;
    end;
    Inc(Pos, 4);
    Inc(Pos, 2);
    AColumns[I].TypeOID := ReadBE32At();
    begin
      { THE TYPE LENGTH IS A SIGNED int16 AND -1 IS THE COMMON CASE: that is
        how Postgres spells a variable-length type, encoded as $FFFF. A
        SmallInt(Word) CONVERSION range-checks and raises ERangeError under
        -Crtio - the value has to be reinterpreted, not converted. }
      WordLen := ReadBE16At();
      if WordLen > $7FFF then
        AColumns[I].TypeLen := Integer(WordLen) - 65536
      else
        AColumns[I].TypeLen := Integer(WordLen);
    end;
    Inc(Pos, 4);
    AColumns[I].Format := ReadBE16At();
  end;
  Result := True;
end;

function PgParseDataRow(const APayload: TSlice; const AColumns: TPgColumns;
  AArena: PArena; out ARow: TSerializable; out AErr: string): Boolean;
var
  Pos, NCols, I: Integer;
  Len: LongInt;
  Text: AnsiString;
  V: TSerializable;
  Code: Integer;
  I64: Int64;
  D: Double;
begin
  Result := False;
  AErr := '';
  ARow := ValueAggregate(vkMap);
  if (APayload.P = nil) or (APayload.Len < 2) then
  begin
    AErr := 'DataRow is shorter than its column count';
    Exit;
  end;
  Pos := 0;
  NCols := (Integer(APayload.P[0]) shl 8) or Integer(APayload.P[1]);
  Inc(Pos, 2);
  if NCols <> Length(AColumns) then
  begin
    AErr := Format('DataRow has %d columns but RowDescription had %d',
      [NCols, Length(AColumns)]);
    Exit;
  end;

  for I := 0 to NCols - 1 do
  begin
    if Pos + 4 > Integer(APayload.Len) then
    begin
      AErr := 'DataRow ended before its column lengths';
      Exit;
    end;
    Len := LongInt((LongInt(APayload.P[Pos]) shl 24) or
      (LongInt(APayload.P[Pos + 1]) shl 16) or
      (LongInt(APayload.P[Pos + 2]) shl 8) or
      LongInt(APayload.P[Pos + 3]));
    Inc(Pos, 4);

    if Len = -1 then
      { A NULL column is a PRESENT key with a vkNull value. }
      V := ValueNull
    else
    begin
      if (Len < 0) or (Pos + Len > Integer(APayload.Len)) then
      begin
        AErr := Format('DataRow column %d claims %d bytes past the end',
          [I, Len]);
        Exit;
      end;
      Text := '';
      SetLength(Text, Len);
      if Len > 0 then
        Move(APayload.P[Pos], Text[1], Len);
      Inc(Pos, Len);

      case AColumns[I].TypeOID of
        OidBool:
          V := ValueBool((Text = 't') or (Text = 'true'));
        OidInt2, OidInt4, OidInt8:
        begin
          Val(string(Text), I64, Code);
          if Code <> 0 then
            V := ValueBytes(AArena, PByte(PAnsiChar(Text)), PtrUInt(Len))
          else
            V := ValueInt64(I64);
        end;
        OidFloat4, OidFloat8:
        begin
          Val(string(Text), D, Code);
          if Code <> 0 then
            V := ValueBytes(AArena, PByte(PAnsiChar(Text)), PtrUInt(Len))
          else
            V := ValueDouble(D);
        end;
      else
        { ANY other type stays bytes: correct for every type, convenient for
          the common ones above. An unknown OID is not an error. }
        V := ValueBytes(AArena, PByte(PAnsiChar(Text)), PtrUInt(Len));
      end;
    end;

    ValueAppend(AArena, ARow, ValueString(AArena, AColumns[I].Name));
    ValueAppend(AArena, ARow, V);
  end;
  Result := True;
end;

function PgParseCommandComplete(const APayload: TSlice; out ATag: string;
  out AErr: string): Boolean;
var
  N: PtrUInt;
begin
  Result := False;
  AErr := '';
  ATag := '';
  if APayload.P = nil then
  begin
    AErr := 'CommandComplete has no payload';
    Exit;
  end;
  N := APayload.Len;
  { The tag is NUL-terminated; a missing NUL is a malformed message. }
  if (N = 0) or (APayload.P[N - 1] <> 0) then
  begin
    AErr := 'CommandComplete tag is not NUL-terminated';
    Exit;
  end;
  ATag := SliceText(SliceOf(APayload.P, N - 1));
  Result := True;
end;

function PgParseReadyForQuery(const APayload: TSlice; out AStatus: AnsiChar;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';
  AStatus := #0;
  if (APayload.P = nil) or (APayload.Len < 1) then
  begin
    AErr := 'ReadyForQuery has no status byte';
    Exit;
  end;
  AStatus := AnsiChar(APayload.P[0]);
  Result := True;
end;

function PgParseErrorResponse(const APayload: TSlice; out AError: TPgError): Boolean;
var
  Pos: Integer;
  FieldType: Byte;
  Start: Integer;

  function ReadField(out AValue: string): Boolean;
  var
    J: Integer;
  begin
    Result := False;
    AValue := '';
    Start := Pos;
    J := Pos;
    while J < Integer(APayload.Len) do
    begin
      if APayload.P[J] = 0 then
      begin
        AValue := SliceText(SliceOf(@APayload.P[Start], PtrUInt(J - Start)));
        Pos := J + 1;
        Exit(True);
      end;
      Inc(J);
    end;
  end;

  procedure SetField(const AType: string; const AValue: string);
  begin
    if AType = 'S' then AError.Severity := AValue
    else if AType = 'C' then AError.SqlState := AValue
    else if AType = 'M' then AError.Message := AValue
    else if AType = 'D' then AError.Detail := AValue
    else if AType = 'H' then AError.Hint := AValue
    else if AType = 'P' then AError.Position := AValue;
  end;

var
  V: string;
begin
  Result := False;
  AError.Severity := '';
  AError.SqlState := '';
  AError.Message := '';
  AError.Detail := '';
  AError.Hint := '';
  AError.Position := '';
  if APayload.P = nil then
    Exit;
  Pos := 0;
  while Pos < Integer(APayload.Len) do
  begin
    FieldType := APayload.P[Pos];
    if FieldType = 0 then
      Break;
    Inc(Pos);
    if not ReadField(V) then
      Exit;
    SetField(AnsiChar(FieldType), V);
  end;
  Result := True;
end;

{ ===== the exchange ===== }

constructor TPgQuery.Create;
begin
  inherited Create;
  FArena.Init(1 shl 16, True);
end;

destructor TPgQuery.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

procedure TPgQuery.StartSimple(const ASql: string);
begin
  FArena.Reset;
  SetLength(FRows, 0);
  SetLength(FColumns, 0);
  FOutput := PgSimpleQuery(ASql);
  FCommandTag := '';
  FTransactionStatus := #0;
  FHaveError := False;
  FError.Severity := '';
  FError.SqlState := '';
  FError.Message := '';
  FError.Detail := '';
  FError.Hint := '';
  FError.Position := '';
end;

procedure TPgQuery.StartExtended(const ASql: string;
  const AParams: array of string);
begin
  StartSimple(ASql);
  { Parse, Bind, Describe the portal, Execute, Sync - the pipelined form a
    server reads in one turn. }
  FOutput := PgMessage('P', PgParseQuery('', ASql, [])) +
             PgMessage('B', PgBindQuery('', '', AParams)) +
             PgMessage('D', PgDescribePortal('')) +
             PgMessage('E', PgExecutePortal('', 0)) +
             PgMessage('S', PgSyncMessage);
end;

function TPgQuery.Take: AnsiString;
begin
  Result := FOutput;
  FOutput := '';
end;

function TPgQuery.Feed(const AMessage: AnsiString): TPgExchange;
var
  Msg: TPgMessage;
  Err, Tag: string;
  Outcome: TPgParseOutcome;
  Row: TSerializable;
  Status: AnsiChar;
  ErrInfo: TPgError;
begin
  if FHaveError then
    Exit(peError);

  Outcome := PgParseMessage(PByte(PAnsiChar(AMessage)),
    PtrUInt(Length(AMessage)), PgDefaultMaxMessage, Msg, Err);
  if Outcome <> pgOk then
  begin
    FHaveError := True;
    FError.Message := 'the server message could not be framed: ' + Err;
    Exit(peError);
  end;

  case Msg.Kind of
    'T':
    begin
      if not PgParseRowDescription(Msg.Payload, FColumns, Err) then
      begin
        FHaveError := True;
        FError.Message := Err;
        Exit(peError);
      end;
      Exit(peMore);
    end;

    'D':
    begin
      if not PgParseDataRow(Msg.Payload, FColumns, @FArena, Row, Err) then
      begin
        FHaveError := True;
        FError.Message := Err;
        Exit(peError);
      end;
      SetLength(FRows, Length(FRows) + 1);
      FRows[High(FRows)] := Row;
      Exit(peMore);
    end;

    'C':
    begin
      if PgParseCommandComplete(Msg.Payload, Tag, Err) then
        FCommandTag := Tag;
      Exit(peMore);
    end;

    'Z':
    begin
      if PgParseReadyForQuery(Msg.Payload, Status, Err) then
        FTransactionStatus := Status;
      Exit(peReady);
    end;

    'E':
    begin
      if PgParseErrorResponse(Msg.Payload, ErrInfo) then
        FError := ErrInfo
      else
        FError.Message := 'an ErrorResponse could not be parsed';
      FHaveError := True;
      Exit(peError);
    end;

    'N', 'S', 'A':
      { NoticeResponse, ParameterStatus, NotificationResponse: informational,
        not errors and not the end of an exchange. }
      Exit(peMore);
  else
    { An unrecognised message type is skipped rather than failed: the protocol
      adds message types a client may ignore. ReadyForQuery is what ends the
      exchange. }
    Exit(peMore);
  end;
end;

function TPgQuery.RowCount: Integer;
begin
  Result := Length(FRows);
end;

function TPgQuery.Row(AIndex: Integer): TSerializable;
begin
  if (AIndex < 0) or (AIndex >= Length(FRows)) then
    Exit(ValueNull);
  Result := FRows[AIndex];
end;

{ The TDataFrame column kind for a type OID. The SAME OIDs the row decoder
  switches on (see PgParseDataRow), so the frame's kinds and the cells' kinds
  cannot disagree. An unknown OID stays ckAny - the row decoder leaves it as
  bytes, and the frame's kind inference will pick ckText for the first value. }
function KindOfOid(AOid: LongWord): TColumnKind;
begin
  case AOid of
    OidBool: Result := ckBool;
    OidInt2, OidInt4, OidInt8: Result := ckInt64;
    OidFloat4, OidFloat8: Result := ckDouble;
  else
    Result := ckAny;
  end;
end;

function TPgQuery.ToDataFrame: TDataFrame;
var
  I, C: Integer;
  Row: array of TSerializable;
  State: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
  Col: Integer;
begin
  Result := TDataFrame.Create;
  try
    for C := 0 to High(FColumns) do
      Result.AddColumn(FColumns[C].Name, KindOfOid(FColumns[C].TypeOID));
    SetLength(Row, Length(FColumns));
    for I := 0 to Length(FRows) - 1 do
    begin
      { A row is a vkMap of (name, value) pairs; the frame is positional, so
        the pairs are walked back into column order. The map's order IS the
        RowDescription order the driver built it in, so a simple walk works and
        the name lookup is only a guard. }
      State := nil;
      Idx := 0;
      for Col := 0 to High(Row) do
        Row[Col] := ValueNull;
      while ValueNext(FRows[I], State, Idx, Key) do
      begin
        ValueNext(FRows[I], State, Idx, Val);
        for C := 0 to High(FColumns) do
          if (Key.Kind in [vkBytes, vkSimpleString]) and
             (SliceText(SliceOf(Key.Data, Key.DataLen)) = FColumns[C].Name) then
          begin
            Row[C] := Val;
            Break;
          end;
      end;
      { AddRow COPIES each cell into the frame's own arena. }
      Result.AddRow(Row);
    end;
  except
    Result.Free;
    raise;
  end;
end;

end.
