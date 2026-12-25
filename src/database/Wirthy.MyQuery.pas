unit Wirthy.MyQuery;
{ The MySQL CLASSIC protocol's query layer: the reply parsers and the result.

  THE SHAPE IS POSTGRES'S (Wirthy.PgQuery), because the same question is being
  answered: a column definition becomes a name, a row packet becomes a
  TSerializable map keyed by that name, and a NULL column is a PRESENT key with
  a vkNull value.

  ONE DIFFERENCE IN FRAMING MEANS THE PARSER IS PACKET-BY-PACKET. A Postgres
  exchange streams with ReadyForQuery as the terminator; a MySQL exchange is a
  run of packets whose shape is positional:

      [column count]  [N column definitions]  [EOF]
      [row] [row] ...  [EOF]                 (a result set), or
      [OK]  /  [ERR]                          (no result set)

  So `TMyResult` is fed packets in order and reports where it got to.

  ROWS ARE OWNED BY THE RESULT: the values live in an arena the result resets
  per query, the same rule the Postgres result carries. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.MyProtocol,
  Wirthy.DataFrame;

type
  { One column from a ColumnDefinition packet. }
  TMyColumn = record
    Name: string;
    Table: string;
    { The MySQL field type (MYSQL_TYPE_LONGLONG = 8 and friends). }
    FieldType: Byte;
    Charset: Word;
    ColumnLength: LongWord;
    Flags: Word;
    Decimals: Byte;
  end;
  TMyColumns = array of TMyColumn;

  { Where a result has got to. `myNeedColumnDefs`, `myNeedRows` and `myDone`
    tell the caller what to feed next. }
  TMyResultState = (myNeedColumnCount, myNeedColumnDefs, myNeedRowEof,
    myNeedRows, myDone, myFailed);

  TMyQueryResult = class
  private
    FArena: TArena;
    FRows: array of TSerializable;
    FColumns: TMyColumns;
    FState: TMyResultState;
    FError: TMyError;
    FHaveError: Boolean;
    FAffected: Int64;
    FLastInsertId: Int64;
    FWarnings: Word;
    FExpectedColumns: Integer;
    FColumnSeen: Integer;
    FIsResultSet: Boolean;
    { COM_STMT_EXECUTE returns BINARY rows, COM_QUERY returns TEXT rows: the
      same packet type byte (0x00 for a binary row, the first lenenc byte for a
      text row) with entirely different payloads. }
    FIsBinaryRows: Boolean;
    procedure ParseColumnDefinition(const APkt: TMyPacket);
    procedure ParseRow(const APkt: TMyPacket);
    procedure ParseBinaryRow(AData: PByte; ALen: Integer);
  public
    constructor Create;
    destructor Destroy; override;

    { Reset for a new query. SetBinaryRows before feeding a COM_STMT_EXECUTE
      reply: its rows are binary, and a binary row read as text is garbage. }
    procedure Reset;
    procedure SetBinaryRows(AValue: Boolean);

    { Feed ONE packet payload (already framed). Returns the new state. }
    function Feed(AFirst: Byte; AData: PByte; ALen: Integer): TMyResultState;

    function RowCount: Integer;
    function Row(AIndex: Integer): TSerializable;

    { THE FRAME PRODUCER (docs/features/Data_Frame/). A TDataFrame whose rows
      are this result's rows and whose column kinds come from the MySQL field
      types. The caller owns the frame. }
    function ToDataFrame: TDataFrame;

    property Columns: TMyColumns read FColumns;
    property State: TMyResultState read FState;
    property HaveError: Boolean read FHaveError;
    property Error: TMyError read FError;
    property AffectedRows: Int64 read FAffected;
    property LastInsertId: Int64 read FLastInsertId;
    property Warnings: Word read FWarnings;
  end;

{ Parse one ColumnDefinition packet into ACol. False with AErr when truncated. }
function MyParseColumnDefinition(const APkt: TMyPacket; out ACol: TMyColumn;
  out AErr: string): Boolean;

{ The wider MySQL type code -> TSerializable kind this client produces. }
function MyValueKindFor(AFieldType: Byte): TSerializableKind;

implementation

function MyValueKindFor(AFieldType: Byte): TSerializableKind;
begin
  case AFieldType of
    MyTypeTiny, MyTypeShort, MyTypeLong, MyTypeLongLong, MyTypeInt24,
    MyTypeYear:
      Result := vkInt64;
    MyTypeFloat, MyTypeDouble:
      Result := vkDouble;
  else
    Result := vkBytes;
  end;
end;

function MyParseColumnDefinition(const APkt: TMyPacket; out ACol: TMyColumn;
  out AErr: string): Boolean;
var
  Pos: Integer;
  P: PByte;
  L: Integer;
  Null: Boolean;
  Names: array[0..5] of string;
  I: Integer;
  Function ReadStr(out S: string): Boolean;
  begin
    S := '';
    if APkt.Data = nil then
      Exit(False);
    if not MyReadLenEncString(APkt.Data, APkt.Len, Pos, P, L, Null) then
      Exit(False);
    SetLength(S, L);
    if L > 0 then
      Move(P^, S[1], L);
    Result := True;
  end;
begin
  Result := False;
  AErr := '';
  ACol.Name := '';
  ACol.Table := '';
  ACol.FieldType := 0;
  ACol.Charset := 0;
  ACol.ColumnLength := 0;
  ACol.Flags := 0;
  ACol.Decimals := 0;

  if APkt.Data = nil then
  begin
    AErr := 'a column definition packet is empty';
    Exit;
  end;
  Pos := 0;
  for I := 0 to 5 do
    if not ReadStr(Names[I]) then
    begin
      AErr := 'a column definition string is truncated';
      Exit;
    end;
  ACol.Table := Names[2];
  ACol.Name := Names[4];

  { after the six strings: 0x0c, charset(2), column_length(4), type(1),
    flags(2), decimals(1), filler(2) = 13 bytes }
  if Pos + 13 > APkt.Len then
  begin
    AErr := 'a column definition is truncated in its fixed part';
    Exit;
  end;
  Inc(Pos);   { 0x0c }
  ACol.Charset := Word(APkt.Data[Pos]) or (Word(APkt.Data[Pos + 1]) shl 8);
  Inc(Pos, 2);
  Move((APkt.Data + Pos)^, ACol.ColumnLength, 4);
  Inc(Pos, 4);
  ACol.FieldType := APkt.Data[Pos];
  Inc(Pos);
  ACol.Flags := Word(APkt.Data[Pos]) or (Word(APkt.Data[Pos + 1]) shl 8);
  Inc(Pos, 2);
  ACol.Decimals := APkt.Data[Pos];
  Inc(Pos);
  Result := True;
end;

constructor TMyQueryResult.Create;
begin
  inherited Create;
  FArena.Init(1 shl 16, True);
  FState := myNeedColumnCount;
end;

destructor TMyQueryResult.Destroy;
begin
  FArena.Done;
  inherited Destroy;
end;

procedure TMyQueryResult.SetBinaryRows(AValue: Boolean);
begin
  FIsBinaryRows := AValue;
end;

procedure TMyQueryResult.Reset;
begin
  FArena.Reset;
  SetLength(FRows, 0);
  SetLength(FColumns, 0);
  FState := myNeedColumnCount;
  FError.Code := 0;
  FError.SqlState := '';
  FError.Message := '';
  FHaveError := False;
  FAffected := 0;
  FLastInsertId := 0;
  FWarnings := 0;
  FExpectedColumns := 0;
  FColumnSeen := 0;
  FIsResultSet := False;
end;

procedure TMyQueryResult.ParseColumnDefinition(const APkt: TMyPacket);
var
  Col: TMyColumn;
  Err: string;
begin
  if not MyParseColumnDefinition(APkt, Col, Err) then
  begin
    FHaveError := True;
    FError.Message := Err;
    FState := myFailed;
    Exit;
  end;
  SetLength(FColumns, FColumnSeen + 1);
  FColumns[FColumnSeen] := Col;
  Inc(FColumnSeen);
  if FColumnSeen >= FExpectedColumns then
    FState := myNeedRowEof;
end;

procedure TMyQueryResult.ParseRow(const APkt: TMyPacket);
var
  Pos, I: Integer;
  P: PByte;
  L: Integer;
  Null: Boolean;
  V: TSerializable;
  Row: TSerializable;
  Raw: AnsiString;
  I64: Int64;
  D: Double;
  Code: Integer;
begin
  Pos := 0;
  Row := ValueAggregate(vkMap);
  for I := 0 to FExpectedColumns - 1 do
  begin
    if not MyReadLenEncString(APkt.Data, APkt.Len, Pos, P, L, Null) then
    begin
      if not Null then
      begin
        FHaveError := True;
        FError.Message := 'a row packet is truncated';
        FState := myFailed;
        Exit;
      end;
      V := ValueNull;
    end
    else
    begin
      SetLength(Raw, L);
      if L > 0 then
        Move(P^, Raw[1], L);
      case MyValueKindFor(FColumns[I].FieldType) of
        vkInt64:
        begin
          Val(string(Raw), I64, Code);
          if Code = 0 then
            V := ValueInt64(I64)
          else
            V := ValueBytes(@FArena, PByte(PAnsiChar(Raw)), PtrUInt(L));
        end;
        vkDouble:
        begin
          Val(string(Raw), D, Code);
          if Code = 0 then
            V := ValueDouble(D)
          else
            V := ValueBytes(@FArena, PByte(PAnsiChar(Raw)), PtrUInt(L));
        end;
      else
        V := ValueBytes(@FArena, PByte(PAnsiChar(Raw)), PtrUInt(L));
      end;
    end;
    ValueAppend(@FArena, Row, ValueString(@FArena, FColumns[I].Name));
    ValueAppend(@FArena, Row, V);
  end;
  SetLength(FRows, Length(FRows) + 1);
  FRows[High(FRows)] := Row;
end;

function TMyQueryResult.Feed(AFirst: Byte; AData: PByte;
  ALen: Integer): TMyResultState;
var
  Pkt: TMyPacket;
  W, S: Word;
begin
  Pkt.Seq := 0;
  Pkt.Data := AData;
  Pkt.Len := ALen;

  if FHaveError then
    Exit(myFailed);

  { ---- an ERR packet ends the exchange wherever it appears ---- }
  if AFirst = $FF then
  begin
    MyParseError(Pkt, FError);
    FHaveError := True;
    FState := myFailed;
    Exit(myFailed);
  end;

  case FState of
    myNeedColumnCount:
    begin
      { An OK with no result set: 0x00. }
      if AFirst = $00 then
      begin
        MyParseOk(Pkt, FAffected, FLastInsertId);
        FIsResultSet := False;
        FState := myDone;
        Exit(myDone);
      end;
      if AFirst = $FE then
        { an EOF where a column count was expected: nothing to read }
      begin
        FIsResultSet := False;
        FState := myDone;
        Exit(myDone);
      end;
      { Otherwise the first byte is a length-encoded column count. It is a
        SMALL integer in practice: this client reads the one-byte form, and a
        count above 250 (the 0xFC form) is refused rather than misread. }
      if AFirst >= $FC then
      begin
        FHaveError := True;
        FError.Message := Format('a MySQL result set with %d columns needs ' +
          'the multi-byte count form, which this client does not read', [AFirst]);
        FState := myFailed;
        Exit(myFailed);
      end;
      FExpectedColumns := AFirst;
      SetLength(FColumns, 0);
      FColumnSeen := 0;
      FIsResultSet := FExpectedColumns > 0;
      if FExpectedColumns = 0 then
        FState := myDone
      else
        FState := myNeedColumnDefs;
      Exit(FState);
    end;

    myNeedColumnDefs:
    begin
      ParseColumnDefinition(Pkt);
      Exit(FState);
    end;

    myNeedRowEof:
    begin
      { The EOF that terminates the column definitions. }
      if AFirst = $FE then
      begin
        MyParseEof(Pkt, W, S);
        FState := myNeedRows;
        Exit(myNeedRows);
      end;
      { Some servers send rows straight after the definitions when
        CLIENT_DEPRECATE_EOF is on — that flag is NOT sent by this client, so
        this is a row. }
      if FIsBinaryRows then
        ParseBinaryRow(Pkt.Data, Pkt.Len)
      else
        ParseRow(Pkt);
      Exit(FState);
    end;

    myNeedRows:
    begin
      if AFirst = $FE then
      begin
        MyParseEof(Pkt, FWarnings, S);
        FState := myDone;
        Exit(myDone);
      end;
      if FIsBinaryRows then
        ParseBinaryRow(Pkt.Data, Pkt.Len)
      else
        ParseRow(Pkt);
      Exit(FState);
    end;
  else
    Exit(FState);
  end;
end;

procedure TMyQueryResult.ParseBinaryRow(AData: PByte; ALen: Integer);
var
  Pos, I, BitmapLen, Bit, ValueLen: Integer;
  Row, V: TSerializable;
  Raw: AnsiString;
  I64: Int64;
  D: Double;
  NullBit: Boolean;
  P: PByte;
  U: LongWord;
  W: Word;
begin
  if (AData = nil) or (ALen < 2) then
  begin
    FHaveError := True;
    FError.Message := 'a binary row is empty';
    FState := myFailed;
    Exit;
  end;

  { A BINARY row: 0x00 header, then the null bitmap, then the values IN ORDER.
    THE BITMAP HAS AN OFFSET OF 2: bit 2 is the first column (bit 0 is the
    header byte, bit 1 unused). COM_STMT_EXECUTE's PARAMETER bitmap has offset
    0 - the two differ, and getting it wrong shifts every null by two columns. }
  BitmapLen := (FExpectedColumns + 7 + 2) div 8;
  Pos := 1 + BitmapLen;
  if Pos > ALen then
  begin
    FHaveError := True;
    FError.Message := 'a binary row is shorter than its null bitmap';
    FState := myFailed;
    Exit;
  end;

  Row := ValueAggregate(vkMap);
  for I := 0 to FExpectedColumns - 1 do
  begin
    Bit := I + 2;
    NullBit := (AData[1 + (Bit div 8)] and (1 shl (Bit mod 8))) <> 0;

    if NullBit then
      V := ValueNull
    else
      case FColumns[I].FieldType of
        MyTypeTiny:
        begin
          if Pos + 1 > ALen then begin FState := myFailed; FHaveError := True; Exit; end;
          { sign-extend from 8 bits without a range-checked conversion }
          U := AData[Pos];
          if U >= 128 then
            I64 := Int64(U) - 256
          else
            I64 := Int64(U);
          V := ValueInt64(I64);
          Inc(Pos, 1);
        end;
        MyTypeShort, MyTypeYear:
        begin
          if Pos + 2 > ALen then begin FState := myFailed; FHaveError := True; Exit; end;
          W := Word(AData[Pos]) or (Word(AData[Pos + 1]) shl 8);
          if W >= $8000 then
            I64 := Int64(W) - 65536
          else
            I64 := Int64(W);
          V := ValueInt64(I64);
          Inc(Pos, 2);
        end;
        MyTypeLong, MyTypeInt24:
        begin
          if Pos + 4 > ALen then begin FState := myFailed; FHaveError := True; Exit; end;
          U := LongWord(AData[Pos]) or (LongWord(AData[Pos + 1]) shl 8) or
               (LongWord(AData[Pos + 2]) shl 16) or (LongWord(AData[Pos + 3]) shl 24);
          if U >= $80000000 then
            I64 := Int64(U) - Int64($100000000)
          else
            I64 := Int64(U);
          V := ValueInt64(I64);
          Inc(Pos, 4);
        end;
        MyTypeLongLong:
        begin
          if Pos + 8 > ALen then begin FState := myFailed; FHaveError := True; Exit; end;
          Move((AData + Pos)^, I64, 8);
          V := ValueInt64(I64);
          Inc(Pos, 8);
        end;
        MyTypeDouble:
        begin
          if Pos + 8 > ALen then begin FState := myFailed; FHaveError := True; Exit; end;
          Move((AData + Pos)^, D, 8);
          V := ValueDouble(D);
          Inc(Pos, 8);
        end;
        MyTypeFloat:
        begin
          if Pos + 4 > ALen then begin FState := myFailed; FHaveError := True; Exit; end;
          D := 0;
          Move((AData + Pos)^, D, 4);
          V := ValueDouble(D);
          Inc(Pos, 4);
        end;
      else
        begin
          { every variable-width type is a length-encoded string here }
          P := nil;
          ValueLen := 0;
          if not MyReadLenEncString(AData, ALen, Pos, P, ValueLen, NullBit) then
          begin
            FHaveError := True;
            FError.Message := 'a binary row''s value is truncated';
            FState := myFailed;
            Exit;
          end;
          SetLength(Raw, ValueLen);
          if ValueLen > 0 then
            Move(P^, Raw[1], ValueLen);
          V := ValueBytes(@FArena, PByte(PAnsiChar(Raw)), PtrUInt(ValueLen));
        end;
      end;

    ValueAppend(@FArena, Row, ValueString(@FArena, FColumns[I].Name));
    ValueAppend(@FArena, Row, V);
  end;

  SetLength(FRows, Length(FRows) + 1);
  FRows[High(FRows)] := Row;
end;


function TMyQueryResult.RowCount: Integer;
begin
  Result := Length(FRows);
end;

function TMyQueryResult.Row(AIndex: Integer): TSerializable;
begin
  if (AIndex < 0) or (AIndex >= Length(FRows)) then
    Exit(ValueNull);
  Result := FRows[AIndex];
end;

{ The TDataFrame column kind for a MySQL field type - the SAME mapping the row
  decoder uses (MyValueKindFor), so the frame's kinds and the cells' kinds
  cannot disagree. }
function KindOfMyField(AFieldType: Byte): TColumnKind;
begin
  case MyValueKindFor(AFieldType) of
    vkInt64: Result := ckInt64;
    vkDouble: Result := ckDouble;
    vkBytes: Result := ckText;
  else
    Result := ckAny;
  end;
end;

function TMyQueryResult.ToDataFrame: TDataFrame;
var
  I, C: Integer;
  Row: array of TSerializable;
  State: PSerializableChunk;
  Idx, Col: Integer;
  Key, Val: TSerializable;
begin
  Result := TDataFrame.Create;
  try
    for C := 0 to High(FColumns) do
      Result.AddColumn(FColumns[C].Name, KindOfMyField(FColumns[C].FieldType));
    SetLength(Row, Length(FColumns));
    for I := 0 to Length(FRows) - 1 do
    begin
      { A row is a vkMap of (name, value) pairs and the frame is positional, so
        the pairs are walked back into column order. }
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
      Result.AddRow(Row);
    end;
  except
    Result.Free;
    raise;
  end;
end;

end.
