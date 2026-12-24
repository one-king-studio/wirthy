unit Wirthy.MyConn;
{ ONE MYSQL CONNECTION as a state machine: greeting -> auth -> ready -> query
  -> ready, driven by bytes and never by a socket.

  THE SHAPE IS POSTGRES'S (Wirthy.PgConn) WITH ONE DIFFERENCE THAT INVERTS THE
  START: in MySQL the SERVER speaks first. `Start` sends nothing - it puts the
  connection in `mcGreeting` and waits for the v10 handshake. The client's
  first bytes are the handshake response, built from that greeting.

  THE RESUME RULE IS THE POINT, as it is for Postgres: a caller that submitted
  a query is resumed when the exchange ENDS - and in MySQL the end is the EOF
  packet after the rows (or the OK/ERR that replaces the whole result set),
  never a row. The state machine reports `mcReady` only there.

  PACKET-BY-PACKET, NOT STREAMED. MySQL's exchange is a run of whole packets
  whose shape is positional (column count, N column definitions, EOF, rows,
  EOF). `Feed` consumes ONE packet and advances; an adapter loops over the
  buffer with `MyReadPacket`.

  NO SOCKET, NO REACTOR, NO LOCK. See docs/features/Database_Wire_Protocols/
  (Phase 6). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.MyProtocol, Wirthy.MyAuth, Wirthy.MyQuery;

type
  { Where the connection is. }
  TMyConnState = (
    mcGreeting,     { waiting for the server's v10 handshake }
    mcAuthenticating, { the handshake response is out, auth is in flight }
    mcReady,        { authenticated and idle }
    mcQuerySent,    { a query is in flight }
    mcFailed);      { the exchange failed; ErrorText says why }

  TMyConnWake = procedure(ASlot: Integer) of object;

  TMyConnConfig = record
    User: string;
    Password: string;
    Database: string;
    Slot: Integer;
    Wake: TMyConnWake;
  end;

  TMyConn = class
  private
    FConfig: TMyConnConfig;
    FState: TMyConnState;
    FResult: TMyQueryResult;
    FErrorText: string;
    FHaveError: Boolean;
    FSeq: Byte;
    FScramble: array[0..19] of Byte;
    FScrambleLen: Integer;
    FAuthPlugin: string;
    FAuthKind: TMyAuthKind;
    procedure Fail(const AReason: string);
  public
    constructor Create(const AConfig: TMyConnConfig);
    destructor Destroy; override;

    { Begin: nothing to send - MySQL's server speaks first. Returns '' and the
      connection is in mcGreeting. }
    function Start: AnsiString;

    { Feed ONE framed packet payload. Returns the bytes to write (the handshake
      response, or '' when nothing is due). Never blocks, never raises. }
    function Feed(AKind: TMyReplyKind; AData: PByte; ALen: Integer;
      ASeq: Byte): AnsiString;

    { Submit a query (COM_QUERY). Returns the framed bytes to write. The caller
      PARKS; the wake fires when the exchange ends. Only legal in mcReady. }
    function Query(const ASql: string): AnsiString;

    property Results: TMyQueryResult read FResult;
    property State: TMyConnState read FState;
    property HaveError: Boolean read FHaveError;
    property ErrorText: string read FErrorText;
    property Seq: Byte read FSeq;
  end;

implementation

constructor TMyConn.Create(const AConfig: TMyConnConfig);
begin
  inherited Create;
  FConfig := AConfig;
  FState := mcGreeting;
  FHaveError := False;
  FErrorText := '';
  FSeq := 0;
  FScrambleLen := 0;
  FAuthPlugin := '';
  FResult := TMyQueryResult.Create;
end;

destructor TMyConn.Destroy;
begin
  FResult.Free;
  inherited Destroy;
end;

procedure TMyConn.Fail(const AReason: string);
begin
  FState := mcFailed;
  FHaveError := True;
  FErrorText := AReason;
end;

function TMyConn.Start: AnsiString;
begin
  { MySQL's server speaks first: there is nothing to send. The connection
    waits for the v10 greeting. }
  FState := mcGreeting;
  Result := '';
end;

function TMyConn.Feed(AKind: TMyReplyKind; AData: PByte; ALen: Integer;
  ASeq: Byte): AnsiString;
var
  Pkt: TMyPacket;
  Hs: TMyHandshake;
  Err: string;
  Found: Boolean;
  Kind: TMyAuthKind;
  Resp: AnsiString;
  I: Integer;
  State: TMyResultState;
  ErrInfo: TMyError;
begin
  Result := '';
  if FState = mcFailed then
    Exit;

  Pkt.Seq := ASeq;
  Pkt.Data := AData;
  Pkt.Len := ALen;

  { ---- the greeting ---- }
  if FState = mcGreeting then
  begin
    if AKind = mrError then
    begin
      MyParseError(Pkt, ErrInfo);
      Fail(Format('the server refused the connection (%d): %s',
        [ErrInfo.Code, ErrInfo.Message]));
      Exit;
    end;
    if not MyParseHandshake(Pkt, Hs, Err) then
    begin
      Fail('the greeting could not be parsed: ' + Err);
      Exit;
    end;
    if Hs.AuthPluginName = '' then
      Hs.AuthPluginName := 'caching_sha2_password';
    FAuthPlugin := Hs.AuthPluginName;
    for I := 0 to 19 do
      FScramble[I] := Hs.Scramble[I];
    FScrambleLen := Hs.ScrambleLen;

    Kind := MyAuthKindOf(FAuthPlugin, Found);
    if not Found then
    begin
      Fail('unsupported MySQL auth plugin: ' + FAuthPlugin);
      Exit;
    end;
    if Kind = akSha256Password then
    begin
      Fail('sha256_password needs TLS or the RSA exchange, not implemented');
      Exit;
    end;
    FAuthKind := Kind;
    Resp := MyAuthResponse(Kind, FConfig.Password, @FScramble[0], FScrambleLen);

    FSeq := 1;
    FState := mcAuthenticating;
    Result := MyFrame(1, MyHandshakeResponse(Hs, FConfig.User, FConfig.Database,
      FAuthPlugin, Resp));
    Exit;
  end;

  { ---- the auth reply ---- }
  if FState = mcAuthenticating then
  begin
    case AKind of
      mrOk:
      begin
        FState := mcReady;
        Exit;
      end;
      mrError:
      begin
        MyParseError(Pkt, ErrInfo);
        Fail(Format('MySQL auth failed (%d): %s', [ErrInfo.Code,
          ErrInfo.Message]));
        Exit;
      end;
      mrAuthMoreData:
      begin
        { 0x03 = fast auth success (an OK follows); 0x04 = full auth demanded,
          which needs TLS or the RSA key exchange and is not implemented. }
        if (ALen >= 2) and (AData[1] = $03) then
        begin
          FState := mcAuthenticating;   { the final OK is still to come }
          Exit;
        end;
        if (ALen >= 2) and (AData[1] = $04) then
        begin
          Fail('MySQL requires full caching_sha2_password auth (no cached ' +
            'password): needs TLS or the RSA exchange, not implemented');
          Exit;
        end;
        Fail('unexpected AuthMoreData from MySQL');
        Exit;
      end;
      mrEof:
      begin
        Fail('MySQL requested an auth switch, which this client does not follow');
        Exit;
      end;
    else
      Fail('unexpected MySQL auth reply');
      Exit;
    end;
  end;

  { ---- the query exchange ---- }
  if (FState = mcQuerySent) or (FState = mcReady) then
  begin
    State := FResult.Feed(AData[0], AData, ALen);
    if State = myFailed then
    begin
      Fail(FResult.Error.Message);
      Exit;
    end;
    if State = myDone then
    begin
      FState := mcReady;
      if Assigned(FConfig.Wake) then
        FConfig.Wake(FConfig.Slot);
    end;
    Exit;
  end;
end;

function TMyConn.Query(const ASql: string): AnsiString;
begin
  Result := '';
  if FState <> mcReady then
    Exit;
  FResult.Reset;
  FResult.SetBinaryRows(False);
  FSeq := 0;
  FState := mcQuerySent;
  Result := MyFrame(0, MyQuery(ASql));
end;

end.
