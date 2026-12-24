unit Wirthy.DbConnProtocol;
{ ONE POSTGRES CONNECTION as an IConnectionProtocol, so a reactor can drive it.

  WHY AN ADAPTER AND NOT A METHOD ON TDbConn. `Wirthy.PgConn` is a state machine
  over bytes: Feed/Query in, output out, and it knows nothing about reactors,
  slots or sockets. `IConnectionProtocol` (src/net) is the reactor's surface:
  OnData/TakeOutput/OnClosed, plus the optional `IResumableProtocol.OnResume`
  for a connection that PARKED. The adapter is the translation, and it contains
  no protocol logic of its own - the same split as `TTunnelExchange` over
  `THttpExchange` (src/http) and `TCacheProtocol` over `TCacheStore`.

  IT LOOPS OVER MESSAGES, BECAUSE ONE READ IS NOT ONE MESSAGE. The reactor hands
  over whatever the socket had, which may hold a RowDescription and three
  DataRows, or half a message. This walks the buffer with `PgParseMessage`
  (which is resumable and consumes nothing on `pgNeedMore`), feeds each WHOLE
  message to the connection, and leaves a partial one for the next call - the
  reactor re-calls OnData with the buffered bytes.

  `paRespond` WHEN THERE IS OUTPUT, `paContinue` WHEN THERE IS NOT, AND
  `paPark` IS DELIBERATELY NOT RETURNED. Parking means "the connection is
  waiting for something THE LOOP owns" (a worker, a file, an upstream socket).
  A database connection waiting for the server is waiting on its own descriptor,
  which is what `paContinue` already is - returning `paPark` would unwatch the
  fd and the reply would never be read. The await half of the SPEC belongs to
  the POOL (a borrow with no free connection queues the slot and a Return wakes
  it, `Wirthy.DbPool`), not to this connection.

  NO SOCKET HERE. The bytes to write come out of `TakeOutput` and the bytes read
  in arrive through `OnData`; connecting is the caller's business. That is what
  keeps this a unit test and what lets the outbound `NetTcpConnect` wiring be
  added without touching a line of it. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.NetProtocol, Wirthy.PgProtocol, Wirthy.PgConn;

type
  TDbConnProtocol = class(TInterfacedObject, IConnectionProtocol,
    IResumableProtocol)
  private
    FConn: TDbConn;
    FHost: IProtocolHost;
    FSlot: Integer;
    FOutput: AnsiString;
    { PENDING bytes in FOutput. Kept separate from Length(FOutput) because
      TakeOutput must leave the buffer alive for the slice it returned - the
      seam's lifetime rule. }
    FOutLen: Integer;
    FResumed: Boolean;
    FClosed: Boolean;
    FInput: AnsiString;
    { The TDbConn wake. It fires on ReadyForQuery - the ONE moment a query's
      caller may resume - and all it does here is record that the protocol has
      an answer to send. }
    procedure HandleWake(ASlot: Integer);
  public
    constructor Create(AHost: IProtocolHost; ASlot: Integer;
      const AConfig: TDbConnConfig);
    destructor Destroy; override;

    { IConnectionProtocol. Never raises past the seam: the reactor has no
      exception boundary and one connection must not take the process down. }
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;

    { IResumableProtocol. A parked connection is resumed by the reactor calling
      this; the answer is whatever output is pending. }
    function OnResume: TProtocolAction;

    { QUEUE THE STARTUP MESSAGE and return how many bytes were queued. The
      adapter owns the delivery path: a caller that called Conn.Start itself
      would get the bytes back and nothing would send them - the query and the
      startup go out the same way, through TakeOutput. }
    function Start: Integer;

    { THE APPLICATION'S ENTRY POINT: submit a query. The bytes are QUEUED for
      TakeOutput (one delivery path - the seam's rule); the result is how many
      bytes were queued, so 0 means the connection was not in a state to accept
      a query. }
    function Submit(const ASql: string; const AParams: array of string): Integer;

    property Conn: TDbConn read FConn;
  end;

implementation

constructor TDbConnProtocol.Create(AHost: IProtocolHost; ASlot: Integer;
  const AConfig: TDbConnConfig);
var
  Cfg: TDbConnConfig;
begin
  inherited Create;
  FHost := AHost;
  FSlot := ASlot;
  FResumed := False;
  FClosed := False;
  FOutput := '';
  FInput := '';

  { The wake is the protocol's OWN, whatever the caller configured: the
    connection's answer is delivered here, not to the app. }
  Cfg := AConfig;
  Cfg.Slot := ASlot;
  Cfg.Wake := HandleWake;
  FConn := TDbConn.Create(Cfg);
end;

destructor TDbConnProtocol.Destroy;
begin
  FConn.Free;
  inherited Destroy;
end;

procedure TDbConnProtocol.HandleWake(ASlot: Integer);
begin
  FResumed := True;
end;

function TDbConnProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Off: PtrUInt;
  Msg: TPgMessage;
  Err: string;
  Outcome: TPgParseOutcome;
  Out_: AnsiString;
  Guard: Integer;
begin
  if FClosed then
    Exit(paClose);

  { The reactor may call with an empty slice when it has buffered bytes to
    drain - `paContinue` rather than assuming progress. }
  if AIncoming.Len > 0 then
  begin
    SetLength(FInput, Length(FInput) + Integer(AIncoming.Len));
    Move(AIncoming.P^, FInput[Length(FInput) - Integer(AIncoming.Len) + 1],
      AIncoming.Len);
  end;
  if Length(FInput) = 0 then
    Exit(paContinue);

  try
    Off := 0;
    Guard := 0;
    while (Off < PtrUInt(Length(FInput))) and (Guard < 1024) do
    begin
      Inc(Guard);
      Outcome := PgParseMessage(PByte(PAnsiChar(FInput)) + Off,
        PtrUInt(Length(FInput)) - Off, PgDefaultMaxMessage, Msg, Err);
      if Outcome = pgNeedMore then
        Break;
      if Outcome <> pgOk then
      begin
        { A frame that can never be valid: close rather than spin. }
        FClosed := True;
        Exit(paClose);
      end;
      { ONE WHOLE MESSAGE, with its type byte and length, as TDbConn.Feed
        expects. }
      Out_ := FConn.Feed(PByte(PAnsiChar(FInput)) + Off, Msg.TotalLen);
      if Out_ <> '' then
      begin
        { Only the PENDING count matters: anything left in the buffer past
          FOutLen is a slice a previous TakeOutput handed out, and reusing it
          would corrupt what that slice points at. }
        if FOutLen = 0 then
          FOutput := Out_
        else
          FOutput := Copy(FOutput, 1, FOutLen) + Out_;
        FOutLen := Length(FOutput);
      end;
      Inc(Off, Msg.TotalLen);
      if FConn.State = dcFailed then
      begin
        FClosed := True;
        Break;
      end;
    end;
    if Off > 0 then
      Delete(FInput, 1, Off);
  except
    { NOTHING RAISES PAST THE SEAM. }
    FClosed := True;
    Exit(paClose);
  end;

  { A FAILED OR CLOSED CONNECTION CLOSES, whatever output is still pending:
    paClose already means "flush whatever is pending, then close", so checking
    it AFTER the output test sent a paRespond for a connection that must go
    away. }
  if FClosed or (FConn.State = dcFailed) then
    Exit(paClose);

  if (FOutLen > 0) or FResumed then
    Exit(paRespond);
  Result := paContinue;
end;

function TDbConnProtocol.TakeOutput: TSlice;
begin
  if FOutLen = 0 then
    Exit(SliceEmpty);
  { THE RETURNED SLICE MUST STAY VALID UNTIL THE NEXT TakeOutput (the seam's
    rule). Setting FOutput := '' would free the bytes the slice points into, so
    the LENGTH is cleared and the buffer kept - the TCacheProtocol pattern. }
  Result := SliceOf(PAnsiChar(FOutput), PtrUInt(FOutLen));
  FOutLen := 0;
end;

procedure TDbConnProtocol.OnClosed;
begin
  FClosed := True;
end;

function TDbConnProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TDbConnProtocol.IsLongLived: Boolean;
begin
  { A database connection is a session, not a request/response pair. }
  Result := True;
end;

function TDbConnProtocol.OnResume: TProtocolAction;
begin
  if FClosed then
    Exit(paClose);
  FResumed := False;
  if FOutLen > 0 then
    Exit(paRespond);
  Result := paContinue;
end;

function TDbConnProtocol.Start: Integer;
var
  Out_: AnsiString;
begin
  Out_ := FConn.Start;
  Result := Length(Out_);
  if Result = 0 then
    Exit;
  if FOutLen = 0 then
    FOutput := Out_
  else
    FOutput := Copy(FOutput, 1, FOutLen) + Out_;
  FOutLen := Length(FOutput);
end;

function TDbConnProtocol.Submit(const ASql: string;
  const AParams: array of string): Integer;
var
  Out_: AnsiString;
begin
  { ONE DELIVERY PATH: the bytes are QUEUED and the caller takes them through
    TakeOutput, which is the seam's rule. Returning them as well would be two
    ways to get the same bytes - and a caller that used both would send the
    query twice. The return value is the LENGTH queued, for a caller that wants
    to know whether a query went out (0 means the connection was not ready). }
  Out_ := FConn.Query(ASql, AParams);
  Result := Length(Out_);
  if Result = 0 then
    Exit;
  if FOutLen = 0 then
    FOutput := Out_
  else
    FOutput := Copy(FOutput, 1, FOutLen) + Out_;
  FOutLen := Length(FOutput);
end;

end.
