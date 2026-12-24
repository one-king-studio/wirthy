unit Wirthy.MyProtocol;
{ The MySQL CLASSIC wire protocol's framing and message shapes: bytes in, bytes
  out. No socket, no reactor.

  THE FRAMING IS NOT POSTGRES'S. A MySQL packet is:

      3-byte LITTLE-endian payload length | 1-byte sequence id | payload

  The length EXCLUDES its own 4 bytes (Postgres's counts itself and has a type
  byte). A payload of 0xFFFFFF bytes is split: the first packet carries exactly
  0xFFFFFF, the remainder follows in the next packet; a payload of exactly
  0xFFFFFF is followed by an empty packet so the receiver knows it ended.

  The SEQUENCE ID restarts at 0 for every new command, and increments across
  every packet of one exchange. The server's greeting is seq 0; the client's
  handshake response is seq 1.

  WHAT IS IN THIS UNIT: the packet codec, the v10 server greeting, the client
  handshake response, the CommandComplete/Error/EOF packets, and the command
  builders (COM_QUERY, COM_PING, COM_QUIT, COM_INIT_DB).

  IT REFUSES FACTS IT CANNOT REPRESENT, like the Postgres framer: a length
  larger than the ceiling is refused before the bytes arrive. }

{$mode delphi}{$H+}

interface

uses
  SysUtils;

