unit Wirthy.MyConnProtocol;
{ ONE MYSQL CONNECTION as an IConnectionProtocol, so a reactor can drive it.

  THE MIRROR OF `Wirthy.DbConnProtocol` (Postgres), with the two differences the
  classic protocol imposes:

  - THE SERVER SPEAKS FIRST. There is no startup message to send: the adapter
    puts the connection in mcGreeting and waits for the v10 handshake, which
    arrives through OnData like any other packet.
  - PACKETS, NOT MESSAGES. A MySQL reply is a run of whole packets whose shape
    is positional. This loops over the buffer with `MyReadPacket` (resumable:
    a partial packet consumes nothing), feeds each whole one to the connection
    and leaves a partial one for the next call.

  NO SOCKET, NO REACTOR, NO LOCK, and `paPark` is never returned - for the same
  reason as Postgres: a database reply arrives on this connection's own
  descriptor, so `paContinue` is what keeps it watched.

  See docs/features/Database_Wire_Protocols/ (Phase 6). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.NetProtocol, Wirthy.MyProtocol, Wirthy.MyConn;

type
  TMyConnProtocol = class(TInterfacedObject, IConnectionProtocol,
    IResumableProtocol)
  private
    FConn: TMyConn;
    FHost: IProtocolHost;
    FSlot: Integer;
    FOutput: AnsiString;
    FOutLen: Integer;
    FResumed: Boolean;
    FClosed: Boolean;
    FInput: AnsiString;
    procedure HandleWake(ASlot: Integer);
  public
    constructor Create(AHost: IProtocolHost; ASlot: Integer;
      const AConfig: TMyConnConfig);
    destructor Destroy; override;

    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
    function OnResume: TProtocolAction;

    { THE APPLICATION'S ENTRY POINT: queue a query. Returns how many bytes
      were queued (0 when the connection is not in a state to accept one). }
    function Submit(const ASql: string): Integer;

    property Conn: TMyConn read FConn;
  end;

implementation

constructor TMyConnProtocol.Create(AHost: IProtocolHost; ASlot: Integer;
  const AConfig: TMyConnConfig);
var
  Cfg: TMyConnConfig;
begin
  inherited Create;
  FHost := AHost;
  FSlot := ASlot;
  FResumed := False;
  FClosed := False;
  FOutput := '';
  FOutLen := 0;
  FInput := '';
  Cfg := AConfig;
  Cfg.Slot := ASlot;
  Cfg.Wake := HandleWake;
  FConn := TMyConn.Create(Cfg);
end;

destructor TMyConnProtocol.Destroy;
begin
  FConn.Free;
  inherited Destroy;
end;

procedure TMyConnProtocol.HandleWake(ASlot: Integer);
begin
  FResumed := True;
end;

function TMyConnProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Off, Guard: Integer;
  Pkt: TMyPacket;
  Err: string;
  Outcome: TMyFrameOutcome;
  Out_: AnsiString;
begin
  if FClosed then
    Exit(paClose);

  if AIncoming.Len > 0 then
  begin
    SetLength(FInput, Length(FInput) + Integer(AIncoming.Len));
    Move(AIncoming.P^, FInput[Length(FInput) - Integer(AIncoming.Len) + 1],
      AIncoming.Len);
  end;
  if Length(FInput) = 0 then
    Exit(paContinue);

  try
    Off := 1;
    Guard := 0;
    while (Off <= Length(FInput)) and (Guard < 1024) do
    begin
      Inc(Guard);
      Outcome := MyReadPacket(PByte(PAnsiChar(FInput)) + Off - 1,
        Length(FInput) - Off + 1, MyDefaultMaxPacket, Pkt, Err);
      if Outcome = myNeedMore then
        Break;
      if Outcome <> myOk then
      begin
        FClosed := True;
        Exit(paClose);
      end;
      Out_ := FConn.Feed(MyReplyKindOf(Pkt.Data[0]), Pkt.Data, Pkt.Len, Pkt.Seq);
      if Out_ <> '' then
      begin
        if FOutLen = 0 then
          FOutput := Out_
        else
          FOutput := Copy(FOutput, 1, FOutLen) + Out_;
        FOutLen := Length(FOutput);
      end;
      Inc(Off, MyPacketFramedLength(Pkt.Len));
      if FConn.State = mcFailed then
      begin
        FClosed := True;
        Break;
      end;
    end;
    if Off > 1 then
      Delete(FInput, 1, Off - 1);
  except
    FClosed := True;
    Exit(paClose);
  end;

  if FClosed or (FConn.State = mcFailed) then
    Exit(paClose);

  if (FOutLen > 0) or FResumed then
    Exit(paRespond);
  Result := paContinue;
end;

function TMyConnProtocol.TakeOutput: TSlice;
begin
  if FOutLen = 0 then
    Exit(SliceEmpty);
  Result := SliceOf(PAnsiChar(FOutput), PtrUInt(FOutLen));
  FOutLen := 0;
end;

procedure TMyConnProtocol.OnClosed;
begin
  FClosed := True;
end;

function TMyConnProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TMyConnProtocol.IsLongLived: Boolean;
begin
  Result := True;
end;

function TMyConnProtocol.OnResume: TProtocolAction;
begin
  if FClosed then
    Exit(paClose);
  FResumed := False;
  if FOutLen > 0 then
    Exit(paRespond);
  Result := paContinue;
end;

function TMyConnProtocol.Submit(const ASql: string): Integer;
var
  Out_: AnsiString;
begin
  Out_ := FConn.Query(ASql);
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
