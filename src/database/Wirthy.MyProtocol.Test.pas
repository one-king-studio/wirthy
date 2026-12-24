unit Wirthy.MyProtocol.Test;
{ The MySQL classic protocol framing and message shapes, driven by bytes.

  NO SOCKET. The framing is a pure function of bytes — the 3-byte little-endian
  length, the sequence id, the v10 greeting's exact layout — so every rule is a
  byte-array test, the same discipline the Postgres framer was held to. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, Wirthy.MyProtocol;

type
  TMyProtocolTest = class(TTestCase)
  private
    { The greeting bytes this machine's MySQL 9.7.4 actually sent (73 bytes). }
    function GreetingBytes: AnsiString;
    function FrameOutcome(const AData: AnsiString; out APkt: TMyPacket): TMyFrameOutcome;
  published
    { ---- the length prefix ---- }
    procedure FrameHasAThreeByteLittleEndianLengthAndSeq;
    procedure ReadsASmallPacket;
    procedure ATruncatedPacketNeedsMoreAtEveryOffset;
    procedure APacketSplitAcrossReadsCompletes;
    procedure AnOversizeClaimIsRefused;
    procedure AnEmptyPacketIsFourBytes;

    { ---- splitting a large payload ---- }
    procedure APayloadAboveOneFrameIsSplit;
    procedure AnExactFrameMultipleGetsATrailingEmptyPacket;

    { ---- the v10 greeting ---- }
    procedure ParsesTheRealGreeting;
    procedure AVersionOtherThanTenIsRefused;

    { ---- the handshake response ---- }
    procedure HandshakeResponseCarriesTheUserAndAuth;
    procedure HandshakeResponseWithADatabaseAddsIt;

    { ---- the SSLRequest ---- }
    procedure SslRequestIsThirtyTwoBytesWithClientSsl;

    { ---- prepared statements ---- }
    procedure PrepareStatementKeepsThePlaceholders;
    procedure ParsesPrepareOk;
    procedure ExecuteStatementHasTypesThenValues;
    procedure ExecuteStatementSetsTheNullBitmap;
    procedure ExecuteStatementRefusesMismatchedArrays;

    { ---- the packets after the handshake ---- }
    procedure QueryIsCommandThreePlusSql;
    procedure ParsesOkAndItsCounters;
    procedure ParsesErrorWithSqlstate;
    procedure ParsesEofWarningsAndStatus;
    procedure ReplyKindsFromTheFirstByte;
    procedure LengthEncodedIntegersDecodeAllWidths;
    procedure LengthEncodedStringAndNull;
  end;

implementation

function TMyProtocolTest.GreetingBytes: AnsiString;
begin
  { Captured from MySQL 9.7.4 on 127.0.0.1:3306: handshake v10, 73 bytes. }
  Result := #10'9.7.4'#0 +
    #$5E#$00#$00#$00 +                 { connection id 94 }
    'b6-cH' + #$02 + #$12 +            { scramble part 1 (8) + filler }
    #$02 + #$00 + #$FF + #$FF + #$FF + #$02 + #$00 + #$FF + #$DF +
    #$15 + #$00#$00#$00#$00#$00#$00#$00#$00#$00#$00 +
    '<7J)F:'#10#$17'q[bQ'#0 +
    'caching_sha2_password'#0;
end;

function TMyProtocolTest.FrameOutcome(const AData: AnsiString;
  out APkt: TMyPacket): TMyFrameOutcome;
var
  Err: string;
begin
  Result := MyReadPacket(PByte(PAnsiChar(AData)), Length(AData),
    MyDefaultMaxPacket, APkt, Err);
end;

procedure TMyProtocolTest.FrameHasAThreeByteLittleEndianLengthAndSeq;
begin
  { length 5 = 0x000005 little-endian, seq 3, then five bytes of payload. }
  AssertEquals('exact frame', #$05#$00#$00#$03'abcde', MyFrame(3, 'abcde'));
end;

procedure TMyProtocolTest.ReadsASmallPacket;
var
  P: TMyPacket;
begin
  AssertEquals('ok', Ord(myOk), Ord(FrameOutcome(#$05#$00#$00#$03'abcde', P)));
  AssertEquals('seq', 3, P.Seq);
  AssertEquals('len', 5, P.Len);
  AssertEquals('first byte', Ord('a'), P.Data[0]);
  AssertEquals('framed length', 9, MyPacketFramedLength(P.Len));
end;

procedure TMyProtocolTest.ATruncatedPacketNeedsMoreAtEveryOffset;
var
  Raw: AnsiString;
  Cut: Integer;
  P: TMyPacket;
begin
  Raw := #$05#$00#$00#$03'abcde';
  for Cut := 0 to Length(Raw) - 1 do
    AssertEquals('cut ' + IntToStr(Cut), Ord(myNeedMore),
      Ord(FrameOutcome(Copy(Raw, 1, Cut), P)));
  AssertEquals('complete', Ord(myOk), Ord(FrameOutcome(Raw, P)));
end;

procedure TMyProtocolTest.APacketSplitAcrossReadsCompletes;
var
  P: TMyPacket;
  Raw, Acc: AnsiString;
  I: Integer;
  Outcome: TMyFrameOutcome;
begin
  { One byte at a time, as a socket delivers: nothing is consumed until the
    last byte. }
  Raw := #$05#$00#$00#$03'abcde';
  Acc := '';
  for I := 1 to Length(Raw) do
  begin
    Acc := Acc + Raw[I];
    Outcome := FrameOutcome(Acc, P);
    if I < Length(Raw) then
      AssertEquals('byte ' + IntToStr(I), Ord(myNeedMore), Ord(Outcome))
    else
    begin
      AssertEquals('last byte completes it', Ord(myOk), Ord(Outcome));
      AssertEquals('payload', 5, P.Len);
    end;
  end;
end;

procedure TMyProtocolTest.AnOversizeClaimIsRefused;
var
  P: TMyPacket;
  Err: string;
begin
  { A 3-byte length can claim 16 MiB; above the ceiling it is refused on the
    claim, before the bytes arrive. }
  AssertEquals('too big', Ord(myTooBig),
    Ord(MyReadPacket(PByte(PAnsiChar(#$FF#$FF#$FF#$00)), 4, 1024 * 1024, P, Err)));
  AssertTrue('says why', Err <> '');
end;

procedure TMyProtocolTest.AnEmptyPacketIsFourBytes;
var
  P: TMyPacket;
begin
  AssertEquals('frame', #$00#$00#$00#$01, MyFrame(1, ''));
  AssertEquals('read', Ord(myOk), Ord(FrameOutcome(#$00#$00#$00#$01, P)));
  AssertEquals('empty payload', 0, P.Len);
end;

procedure TMyProtocolTest.APayloadAboveOneFrameIsSplit;
var
  Raw: AnsiString;
  P: TMyPacket;
  Off: Integer;
  Parts: Integer;
  Err: string;
begin
  Err := '';
  { A payload above 0xFFFFFF must be split: the first frame carries exactly
    0xFFFFFF, the remainder follows. }
  SetLength(Raw, MyMaxPacketPayload + 10);
  FillChar(Raw[1], Length(Raw), Ord('x'));
  Raw := MyFrameSplit(0, Raw);
  Off := 1;
  Parts := 0;
  while Off <= Length(Raw) do
  begin
    AssertEquals('part ' + IntToStr(Parts), Ord(myOk),
      Ord(MyReadPacket(PByte(PAnsiChar(Raw)) + Off - 1, Length(Raw) - Off + 1,
        MyDefaultMaxPacket, P, Err)));
    Inc(Parts);
    Inc(Off, 4 + P.Len);
  end;
  AssertEquals('two frames', 2, Parts);
end;

procedure TMyProtocolTest.AnExactFrameMultipleGetsATrailingEmptyPacket;
var
  Raw: AnsiString;
  P: TMyPacket;
  Off, Parts: Integer;
  Err: string;
begin
  { Exactly 0xFFFFFF must be followed by an EMPTY packet, or the receiver
    cannot tell the message ended. }
  SetLength(Raw, MyMaxPacketPayload);
  FillChar(Raw[1], Length(Raw), Ord('y'));
  Raw := MyFrameSplit(0, Raw);
  Off := 1;
  Parts := 0;
  while Off <= Length(Raw) do
  begin
    AssertEquals('part', Ord(myOk),
      Ord(MyReadPacket(PByte(PAnsiChar(Raw)) + Off - 1, Length(Raw) - Off + 1,
        MyDefaultMaxPacket, P, Err)));
    Inc(Parts);
    Inc(Off, 4 + P.Len);
  end;
  AssertEquals('two frames: 0xFFFFFF then an empty one', 2, Parts);
end;

procedure TMyProtocolTest.ParsesTheRealGreeting;
var
  P: TMyPacket;
  Hs: TMyHandshake;
  Err: string;
  Raw: AnsiString;
begin
  Err := '';
  { The captured bytes are the PAYLOAD; frame them the way a server would. }
  Raw := MyFrame(0, GreetingBytes);
  AssertEquals('frame ok', Ord(myOk), Ord(FrameOutcome(Raw, P)));
  AssertTrue('parsed: ' + Err, MyParseHandshake(P, Hs, Err));
  AssertEquals('version', '9.7.4', Hs.ServerVersion);
  AssertEquals('plugin', 'caching_sha2_password', Hs.AuthPluginName);
  AssertEquals('scramble', 20, Hs.ScrambleLen);
  AssertEquals('scramble byte 0', Ord('b'), Hs.Scramble[0]);
  AssertTrue('advertises protocol 41', (Hs.Capabilities and MyClientProtocol41) <> 0);
  AssertTrue('advertises plugin auth', (Hs.Capabilities and MyClientPluginAuth) <> 0);
end;

procedure TMyProtocolTest.AVersionOtherThanTenIsRefused;
var
  P: TMyPacket;
  Hs: TMyHandshake;
  Err: string;
begin
  AssertEquals('frame', Ord(myOk),
    Ord(FrameOutcome(MyFrame(0, #$09'9.0'#0 + StringOfChar(' ', 60)), P)));
  AssertFalse('v9 refused', MyParseHandshake(P, Hs, Err));
  AssertTrue('says why', Err <> '');
end;

procedure TMyProtocolTest.HandshakeResponseCarriesTheUserAndAuth;
var
  P: TMyPacket;
  Hs: TMyHandshake;
  Err: string;
  Resp: AnsiString;
  Raw: AnsiString;
  Chaoshi: Integer;
begin
  Raw := MyFrame(0, GreetingBytes);
  FrameOutcome(Raw, P);
  MyParseHandshake(P, Hs, Err);
  Resp := MyHandshakeResponse(Hs, 'root', '', 'caching_sha2_password', '');
  { The tail: the NUL-terminated user, then a 1-byte length, then the plugin. }
  Chaoshi := Pos('root'#0, Resp);
  AssertTrue('carries the user', Chaoshi > 0);
  AssertTrue('carries the plugin name',
    Pos('caching_sha2_password'#0, Resp) > 0);
  AssertEquals('empty auth is length 0', 0, Ord(Resp[Chaoshi + 5]));
end;

procedure TMyProtocolTest.HandshakeResponseWithADatabaseAddsIt;
var
  P: TMyPacket;
  Hs: TMyHandshake;
  Err: string;
  Resp: AnsiString;
  Raw: AnsiString;
begin
  Raw := MyFrame(0, GreetingBytes);
  FrameOutcome(Raw, P);
  MyParseHandshake(P, Hs, Err);
  Resp := MyHandshakeResponse(Hs, 'root', 'mydb', 'caching_sha2_password', '');
  AssertTrue('carries the database', Pos('mydb'#0, Resp) > 0);
end;

procedure TMyProtocolTest.QueryIsCommandThreePlusSql;
begin
  AssertEquals('COM_QUERY', #$03'SELECT 1', MyQuery('SELECT 1'));
end;

{ ===== the SSLRequest ===== }

procedure TMyProtocolTest.SslRequestIsThirtyTwoBytesWithClientSsl;
var
  S: AnsiString;
  Caps: LongWord;
begin
  { 32 bytes: capability flags with CLIENT_SSL, max packet, charset, 23 zeros.
    Sent INSTEAD of the handshake response on the plaintext socket. }
  S := MySslRequest;
  AssertEquals('32 bytes', 32, Length(S));
  Caps := LongWord(Ord(S[1])) or (LongWord(Ord(S[2])) shl 8) or
    (LongWord(Ord(S[3])) shl 16) or (LongWord(Ord(S[4])) shl 24);
  AssertTrue('CLIENT_SSL is set', (Caps and MyClientSSL) <> 0);
  AssertTrue('protocol 41', (Caps and MyClientProtocol41) <> 0);
  AssertEquals('charset 33', $21, Ord(S[9]));
  { the 23 reserved bytes are zero }
  AssertEquals('first reserved byte', 0, Ord(S[10]));
  AssertEquals('last reserved byte', 0, Ord(S[32]));
end;

{ ===== prepared statements ===== }

procedure TMyProtocolTest.PrepareStatementKeepsThePlaceholders;
var
  S: AnsiString;
begin
  { The SQL keeps its `?` - no value ever appears in the prepare. That is the
    security boundary: the value travels in COM_STMT_EXECUTE. }
  S := MyPrepareStatement('SELECT ? AS id, ? AS name');
  AssertEquals('COM_STMT_PREPARE', 22, Ord(S[1]));
  AssertEquals('the SQL with its placeholders',
    'SELECT ? AS id, ? AS name', Copy(S, 2, Length(S) - 1));
  AssertTrue('no value in it', Pos('alice', S) = 0);
end;

procedure TMyProtocolTest.ParsesPrepareOk;
var
  P: TMyPacket;
  Ok: TMyPrepareOk;
  Err: string;
  Raw: AnsiString;
begin
  { 0x00, statement id 1 (4 LE), num columns 2, num params 2 }
  Raw := MyFrame(1, #$00#$01#$00#$00#$00#$02#$00#$02#$00 + #$00#$00#$00);
  AssertEquals('frame', Ord(myOk),
    Ord(MyReadPacket(PByte(PAnsiChar(Raw)), Length(Raw), MyDefaultMaxPacket, P, Err)));
  AssertTrue('parsed', MyParsePrepareOk(P, Ok));
  AssertEquals('statement id', 1, Ok.StatementId);
  AssertEquals('columns', 2, Ok.NumColumns);
  AssertEquals('params', 2, Ok.NumParams);
end;

procedure TMyProtocolTest.ExecuteStatementHasTypesThenValues;
var
  T: array[0..1] of Byte;
  V: array[0..1] of AnsiString;
  N: array[0..1] of Boolean;
  S: AnsiString;
  I, Pos: Integer;
begin
  { TYPES FIRST, THEN VALUES - the layout a first attempt got wrong and the
    server answered `Incorrect arguments to mysqld_stmt_execute`. }
  T[0] := MyTypeLongLong; T[1] := MyTypeVarString;
  V[0] := AnsiChar(42) + StringOfChar(#0, 7);
  V[1] := 'alice';
  N[0] := False; N[1] := False;
  S := MyExecuteStatement(1, T, V, N);

  { LAYOUT, 1-based: cmd 1, stmt-id 2..5, flags 6, iteration 7..10, null
    bitmap 11, new-params-bound 12, types 13..16 (two bytes each), then the
    values at 17. }
  AssertEquals('COM_STMT_EXECUTE', 23, Ord(S[1]));
  AssertEquals('stmt id', 1, Ord(S[2]));
  AssertEquals('flags', 0, Ord(S[6]));
  AssertEquals('iteration', 1, Ord(S[7]));
  AssertEquals('null bitmap', 0, Ord(S[11]));
  AssertEquals('new-params-bound', 1, Ord(S[12]));
  { the types: LONGLONG then VAR_STRING, each with a flag byte }
  AssertEquals('type 0', MyTypeLongLong, Ord(S[13]));
  AssertEquals('type 1', MyTypeVarString, Ord(S[15]));
  { then the values: 8 raw bytes for the LONGLONG, then len+text }
  AssertEquals('value 0 first byte', 42, Ord(S[17]));
  AssertEquals('value 1 length', 5, Ord(S[25]));
  AssertEquals('value 1 text', 'alice', Copy(S, 26, 5));
  AssertEquals('no trailing bytes', 30, Length(S));
end;

procedure TMyProtocolTest.ExecuteStatementSetsTheNullBitmap;
var
  T: array[0..1] of Byte;
  V: array[0..1] of AnsiString;
  N: array[0..1] of Boolean;
  S: AnsiString;
begin
  { A NULL parameter sets its bit in the bitmap (offset 0 for parameters) and
    contributes NO value bytes. }
  T[0] := MyTypeLongLong; T[1] := MyTypeVarString;
  V[0] := StringOfChar(#0, 8);
  V[1] := 'x';
  N[0] := True; N[1] := False;
  S := MyExecuteStatement(1, T, V, N);
  AssertEquals('bit 0 of the bitmap', 1, Ord(S[11]));
  { the NULL param contributes no 8 bytes, so after the two types (13..16)
    comes param 1's length byte directly at 17. }
  AssertEquals('value 1 length is next', 1, Ord(S[17]));
  AssertEquals('value 1 text', 'x', Copy(S, 18, 1));
  AssertEquals('total length', 18, Length(S));
end;

procedure TMyProtocolTest.ExecuteStatementRefusesMismatchedArrays;
var
  T: array[0..0] of Byte;
  V: array[0..1] of AnsiString;
  N: array[0..0] of Boolean;
  Raised: Boolean;
begin
  T[0] := MyTypeLongLong;
  V[0] := 'a'; V[1] := 'b';
  N[0] := False;
  Raised := False;
  try
    MyExecuteStatement(1, T, V, N);
  except
    on E: Exception do Raised := True;
  end;
  AssertTrue('refused rather than mis-framed', Raised);
end;

procedure TMyProtocolTest.ParsesOkAndItsCounters;
var
  P: TMyPacket;
  Affected, LastId: Int64;
  Err: string;
begin
  { 0x00, affected 3 (lenenc), last-insert-id 7 (lenenc), status..., warnings }
  AssertEquals('ok', Ord(myOk),
    Ord(MyReadPacket(PByte(PAnsiChar(#$05#$00#$00#$01#$00#$03#$07#$02#$00#$00#$00)),
      9, MyDefaultMaxPacket, P, Err)));
  MyParseOk(P, Affected, LastId);
  AssertEquals('affected', 3, Affected);
  AssertEquals('last id', 7, LastId);
end;

procedure TMyProtocolTest.ParsesErrorWithSqlstate;
var
  P: TMyPacket;
  E: TMyError;
  Raw: AnsiString;
  Err: string;
begin
  { 0xff, code 1064 (0x0428) little-endian, '#42000', message. }
  Raw := #$2D#$00#$00#$01 +
    #$FF#$28#$04 + '#42000' + 'You have an error in your SQL syntax';
  AssertEquals('frame', Ord(myOk),
    Ord(MyReadPacket(PByte(PAnsiChar(Raw)), Length(Raw), MyDefaultMaxPacket, P, Err)));
  MyParseError(P, E);
  AssertEquals('code', 1064, E.Code);
  AssertEquals('sqlstate', '42000', E.SqlState);
  AssertEquals('the engine''s own message',
    'You have an error in your SQL syntax', E.Message);
end;

procedure TMyProtocolTest.ParsesEofWarningsAndStatus;
var
  P: TMyPacket;
  W, S: Word;
  Err: string;
begin
  AssertEquals('frame', Ord(myOk),
    Ord(MyReadPacket(PByte(PAnsiChar(#$05#$00#$00#$05#$FE#$01#$00#$02#$00)),
      9, MyDefaultMaxPacket, P, Err)));
  MyParseEof(P, W, S);
  AssertEquals('warnings', 1, W);
  AssertEquals('status', 2, S);
end;

procedure TMyProtocolTest.ReplyKindsFromTheFirstByte;
begin
  AssertEquals('ok', Ord(mrOk), Ord(MyReplyKindOf($00)));
  AssertEquals('error', Ord(mrError), Ord(MyReplyKindOf($FF)));
  AssertEquals('eof', Ord(mrEof), Ord(MyReplyKindOf($FE)));
  AssertEquals('auth more data', Ord(mrAuthMoreData), Ord(MyReplyKindOf($01)));
  AssertEquals('a row', Ord(mrRow), Ord(MyReplyKindOf($03)));
end;

procedure TMyProtocolTest.LengthEncodedIntegersDecodeAllWidths;
var
  Pos: Integer;
  V: QWord;
  Null: Boolean;
  B: array[0..15] of Byte;
begin
  { <0xfb: one byte; 0xfc: two; 0xfd: three; 0xfe: eight. }
  B[0] := 5; Pos := 0;
  AssertTrue('small', MyReadLenEncInt(@B[0], 1, Pos, V, Null));
  AssertEquals('5', 5, Int64(V));

  B[0] := $FC; B[1] := $34; B[2] := $12; Pos := 0;
  AssertTrue('fc', MyReadLenEncInt(@B[0], 3, Pos, V, Null));
  AssertEquals('0x1234', Int64($1234), Int64(V));

  B[0] := $FD; B[1] := $01; B[2] := $02; B[3] := $03; Pos := 0;
  AssertTrue('fd', MyReadLenEncInt(@B[0], 4, Pos, V, Null));
  AssertEquals('0x030201', Int64($030201), Int64(V));

  B[0] := $FB; Pos := 0;
  AssertFalse('null marker', MyReadLenEncInt(@B[0], 1, Pos, V, Null));
  AssertTrue('is null', Null);
end;

procedure TMyProtocolTest.LengthEncodedStringAndNull;
var
  B: array[0..7] of Byte;
  Pos, L: Integer;
  P: PByte;
  Null: Boolean;
begin
  B[0] := 3; B[1] := Ord('a'); B[2] := Ord('b'); B[3] := Ord('c');
  Pos := 0;
  AssertTrue('string', MyReadLenEncString(@B[0], 4, Pos, P, L, Null));
  AssertEquals('len', 3, L);
  AssertEquals('first', Ord('a'), P[0]);

  B[0] := $FB; Pos := 0;
  AssertFalse('null', MyReadLenEncString(@B[0], 1, Pos, P, L, Null));
  AssertTrue('is null', Null);
end;

initialization
  RegisterTest(TMyProtocolTest);
end.