const
  { A single packet's payload cannot exceed this; the framing is 3 bytes. }
  MyMaxPacketPayload = $FFFFFF;

  { The ceiling on a whole packet body this client will buffer. A MySQL row
    that needs more than 64 MiB is not something a client should assemble. }
  MyDefaultMaxPacket = 64 * 1024 * 1024;

  { Capability flags we send. Only the ones this client implements. }
  MyClientProtocol41    = $00000200;
  MyClientSSL           = $00000800;   { the client wants TLS }
  MyClientSecureConn    = $00008000;   { length-prefixed auth response }
  MyClientConnectWithDb = $00000008;
  MyClientPluginAuth    = $00080000;   { send the plugin name }
  MyClientLongFlag      = $00000004;
  MyClientTransactions  = $00200000;

  { MySQL field type codes. The framing unit owns the wire numbers; MyQuery
    and the statement binder both read them from here. }
  MyTypeDecimal = 0;
  MyTypeTiny = 1;
  MyTypeShort = 2;
  MyTypeLong = 3;
  MyTypeFloat = 4;
  MyTypeDouble = 5;
  MyTypeNull = 6;
  MyTypeLongLong = 8;
  MyTypeInt24 = 9;
  MyTypeYear = 13;
  MyTypeVarString = 253;
  MyTypeString = 254;

  { Command bytes. }
  MyComQuit = $01;
  MyComQuery = $03;
  MyComPing = $0e;
  MyComInitDb = $02;
  { The prepared-statement commands. COM_STMT_EXECUTE is what makes a parameter
    BOUND rather than interpolated - the security boundary the SPEC names. }
  MyComStmtPrepare = $16;
  MyComStmtExecute = $17;
  MyComStmtClose = $19;

type
  { One framed packet. Data is a VIEW into the caller's buffer. }
  TMyPacket = record
    Seq: Byte;
    Data: PByte;
    Len: Integer;
  end;

  TMyFrameOutcome = (
    myOk,        { a whole packet was read }
    myNeedMore,  { not enough bytes yet; nothing consumed }
    myTooBig,    { the declared length exceeds the ceiling }
    myBadLength); { the length is zero and the packet is malformed in context }

  { The server's v10 greeting, parsed. }
  TMyHandshake = record
    ServerVersion: string;
    ConnectionId: LongWord;
    Capabilities: LongWord;
    { 20 bytes: the first 8 come before the filler, the next 12 after the
      reserved block. This record assembles them. }
    Scramble: array[0..19] of Byte;
    ScrambleLen: Integer;
    Charset: Byte;
    StatusFlags: Word;
    AuthPluginName: string;
  end;

  TMyError = record
    Code: Word;
    SqlState: string;    { five characters, e.g. '42000'; '' when absent }
    Message: string;
  end;

  { What a first response byte means. }
  TMyReplyKind = (mrOk, mrError, mrEof, mrColumnCount, mrAuthMoreData,
    mrAuthSwitch, mrRow);

  { Classify the first byte of a server packet. }
  function MyReplyKindOf(AFirst: Byte): TMyReplyKind;

{ ---- the packet codec ---- }

{ Read one packet from the front of AData/ALen. On myOk, APkt.Data points into
  AData and APkt.Len is the payload length; the caller advances by 4 + APkt.Len
  (use MyPacketFramedLength). On myNeedMore, nothing is consumed. }
function MyReadPacket(AData: PByte; ALen: Integer; AMaxPacket: Integer;
  out APkt: TMyPacket; out AErr: string): TMyFrameOutcome;

{ The bytes a packet occupies on the wire: 4 + payload length. }
function MyPacketFramedLength(APayloadLen: Integer): Integer;

{ Build one packet (a single frame). Refuses a payload above the framing limit. }
function MyFrame(Aseq: Byte; const APayload: AnsiString): AnsiString;

{ Build a payload larger than one frame as the split series the protocol
  requires: chunks of 0xFFFFFF followed by the remainder, with an extra empty
  packet when the length is an exact multiple. }
function MyFrameSplit(Aseq: Byte; const APayload: AnsiString): AnsiString;

{ ---- the server greeting ---- }

{ Parse the v10 handshake packet. False with AErr when the version is not 10 or
  the packet is truncated. }
function MyParseHandshake(const APkt: TMyPacket; out AHs: TMyHandshake;
  out AErr: string): Boolean;

{ The client's handshake response (protocol 41), given the server greeting and
  the caller's credentials. AuthResponse is the scramble the auth layer built
  (empty for an empty password). }
function MyHandshakeResponse(const AHs: TMyHandshake; const AUser, ADatabase,
  APluginName: string; const AAuthResponse: AnsiString): AnsiString;

{ The 32-byte SSLRequest: capability flags WITH CLIENT_SSL, max packet, the
  charset byte, then 23 zero bytes. Sent INSTEAD of the handshake response, on
  the plaintext socket; the server answers nothing - the CLIENT then wraps the
  socket in TLS and sends the real handshake response over it. }
function MySslRequest: AnsiString;

{ ---- the packets after the handshake ---- }

function MyCommand(Acmd: Byte; const APayload: AnsiString): AnsiString;

{ A COM_QUERY payload (the SQL, no NUL). }
function MyQuery(const ASql: string): AnsiString;

{ Parse an OK packet (0x00 ...). Returns the affected-rows and last-insert-id. }
procedure MyParseOk(const APkt: TMyPacket; out AAffectedRows, ALastInsertId: Int64);

{ Parse an ERR packet (0xff ...): code, SQLSTATE, message — the engine's own. }
procedure MyParseError(const APkt: TMyPacket; out AErr: TMyError);

{ Parse an EOF packet (0xfe with length < 9): warnings and status flags. }
procedure MyParseEof(const APkt: TMyPacket; out AWarnings: Word; out AStatus: Word);

{ Read a length-encoded integer at APos within AData. Returns the value and
  advances APos. A NULL marker (0xfb) returns False with AIsNull set. }
function MyReadLenEncInt(AData: PByte; ALen: Integer; var APos: Integer;
  out AValue: QWord; out AIsNull: Boolean): Boolean;

{ Read a length-encoded string (integer length + bytes) at APos. A NULL marker
  (0xfb) yields False with AIsNull set. The result is a VIEW into AData. }
function MyReadLenEncString(AData: PByte; ALen: Integer; var APos: Integer;
  out AValue: PByte; out AValueLen: Integer; out AIsNull: Boolean): Boolean;

{ ---- the prepared-statement packets ---- }

{ The COM_STMT_PREPARE payload: the command byte then the SQL. The SQL keeps
  its `?` placeholders - the values never appear here. }
function MyPrepareStatement(const ASql: string): AnsiString;

{ The prepared-statement OK packet: statement id, the column count and the
  parameter count. }
type
  TMyPrepareOk = record
    StatementId: LongWord;
    NumColumns: Word;
    NumParams: Word;
  end;

function MyParsePrepareOk(const APkt: TMyPacket; out AOk: TMyPrepareOk): Boolean;

{ COM_STMT_EXECUTE, with parameters BOUND.

  THE BOUND PARAMETERS ARE TYPES FIRST, THEN VALUES - a layout a first
  attempt got wrong (interleaving them earns `Incorrect arguments to
  mysqld_stmt_execute` from the server). The null bitmap covers the parameters:
  one bit per parameter, in bytes of (count + 7) div 8, starting at bit 0 for
  the FIRST parameter (a binary row's bitmap starts at bit 2 - they differ).

  ATypes is the MySQL field type per parameter; AValues the raw bytes in the
  same order, already formatted for the type (an 8-byte little-endian LONGLONG,
  or the text of a VAR_STRING). An AIsNull[i] True parameter contributes no
  value bytes and its bit is set. }
function MyExecuteStatement(AStatementId: LongWord;
  const ATypes: array of Byte; const AValues: array of AnsiString;
  const AIsNull: array of Boolean): AnsiString;


implementation

function MyReplyKindOf(AFirst: Byte): TMyReplyKind;
begin
  case AFirst of
    $00: Result := mrOk;
    $ff: Result := mrError;
    $fe: Result := mrEof;
    $01: Result := mrAuthMoreData;
  else
    Result := mrRow;   { ANOTHER: the caller knows by position }
  end;
end;

function MyPacketFramedLength(APayloadLen: Integer): Integer;
begin
  Result := 4 + APayloadLen;
end;

function MyReadPacket(AData: PByte; ALen: Integer; AMaxPacket: Integer;
  out APkt: TMyPacket; out AErr: string): TMyFrameOutcome;
var
  Declared: Integer;
begin
  APkt.Seq := 0;
  APkt.Data := nil;
  APkt.Len := 0;
  AErr := '';

  if (AData = nil) or (ALen < 4) then
    Exit(myNeedMore);

  Declared := Integer(AData[0]) or (Integer(AData[1]) shl 8) or
    (Integer(AData[2]) shl 16);

  { A packet can be larger than the ceiling only by claim: refused before the
    bytes arrive, like the Postgres framer. }
  if Declared > AMaxPacket then
  begin
    AErr := Format('MySQL packet claims %d bytes, above the %d ceiling',
      [Declared, AMaxPacket]);
    Exit(myTooBig);
  end;

  if ALen < 4 + Declared then
    Exit(myNeedMore);

  APkt.Seq := AData[3];
  APkt.Data := AData + 4;
  APkt.Len := Declared;
  Result := myOk;
end;

function MyFrame(Aseq: Byte; const APayload: AnsiString): AnsiString;
var
  N: Integer;
begin
  N := Length(APayload);
  if N > MyMaxPacketPayload then
    raise Exception.CreateFmt(
      'MyFrame: payload of %d bytes exceeds one frame (%d); use MyFrameSplit',
      [N, MyMaxPacketPayload]);
  SetLength(Result, 4 + N);
  Result[1] := AnsiChar(N and $FF);
  Result[2] := AnsiChar((N shr 8) and $FF);
  Result[3] := AnsiChar((N shr 16) and $FF);
  Result[4] := AnsiChar(Aseq);
  if N > 0 then
    Move(PAnsiChar(APayload)^, Result[5], N);
end;

function MyFrameSplit(Aseq: Byte; const APayload: AnsiString): AnsiString;
var
  Off, Chunk, N: Integer;
  SeqB: Byte;
  Part: AnsiString;
begin
  Result := '';
  N := Length(APayload);
  Off := 0;
  SeqB := Aseq;
  repeat
    Chunk := N - Off;
    if Chunk > MyMaxPacketPayload then
      Chunk := MyMaxPacketPayload;
    if Chunk > 0 then
      Part := Copy(APayload, Off + 1, Chunk)
    else
      Part := '';
    Result := Result + MyFrame(SeqB, Part);
    Inc(SeqB);
    Inc(Off, Chunk);
  until Off >= N;
  { AN EXACT MULTIPLE OF THE FRAME LIMIT NEEDS A TRAILING EMPTY PACKET. With
    the loop above, a payload of exactly 0xFFFFFF ends after one full frame and
    the receiver cannot tell whether more follows: the protocol says the sender
    MUST append an empty packet. Without it the payload looks truncated for any
    length that lands on the boundary. }
  if (N > 0) and ((N mod MyMaxPacketPayload) = 0) then
    Result := Result + MyFrame(SeqB, '');
end;

function MyParseHandshake(const APkt: TMyPacket; out AHs: TMyHandshake;
  out AErr: string): Boolean;
var
  P, EndPos, J, ScrambleWanted: Integer;
  CapLow, CapHigh: Word;
  Scramble2: Integer;
  Rest: Integer;

  function ReadCString(out S: string): Boolean;
  var
    K: Integer;
  begin
    S := '';
    K := P;
    while K < EndPos do
    begin
      if APkt.Data[K] = 0 then
      begin
        SetLength(S, K - P);
        if K > P then
          Move((APkt.Data + P)^, S[1], K - P);
        P := K + 1;
        Exit(True);
      end;
      Inc(K);
    end;
    Result := False;
  end;

begin
  Result := False;
  AErr := '';
  AHs.ServerVersion := '';
  AHs.ConnectionId := 0;
  AHs.Capabilities := 0;
  AHs.ScrambleLen := 0;
  AHs.Charset := 0;
  AHs.StatusFlags := 0;
  AHs.AuthPluginName := '';

  if (APkt.Data = nil) or (APkt.Len < 1) then
  begin
    AErr := 'MySQL handshake packet is empty';
    Exit;
  end;
  if APkt.Data[0] <> 10 then
  begin
    AErr := Format('unsupported MySQL handshake version %d (this client speaks 10)',
      [APkt.Data[0]]);
    Exit;
  end;

  P := 1;
  EndPos := APkt.Len;
  if not ReadCString(AHs.ServerVersion) then
  begin
    AErr := 'MySQL handshake has no server version terminator';
    Exit;
  end;

  { connection id (4) + auth-plugin-data-part-1 (8) + filler (1) = 13 bytes }
  if P + 13 > EndPos then
  begin
    AErr := 'MySQL handshake is truncated before the capability flags';
    Exit;
  end;
  Move((APkt.Data + P)^, AHs.ConnectionId, 4);
  Inc(P, 4);
  Move((APkt.Data + P)^, AHs.Scramble[0], 8);
  Inc(P, 8);
  Inc(P, 1);   { the filler }

  if P + 2 > EndPos then
  begin
    AErr := 'MySQL handshake has no capability flags';
    Exit;
  end;
  CapLow := Word(APkt.Data[P]) or (Word(APkt.Data[P + 1]) shl 8);
  Inc(P, 2);

  if P + 1 + 2 + 2 + 1 + 10 > EndPos then
  begin
    { The v10 tail. A server could be old; refuse rather than guess. }
    AErr := 'MySQL handshake is truncated in its v10 tail';
    Exit;
  end;
  AHs.Charset := APkt.Data[P];
  Inc(P, 1);
  AHs.StatusFlags := Word(APkt.Data[P]) or (Word(APkt.Data[P + 1]) shl 8);
  Inc(P, 2);
  CapHigh := Word(APkt.Data[P]) or (Word(APkt.Data[P + 1]) shl 8);
  Inc(P, 2);
  AHs.Capabilities := LongWord(CapLow) or (LongWord(CapHigh) shl 16);
  Inc(P, 1 + 10);   { auth-plugin-data-length + reserved }

  { The second scramble half is 12 bytes (plus a NUL in older servers). }
  Scramble2 := 0;
  if (AHs.Capabilities and MyClientSecureConn) <> 0 then
  begin
    Scramble2 := 12;
    if P + Scramble2 > EndPos then
    begin
      AErr := 'MySQL handshake is truncated in its scramble';
      Exit;
    end;
    Move((APkt.Data + P)^, AHs.Scramble[8], Scramble2);
    Inc(P, Scramble2);
    if (P < EndPos) and (APkt.Data[P] = 0) then
      Inc(P);
  end;
  AHs.ScrambleLen := 8 + Scramble2;

  { The plugin name, when the server advertises CLIENT_PLUGIN_AUTH. }
  if (AHs.Capabilities and MyClientPluginAuth) <> 0 then
  begin
    Rest := P;
    J := P;
    while (J < EndPos) and (APkt.Data[J] <> 0) do
      Inc(J);
    SetLength(AHs.AuthPluginName, J - Rest);
    if J > Rest then
      Move((APkt.Data + Rest)^, AHs.AuthPluginName[1], J - Rest);
    P := J + 1;
  end;

  Result := True;
  ScrambleWanted := 0;
  if ScrambleWanted <> 0 then ;   { silence the hint about an unused local }
end;

function MyHandshakeResponse(const AHs: TMyHandshake; const AUser, ADatabase,
  APluginName: string; const AAuthResponse: AnsiString): AnsiString;
var
  Caps: LongWord;
  User, Db, Plugin: AnsiString;
  N, Alen: Integer;
begin
  Caps := MyClientProtocol41 or MyClientSecureConn or MyClientLongFlag or
    MyClientTransactions;
  if APluginName <> '' then
    Caps := Caps or MyClientPluginAuth;
  if ADatabase <> '' then
    Caps := Caps or MyClientConnectWithDb;
  Caps := Caps and AHs.Capabilities;

  User := AnsiString(AUser);
  Db := AnsiString(ADatabase);
  Plugin := AnsiString(APluginName);
  Alen := 1 + Length(User) + 1 + 1 + Length(AAuthResponse);

  Result := '';
  SetLength(Result, 4 + 4 + 1 + 23 + Alen + Length(Db) + 1 + Length(Plugin) + 1);
  N := 1;
  Result[N] := AnsiChar(Caps and $FF);
  Result[N + 1] := AnsiChar((Caps shr 8) and $FF);
  Result[N + 2] := AnsiChar((Caps shr 16) and $FF);
  Result[N + 3] := AnsiChar((Caps shr 24) and $FF);
  Inc(N, 4);
  { max packet size 16 MiB }
  Result[N] := #0; Result[N + 1] := #0; Result[N + 2] := #0;
  Result[N + 3] := #0; Inc(N, 4);
  Result[N] := #$21; Inc(N);       { charset 33 = utf8_general_ci }
  FillChar(Result[N], 23, 0); Inc(N, 23);
  if Length(User) > 0 then
  begin
    Move(PAnsiChar(User)^, Result[N], Length(User));
    Inc(N, Length(User));
  end;
  Result[N] := #0; Inc(N);
  Result[N] := AnsiChar(Length(AAuthResponse)); Inc(N);
  if Length(AAuthResponse) > 0 then
  begin
    Move(PAnsiChar(AAuthResponse)^, Result[N], Length(AAuthResponse));
    Inc(N, Length(AAuthResponse));
  end;
  if ADatabase <> '' then
  begin
    Move(PAnsiChar(Db)^, Result[N], Length(Db));
    Inc(N, Length(Db));
    Result[N] := #0; Inc(N);
  end;
  if APluginName <> '' then
  begin
    Move(PAnsiChar(Plugin)^, Result[N], Length(Plugin));
    Inc(N, Length(Plugin));
    Result[N] := #0; Inc(N);
  end;
  SetLength(Result, N - 1);
end;

function MySslRequest: AnsiString;
var
  Caps: LongWord;
begin
  Caps := MyClientProtocol41 or MyClientSecureConn or MyClientPluginAuth or
    MyClientLongFlag or MyClientTransactions or MyClientSSL;
  SetLength(Result, 32);
  Result[1] := AnsiChar(Caps and $FF);
  Result[2] := AnsiChar((Caps shr 8) and $FF);
  Result[3] := AnsiChar((Caps shr 16) and $FF);
  Result[4] := AnsiChar((Caps shr 24) and $FF);
  Result[5] := #0; Result[6] := #0; Result[7] := #0; Result[8] := #0;
  Result[9] := #$21;
  FillChar(Result[10], 23, 0);
end;

function MyCommand(Acmd: Byte; const APayload: AnsiString): AnsiString;
begin
  Result := AnsiChar(Acmd) + APayload;
end;

{ ---- the prepared-statement packets ---- }

{ The COM_STMT_PREPARE payload: the command byte then the SQL. The SQL keeps
  its `?` placeholders - the values never appear here. }
function MyPrepareStatement(const ASql: string): AnsiString;
begin
  Result := AnsiChar(MyComStmtPrepare) + AnsiString(ASql);
end;

function MyQuery(const ASql: string): AnsiString;
begin
  Result := AnsiChar(MyComQuery) + AnsiString(ASql);
end;

function MyParsePrepareOk(const APkt: TMyPacket; out AOk: TMyPrepareOk): Boolean;
begin
  AOk.StatementId := 0;
  AOk.NumColumns := 0;
  AOk.NumParams := 0;
  Result := False;
  { 0x00, statement id (4, little-endian), num columns (2), num params (2) }
  if (APkt.Data = nil) or (APkt.Len < 9) or (APkt.Data[0] <> $00) then
    Exit;
  Move((APkt.Data + 1)^, AOk.StatementId, 4);
  AOk.NumColumns := Word(APkt.Data[5]) or (Word(APkt.Data[6]) shl 8);
  AOk.NumParams := Word(APkt.Data[7]) or (Word(APkt.Data[8]) shl 8);
  Result := True;
end;

function MyExecuteStatement(AStatementId: LongWord;
  const ATypes: array of Byte; const AValues: array of AnsiString;
  const AIsNull: array of Boolean): AnsiString;
var
  N, I, BitmapLen, NulBit: Integer;
  Bitmap: array[0..63] of Byte;
  Types, Values, BitmapStr: AnsiString;
begin
  N := Length(ATypes);
  if (Length(AValues) <> N) or (Length(AIsNull) <> N) then
    raise Exception.CreateFmt(
      'MyExecuteStatement: %d types, %d values, %d null flags - they must match',
      [N, Length(AValues), Length(AIsNull)]);

  BitmapLen := (N + 7) div 8;
  if BitmapLen > SizeOf(Bitmap) then
    raise Exception.CreateFmt('MyExecuteStatement: %d parameters is above the ' +
      '%d this client builds a null bitmap for', [N, SizeOf(Bitmap) * 8]);
  FillChar(Bitmap, SizeOf(Bitmap), 0);
  for I := 0 to N - 1 do
    if AIsNull[I] then
    begin
      { For COM_STMT_EXECUTE the null bitmap starts at offset 0 for the FIRST
        parameter (unlike a binary row, which has an offset of 2). }
      NulBit := I;
      Bitmap[NulBit div 8] := Bitmap[NulBit div 8] or (1 shl (NulBit mod 8));
    end;

  { TYPES FIRST, THEN VALUES. }
  Types := '';
  for I := 0 to N - 1 do
    Types := Types + AnsiChar(ATypes[I]) + #$00;   { the flag byte: 0 = signed }

  Values := '';
  for I := 0 to N - 1 do
  begin
    if AIsNull[I] then
      Continue;
    { A STRING carries a length-encoded prefix; a fixed-width number is written
      RAW, little-endian, with no prefix. The caller has already formatted the
      bytes for its type (an 8-byte LONGLONG, or the text of a VAR_STRING). }
    if ATypes[I] in [MyTypeVarString, MyTypeString, MyTypeDecimal] then
      Values := Values + AnsiChar(Length(AValues[I])) + AValues[I]
    else
      Values := Values + AValues[I];
  end;

  { THE NULL BITMAP, WITH AN EXPLICIT LOOP. `Copy(PAnsiChar(@Bitmap[0]), 1,
    BitmapLen)` looks right and is not: Copy on a PAnsiChar reads to the first
    NUL, and a bitmap with no NULLs IS a zero byte - so it produced an EMPTY
    string and the whole payload shifted one byte, which the server answers
    `Incorrect arguments to mysqld_stmt_execute`. }
  BitmapStr := '';
  for I := 0 to BitmapLen - 1 do
    BitmapStr := BitmapStr + AnsiChar(Bitmap[I]);

  Result := AnsiChar(MyComStmtExecute) +
    AnsiChar(AStatementId and $FF) +
    AnsiChar((AStatementId shr 8) and $FF) +
    AnsiChar((AStatementId shr 16) and $FF) +
    AnsiChar((AStatementId shr 24) and $FF) +
    #$00 +                                { flags: CURSOR_TYPE_NO_CURSOR }
    #$01#$00#$00#$00 +                    { iteration count = 1 }
    BitmapStr +
    #$01 +                                { new-params-bound-flag = 1 }
    Types + Values;
end;

function MyReadLenEncInt(AData: PByte; ALen: Integer; var APos: Integer;
  out AValue: QWord; out AIsNull: Boolean): Boolean;
var
  B: Byte;
begin
  AValue := 0;
  AIsNull := False;
  if APos >= ALen then
    Exit(False);
  B := AData[APos];
  if B < $FB then
  begin
    AValue := B;
    Inc(APos);
    Exit(True);
  end;
  case B of
    $FB:
    begin
      AIsNull := True;
      Inc(APos);
      Exit(False);
    end;
    $FC:
    begin
      if APos + 3 > ALen then
        Exit(False);
      AValue := QWord(AData[APos + 1]) or (QWord(AData[APos + 2]) shl 8);
      Inc(APos, 3);
      Exit(True);
    end;
    $FD:
    begin
      if APos + 4 > ALen then
        Exit(False);
      AValue := QWord(AData[APos + 1]) or (QWord(AData[APos + 2]) shl 8) or
        (QWord(AData[APos + 3]) shl 16);
      Inc(APos, 4);
      Exit(True);
    end;
    $FE:
    begin
      if APos + 9 > ALen then
        Exit(False);
      Move((AData + APos + 1)^, AValue, 8);
      Inc(APos, 9);
      Exit(True);
    end;
  end;
  Result := False;
end;

function MyReadLenEncString(AData: PByte; ALen: Integer; var APos: Integer;
  out AValue: PByte; out AValueLen: Integer; out AIsNull: Boolean): Boolean;
var
  L: QWord;
begin
  AValue := nil;
  AValueLen := 0;
  AIsNull := False;
  if not MyReadLenEncInt(AData, ALen, APos, L, AIsNull) then
    Exit(False);
  if AIsNull then
    Exit(False);
  if APos + Integer(L) > ALen then
    Exit(False);
  AValue := AData + APos;
  AValueLen := Integer(L);
  Inc(APos, Integer(L));
  Result := True;
end;

procedure MyParseOk(const APkt: TMyPacket; out AAffectedRows, ALastInsertId: Int64);
var
  Pos: Integer;
  V: QWord;
  Null: Boolean;
begin
  AAffectedRows := 0;
  ALastInsertId := 0;
  if (APkt.Data = nil) or (APkt.Len < 1) then
    Exit;
  Pos := 1;
  if MyReadLenEncInt(APkt.Data, APkt.Len, Pos, V, Null) then
    AAffectedRows := Int64(V);
  if MyReadLenEncInt(APkt.Data, APkt.Len, Pos, V, Null) then
    ALastInsertId := Int64(V);
end;

procedure MyParseError(const APkt: TMyPacket; out AErr: TMyError);
var
  Pos: Integer;
  Code: Word;
  StateLen: Byte;
begin
  AErr.Code := 0;
  AErr.SqlState := '';
  AErr.Message := '';
  if (APkt.Data = nil) or (APkt.Len < 3) then
    Exit;
  Code := Word(APkt.Data[1]) or (Word(APkt.Data[2]) shl 8);
  AErr.Code := Code;
  Pos := 3;
  if (APkt.Len > 9) and (APkt.Data[3] = Ord('#')) then
  begin
    StateLen := 5;
    SetLength(AErr.SqlState, StateLen);
    Move((APkt.Data + 4)^, AErr.SqlState[1], StateLen);
    Inc(Pos, 1 + StateLen);
  end;
  SetLength(AErr.Message, APkt.Len - Pos);
  if APkt.Len > Pos then
    Move((APkt.Data + Pos)^, AErr.Message[1], APkt.Len - Pos);
end;

procedure MyParseEof(const APkt: TMyPacket; out AWarnings: Word; out AStatus: Word);
begin
  AWarnings := 0;
  AStatus := 0;
  if (APkt.Data = nil) or (APkt.Len < 5) then
    Exit;
  AWarnings := Word(APkt.Data[1]) or (Word(APkt.Data[2]) shl 8);
  AStatus := Word(APkt.Data[3]) or (Word(APkt.Data[4]) shl 8);
end;

end.
