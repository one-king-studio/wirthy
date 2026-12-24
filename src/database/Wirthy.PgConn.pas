unit Wirthy.PgConn;
{ ONE POSTGRES CONNECTION as a state machine: startup -> auth -> ready -> query
  -> query sent -> ready, driven by bytes and never by a socket.

  WHY THIS UNIT EXISTS. `Wirthy.PgProtocol` frames a message, `Wirthy.PgAuth`
  runs the authentication exchange and `Wirthy.PgQuery` turns a reply into
  rows - each of them knows one layer and nothing about the others. This is
  the piece that holds ONE CONNECTION'S state across all three: which
  handshake step it is on, whether a query is in flight, and when the caller
  may be resumed.

  THE RESUME RULE IS THE POINT. A caller that submitted a query PARKS. It is
  resumed by `ReadyForQuery` and by NOTHING ELSE: a RowDescription would give
  it a half-filled result set and a CommandComplete would race the server's
  own end-of-exchange marker. `TQueryParksTheCallerAndResumesOnReadyForQuery`
  asserts the parking step by step - it feeds RowDescription, DataRow and
  CommandComplete and checks the wake has STILL not fired.

  NO SOCKET, NO REACTOR, NO LOCK. `Feed` takes bytes and returns the bytes the
  client should write; the wake is a callback the caller installs. That is what
  lets every rule above be a unit test, and it is why this unit may be driven
  by a reactor later without changing a line of it.

  See docs/features/Database_Wire_Protocols/ (Phase 4). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Serializable, Wirthy.PgProtocol, Wirthy.PgAuth,
  Wirthy.PgQuery;

type
  { Where the connection is. dcReady is the only state a query may start in;
    dcFailed is terminal until the connection is replaced. }
  TDbConnState = (
    dcStartup,         { the startup message has been sent, nothing back yet }
    dcAuthenticating,  { in the authentication exchange }
    dcReady,           { authenticated and idle: a query may be sent }
    dcQuerySent,       { a query is in flight; the caller is parked }
    dcFailed);         { the exchange failed; ErrorText says why }

  { Invoked on the reactor thread when a parked caller may resume. The pool
    and the connection share this shape so one callback serves both. }
  TDbConnWake = procedure(ASlot: Integer) of object;

  TDbConnConfig = record
    User: string;
    Password: string;
    Database: string;
    { The connection's slot, handed back to the wake. }
    Slot: Integer;
    { Injectable for the RFC 7677 vector; '' means "generate one". }
    ClientNonce: string;
    { NIL makes the connection pure bookkeeping: a query still parks and still
      collects its rows, nothing is resumed. }
    Wake: TDbConnWake;
  end;

  { ONE CONNECTION. Not thread-safe and not meant to be: every method is
    called on the reactor thread, for this connection only. }
  TDbConn = class
  private
    FConfig: TDbConnConfig;
    FState: TDbConnState;
    FAuth: TPgAuth;
    FQuery: TPgQuery;
    FErrorText: string;
    FHaveError: Boolean;
    { The startup message is built once and returned by Start. }
    FStarted: Boolean;
    FStartupSent: Boolean;
    procedure Fail(const AReason: string);
  public
    constructor Create(const AConfig: TDbConnConfig);
    destructor Destroy; override;

    { The bytes to send first: the SSLRequest-less StartupMessage. Returns the
      framed startup bytes; the connection is then in dcStartup. }
    function Start: AnsiString;

    { Feed bytes from the socket. Returns the bytes the client should write
      (a PasswordMessage, a SASL response, or '' when nothing is due). Never
      blocks and never raises. }
    function Feed(AData: PByte; ALen: PtrUInt): AnsiString;

    { Submit a query. Returns the bytes to write. The caller PARKS: it is
      resumed through the wake when the server's ReadyForQuery arrives.

      Only legal in dcReady; in any other state this returns '' and sets no
      error - a caller that submits out of turn is a caller bug, not a
      protocol failure. }
    function Query(const ASql: string; const AParams: array of string): AnsiString;

    { The rows and error of the last completed exchange. }
    property Results: TPgQuery read FQuery;
    property State: TDbConnState read FState;
    property HaveError: Boolean read FHaveError;
    property ErrorText: string read FErrorText;
  end;

implementation

constructor TDbConn.Create(const AConfig: TDbConnConfig);
begin
  inherited Create;
  FConfig := AConfig;
  FState := dcStartup;
  FStarted := False;
  FStartupSent := False;
  FHaveError := False;
  FErrorText := '';
  FQuery := TPgQuery.Create;
end;

destructor TDbConn.Destroy;
begin
  FAuth.Free;
  FQuery.Free;
  inherited Destroy;
end;

procedure TDbConn.Fail(const AReason: string);
begin
  FState := dcFailed;
  FHaveError := True;
  FErrorText := AReason;
end;

function TDbConn.Start: AnsiString;
begin
  { The StartupMessage has NO type byte. The parameters are the ones a plain
    connection needs: user, database. Anything else (application_name, a
    search_path) is an operator's want, not a protocol need. }
  Result := PgStartupMessage(['user', FConfig.User, 'database', FConfig.Database]);
  FStarted := True;
  FStartupSent := True;
  FState := dcStartup;
end;

function TDbConn.Feed(AData: PByte; ALen: PtrUInt): AnsiString;
var
  Msg: TPgMessage;
  Err, Reply: string;
  Outcome: TPgParseOutcome;
  AuthPayload: TSlice;
  Exchange: TPgExchange;
  Framed: AnsiString;
begin
  Result := '';
  if FState = dcFailed then
    Exit;

  { ONE MESSAGE PER CALL is enough: the caller (a reactor, or a test) feeds the
    bytes it got, and this consumes the first complete message. A buffer of
    several messages is the caller's to loop over - which it must, because the
    reactor gives a protocol a slice it does not own. }
  Outcome := PgParseMessage(AData, ALen, PgDefaultMaxMessage, Msg, Err);
  if Outcome = pgNeedMore then
    Exit;
  if Outcome <> pgOk then
  begin
    Fail('the server message could not be framed: ' + Err);
    Exit;
  end;
  if Msg.TotalLen < ALen then
    { The caller must loop; anything after the first message is left to it. }
    ;

  { ---- 'R': an Authentication* message ---- }
  if Msg.Kind = 'R' then
  begin
    if FAuth = nil then
      FAuth := TPgAuth.Create(FConfig.User, FConfig.Password,
        FConfig.ClientNonce);
    AuthPayload := Msg.Payload;
    case FAuth.Handle(AuthPayload, Reply, Err) of
      arNeedReply:
      begin
        FState := dcAuthenticating;
        { A SASLInitialResponse / SASLResponse is a 'p' message; the cleartext
          and MD5 replies are a 'p' with the password. Either way the reply is
          a payload to frame. }
        Result := PgMessage('p', Reply);
      end;
      arAwaitOk:
      begin
        { NOTHING TO SEND. The SCRAM server signature verified and the only
          message left is the server's AuthenticationOk - framing an empty 'p'
          here is what a live server rejected with `invalid frontend message
          type 112`. }
        FState := dcAuthenticating;
      end;
      arDone:
      begin
        FState := dcReady;
      end;
      arFailed:
      begin
        Fail(Err);
      end;
    end;
    Exit;
  end;

  { ---- 'Z': ReadyForQuery - the only thing that ends an exchange ---- }
  if Msg.Kind = 'Z' then
  begin
    if FState = dcQuerySent then
    begin
      Exchange := FQuery.Feed(PgMessage(Msg.Kind, SliceText(Msg.Payload)));
      if Exchange = peError then
        Fail(FQuery.Error.Message)
      else
      begin
        FState := dcReady;
        { THE WAKE, and only here: a parked caller is resumed by the server's
          end-of-exchange marker. }
        if Assigned(FConfig.Wake) then
          FConfig.Wake(FConfig.Slot);
      end;
    end
    else
      { A ReadyForQuery outside an exchange (after auth) just means ready. }
      FState := dcReady;
    Exit;
  end;

  { ---- everything else belongs to the query exchange ---- }
  if (FState = dcQuerySent) or (FState = dcReady) then
  begin
    Framed := PgMessage(Msg.Kind, SliceText(Msg.Payload));
    Exchange := FQuery.Feed(Framed);
    if Exchange = peError then
      Fail(FQuery.Error.Message);
    Exit;
  end;

  { An unhandled message type during a handshake step is not fatal: the
    protocol adds types a client may ignore. }
end;

function TDbConn.Query(const ASql: string; const AParams: array of string): AnsiString;
begin
  Result := '';
  if FState <> dcReady then
    Exit;
  FQuery.StartExtended(ASql, AParams);
  FState := dcQuerySent;
  Result := FQuery.Take;
end;

end.
