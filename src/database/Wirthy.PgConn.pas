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
  SysUtils, Wirthy.Slice, Wirthy.Serializable, Wirthy.NetTls, Wirthy.NetTlsClient,
  Wirthy.PgProtocol, Wirthy.PgAuth, Wirthy.PgQuery, Wirthy.DbTls;

type
  { Where the connection is. dcReady is the only state a query may start in;
    dcFailed is terminal until the connection is replaced. }
  TDbConnState = (
    { TLS: the SSLRequest is out and the one-byte answer is awaited. That
      answer is NOT a framed message - it is one byte, 'S' or 'N' - which is
      why this state is checked before the framer runs. }
    dcTlsRequest,
    { TLS: the handshake is in flight; ciphertext in, ciphertext out. }
    dcTlsHandshake,
    dcStartup,         { the startup message has been sent, nothing back yet }
    dcAuthenticating,  { in the authentication exchange }
    dcReady,           { authenticated and idle: a query may be sent }
    dcQuerySent,       { a query is in flight; the caller is parked }
    dcFailed);         { the exchange failed; ErrorText says why }

  { Invoked on the reactor thread when a parked caller may resume. The pool
    and the connection share this shape so one callback serves both. }
  TDbConnWake = procedure(ASlot: Integer) of object;

  TDbConnConfig = record
    { The host is used ONLY for the TLS name check (SNI + certificate name) -
      the protocol itself never sees it. }
    Host: string;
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
    { Ask for TLS (a Postgres SSLRequest) before the startup message. The
      handshake runs IN MEMORY inside this state machine, so a reactor adapter
      or a blocking client pumps ciphertext without knowing TLS exists. }
    UseTls: Boolean;
    TlsPolicy: TTlsClientPolicy;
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
    FTls: TDbTls;
    FTlsBuf: AnsiString;    { ciphertext received but not yet consumed }
    FBytes: AnsiString;     { bytes fed in but not yet consumed }
    { TRUE while FeedTls is handing DECRYPTED bytes to Feed. Without it the
      TLS dispatch in Feed would treat the plaintext as ciphertext and recurse
      - the bug this flag exists to stop. }
    FInPlainFeed: Boolean;
    procedure Fail(const AReason: string);
    function StartupBytes: AnsiString;
    function FeedTls(AData: PByte; ALen: PtrUInt): AnsiString;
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

    { THE BYTE-LEVEL ENTRY POINT a reactor wants: feed whatever the socket
      had (a partial message, several messages, or TLS ciphertext) and get
      back every byte to write. It loops over whole messages when the stream
      is plaintext, or hands the slice to the TLS session when it is not, so
      the CALLER never has to know which. }
    function FeedBytes(AData: PByte; ALen: PtrUInt): AnsiString;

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
  FTls := nil;
  FTlsBuf := '';
  FBytes := '';
  FInPlainFeed := False;
end;

destructor TDbConn.Destroy;
begin
  FTls.Free;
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

