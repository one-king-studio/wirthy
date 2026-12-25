unit Wirthy.MyClient;
{ A SYNCHRONOUS MySQL client over the CLASSIC protocol: connect, authenticate,
  run a query, read rows.

  IT IS THE POSTGRES CLIENT'S SHAPE (Wirthy.DbClient) FOR A DIFFERENT WIRE.
  Blocking, deliberate, and reused from a CLI or a worker; a reactor would
  drive the same units (MyProtocol/MyAuth/MyQuery) packet by packet instead.

  THE PROTOCOL IS PACKET-BY-PACKET, NOT STREAMED. Every reply is a whole
  packet; this loops recv → frame → feed until the result says myDone.

  AUTH COMPLETES ALL THREE WAYS. With a warm server cache it finishes in one
  round trip (AuthMoreData 0x03). A cold cache demands full authentication
  (0x04), and the client takes whichever path the transport allows: over TLS the
  password goes down the secure channel, and over PLAINTEXT it is the RSA
  public-key exchange (ask for the key, obfuscate the password with the
  scramble, RSA-OAEP it). An empty password needs no scramble at all and always
  works.

  See docs/research/mysql-two-protocols.md for why: MySQL 9.7 removed
  mysql_native_password, and its remaining default cannot authenticate over
  plaintext without TLS or the RSA public-key exchange. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Sockets, Wirthy.Arena, Wirthy.Serializable,
  Wirthy.NetMultiplexer, Wirthy.NetTcpConnect, Wirthy.NetTls,
  Wirthy.NetTlsClient, Wirthy.MyProtocol,
  Wirthy.MyAuth, Wirthy.MyQuery, Wirthy.DataFrame;

const
  MyClientDefaultTimeoutMs = 5000;

type
  TMyClientConfig = record
    Host: string;
    Port: Word;
    User: string;
    Password: string;
    Database: string;
    ConnectTimeoutMs: Integer;
    QueryTimeoutMs: Integer;
    { Ask the server for TLS (a 32-byte SSLRequest) before the handshake
      response. REQUIRED for caching_sha2_password full auth, which is the
      only way to authenticate with a password against a cold cache. }
    UseTls: Boolean;
    { What a TLS handshake must verify. The default is full verification. }
    TlsPolicy: TTlsClientPolicy;
  end;

  TMyResult = record
    { THE ROWS AS A FRAME (decision 20). The CLIENT owns it: rebuilt on the
      next Query, freed with the client. }
    Rows: TDataFrame;
    RowCount: Integer;
    AffectedRows: Int64;
    LastInsertId: Int64;
    Error: string;
    SqlState: string;
    Code: Word;
    Failed: Boolean;
  end;

  TMyClient = class
  private
    FConfig: TMyClientConfig;
    FFd: Integer;
    FClosed: Boolean;
    FResult: TMyQueryResult;
    { The owned frame behind TMyResult.Rows - rebuilt per Query. }
    FFrame: TDataFrame;
    FBuf: AnsiString;          { bytes received but not yet consumed }
    FSession: ITlsSession;     { nil = plaintext }
    FSeq: Byte;
    function Connect: Boolean;
    function SendAll(const AData: AnsiString): Boolean;
    function ReadOnePacket(out APkt: TMyPacket; ATimeoutMs: Integer;
      out AErr: string): Boolean;
    function FeedOne(ATimeoutMs: Integer; out AErr: string): TMyResultState;
    function Authenticate(out AError: string): Boolean;
    { caching_sha2_password FULL auth over a PLAINTEXT socket: ask the server
      for its RSA public key, obfuscate the password with the scramble, encrypt
      under OAEP, and read the OK. ANextSeq is the sequence id the request must
      carry (it continues the AuthMoreData packet). }
    function FinishFullAuthOverRsa(ANextSeq: Byte;
      const AScramble: array of Byte; AScrambleLen: Integer;
      out AError: string): Boolean;
  public
    constructor Create(const AConfig: TMyClientConfig);
    destructor Destroy; override;

    function Open(out AError: string): Boolean;

    { A simple query (COM_QUERY): the SQL is sent as text with no parameters.
      Use Prepare+Execute when a value must be BOUND, never interpolated. }
    function Query(const ASql: string; out AResult: TMyResult;
      out AError: string): Boolean;

    { Prepare a statement. Returns its statement id (0 on failure).
      The SQL keeps its `?` placeholders - no value is ever in it. }
    function Prepare(const ASql: string; out AStatementId: LongWord;
      out AParamCount: Integer; out AError: string): Boolean;

    { Execute a prepared statement with parameters BOUND in COM_STMT_EXECUTE.

      ATypes is the MySQL field type per parameter (MyTypeLongLong for an
      integer, MyTypeVarString for text). AValues holds the parameter's bytes
      in the type's wire form: 8 little-endian bytes for LONGLONG, 4 for LONG,
      or the text for a VAR_STRING. }
    function Execute(AStatementId: LongWord;
      const ATypes: array of Byte; const AValues: array of AnsiString;
      const AIsNull: array of Boolean; out AResult: TMyResult;
      out AError: string): Boolean;

    { Close a prepared statement (COM_STMT_CLOSE, which has no reply). }
    procedure CloseStatement(AStatementId: LongWord);

    procedure Close;
    property Closed: Boolean read FClosed;
  end;

function DefaultMyClientConfig: TMyClientConfig;

implementation

function DefaultMyClientConfig: TMyClientConfig;
begin
  Result.Host := '127.0.0.1';
  Result.Port := 3306;
  Result.User := '';
  Result.Password := '';
  Result.Database := '';
  Result.ConnectTimeoutMs := MyClientDefaultTimeoutMs;
  Result.QueryTimeoutMs := MyClientDefaultTimeoutMs;
  { TLS OFF by default: an empty-password connection needs no TLS, and the
    caller who wants full caching_sha2_password auth sets UseTls with a policy. }
  Result.UseTls := False;
  Result.TlsPolicy := DefaultTlsClientPolicy;
end;

function WaitReadable(AFd, ATimeoutMs: Integer): Boolean;
var
  Fds: array[0..0] of TPollFd;
  R: cint;
  Deadline: Int64;
  SliceMs: Integer;
begin
  Result := False;
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while Int64(GetTickCount64) < Deadline do
  begin
    SliceMs := ATimeoutMs;
    if SliceMs > 50 then
      SliceMs := 50;
    Fds[0].fd := AFd;
    Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    R := FpPoll(@Fds[0], 1, SliceMs);
    if R > 0 then
      Exit(True);
    if R < 0 then
      Exit(False);
  end;
end;

constructor TMyClient.Create(const AConfig: TMyClientConfig);
begin
  inherited Create;
  FConfig := AConfig;
  FFd := -1;
  FClosed := True;
  FBuf := '';
  FSeq := 0;
  FResult := TMyQueryResult.Create;
end;

destructor TMyClient.Destroy;
begin
  Close;
  FResult.Free;
  FFrame.Free;
  inherited Destroy;
end;

procedure TMyClient.Close;
begin
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
  FClosed := True;
end;

function TMyClient.Connect: Boolean;
var
  Addr: TResolvedAddr;
  RR: TResolveResult;
  C: TTcpConnect;
  Mux: TIoMultiplexer;
  R: TConnectResult;
  Events: array[0..3] of TIoEvent;
  Deadline: Int64;
  Flags: cint;
begin
  Result := False;
  RR := ResolveAddr(AnsiString(FConfig.Host), FConfig.Port, Addr);
  if RR <> rrOk then
    Exit;

  C := TTcpConnect.Create;
  Mux := CreateMultiplexer;
  try
    R := C.BeginConnect(Addr, FConfig.ConnectTimeoutMs);
    if R = ccInProgress then
    begin
      Mux.Watch(C.Socket, [BW_IOWrite], 1);
      Deadline := Int64(GetTickCount64) + Int64(FConfig.ConnectTimeoutMs);
      while True do
      begin
        if Int64(GetTickCount64) >= Deadline then
        begin
          C.CheckTimeout;
          R := ccTimedOut;
          Break;
        end;
        if Mux.Wait(@Events[0], Length(Events), 50) > 0 then
        begin
          R := C.Advance;
          if R <> ccInProgress then
            Break;
        end;
      end;
    end;
    if R <> ccConnected then
      Exit;
    FFd := C.TakeSocket;
    if FFd < 0 then
      Exit;
    { TTcpConnect leaves the socket NON-BLOCKING; this client is blocking. }
    Flags := FpFcntl(FFd, F_GETFL, 0);
    if Flags >= 0 then
      FpFcntl(FFd, F_SETFL, Flags and (not 2048));
    Result := True;
  finally
    Mux.Free;
    C.Free;
  end;
end;

function TMyClient.SendAll(const AData: AnsiString): Boolean;
var
  Sent, N: Integer;
  Err: string;
begin
  if FSession <> nil then
  begin
    if Length(AData) = 0 then
      Exit(True);
    Result := TlsSendAll(FSession, FFd, FConfig.QueryTimeoutMs,
      PAnsiChar(@AData[1]), Length(AData), Err);
    Exit;
  end;
  Sent := 0;
  while Sent < Length(AData) do
  begin
    N := fpSend(FFd, PAnsiChar(@AData[Sent + 1]), Length(AData) - Sent, 0);
    if N <= 0 then
      Exit(False);
    Inc(Sent, N);
  end;
  Result := True;
end;

function TMyClient.ReadOnePacket(out APkt: TMyPacket; ATimeoutMs: Integer;
  out AErr: string): Boolean;
var
  Buf: array[0..65535] of Byte;
  N: Integer;
  Outcome: TMyFrameOutcome;
  Consumed: Integer;
begin
  Result := False;
  AErr := '';
  APkt.Seq := 0;
  APkt.Data := nil;
  APkt.Len := 0;
  repeat
    Outcome := MyReadPacket(PByte(PAnsiChar(FBuf)), Length(FBuf),
      MyDefaultMaxPacket, APkt, AErr);
    if Outcome = myOk then
    begin
      { Copy the payload out: the caller consumes it after FBuf shifts. }
      Consumed := MyPacketFramedLength(APkt.Len);
      GetMem(APkt.Data, APkt.Len);
      if APkt.Len > 0 then
        Move(PByte(PAnsiChar(FBuf) + 4)^, APkt.Data^, APkt.Len);
      Delete(FBuf, 1, Consumed);
      Exit(True);
    end;
    if Outcome <> myNeedMore then
      Exit(False);
    if FSession <> nil then
    begin
      if not TlsRecv(FSession, FFd, ATimeoutMs, @Buf[0], SizeOf(Buf), N, AErr) then
        Exit;
      if N <= 0 then
      begin
        AErr := 'the server closed the connection';
        Exit;
      end;
    end
    else
    begin
      if not WaitReadable(FFd, ATimeoutMs) then
      begin
        AErr := 'timed out waiting for a MySQL packet';
        Exit;
      end;
      N := fpRecv(FFd, @Buf[0], SizeOf(Buf), 0);
      if N <= 0 then
      begin
        AErr := 'the server closed the connection';
        Exit;
      end;
    end;
    SetLength(FBuf, Length(FBuf) + N);
    Move(Buf[0], FBuf[Length(FBuf) - N + 1], N);
  until False;
end;

function TMyClient.Authenticate(out AError: string): Boolean;
var
  Pkt: TMyPacket;
  Hs: TMyHandshake;
  Err: string;
  Kind: TMyAuthKind;
  Found: Boolean;
  Scramble: array[0..19] of Byte;
  Resp: AnsiString;
  AuthErr: TMyError;
  Cred: TTlsCredentials;
  St: TTlsStep;
  NextSeq: Byte;
begin
  Result := False;
  AError := '';
  if not ReadOnePacket(Pkt, FConfig.ConnectTimeoutMs, Err) then
  begin
    AError := Err;
    Exit;
  end;
  if Pkt.Data[0] = $FF then
  begin
    AError := 'the server refused the connection';
    Exit;
  end;
  if not MyParseHandshake(Pkt, Hs, Err) then
  begin
    FreeMem(Pkt.Data);
    AError := Err;
    Exit;
  end;
  FreeMem(Pkt.Data);

  if Hs.AuthPluginName = '' then
    Hs.AuthPluginName := 'caching_sha2_password';
  Kind := MyAuthKindOf(Hs.AuthPluginName, Found);
  if not Found then
  begin
    AError := 'unsupported MySQL auth plugin: ' + Hs.AuthPluginName;
    Exit;
  end;

  if Kind = akSha256Password then
  begin
    AError := 'sha256_password is not supported by this client ' +
      '(it needs a TLS or RSA exchange this client does not perform for it)';
    Exit;
  end;

  { ---- TLS: the 32-byte SSLRequest on the PLAINTEXT socket, then wrap ----
    REQUIRED for caching_sha2_password full auth: one palette password against a
    cold cache asks for it, and without TLS there is only the RSA exchange. }
  if FConfig.UseTls then
  begin
    FSeq := 1;
    if not SendAll(MyFrame(1, MySslRequest)) then
    begin
      AError := 'cannot send the SSLRequest';
      Exit;
    end;
    if not ResolveClientCredentials(FConfig.TlsPolicy, FConfig.Host, Cred, Err) then
    begin
      AError := 'TLS: ' + Err;
      Exit;
    end;
    if not StartClientTls(Cred, FFd, FSession, St, Err) then
    begin
      AError := 'TLS: ' + Err;
      Exit;
    end;
    if not DriveHandshakeBlocking(FSession, FFd, FConfig.ConnectTimeoutMs, St, Err) then
    begin
      FSession := nil;
      AError := 'TLS: ' + Err;
      Exit;
    end;
    FSeq := 2;
  end;

  Move(Hs.Scramble[0], Scramble[0], 20);
  Resp := MyAuthResponse(Kind, FConfig.Password, @Scramble[0], Hs.ScrambleLen);
  { THE SEQUENCE ID CONTINUES ACROSS THE SSLRequest. Plain: greeting(0) then
    response(1). TLS: greeting(0), SSLRequest(1), then the response is 2 - and
    sending 1 earns `Got packets out of order` from the server. }
  if not FConfig.UseTls then
    FSeq := 1;
  if not SendAll(MyFrame(FSeq, MyHandshakeResponse(Hs, FConfig.User,
    FConfig.Database, Hs.AuthPluginName, Resp))) then
  begin
    AError := 'cannot send the handshake response';
    Exit;
  end;

  { Read the auth reply: OK, ERR, or AuthMoreData for caching_sha2_password. }
  if not ReadOnePacket(Pkt, FConfig.QueryTimeoutMs, Err) then
  begin
    AError := Err;
    Exit;
  end;
  case Pkt.Data[0] of
    $00:
    begin
      FreeMem(Pkt.Data);
      Exit(True);
    end;
    $FF:
    begin
      MyParseError(Pkt, AuthErr);
      AError := Format('MySQL auth failed (%d): %s', [AuthErr.Code,
        AuthErr.Message]);
      FreeMem(Pkt.Data);
      Exit;
    end;
    $01:
    begin
      { AuthMoreData. 0x03 = fast auth success, 0x04 = full auth required. }
      if (Pkt.Len >= 2) and (Pkt.Data[1] = $03) then
      begin
        FreeMem(Pkt.Data);
        { After fast-auth success the server still sends the final OK. }
        if not ReadOnePacket(Pkt, FConfig.QueryTimeoutMs, Err) then
        begin
          AError := Err;
          Exit;
        end;
        FreeMem(Pkt.Data);
        Exit(True);
      end;
      if (Pkt.Len >= 2) and (Pkt.Data[1] = $04) then
      begin
        FreeMem(Pkt.Data);
        { FULL AUTH. Two ways to finish, and which one we take depends on the
          transport the server ALREADY sees:
            - TLS: the password goes in the clear down the secure channel,
              NUL-terminated.
            - PLAINTEXT: the RSA public-key exchange. The server sends its
              public key, and the password is XORed with the scramble and
              RSA-OAEP encrypted with it. }
        NextSeq := Pkt.Seq + 1;
        if FSession = nil then
        begin
          if not FinishFullAuthOverRsa(NextSeq, Scramble, Hs.ScrambleLen,
            AError) then
            Exit;
          Exit(True);
        end;
        { FRAMED, with the NEXT sequence id: the AuthMoreData packet we just
          read had a sequence number, and the reply must continue it. A bare
          payload (no frame) earns Got packets out of order. }
        if not SendAll(MyFrame(NextSeq, AnsiString(FConfig.Password) + #0)) then
        begin
          AError := 'cannot send the full-auth password';
          Exit;
        end;
        if not ReadOnePacket(Pkt, FConfig.QueryTimeoutMs, Err) then
        begin
          AError := Err;
          Exit;
        end;
        Result := Pkt.Data[0] = $00;
        if Pkt.Data[0] = $FF then
        begin
          MyParseError(Pkt, AuthErr);
          AError := Format('MySQL full auth failed (%d): %s',
            [AuthErr.Code, AuthErr.Message]);
        end
        else if Pkt.Data[0] <> $00 then
          AError := 'unexpected reply after the full-auth password';
        FreeMem(Pkt.Data);
        Exit;
      end;
      FreeMem(Pkt.Data);
      AError := 'unexpected AuthMoreData from MySQL';
      Exit;
    end;
    $FE:
    begin
      { AuthSwitchRequest: a different plugin demanded. Refused, not guessed. }
      AError := 'MySQL requested an auth switch, which this client does not ' +
        'follow';
      FreeMem(Pkt.Data);
      Exit;
    end;
  else
    begin
      AError := 'unexpected MySQL auth reply byte ' + IntToStr(Pkt.Data[0]);
      FreeMem(Pkt.Data);
      Exit;
    end;
  end;
end;

function TMyClient.FinishFullAuthOverRsa(ANextSeq: Byte;
  const AScramble: array of Byte; AScrambleLen: Integer;
  out AError: string): Boolean;
var
  Err: string;
  AuthErr: TMyError;
  Obfus, PubKey, Cipher: AnsiString;
  KeyReply, OkReply: TMyPacket;
  CipherSeq: Byte;
begin
  Result := False;
  AError := '';
  { ---- 1. Ask for the server's RSA public key: ONE byte, 0x02. ---- }
  if not SendAll(MyFrame(ANextSeq, #$02)) then
  begin
    AError := 'cannot send the public-key request';
    Exit;
  end;
  if not ReadOnePacket(KeyReply, FConfig.QueryTimeoutMs, Err) then
  begin
    AError := Err;
    Exit;
  end;
  CipherSeq := KeyReply.Seq + 1;
  try
    { AuthMoreData 0x01 followed DIRECTLY by the PEM - there is no 0x02 marker
      byte inside (the 0x02 was what we SENT to ask). Verified on the wire: the
      reply's second byte is '-' from "-----BEGIN PUBLIC KEY-----". The 0x01 is
      the protocol byte and not part of the key. }
    if (KeyReply.Len < 2) or (KeyReply.Data[0] <> $01) then
    begin
      if KeyReply.Data[0] = $FF then
      begin
        MyParseError(KeyReply, AuthErr);
        AError := Format('MySQL refused the public-key request (%d): %s',
          [AuthErr.Code, AuthErr.Message]);
      end
      else
        AError := 'unexpected reply to the public-key request';
      Exit;
    end;
    SetLength(PubKey, KeyReply.Len - 1);
    Move(PByte(KeyReply.Data + 1)^, PubKey[1], KeyReply.Len - 1);
  finally
    FreeMem(KeyReply.Data);
  end;

  { ---- 2. Obfuscate the password with the scramble, then RSA-OAEP it. ----
    The XOR is NOT encryption: it exists so the password is never visible in a
    decrypted buffer, and the server undoes it because it knows the scramble
    from its own greeting. The RSA layer is what actually protects it. }
  Obfus := MyRsaPasswordObfuscate(FConfig.Password,
    @AScramble[0], AScrambleLen);
  if not TlsRsaOaepEncryptSha1(PubKey, Obfus, Cipher, Err) then
  begin
    AError := 'the RSA public-key exchange failed: ' + Err;
    Exit;
  end;
  if not SendAll(MyFrame(CipherSeq, Cipher)) then
  begin
    AError := 'cannot send the encrypted password';
    Exit;
  end;
  if not ReadOnePacket(OkReply, FConfig.QueryTimeoutMs, Err) then
  begin
    AError := Err;
    Exit;
  end;
  try
    if OkReply.Data[0] = $00 then
      Result := True
    else if OkReply.Data[0] = $FF then
    begin
      MyParseError(OkReply, AuthErr);
      AError := Format('MySQL full auth failed (%d): %s',
        [AuthErr.Code, AuthErr.Message]);
    end
    else
      AError := 'unexpected reply after the encrypted password';
  finally
    FreeMem(OkReply.Data);
  end;
end;

function TMyClient.Open(out AError: string): Boolean;
begin
  Result := False;
  AError := '';
  if not Connect then
  begin
    AError := 'cannot connect to ' + FConfig.Host + ':' + IntToStr(FConfig.Port);
    Exit;
  end;
  FClosed := False;
  if not Authenticate(AError) then
  begin
    Close;
    Exit;
  end;
  Result := True;
end;

function TMyClient.FeedOne(ATimeoutMs: Integer;
  out AErr: string): TMyResultState;
var
  Pkt: TMyPacket;
begin
  AErr := '';
  if not ReadOnePacket(Pkt, ATimeoutMs, AErr) then
    Exit(myFailed);
  try
    Result := FResult.Feed(Pkt.Data[0], Pkt.Data, Pkt.Len);
  finally
    FreeMem(Pkt.Data);
  end;
end;

function TMyClient.Query(const ASql: string; out AResult: TMyResult;
  out AError: string): Boolean;
var
  State: TMyResultState;
  Err: string;
  Guard: Integer;
begin
  Result := False;
  AError := '';
  AResult.RowCount := 0;
  AResult.AffectedRows := 0;
  AResult.LastInsertId := 0;
  AResult.Error := '';
  AResult.SqlState := '';
  AResult.Code := 0;
  AResult.Failed := False;

  if FClosed then
  begin
    AError := 'the client is not connected';
    Exit;
  end;

  FResult.Reset;
  FSeq := 0;
  if not SendAll(MyFrame(0, MyQuery(ASql))) then
  begin
    AError := 'cannot send the query';
    Exit;
  end;

  Guard := 0;
  repeat
    Inc(Guard);
    if Guard > 100000 then
    begin
      AError := 'the query did not finish';
      Exit;
    end;
    State := FeedOne(FConfig.QueryTimeoutMs, Err);
    if Err <> '' then
    begin
      AError := Err;
      Exit;
    end;
  until (State = myDone) or (State = myFailed);

  { THE FRAME, built once the exchange finished (decision 20); the client owns
    it, rebuilt per Query. }
  FFrame.Free;
  FFrame := FResult.ToDataFrame;
  AResult.Rows := FFrame;
  AResult.RowCount := FResult.RowCount;
  AResult.AffectedRows := FResult.AffectedRows;
  AResult.LastInsertId := FResult.LastInsertId;
  if FResult.HaveError then
  begin
    AResult.Error := FResult.Error.Message;
    AResult.SqlState := FResult.Error.SqlState;
    AResult.Code := FResult.Error.Code;
    AResult.Failed := True;
    AError := FResult.Error.Message;
    Exit;
  end;
  Result := True;
end;

function TMyClient.Prepare(const ASql: string; out AStatementId: LongWord;
  out AParamCount: Integer; out AError: string): Boolean;
var
  Pkt: TMyPacket;
  Err: string;
  Ok: TMyPrepareOk;
  State: TMyResultState;
  PrepErr: TMyError;
  Guard: Integer;
begin
  Result := False;
  AError := '';
  AStatementId := 0;
  AParamCount := 0;
  if FClosed then
  begin
    AError := 'the client is not connected';
    Exit;
  end;

  if not SendAll(MyFrame(0, MyPrepareStatement(ASql))) then
  begin
    AError := 'cannot send the prepare';
    Exit;
  end;
  if not ReadOnePacket(Pkt, FConfig.QueryTimeoutMs, Err) then
  begin
    AError := Err;
    Exit;
  end;
  if Pkt.Data[0] = $FF then
  begin
    MyParseError(Pkt, PrepErr);
    AError := PrepErr.Message;
    FreeMem(Pkt.Data);
    Exit;
  end;
  if not MyParsePrepareOk(Pkt, Ok) then
  begin
    FreeMem(Pkt.Data);
    AError := 'the prepare reply was not a prepare-OK packet';
    Exit;
  end;
  AStatementId := Ok.StatementId;
  AParamCount := Ok.NumParams;
  FreeMem(Pkt.Data);

  { The server now sends the parameter definitions and the column
    definitions, each followed by an EOF. They are drained here: the statement
    id is all the caller needs. }
  Guard := 0;
  if Ok.NumParams > 0 then
  begin
    repeat
      Inc(Guard);
      if not ReadOnePacket(Pkt, FConfig.QueryTimeoutMs, Err) then
      begin
        AError := Err;
        Exit;
      end;
      State := myNeedRows;
      if Pkt.Data[0] = $FE then
      begin
        FreeMem(Pkt.Data);
        Break;
      end;
      FreeMem(Pkt.Data);
    until Guard > 256;
  end;
  if Ok.NumColumns > 0 then
  begin
    Guard := 0;
    repeat
      Inc(Guard);
      if not ReadOnePacket(Pkt, FConfig.QueryTimeoutMs, Err) then
      begin
        AError := Err;
        Exit;
      end;
      if Pkt.Data[0] = $FE then
      begin
        FreeMem(Pkt.Data);
        Break;
      end;
      FreeMem(Pkt.Data);
    until Guard > 256;
  end;
  if Guard < 0 then
    State := myNeedRows;   { silence an unused-state hint }
  Result := True;
end;

function TMyClient.Execute(AStatementId: LongWord;
  const ATypes: array of Byte; const AValues: array of AnsiString;
  const AIsNull: array of Boolean; out AResult: TMyResult;
  out AError: string): Boolean;
var
  State: TMyResultState;
  Err: string;
  Guard: Integer;
begin
  Result := False;
  AError := '';
  AResult.RowCount := 0;
  AResult.AffectedRows := 0;
  AResult.LastInsertId := 0;
  AResult.Error := '';
  AResult.SqlState := '';
  AResult.Code := 0;
  AResult.Failed := False;

  if FClosed then
  begin
    AError := 'the client is not connected';
    Exit;
  end;

  FResult.Reset;
  FResult.SetBinaryRows(True);
  FSeq := 0;
  if not SendAll(MyFrame(0, MyExecuteStatement(AStatementId, ATypes, AValues,
    AIsNull))) then
  begin
    AError := 'cannot send the execute';
    Exit;
  end;

  Guard := 0;
  repeat
    Inc(Guard);
    if Guard > 100000 then
    begin
      AError := 'the execute did not finish';
      Exit;
    end;
    State := FeedOne(FConfig.QueryTimeoutMs, Err);
    if Err <> '' then
    begin
      AError := Err;
      Exit;
    end;
  until (State = myDone) or (State = myFailed);

  { THE FRAME, built once the exchange finished (decision 20); the client owns
    it, rebuilt per Query. }
  FFrame.Free;
  FFrame := FResult.ToDataFrame;
  AResult.Rows := FFrame;
  AResult.RowCount := FResult.RowCount;
  AResult.AffectedRows := FResult.AffectedRows;
  AResult.LastInsertId := FResult.LastInsertId;
  if FResult.HaveError then
  begin
    AResult.Error := FResult.Error.Message;
    AResult.SqlState := FResult.Error.SqlState;
    AResult.Code := FResult.Error.Code;
    AResult.Failed := True;
    AError := FResult.Error.Message;
    Exit;
  end;
  Result := True;
end;

procedure TMyClient.CloseStatement(AStatementId: LongWord);
begin
  if FClosed then
    Exit;
  { COM_STMT_CLOSE has no reply - fire and forget. }
  SendAll(MyFrame(0, MyCommand(MyComStmtClose, AnsiChar(AStatementId and $FF) +
    AnsiChar((AStatementId shr 8) and $FF) +
    AnsiChar((AStatementId shr 16) and $FF) +
    AnsiChar((AStatementId shr 24) and $FF))));
end;

end.
