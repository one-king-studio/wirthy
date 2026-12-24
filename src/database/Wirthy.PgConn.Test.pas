unit Wirthy.PgConn.Test;
{ One Postgres connection as a state machine, driven by bytes with no socket.

  THE ONE TEST THAT MATTERS MOST is the park/resume: a query is submitted, the
  caller PARKS, and it is resumed by the ReadyForQuery that ends the exchange -
  not by any earlier message. A client resumed at RowDescription would read a
  half-filled result set; a client resumed at CommandComplete would race the
  server's own end-of-exchange marker. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Serializable, Wirthy.PgProtocol, Wirthy.PgAuth,
  Wirthy.PgQuery, Wirthy.PgConn;

type
  TPgConnTest = class(TTestCase)
  private
    FConn: TDbConn;
    FWakeLog: string;
    procedure OnWake(ASlot: Integer);
    function RowDesc(const ASpecs: array of string): AnsiString;
    function DataRow(const AValues: array of string): AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure StartSendsTheStartupMessage;
    procedure CleartextAuthReplyIsFramedAsAPasswordMessage;
    procedure AuthenticationOkThenReadyForQueryMakesItReady;
    procedure AQueryParksTheCallerAndResumesOnReadyForQuery;
    procedure ResultsAreAvailableAfterTheWake;
    procedure AnErrorResponseFailsTheConnectionWithTheEngineMessage;
    procedure AnUnknownAuthCodeFailsTheConnection;
  end;

implementation

function BE16(AValue: Word): AnsiString;
begin
  Result := AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

function BE32(AValue: LongWord): AnsiString;
begin
  Result := AnsiChar((AValue shr 24) and $FF) + AnsiChar((AValue shr 16) and $FF) +
            AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

procedure TPgConnTest.OnWake(ASlot: Integer);
begin
  if FWakeLog <> '' then
    FWakeLog := FWakeLog + ',';
  FWakeLog := FWakeLog + IntToStr(ASlot);
end;

function TPgConnTest.RowDesc(const ASpecs: array of string): AnsiString;
var
  I: Integer;
  Len: Integer;
  W: Word;
begin
  Result := BE16(Length(ASpecs) div 2);
  I := 0;
  while I <= High(ASpecs) do
  begin
    Len := StrToInt(ASpecs[I + 1]);
    if Len < 0 then
      W := Word(Len + 65536)
    else
      W := Word(Len);
    Result := Result + ASpecs[I] + #0 + BE32(0) + BE16(0) +
      BE32(StrToInt(ASpecs[I + 1])) + BE16(W) + BE32(0) + BE16(0);
    Inc(I, 2);
  end;
end;

function TPgConnTest.DataRow(const AValues: array of string): AnsiString;
var
  I: Integer;
begin
  Result := BE16(Length(AValues));
  for I := 0 to High(AValues) do
    Result := Result + BE32(Length(AValues[I])) + AValues[I];
end;

procedure TPgConnTest.SetUp;
var
  Cfg: TDbConnConfig;
begin
  FWakeLog := '';
  Cfg.UseTls := False;
  Cfg.Host := '';
  Cfg.User := 'user';
  Cfg.Password := 'pencil';
  Cfg.Database := 'test';
  Cfg.Slot := 7;
  Cfg.ClientNonce := '';
  Cfg.Wake := OnWake;
  FConn := TDbConn.Create(Cfg);
end;

procedure TPgConnTest.TearDown;
begin
  FConn.Free;
end;

procedure TPgConnTest.StartSendsTheStartupMessage;
var
  S: AnsiString;
begin
  S := FConn.Start;
  AssertTrue('the startup message has no type byte', S[1] = #0);
  AssertTrue('carries the user', Pos('user'#0, S) > 0);
  AssertTrue('carries the database', Pos('database'#0'test'#0, S) > 0);
  AssertEquals('still in the startup state', Ord(dcStartup), Ord(FConn.State));
end;

procedure TPgConnTest.CleartextAuthReplyIsFramedAsAPasswordMessage;
var
  Reply: AnsiString;
begin
  FConn.Start;
  { AuthenticationCleartextPassword = R, length 8, code 3 }
  Reply := FConn.Feed(PByte(PAnsiChar(PgMessage('R', #0#0#0#3))),
    PtrUInt(Length(PgMessage('R', #0#0#0#3))));
  { The reply is a PasswordMessage: 'p' + length + the password NUL-terminated.
    Six bytes of payload: 'pencil' + NUL. }
  AssertEquals('framed password', 'p'#0#0#0#11'pencil'#0, Reply);
  AssertEquals('authenticating', Ord(dcAuthenticating), Ord(FConn.State));
end;

procedure TPgConnTest.AuthenticationOkThenReadyForQueryMakesItReady;
var
  Ok, Ready: AnsiString;
begin
  FConn.Start;
  Ok := PgMessage('R', #0#0#0#0);
  Ready := PgMessage('Z', 'I');
  FConn.Feed(PByte(PAnsiChar(Ok)), PtrUInt(Length(Ok)));
  FConn.Feed(PByte(PAnsiChar(Ready)), PtrUInt(Length(Ready)));
  AssertEquals('ready', Ord(dcReady), Ord(FConn.State));
end;

procedure TPgConnTest.AQueryParksTheCallerAndResumesOnReadyForQuery;
var
  Out_, Msg: AnsiString;
begin
  FConn.Start;
  FConn.Feed(PByte(PAnsiChar(PgMessage('R', #0#0#0#0))), 9);
  FConn.Feed(PByte(PAnsiChar(PgMessage('Z', 'I'))), 6);
  AssertEquals('no wake during startup', '', FWakeLog);

  Out_ := FConn.Query('SELECT 1', []);
  AssertTrue('a query was queued', Length(Out_) > 0);
  AssertEquals('query sent', Ord(dcQuerySent), Ord(FConn.State));
  AssertEquals('no wake yet - the query is in flight', '', FWakeLog);

  { RowDescription and DataRow must NOT resume the caller. }
  Msg := PgMessage('T', RowDesc(['id', '23']));
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));
  Msg := PgMessage('D', DataRow(['42']));
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));
  Msg := PgMessage('C', 'SELECT 1'#0);
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));
  AssertEquals('still parked before ReadyForQuery', '', FWakeLog);

  { ReadyForQuery resumes it, once. }
  Msg := PgMessage('Z', 'I');
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));
  AssertEquals('resumed on ReadyForQuery', '7', FWakeLog);
  AssertEquals('back to ready', Ord(dcReady), Ord(FConn.State));
end;

procedure TPgConnTest.ResultsAreAvailableAfterTheWake;
var
  Msg: AnsiString;
  Row: TSerializable;
begin
  FConn.Start;
  FConn.Feed(PByte(PAnsiChar(PgMessage('R', #0#0#0#0))), 9);
  FConn.Feed(PByte(PAnsiChar(PgMessage('Z', 'I'))), 6);
  FConn.Query('SELECT 1', []);
  Msg := PgMessage('T', RowDesc(['id', '23']));
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));
  Msg := PgMessage('D', DataRow(['42']));
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));
  Msg := PgMessage('C', 'SELECT 1'#0);
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));
  Msg := PgMessage('Z', 'I');
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));

  AssertEquals('one row', 1, FConn.Results.RowCount);
  Row := FConn.Results.Row(0);
  AssertEquals('the row map has two entries', 2, Row.Total);
end;

procedure TPgConnTest.AnErrorResponseFailsTheConnectionWithTheEngineMessage;
var
  Payload, Msg: AnsiString;
begin
  FConn.Start;
  FConn.Feed(PByte(PAnsiChar(PgMessage('R', #0#0#0#0))), 9);
  FConn.Feed(PByte(PAnsiChar(PgMessage('Z', 'I'))), 6);
  FConn.Query('SELEC 1', []);

  Payload := 'S' + 'ERROR'#0 + 'C' + '42601'#0 + 'M' + 'syntax error'#0 + #0;
  Msg := PgMessage('E', Payload);
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));

  AssertEquals('failed', Ord(dcFailed), Ord(FConn.State));
  AssertTrue('an error is recorded', FConn.HaveError);
  AssertEquals('with the engine''s own message', 'syntax error',
    FConn.Results.Error.Message);
  AssertEquals('and its SQLSTATE', '42601', FConn.Results.Error.SqlState);
end;

procedure TPgConnTest.AnUnknownAuthCodeFailsTheConnection;
var
  Msg: AnsiString;
begin
  FConn.Start;
  { AuthenticationSASL (10) with no mechanisms this client knows. }
  Msg := PgMessage('R', #0#0#0#10'SCRAM-SHA-1'#0#0);
  FConn.Feed(PByte(PAnsiChar(Msg)), PtrUInt(Length(Msg)));
  AssertEquals('failed', Ord(dcFailed), Ord(FConn.State));
  AssertTrue('and says why', FConn.ErrorText <> '');
end;

initialization
  RegisterTest(TPgConnTest);
end.
