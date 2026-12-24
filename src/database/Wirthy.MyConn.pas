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
  SysUtils, Wirthy.NetTls, Wirthy.NetTlsClient, Wirthy.MyProtocol, Wirthy.MyAuth,
  Wirthy.MyQuery, Wirthy.DbTls;

type
  { Where the connection is. }
  TMyConnState = (
    mcGreeting,     { waiting for the server's v10 handshake }
    { TLS: the SSLRequest is out; ciphertext is next (a TLS handshake). }
    mcTlsRequest,
    { TLS: the handshake is in flight; ciphertext in, ciphertext out. }
    mcTlsHandshake,
    { FULL AUTH over a PLAINTEXT socket: the one-byte public-key request is out,
      and the server's reply (AuthMoreData 0x02 followed by its RSA key PEM) is
      what is awaited. Next comes the encrypted password, then mcAuthenticating
      again for the OK. }
    mcRsaKeyRequest,
    mcAuthenticating, { the handshake response is out, auth is in flight }
    mcReady,        { authenticated and idle }
    mcQuerySent,    { a query is in flight }
    mcFailed);      { the exchange failed; ErrorText says why }

  TMyConnWake = procedure(ASlot: Integer) of object;

  TMyConnConfig = record
    { For the TLS name check (SNI + certificate name) only. }
    Host: string;
    User: string;
    Password: string;
    Database: string;
    Slot: Integer;
    Wake: TMyConnWake;
    { Ask for TLS before the handshake response. REQUIRED for a password user
      against a cold cache (caching_sha2_password full auth). }
    UseTls: Boolean;
    TlsPolicy: TTlsClientPolicy;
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
    FTls: TDbTls;
    FHs: TMyHandshake;
    FTlsBuf: AnsiString;
    FBytes: AnsiString;
    FInPlainFeed: Boolean;
    procedure Fail(const AReason: string);
    function FeedTls(AData: PByte; ALen: PtrUInt): AnsiString;
    function HandshakeResponseBytes: AnsiString;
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

    { THE BYTE-LEVEL ENTRY POINT a reactor wants: feed whatever the socket had
      (a whole packet, a partial one, TLS ciphertext) and get back every byte
      to write. The caller never has to know whether TLS is on. }
    function FeedBytes(AData: PByte; ALen: PtrUInt): AnsiString;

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
  FTls := nil;
  FTlsBuf := '';
  FBytes := '';
  FInPlainFeed := False;
  FResult := TMyQueryResult.Create;
end;

destructor TMyConn.Destroy;
begin
  FTls.Free;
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
  PubKey, Obfus, Cipher: AnsiString;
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
    FHs := Hs;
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
      Fail('sha256_password is not supported by this client');
      Exit;
    end;
    FAuthKind := Kind;

    { ---- TLS: send the 32-byte SSLRequest INSTEAD of the response ---- }
    if FConfig.UseTls then
    begin
      FSeq := 1;
      FState := mcTlsRequest;
      Result := MyFrame(1, MySslRequest);

      Exit;
    end;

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
          if FTls = nil then
          begin
            { PLAINTEXT: the RSA public-key exchange. Ask for the key with one
              byte, 0x02; the reply is the PEM. }
            FState := mcRsaKeyRequest;
            Result := MyFrame(ASeq + 1, #$02);
            Exit;
          end;
          { Over TLS: send the password NUL-terminated, framed, continuing the
            packet's sequence id. (The blocking client proved this works.) }
          Result := FTls.WritePlain(MyFrame(ASeq + 1,
            AnsiString(FConfig.Password) + #0));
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

  { ---- the RSA public key reply (plaintext full auth) ---- }
  if FState = mcRsaKeyRequest then
  begin
    { AuthMoreData 0x02 then the PEM. Anything else is a refusal: an ERR, or a
      different AuthMoreData we do not know how to answer. }
    if AKind = mrError then
    begin
      MyParseError(Pkt, ErrInfo);
      Fail(Format('MySQL refused the public-key request (%d): %s',
        [ErrInfo.Code, ErrInfo.Message]));
      Exit;
    end;
    if (AKind <> mrAuthMoreData) or (ALen < 2) then
    begin
      Fail('unexpected reply to the RSA public-key request');
      Exit;
    end;
    { The 0x01 byte is the protocol marker; the PEM follows IMMEDIATELY. There
      is no 0x02 - that was the request byte we sent. Verified against the live
      server, where the reply's second byte is '-' from the PEM header. }
    SetLength(PubKey, ALen - 1);
    Move(PByte(AData + 1)^, PubKey[1], ALen - 1);
    Obfus := MyRsaPasswordObfuscate(FConfig.Password,
      @FScramble[0], FScrambleLen);
    if not TlsRsaOaepEncryptSha1(PubKey, Obfus, Cipher, Err) then
    begin
      Fail('the RSA public-key exchange failed: ' + Err);
      Exit;
    end;
    FSeq := ASeq + 1;
    FState := mcAuthenticating;
    Result := MyFrame(FSeq, Cipher);
    Exit;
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


{ Send the handshake response ENCRYPTED (called once the TLS handshake is done). }
function TMyConn.HandshakeResponseBytes: AnsiString;
var
  Resp: AnsiString;
begin
  Resp := MyAuthResponse(FAuthKind, FConfig.Password, @FScramble[0], FScrambleLen);
  Result := MyHandshakeResponse(FHs, FConfig.User, FConfig.Database,
    FAuthPlugin, Resp);
end;

{ Ciphertext in, ciphertext out. }
function TMyConn.FeedTls(AData: PByte; ALen: PtrUInt): AnsiString;
var
  Err: string;
  Plain: AnsiString;
begin
  Result := FTls.FeedCipher(AData, ALen, Err);
  if Err <> '' then
  begin
    Fail('TLS: ' + Err);
    Exit;
  end;
  if not FTls.HandshakeDone then
  begin
    FState := mcTlsHandshake;
    Exit;
  end;
  { The handshake just completed: send the handshake response ENCRYPTED. }
  if FState = mcTlsHandshake then
  begin
    FSeq := 3;
    FState := mcAuthenticating;
    Result := Result + FTls.WritePlain(MyFrame(3,
      MyHandshakeResponse(FHs, FConfig.User, FConfig.Database,
        FAuthPlugin, MyAuthResponse(FAuthKind, FConfig.Password,
        @FScramble[0], FScrambleLen))));
  end;
  Plain := FTls.ReadPlain;
  if Length(Plain) = 0 then
    Exit;
  FTlsBuf := FTlsBuf + Plain;
  { feed the plaintext packets to the ordinary Feed path }
  FInPlainFeed := True;
  try
    Result := Result + FTls.WritePlain(Feed(mrRow,
      PByte(PAnsiChar(FTlsBuf)), Length(FTlsBuf), 0));
  finally
    FInPlainFeed := False;
  end;
  FTlsBuf := '';
end;

function TMyConn.FeedBytes(AData: PByte; ALen: PtrUInt): AnsiString;
var
  Pkt: TMyPacket;
  Err, Out_: string;
  Outcome: TMyFrameOutcome;
  Off: Integer;
begin
  Result := '';
  if (AData <> nil) and (ALen > 0) then
  begin
    SetLength(FBytes, Length(FBytes) + Integer(ALen));
    Move(AData^, FBytes[Length(FBytes) - Integer(ALen) + 1], ALen);
  end;

  { While the stream is encrypted, the whole slice belongs to the TLS session. }
  if (FTls <> nil) and (not FInPlainFeed) then
  begin
    Out_ := FeedTls(PByte(PAnsiChar(FBytes)), PtrUInt(Length(FBytes)));
    FBytes := '';
    if Out_ <> '' then
      Result := Result + Out_;
    Exit;
  end;

  Off := 1;
  repeat
    if Off > Length(FBytes) then
      Break;
    Outcome := MyReadPacket(PByte(PAnsiChar(FBytes)) + Off - 1,
      Length(FBytes) - Off + 1, MyDefaultMaxPacket, Pkt, Err);
    if Outcome <> myOk then
      Break;
    Out_ := Feed(MyReplyKindOf(Pkt.Data[0]), Pkt.Data, Pkt.Len, Pkt.Seq);
    Result := Result + Out_;
    Inc(Off, MyPacketFramedLength(Pkt.Len));
    if FState = mcFailed then
      Break;
  until False;
  if Off > 1 then
    Delete(FBytes, 1, Off - 1);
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
