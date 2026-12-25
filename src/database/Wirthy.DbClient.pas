unit Wirthy.DbClient;
{ A SYNCHRONOUS Postgres client: connect, authenticate, run a query, read rows.

  WHY THIS EXISTS ALONGSIDE THE REACTOR PROTOCOL. `Wirthy.DbConnProtocol` is
  bytes-in/bytes-out for a reactor: it never opens a socket, and the await model
  is the pool's. That is the right shape for a server. It is the wrong shape for
  a CLI, a script, a worker thread or a test, where blocking for one query and
  getting rows back is exactly what is wanted. This is that client, and it owns
  the descriptor so the caller does not have to.

  IT REUSES EVERYTHING BELOW IT - no protocol logic lives here:
  `TDbConn` is the state machine, `TDbConnProtocol` the adapter that loops over
  messages and buffers what a single read delivered, and `NetTcpConnect` +
  `NetMultiplexer` the non-blocking connect. This unit is the LOOP: send, wait
  for readiness, receive, hand the bytes over, repeat until the exchange ends.

  IT BLOCKS, DELIBERATELY, AND SAYS SO. Every call blocks the calling thread for
  as long as the server takes. That is honest for a client used from a worker or
  a CLI (the same trade `THttpClient` documents) and it is NOT safe on a reactor
  thread, where one slow query stops every connection sharing it. A server uses
  `Wirthy.DbConnProtocol`.

  ONE CONNECTION, ONE QUERY AT A TIME. The protocol is not pipelined: `Query`
  sends, waits, and returns the rows. Concurrency comes from many connections,
  which is what the pool is for.

  See docs/features/Database_Wire_Protocols/ (Phase 5). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Sockets, Wirthy.Slice, Wirthy.Serializable,
  Wirthy.NetMultiplexer, Wirthy.NetTcpConnect, Wirthy.NetTls, Wirthy.NetTlsClient,
  Wirthy.PgQuery, Wirthy.PgConn, Wirthy.DbConnProtocol, Wirthy.DataFrame;

const
  { How long a connect, and how long one query, may take. Generous enough for a
    cold server, short enough that a dead one does not hang a CLI for ever. }
  DbClientDefaultTimeoutMs = 5000;

type
  { What a query produced: the rows, the tag, and the engine's own error.

    ROWS ARE OWNED BY THE CLIENT, not by the caller: they live in the
    connection's arena and stay valid until the next `Query` or until the client
    is freed. That is the same rule `TSerializable` documents everywhere else -
    a value is valid until its arena resets - and it is why the rows are read
    before the next call rather than kept by the caller.

    The same struct carries a failure: Error is '' on success, and on failure it
    is the ENGINE'S OWN message (never a generic one), with the SQLSTATE
    beside it. }
  TDbResult = record
    { THE ROWS AS A FRAME (decision 20). The CLIENT owns it: rebuilt on the
      next Query, freed with the client. Read it as a TDataFrame - Cell/Row/
      Sum/Filter/ToSerializable. }
    Rows: TDataFrame;
    Error: string;
    SqlState: string;
    CommandTag: string;
    RowCount: Integer;
    Failed: Boolean;
  end;

  { The connect parameters. No password in a URL yet: one thing at a time. }
  TDbClientConfig = record
    Host: string;
    Port: Word;
    User: string;
    Password: string;
    Database: string;
    ConnectTimeoutMs: Integer;
    QueryTimeoutMs: Integer;
    { Ask for TLS (an SSLRequest) before the startup message. }
    UseTls: Boolean;
    TlsPolicy: TTlsClientPolicy;
  end;

  TDbClient = class
  private
    FConfig: TDbClientConfig;
    FProto: TDbConnProtocol;
    { The owned frame behind TDbResult.Rows - rebuilt per Query. }
    FFrame: TDataFrame;
    FFd: Integer;
    FClosed: Boolean;
    function Connect: Boolean;
    function Pump(TConvert: Boolean): Boolean;
    function FlushOutput: Boolean;
  public
    constructor Create(const AConfig: TDbClientConfig);
    destructor Destroy; override;

    { Connect and authenticate. False with AError naming the reason - including
      the server's own message when it refused the credentials. }
    function Open(out AError: string): Boolean;

    { Run one statement (parameters bound, never interpolated) and wait for the
      server's ReadyForQuery. }
    function Query(const ASql: string; const AParams: array of string;
      out AResult: TDbResult; out AError: string): Boolean;

    procedure Close;
    property Proto: TDbConnProtocol read FProto;
    property Closed: Boolean read FClosed;
  end;

function DefaultDbClientConfig: TDbClientConfig;

implementation

function DefaultDbClientConfig: TDbClientConfig;
begin
  Result.Host := '127.0.0.1';
  Result.Port := 5432;
  Result.User := '';
  Result.Password := '';
  Result.Database := '';
  Result.ConnectTimeoutMs := DbClientDefaultTimeoutMs;
  Result.QueryTimeoutMs := DbClientDefaultTimeoutMs;
  Result.UseTls := False;
  Result.TlsPolicy := DefaultTlsClientPolicy;
end;

constructor TDbClient.Create(const AConfig: TDbClientConfig);
begin
  inherited Create;
  FConfig := AConfig;
  FFd := -1;
  FClosed := True;
  FProto := nil;
end;

destructor TDbClient.Destroy;
begin
  Close;
  FFrame.Free;
  FProto.Free;
  inherited Destroy;
end;

procedure TDbClient.Close;
begin
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
  FClosed := True;
end;

{ A blocking wait for readability, sliced so a deadline can be enforced without
  a timer thread. Same shape as THttpClient's WaitReadable - the poll timeout is
  the deadline check. }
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

function TDbClient.Connect: Boolean;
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
    { THE SOCKET IS LEFT NON-BLOCKING BY TTcpConnect (that is what a
      non-blocking connect needs). This client is a BLOCKING one - a
      non-blocking socket here returns EAGAIN from fpSend/fpRecv and the
      exchange looks like a closed connection. Clear O_NONBLOCK once the
      connect has completed. }
    Flags := FpFcntl(FFd, F_GETFL, 0);
    if Flags >= 0 then
      FpFcntl(FFd, F_SETFL, Flags and (not 2048));
    Result := True;
  finally
    Mux.Free;
    C.Free;
  end;
end;

function TDbClient.FlushOutput: Boolean;
var
  Out_: TSlice;
  Sent, N: Integer;
  S: AnsiString;
begin
  Result := True;
  Out_ := FProto.TakeOutput;
  if Out_.Len = 0 then
    Exit;
  { A COPY, because the slice is only valid until the next TakeOutput and this
    loop may block in between. }
  SetLength(S, Out_.Len);
  Move(Out_.P^, S[1], Out_.Len);
  Sent := 0;
  while Sent < Length(S) do
  begin
    N := fpSend(FFd, PAnsiChar(@S[Sent + 1]), Length(S) - Sent, 0);
    if N <= 0 then
      Exit(False);
    Inc(Sent, N);
  end;
end;

{ Read one chunk, hand it to the adapter, send back whatever it wants to say.
  Returns False on a dead socket or a timeout. }
function TDbClient.Pump(TConvert: Boolean): Boolean;
var
  Buf: array[0..65535] of Byte;
  N: Integer;
begin
  Result := False;
  if not WaitReadable(FFd, FConfig.QueryTimeoutMs) then
    Exit;
  N := fpRecv(FFd, @Buf[0], SizeOf(Buf), 0);
  if N <= 0 then
    Exit;
  FProto.OnData(SliceOf(@Buf[0], PtrUInt(N)));
  if not FlushOutput then
    Exit;
  Result := True;
end;

function TDbClient.Open(out AError: string): Boolean;
var
  Cfg: TDbConnConfig;
  Guard: Integer;
begin
  Result := False;
  AError := '';
  if not Connect then
  begin
    AError := 'cannot connect to ' + FConfig.Host + ':' + IntToStr(FConfig.Port);
    Exit;
  end;
  FClosed := False;

  Cfg.UseTls := FConfig.UseTls;
  Cfg.TlsPolicy := FConfig.TlsPolicy;
  Cfg.Host := FConfig.Host;
  Cfg.User := FConfig.User;
  Cfg.Password := FConfig.Password;
  Cfg.Database := FConfig.Database;
  Cfg.Slot := 1;
  Cfg.ClientNonce := '';
  Cfg.Wake := nil;
  FProto := TDbConnProtocol.Create(nil, 1, Cfg);

  { The startup message goes out first; the server answers with the
    authentication exchange. Start QUEUES it in the adapter - calling
    Conn.Start instead would return the bytes and nothing would send them. }
  FProto.Start;
  if not FlushOutput then
  begin
    AError := 'cannot send the startup message';
    Exit;
  end;

  Guard := 0;
  while (FProto.Conn.State <> dcReady) and (FProto.Conn.State <> dcFailed) do
  begin
    Inc(Guard);
    if Guard > 64 then
    begin
      AError := 'the authentication exchange did not finish';
      Exit;
    end;
    if not Pump(True) then
    begin
      AError := FProto.Conn.ErrorText;
      if AError = '' then
        AError := 'the server closed the connection during authentication';
      Exit;
    end;
  end;

  if FProto.Conn.State = dcFailed then
  begin
    AError := FProto.Conn.ErrorText;
    Exit;
  end;
  Result := True;
end;

function TDbClient.Query(const ASql: string; const AParams: array of string;
  out AResult: TDbResult; out AError: string): Boolean;
var
  Guard: Integer;
begin
  Result := False;
  AError := '';
  AResult.Rows := nil;
  AResult.RowCount := 0;
  AResult.CommandTag := '';
  AResult.Error := '';
  AResult.SqlState := '';
  AResult.Failed := False;

  if FClosed or (FProto = nil) then
  begin
    AError := 'the client is not connected';
    Exit;
  end;
  if FProto.Conn.State <> dcReady then
  begin
    AError := 'the connection is not ready for a query';
    Exit;
  end;

  if FProto.Submit(ASql, AParams) = 0 then
  begin
    AError := 'the query could not be queued';
    Exit;
  end;
  if not FlushOutput then
  begin
    AError := 'cannot send the query';
    Exit;
  end;

  Guard := 0;
  while (FProto.Conn.State <> dcReady) and (FProto.Conn.State <> dcFailed) do
  begin
    Inc(Guard);
    if Guard > 4096 then
    begin
      AError := 'the query did not finish';
      Exit;
    end;
    if not Pump(True) then
    begin
      AError := FProto.Conn.ErrorText;
      if AError = '' then
        AError := 'the server closed the connection during the query';
      Exit;
    end;
  end;

  { THE FRAME, rebuilt per Query and owned by the client (decision 20). }
  FFrame.Free;
  FFrame := FProto.Conn.Results.ToDataFrame;
  AResult.Rows := FFrame;
  AResult.RowCount := FProto.Conn.Results.RowCount;
  AResult.CommandTag := FProto.Conn.Results.CommandTag;
  AResult.Error := FProto.Conn.Results.Error.Message;
  AResult.SqlState := FProto.Conn.Results.Error.SqlState;
  AResult.Failed := FProto.Conn.State = dcFailed;

  if AResult.Failed then
  begin
    AError := AResult.Error;
    Exit;
  end;
  Result := True;
end;

end.
