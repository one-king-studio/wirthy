unit Wirthy.MyConn.Test;
{ One MySQL connection as a state machine, driven by bytes with no socket.

  THE ONE TEST THAT MATTERS MOST is the wake: a query is submitted, the caller
  PARKS, and it is resumed when the exchange ENDS - the EOF after the rows, not
  a row. A caller resumed at a row would read a half-filled result set.

  AND THE START IS INVERTED FROM POSTGRES: MySQL's server speaks first, so
  `Start` sends nothing. The first thing the client sends is the handshake
  response, built from the greeting it was given. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.MyProtocol, Wirthy.MyAuth, Wirthy.MyQuery, Wirthy.MyConn;

type
  TMyConnTest = class(TTestCase)
  private
    FConn: TMyConn;
    FWakeLog: string;
    procedure OnWake(ASlot: Integer);
    { The real 9.7.4 greeting payload (unframed - Feed takes the payload). }
    function GreetingPayload: AnsiString;
    { An OK packet payload. }
    function OkPayload: AnsiString;
    { An ERR packet payload: code, SQLSTATE, message. }
    function ErrPayload(const AMessage: string): AnsiString;
    { A ColumnDefinition payload for a VAR_STRING column. }
    function ColDef(const AName: string): AnsiString;
    { Drive the connection to mcReady: greeting, then an OK. }
    procedure ReachReady;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure StartSendsNothingTheServerSpeaksFirst;
    procedure TheGreetingProducesTheHandshakeResponse;
    procedure AuthOkMakesItReady;
    procedure AQueryParksAndResumesOnTheFinalEof;
    procedure AnAuthErrorFailsWithTheEnginesMessage;
    procedure AQueryErrorFailsWithTheEnginesMessage;
  end;

implementation

const
  GreetingBytes =
    #10'9.7.4'#0 +
    #$5E#$00#$00#$00 + 'b6-cH' + #$02 + #$12 +
    #$02 + #$00 + #$FF + #$FF + #$FF + #$02 + #$00 + #$FF + #$DF +
    #$15 + #$00#$00#$00#$00#$00#$00#$00#$00#$00#$00 +
    '<7J)F:'#10#$17'q[bQ'#0 +
    'caching_sha2_password'#0;

procedure TMyConnTest.OnWake(ASlot: Integer);
begin
  if FWakeLog <> '' then
    FWakeLog := FWakeLog + ',';
  FWakeLog := FWakeLog + IntToStr(ASlot);
end;

function TMyConnTest.GreetingPayload: AnsiString;
begin
  Result := GreetingBytes;
end;

function TMyConnTest.OkPayload: AnsiString;
begin
  { 0x00, affected rows 0, last-insert-id 0, status, warnings }
  Result := #$00#$00#$00#$02#$00#$00#$00;
end;

function TMyConnTest.ErrPayload(const AMessage: string): AnsiString;
begin
  { 0xFF, code 1045 (0x0415) little-endian, '#', SQLSTATE, message }
  Result := #$FF#$15#$04 + '#42000' + AMessage;
end;

function TMyConnTest.ColDef(const AName: string): AnsiString;
begin
  { catalog/schema/table/org_table/org_name empty, name, then the fixed part }
  Result := AnsiChar(3) + 'def' + #0 + #0 + #0 + #0 +
    AnsiChar(Length(AName)) + AName + #0 +
    #12 + #$21#$00 + #$FF#$FF#$FF#$00 + AnsiChar(MyTypeVarString) +
    #$00#$00 + #$00 + #$00#$00;
end;

procedure TMyConnTest.SetUp;
var
  Cfg: TMyConnConfig;
begin
  FWakeLog := '';
  Cfg.UseTls := False;
  Cfg.Host := '';
  Cfg.User := 'root';
  Cfg.Password := '';
  Cfg.Database := '';
  Cfg.Slot := 5;
  Cfg.Wake := OnWake;
  FConn := TMyConn.Create(Cfg);
end;

procedure TMyConnTest.TearDown;
begin
  FConn.Free;
end;

procedure TMyConnTest.ReachReady;
var
  Raw: AnsiString;
begin
  Raw := GreetingPayload;
  FConn.Feed(mrRow, PByte(PAnsiChar(Raw)), Length(Raw), 0);
  Raw := OkPayload;
  FConn.Feed(mrOk, PByte(PAnsiChar(Raw)), Length(Raw), 2);
end;

procedure TMyConnTest.StartSendsNothingTheServerSpeaksFirst;
begin
  { INVERTED FROM POSTGRES: MySQL's server speaks first, so Start sends
    nothing and the connection waits for the greeting. }
  AssertEquals('nothing to send', '', FConn.Start);
  AssertEquals('waiting for the greeting', Ord(mcGreeting), Ord(FConn.State));
end;

procedure TMyConnTest.TheGreetingProducesTheHandshakeResponse;
var
  Reply, Raw: AnsiString;
begin
  FConn.Start;
  Raw := GreetingPayload;
  Reply := FConn.Feed(mrRow, PByte(PAnsiChar(Raw)), Length(Raw), 0);
  AssertTrue('a response was produced', Length(Reply) > 0);
  AssertEquals('framed: seq 1', 1, Ord(Reply[4]));
  AssertTrue('carries the user', Pos('root', Reply) > 0);
  AssertEquals('authenticating', Ord(mcAuthenticating), Ord(FConn.State));
end;

procedure TMyConnTest.AuthOkMakesItReady;
begin
  FConn.Start;
  ReachReady;
  AssertEquals('ready', Ord(mcReady), Ord(FConn.State));
  { NO WAKE ON AUTH: the wake exists for a caller PARKED ON A QUERY, and
    during auth nobody is parked. Firing here would resume a connection that
    never asked. }
  AssertEquals('no wake during auth', '', FWakeLog);
end;

procedure TMyConnTest.AQueryParksAndResumesOnTheFinalEof;
var
  Raw: AnsiString;
  Reply: AnsiString;
begin
  FConn.Start;
  ReachReady;
  FWakeLog := '';

  Reply := FConn.Query('SELECT 1 AS one');
  AssertTrue('the query was framed', Length(Reply) > 0);
  AssertEquals('parked in a query', Ord(mcQuerySent), Ord(FConn.State));
  AssertEquals('no wake yet', '', FWakeLog);

  { column count 1 }
  Raw := #$01;
  FConn.Feed(mrRow, PByte(PAnsiChar(Raw)), Length(Raw), 1);
  { the column definition }
  Raw := ColDef('one');
  FConn.Feed(mrRow, PByte(PAnsiChar(Raw)), Length(Raw), 2);
  { the EOF ending the column definitions }
  Raw := #$FE#$00#$00#$02#$00;
  FConn.Feed(mrEof, PByte(PAnsiChar(Raw)), Length(Raw), 3);
  AssertEquals('still parked after the column definitions', '', FWakeLog);

  { one row: lenenc length 1, '1' }
  Raw := #$01'1';
  FConn.Feed(mrRow, PByte(PAnsiChar(Raw)), Length(Raw), 4);
  AssertEquals('STILL parked after a row - the rows may not be over', '',
    FWakeLog);

  { the EOF after the rows: THIS is the end of the exchange }
  Raw := #$FE#$00#$00#$02#$00;
  FConn.Feed(mrEof, PByte(PAnsiChar(Raw)), Length(Raw), 5);
  AssertEquals('woken by the final EOF', '5', FWakeLog);
  AssertEquals('back to ready', Ord(mcReady), Ord(FConn.State));
  AssertEquals('one row collected', 1, FConn.Results.RowCount);
end;

procedure TMyConnTest.AnAuthErrorFailsWithTheEnginesMessage;
var
  Raw: AnsiString;
begin
  FConn.Start;
  Raw := GreetingPayload;
  FConn.Feed(mrRow, PByte(PAnsiChar(Raw)), Length(Raw), 0);
  Raw := ErrPayload('Access denied for user ''root''');
  FConn.Feed(mrError, PByte(PAnsiChar(Raw)), Length(Raw), 2);
  AssertEquals('failed', Ord(mcFailed), Ord(FConn.State));
  AssertTrue('the engine''s own message', Pos('Access denied',
    FConn.ErrorText) > 0);
end;

procedure TMyConnTest.AQueryErrorFailsWithTheEnginesMessage;
var
  Raw: AnsiString;
begin
  FConn.Start;
  ReachReady;
  FWakeLog := '';
  FConn.Query('SELEC 1');
  Raw := ErrPayload('You have an error in your SQL syntax');
  FConn.Feed(mrError, PByte(PAnsiChar(Raw)), Length(Raw), 1);
  AssertEquals('failed', Ord(mcFailed), Ord(FConn.State));
  AssertTrue('the engine''s own message', Pos('SQL syntax',
    FConn.ErrorText) > 0);
  AssertEquals('no wake on a failure', '', FWakeLog);
end;

initialization
  RegisterTest(TMyConnTest);
end.
