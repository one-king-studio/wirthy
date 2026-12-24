unit Wirthy.DbOutbound;
{ ONE DATABASE QUERY as an IOutboundCall, so a reactor can drive it.

  WHY THIS EXISTS. `Wirthy.DbConnProtocol` takes bytes in and gives bytes back,
  and deliberately never opens a socket: connecting is the caller's business. A
  reactor caller then had to write the loop itself - connect, send what the
  adapter produced, read what the socket had, feed it, repeat. That loop existed
  twice, hand-written: once in `examples/my_bench.pas` and once (blocking) in
  `Wirthy.DbClient`. This is the one that runs ON A REACTOR: the deferred half of
  Phase 4 in docs/features/Database_Wire_Protocols/.

  THE CONTRACT IS IOutboundCall'S, and the only property that matters is the one
  `THttpExchange` documents too: ONE Step NEVER BLOCKS. It advances until it
  would have to wait, then returns. A Step that looped internally until the query
  finished would be the blocking client wearing a different name.

  THE RESULT IS A DATABASE SHAPE, NOT AN HTTP ONE. `IOutboundCall.TakeResult`
  hands back a status and a body because that is what its only other
  implementation (a proxy) needs. A database answer is ROWS and an ENGINE ERROR,
  so it crosses in the call's own object - `Rows`, `RowCount`, `Error`,
  `SqlState` - exactly as the SPEC decided: "the call reports osDone and the
  caller reads its own object". `TakeResult` still returns True with 200, which
  is what the interface documents for a non-HTTP implementation.

  ONE QUERY PER CALL. The protocol is not pipelined: a call connects, queues one
  statement, and is done when ReadyForQuery arrives. Concurrency is what the
  reactor's outbound table is for.

  NO PROTOCOL LOGIC LIVES HERE. `TDbConnProtocol` loops over messages and buffers
  what one read delivered; `TTcpConnect` does the non-blocking connect. This unit
  is the SCHEDULING of those steps.

  NAME RESOLUTION BLOCKS, SO IT IS NOT IN Step. getaddrinfo has no timeout; it
  is called from the CONSTRUCTOR, which is the one place a caller is already
  expecting work. That is the same trade `THttpExchange.Restart` makes.

  See docs/features/Database_Wire_Protocols/ (Phase 4). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Sockets, Wirthy.Slice, Wirthy.Serializable,
  Wirthy.NetProtocol, Wirthy.NetOutbound, Wirthy.NetTcpConnect, Wirthy.NetTls,
  Wirthy.NetTlsClient, Wirthy.PgQuery, Wirthy.PgConn, Wirthy.DbConnProtocol;

const
  DbOutboundDefaultTimeoutMs = 5000;

type
  TDbOutboundState = (
    { Connecting. Watch for WRITE. }
    dbsConnecting,
    { The socket is up and the adapter has bytes to send. Watch for WRITE. }
    dbsSending,
    { Waiting for the server - the handshake or the query. Watch for READ. }
    dbsReading,
    { Finished successfully. Rows / RowCount are valid. }
    dbsDone,
    { Finished in failure. Error says why - the ENGINE'S message when the server
      sent one. }
    dbsFailed);

  TDbOutboundConfig = record
    Host: string;
    Port: Word;
    User: string;
    Password: string;
    Database: string;
    { How long the connect may take. }
    ConnectTimeoutMs: Integer;
    { How long the whole exchange may take once connected. }
    QueryTimeoutMs: Integer;
    { Ask for TLS (an SSLRequest) before the startup message. }
    UseTls: Boolean;
    TlsPolicy: TTlsClientPolicy;
  end;

  TDbOutbound = class(TInterfacedObject, IOutboundCall)
  private
    FConfig: TDbOutboundConfig;
    FSql: string;
    FParams: array of string;
    FState: TDbOutboundState;
    FConnect: TTcpConnect;
    FProto: TDbConnProtocol;
    FFd: Integer;
    FNeedsWrite: Boolean;
    { Bytes the adapter produced that the socket has not taken yet. A COPY,
      because the slice TakeOutput returns is only valid until the next call. }
    FPending: AnsiString;
    FPendingSent: PtrUInt;
    FQueryQueued: Boolean;
    FError: string;
    FDeadline: Int64;
    FResultTaken: Boolean;
    procedure FailWith(const AMsg: string);
    procedure StartProtocol;
    function StepConnecting: TOutboundState;
    function StepSending: TOutboundState;
    function StepReading: TOutboundState;
    function FlushOutput: Boolean;
    function ReadAvailable: Boolean;
    function ConnError: string;
    function GetRows: TPgQuery;
    function GetRowCount: Integer;
    function GetSqlState: string;
  public
    { ONE query. The SQL and its bound parameters are the call's whole purpose,
      so they are given here rather than in a setter a caller could forget. }
    constructor Create(const AConfig: TDbOutboundConfig; const ASql: string;
      const AParams: array of string);
    destructor Destroy; override;

    { IOutboundCall. }
    function Socket: Integer;
    function NeedsWrite: Boolean;
    function Step: TOutboundState;
    { 200 and '' for a success, because the interface's result is HTTP-shaped.
      THE ROWS ARE READ FROM THE CALL ITSELF - see the unit header. }
    function TakeResult(out AStatus: Word; out ABody: string): Boolean;
    function Error: string;
    procedure Close;

    { The answer, valid once State is dbsDone. Rows live in the connection's own
      arena, so they stay valid until the call is freed. }
    property Rows: TPgQuery read GetRows;
    property RowCount: Integer read GetRowCount;
    property SqlState: string read GetSqlState;
    property State: TDbOutboundState read FState;
  end;

function DefaultDbOutboundConfig: TDbOutboundConfig;

implementation

{ WHY EACH CONNECT OUTCOME IS NAMED. A refused connection means nothing is
  listening; a timeout means SYNs are being dropped. The remediation differs, so
  collapsing them into "failed" makes every caller guess - and the guess is
  usually wrong. Same distinction `TConnectResult` exists to keep. }
function ConnectErrorText(const AResult: TConnectResult): string;
begin
  case AResult of
    ccRefused:      Result := 'connection refused';
    ccTimedOut:     Result := 'connect timed out';
    ccUnreachable:  Result := 'host unreachable';
    ccNameNotFound: Result := 'name not found';
    ccInProgress:   Result := 'connect still in progress';
    ccConnected:    Result := '';
    ccFailed:       Result := 'connect failed';
  end;
end;

function DefaultDbOutboundConfig: TDbOutboundConfig;
begin
  Result.Host := '127.0.0.1';
  Result.Port := 5432;
  Result.User := '';
  Result.Password := '';
  Result.Database := '';
  Result.ConnectTimeoutMs := DbOutboundDefaultTimeoutMs;
  Result.QueryTimeoutMs := DbOutboundDefaultTimeoutMs;
  Result.UseTls := False;
  Result.TlsPolicy := DefaultTlsClientPolicy;
end;

constructor TDbOutbound.Create(const AConfig: TDbOutboundConfig;
  const ASql: string; const AParams: array of string);
var
  I: Integer;
  Addr: TResolvedAddr;
  RR: TResolveResult;
  R: TConnectResult;
begin
  inherited Create;
  FConfig := AConfig;
  FSql := ASql;
  SetLength(FParams, Length(AParams));
  for I := 0 to High(AParams) do
    FParams[I] := AParams[I];
  FState := dbsConnecting;
  FFd := -1;
  FNeedsWrite := True;
  FPending := '';
  FPendingSent := 0;
  FQueryQueued := False;
  FError := '';
  FResultTaken := False;
  FDeadline := Int64(GetTickCount64) + Int64(AConfig.ConnectTimeoutMs);

  { RESOLVE AND START THE CONNECT HERE, not in Step: getaddrinfo blocks and
    Step must not. See the unit header. }
  if AConfig.Host = '' then
  begin
    FailWith('no host was given');
    Exit;
  end;
  RR := ResolveAddr(AnsiString(AConfig.Host), AConfig.Port, Addr);
  if RR <> rrOk then
  begin
    FailWith('cannot resolve ' + AConfig.Host);
    Exit;
  end;

  FConnect := TTcpConnect.Create;
  R := FConnect.BeginConnect(Addr, AConfig.ConnectTimeoutMs);
  case R of
    ccConnected:
      begin
        { Loopback connects complete inline, without an EINPROGRESS. }
        FFd := FConnect.TakeSocket;
        if FFd < 0 then
        begin
          FailWith('connect produced no socket');
          Exit;
        end;
        StartProtocol;
        FState := dbsSending;
        FNeedsWrite := True;
      end;
    ccInProgress:
      begin
        { Watch for WRITE: a completing connect reports writability. }
        FFd := FConnect.Socket;
        FNeedsWrite := True;
      end;
  else
    FailWith(ConnectErrorText(R));
  end;
end;

destructor TDbOutbound.Destroy;
begin
  Close;
  FProto.Free;
  FConnect.Free;
  inherited Destroy;
end;

procedure TDbOutbound.Close;
begin
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
  if FConnect <> nil then
    FConnect.Close;
end;

procedure TDbOutbound.FailWith(const AMsg: string);
begin
  FState := dbsFailed;
  FError := AMsg;
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
end;

function TDbOutbound.ConnError: string;
begin
  if (FProto <> nil) and (FProto.Conn.ErrorText <> '') then
    Result := FProto.Conn.ErrorText
  else
    Result := '';
end;

function TDbOutbound.Socket: Integer;
begin
  Result := FFd;
end;

function TDbOutbound.NeedsWrite: Boolean;
begin
  Result := FNeedsWrite;
end;

function TDbOutbound.GetRows: TPgQuery;
begin
  if FProto = nil then
    Result := nil
  else
    Result := FProto.Conn.Results;
end;

function TDbOutbound.GetRowCount: Integer;
begin
  if FProto = nil then
    Result := 0
  else
    Result := FProto.Conn.Results.RowCount;
end;

function TDbOutbound.GetSqlState: string;
begin
  if FProto = nil then
    Result := ''
  else
    Result := FProto.Conn.Results.Error.SqlState;
end;

{ Build the adapter and queue the startup message. Called once the socket is
  up. `Start` QUEUES - calling Conn.Start instead would return the bytes and
  nothing would send them. }
procedure TDbOutbound.StartProtocol;
var
  Cfg: TDbConnConfig;
begin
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
  FProto.Start;
end;

function TDbOutbound.FlushOutput: Boolean;
var
  Out_: TSlice;
  N: Integer;
  Err: cint;
begin
  Result := True;

  { Take whatever the adapter has produced and append it to the unsent buffer. }
  Out_ := FProto.TakeOutput;
  if Out_.Len > 0 then
  begin
    SetLength(FPending, Length(FPending) + Integer(Out_.Len));
    Move(Out_.P^, FPending[Length(FPending) - Integer(Out_.Len) + 1], Out_.Len);
  end;

  { Send as much as the socket takes. A partial send is normal on a non-blocking
    socket and is resumed on the next Step - that is why FPendingSent is a
    field. }
  while FPendingSent < PtrUInt(Length(FPending)) do
  begin
    N := fpSend(FFd, @FPending[FPendingSent + 1],
      PtrUInt(Length(FPending)) - FPendingSent, 0);
    if N < 0 then
    begin
      Err := fpgeterrno;
      if Err = ESysEAGAIN then
        Exit(True);          { the socket is full - come back when writable }
      FailWith('cannot send to the server: ' + IntToStr(Err));
      Exit(False);
    end;
    if N = 0 then
    begin
      FailWith('the server closed the connection while sending');
      Exit(False);
    end;
    Inc(FPendingSent, PtrUInt(N));
  end;

  { Everything sent: the buffer is done. }
  FPending := '';
  FPendingSent := 0;
end;

function TDbOutbound.ReadAvailable: Boolean;
var
  Buf: array[0..65535] of Byte;
  N: Integer;
  Err: cint;
  Act: TProtocolAction;
begin
  Result := True;
  N := fpRecv(FFd, @Buf[0], SizeOf(Buf), 0);
  if N < 0 then
  begin
    Err := fpgeterrno;
    if Err = ESysEAGAIN then
      Exit(True);            { nothing to read after all }
    FailWith('cannot read from the server: ' + IntToStr(Err));
    Exit(False);
  end;
  if N = 0 then
  begin
    { EOF before the exchange ended: the server hung up. The adapter's own error
      is better than a generic one when it has one. }
    if ConnError <> '' then
      FailWith(ConnError)
    else
      FailWith('the server closed the connection');
    Exit(False);
  end;

  { THE ADAPTER TAKES WHATEVER THE SOCKET HAD - half a message, several
    messages, or TLS ciphertext - and returns the action it wants. }
  Act := FProto.OnData(SliceOf(@Buf[0], PtrUInt(N)));
  if Act = paClose then
  begin
    if ConnError <> '' then
      FailWith(ConnError)
    else
      FailWith('the connection closed during the exchange');
    Exit(False);
  end;
end;

function TDbOutbound.StepConnecting: TOutboundState;
var
  R: TConnectResult;
begin
  if FConnect = nil then
  begin
    FailWith('no connect is in progress');
    Exit(osFailed);
  end;
  { ADVANCE, not CheckTimeout: the caller told us the socket is writable, so
    SO_ERROR now holds the verdict. }
  R := FConnect.Advance;
  case R of
    ccInProgress:
      begin
        FNeedsWrite := True;
        Result := osPending;
      end;
    ccConnected:
      begin
        FFd := FConnect.TakeSocket;
        if FFd < 0 then
        begin
          FailWith('connect produced no socket');
          Exit(osFailed);
        end;
        { The connect's deadline was the connect's; the exchange gets its own. }
        FDeadline := Int64(GetTickCount64) + Int64(FConfig.QueryTimeoutMs);
        StartProtocol;
        FState := dbsSending;
        FNeedsWrite := True;
        Result := osPending;
      end;
  else
    begin
      FailWith(ConnectErrorText(R));
      Result := osFailed;
    end;
  end;
end;

function TDbOutbound.StepSending: TOutboundState;
begin
  if not FlushOutput then
    Exit(osFailed);

  { The socket took only part of it: wait to be writable again. }
  if FPendingSent < PtrUInt(Length(FPending)) then
  begin
    FNeedsWrite := True;
    Exit(osPending);
  end;

  if FProto.Conn.State = dcFailed then
  begin
    FailWith(ConnError);
    Exit(osFailed);
  end;

  { The handshake finished and the query has not gone out yet: queue it, then
    send those bytes in the same step. }
  if (FProto.Conn.State = dcReady) and (not FQueryQueued) then
  begin
    if FProto.Submit(FSql, FParams) = 0 then
    begin
      FailWith('the query could not be queued');
      Exit(osFailed);
    end;
    FQueryQueued := True;
    if not FlushOutput then
      Exit(osFailed);
    if FPendingSent < PtrUInt(Length(FPending)) then
    begin
      FNeedsWrite := True;
      Exit(osPending);
    end;
  end;

  { Everything sent: from here the server drives, so wait to be readable. }
  FState := dbsReading;
  FNeedsWrite := False;
  Result := osPending;
end;

function TDbOutbound.StepReading: TOutboundState;
begin
  if not ReadAvailable then
    Exit(osFailed);

  { Feeding may have produced output - a PasswordMessage, a SASL response, a
    TLS flight. Send it. }
  if not FlushOutput then
    Exit(osFailed);
  if FPendingSent < PtrUInt(Length(FPending)) then
  begin
    FState := dbsSending;
    FNeedsWrite := True;
    Exit(osPending);
  end;

  if FProto.Conn.State = dcFailed then
  begin
    FailWith(ConnError);
    Exit(osFailed);
  end;

  if FProto.Conn.State = dcReady then
  begin
    if FQueryQueued then
    begin
      { ReadyForQuery after the query: the exchange is over. }
      FState := dbsDone;
      Exit(osDone);
    end;
    { Authentication finished: the query goes out next. }
    FState := dbsSending;
    FNeedsWrite := True;
    Exit(osPending);
  end;

  { Still handshaking, or the query is in flight: wait for more bytes. }
  FNeedsWrite := False;
  Result := osPending;
end;

function TDbOutbound.Step: TOutboundState;
begin
  case FState of
    dbsDone: Exit(osDone);
    dbsFailed: Exit(osFailed);
    dbsConnecting, dbsSending, dbsReading: ;
  end;

  if Int64(GetTickCount64) > FDeadline then
  begin
    FailWith('the database exchange timed out');
    Exit(osFailed);
  end;

  case FState of
    dbsConnecting: Result := StepConnecting;
    dbsSending:    Result := StepSending;
    dbsReading:    Result := StepReading;
  else
    { dbsDone and dbsFailed returned above. }
    Result := osFailed;
  end;
end;

function TDbOutbound.TakeResult(out AStatus: Word;
  out ABody: string): Boolean;
begin
  Result := False;
  AStatus := 0;
  ABody := '';
  if FResultTaken then
    Exit;
  FResultTaken := True;
  if FState <> dbsDone then
    Exit;
  { THE INTERFACE'S SHAPE IS HTTP'S; THE ANSWER IS THE CALL'S OWN. A 200 here
    means "the server answered" - the caller reads Rows. See the unit header. }
  AStatus := 200;
  ABody := '';
  Result := True;
end;

function TDbOutbound.Error: string;
begin
  Result := FError;
end;

end.