function TDbConn.StartupBytes: AnsiString;
begin
  { The StartupMessage has NO type byte. The parameters are the ones a plain
    connection needs: user, database. Anything else (application_name, a
    search_path) is an operator's want, not a protocol need. }
  Result := PgStartupMessage(['user', FConfig.User, 'database', FConfig.Database]);
  FStarted := True;
  FStartupSent := True;
  FState := dcStartup;
end;

function TDbConn.Start: AnsiString;
begin
  if FConfig.UseTls then
  begin
    { THE SSLREQUEST COMES FIRST - 8 bytes, with NO type byte - and the
      server answers ONE BYTE ('S' or 'N') which is not framed. The caller
      sends these bytes and then feeds that byte back through Feed. }
    FState := dcTlsRequest;
    FStarted := True;
    Exit(PgSslRequest);
  end;
  Result := StartupBytes;
end;

{ Ciphertext in, ciphertext out: the TLS handshake and, once it is done, the
  plaintext behind it. Returns the bytes the caller should write. }
function TDbConn.FeedTls(AData: PByte; ALen: PtrUInt): AnsiString;
var
  Err: string;
  Plain: AnsiString;
  Msg: TPgMessage;
  Outcome: TPgParseOutcome;
  Off: PtrUInt;
begin
  Result := '';
  { Ciphertext to the session, then whatever ciphertext it wants to send. }
  Result := FTls.FeedCipher(AData, ALen, Err);
  if Err <> '' then
  begin
    Fail('TLS: ' + Err);
    Exit;
  end;
  if not FTls.HandshakeDone then
  begin
    FState := dcTlsHandshake;
    Exit;
  end;
  { THE HANDSHAKE JUST COMPLETED: send the StartupMessage, ENCRYPTED. Nothing
    else would - the SSLRequest was the only thing Start queued - and without
    it the server waits for a message that never comes. }
  if FState = dcTlsHandshake then
  begin
    Result := Result + FTls.WritePlain(StartupBytes);
  end;
  { The handshake completed. Feed the still-buffered ciphertext into the
    session and any plaintext the session produced into the protocol. }
  Plain := FTls.ReadPlain;
  if Length(Plain) = 0 then
    Exit;
  FTlsBuf := FTlsBuf + Plain;
  { NO STATE RESET HERE: the state was set to dcStartup when the handshake
    completed, and Feed moves it on to dcAuthenticating / dcReady. Assigning
    dcStartup again on every later call clobbered the authentication state. }
  { Loop over whole messages the decrypted bytes contain. }
  Off := 0;
  while Off < PtrUInt(Length(FTlsBuf)) do
  begin
    Outcome := PgParseMessage(PByte(PAnsiChar(FTlsBuf)) + Off,
      PtrUInt(Length(FTlsBuf)) - Off, PgDefaultMaxMessage, Msg, Err);
    if Outcome <> pgOk then
      Break;
    { Hand the WHOLE message to the ordinary Feed path - it returns PLAINTEXT
      to write, which goes back through the TLS session. FInPlainFeed stops
      Feed routing these decrypted bytes back into the TLS branch. }
    FInPlainFeed := True;
    Plain := Feed(PByte(PAnsiChar(FTlsBuf)) + Off, Msg.TotalLen);
    FInPlainFeed := False;
    if Plain <> '' then
      Result := Result + FTls.WritePlain(Plain);
    Inc(Off, Msg.TotalLen);
    if FState = dcFailed then
      Break;
  end;
  if Off > 0 then
    Delete(FTlsBuf, 1, Off);
end;

function TDbConn.Feed(AData: PByte; ALen: PtrUInt): AnsiString;
var
  Msg: TPgMessage;
  Err, Reply: string;
  Outcome: TPgParseOutcome;
  AuthPayload: TSlice;
  Exchange: TPgExchange;
  Framed: AnsiString;
var
  Cred: TTlsCredentials;
  CredErr: string;
begin
  Result := '';
  if FState = dcFailed then
    Exit;

  { ---- the SSLRequest answer: ONE BYTE, NOT a framed message ---- }
  if FState = dcTlsRequest then
  begin
    if ALen = 0 then
      Exit;
    if AData[0] <> Ord('S') then
    begin
      Fail('the server refused TLS (SSLRequest answered N)');
      Exit;
    end;
    { 'S': start the in-memory client handshake. }
    FTls := TDbTls.Create;
    CredErr := '';
    if not ResolveClientCredentials(FConfig.TlsPolicy, FConfig.Host, Cred, CredErr) then
    begin
      Fail('TLS: ' + CredErr);
      Exit;
    end;
    Result := FTls.Start(Cred, CredErr);
    if CredErr <> '' then
    begin
      Fail('TLS: ' + CredErr);
      Exit;
    end;
    FState := dcTlsHandshake;
    Exit;
  end;

  { ---- the TLS handshake / encrypted traffic ---- }
  if (not FInPlainFeed) and (FTls <> nil) then
  begin
    Result := FeedTls(AData, ALen);
    Exit;
  end;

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


function TDbConn.FeedBytes(AData: PByte; ALen: PtrUInt): AnsiString;
var
  Msg: TPgMessage;
  Err, Out_: string;
  Outcome: TPgParseOutcome;
  Off: PtrUInt;
begin
  Result := '';
  FBytes := FBytes + '';
  if (AData <> nil) and (ALen > 0) then
  begin
    SetLength(FBytes, Length(FBytes) + Integer(ALen));
    Move(AData^, FBytes[Length(FBytes) - Integer(ALen) + 1], ALen);
  end;

  { While the stream is encrypted, the whole slice belongs to the TLS session
    and it produces ciphertext to write. }
  if (FTls <> nil) then
  begin
    Out_ := FeedTls(PByte(PAnsiChar(FBytes)), PtrUInt(Length(FBytes)));
    FBytes := '';
    if Out_ <> '' then
      Result := Result + Out_;
    Exit;
  end;

  { Plaintext: loop whole messages. Feed itself handles the TLS-request byte
    and the handshake states, so this keeps looping while it makes progress. }
  Off := 0;
  repeat
    if Off >= PtrUInt(Length(FBytes)) then
      Break;
    Outcome := PgParseMessage(PByte(PAnsiChar(FBytes)) + Off,
      PtrUInt(Length(FBytes)) - Off, PgDefaultMaxMessage, Msg, Err);
    if (FState = dcTlsRequest) or (FState = dcTlsHandshake) then
    begin
      { Not a framed stream: hand the rest over as bytes. }
      Out_ := Feed(PByte(PAnsiChar(FBytes)) + Off, PtrUInt(Length(FBytes)) - Off);
      Result := Result + Out_;
      if FTls <> nil then
      begin
        { The handshake started: everything left is ciphertext for it. }
        FBytes := '';
        Off := 0;
        Break;
      end;
      Off := PtrUInt(Length(FBytes));
      Break;
    end;
    if Outcome <> pgOk then
      Break;
    Out_ := Feed(PByte(PAnsiChar(FBytes)) + Off, Msg.TotalLen);
    Result := Result + Out_;
    Inc(Off, Msg.TotalLen);
    if FState = dcFailed then
      Break;
  until False;
  if Off > 0 then
    Delete(FBytes, 1, Off);
end;

function TDbConn.Query(const ASql: string; const AParams: array of string): AnsiString;
var
  Plain: AnsiString;
begin
  Result := '';
  if FState <> dcReady then
    Exit;
  FQuery.StartExtended(ASql, AParams);
  FState := dcQuerySent;
  Plain := FQuery.Take;
  { THE QUERY GOES THROUGH THE TLS SESSION TOO. Returning the plaintext would
    hand the caller bytes the server cannot read - and the query failed with
    "the server closed the connection during the query". }
  if FTls <> nil then
    Result := FTls.WritePlain(Plain)
  else
    Result := Plain;
end;

end.
