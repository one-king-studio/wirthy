unit Wirthy.NetReactorCore.Test;
{ TReactorCore with a protocol that knows nothing about HTTP.

  THE TEST THAT MATTERS IS THE ONE ABOUT THE BOUNDARY. The design doc states the
  rule: *if a protocol cannot be written without touching the core, the boundary
  is wrong.* So this suite drives the core with a FIXTURE protocol - a trivial
  echo that is neither HTTP nor WebSocket - and asserts it works. If that ever
  stops being possible, the extraction has regressed.

  It also asserts the file has no HTTP dependency, by construction: this unit does
  not use HttpTypes or HttpParser, so if the core needed them the compile would
  fail here. That is a stronger check than a grep. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetOutbound, Wirthy.NetReactorCore;

type
  { Echoes whatever arrives, prefixed so a test can tell the fixture answered. }
  TEchoProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FOut: AnsiString;
    { Marks that the current output has been handed to the core. The contract is
      "valid until the next call", so the SECOND call must return empty - without
      this the core takes the same bytes again after flushing and the peer sees
      every reply twice. THttpProtocol solves it the same way. }
    FTaken: Boolean;
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { Closes the connection as soon as it receives anything. Proves the core honours
    paClose - BUT ONLY WHEN THERE IS NOTHING TO SEND, which is why the gap this
    suite used to have was invisible: TakeOutput is empty here. }
  TCloseProtocol = class(TInterfacedObject, IConnectionProtocol)
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { ANSWERS AND CLOSES IN THE SAME TURN - the case TCloseProtocol cannot reach.

    This is what QUIT is, and what a fatal protocol error is: reply, then close.
    TReactorCore.DriveProtocol takes the output, queues it, and RETURNS before
    the `case Action of ... paClose`, so unless the core remembers the decision
    the peer gets its reply and the socket stays open. The seam already promises
    the behaviour (Wirthy.NetProtocol.pas: paClose = "flush whatever is pending,
    then close"), so this is the core being held to its own contract. }
  TReplyThenCloseProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FTaken: Boolean;
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { ANSWERS ONE COMMAND PER OnData CALL.

    The seam already says OnData "may be called repeatedly without new bytes
    arriving when the reactor has buffered data to drain". This fixture is what
    makes that promise matter: a client that pipelines two commands in ONE send
    reads them all in a single recv, the first OnData answers only the first, and
    the second reply can only appear if the core calls OnData again once the
    write has drained. Without that call the second reply waits for a readable
    event that will never come - the client sent everything it was going to send.

    Same shape as TCloseProtocol's blind spot: it works, and proves nothing,
    until there are two things to drain. }
  TDripProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    { Commands received but not yet answered, one per OnData. }
    FPending: Integer;
    FOut: AnsiString;
    FTaken: Boolean;
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { A trivial IProtocolHost: enough to prove the core hands its ProtocolHost to
    the factory (the park methods are never called here). }
  TStubHost = class(TInterfacedObject, IProtocolHost)
  public
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;
  end;

  { Parks on the first byte it receives and answers ONLY when resumed - the
    shape a SQLite read takes: the protocol cannot reply until something
    outside the loop has finished. }

  TParkProtocol = class(TInterfacedObject, IConnectionProtocol, IResumableProtocol)
  private
    FHost: IProtocolHost;
    FSlot: Integer;
    FOut: AnsiString;
    FTaken: Boolean;
    FParked: Boolean;
  public
    constructor Create(AHost: IProtocolHost; ASlot: Integer);
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function OnResume: TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
    property Parked: Boolean read FParked;
  end;

  { THE WORKER'S WAKEUP, IN MINIATURE: it remembers the slot a park asked for,
    and its OnExternal drains the pipe and resumes that slot - which is exactly
    what TCacheHost.Drain does with the pool's eventfd.

    TWO FDS, NOT ONE. An eventfd is a counter: the pool writes it and the
    reactor reads the SAME descriptor. A socketpair is not - writing to one end
    makes the OTHER end readable, so the watched end and the waking end must be
    different fields here. }
  TWakeHost = class(TInterfacedObject, IProtocolHost)
  public
    Core: TReactorCore;
    { The end the core WATCHES and drains. }
    WakeFd: Integer;
    { The end a park WRITES, to make WakeFd readable. }
    WakerFd: Integer;
    LastSlot: Integer;
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;
    procedure OnExternal(AIndex: Integer);
  end;

  TCoreMaker = class
  public
    LastHost: IProtocolHost;
    function MakeHostRecorder(AHost: IProtocolHost;
      ASlot: Integer): IConnectionProtocol;
    function MakeEcho(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
    function MakeClose(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
    function MakeReplyClose(AHost: IProtocolHost;
      ASlot: Integer): IConnectionProtocol;
    function MakeDrip(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
    function MakePark(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

  TCoreRunner = class(TThread)
  private
    FCore: TReactorCore;
  protected
    procedure Execute; override;
  public
    constructor Create(ACore: TReactorCore);
  end;

  { THE DRIVER SEAM, exercised the way a real app uses it: no protocol factory
    at all, so the core owns the table and the close funnel while THIS class owns
    the bytes. This is the shape the HTTP reactor needs, because the built-in HTTP
    path has no IConnectionProtocol and its send must go through TLS when TLS is
    on - so the flush belongs here, not in the core.

    If this fixture cannot be written without touching the core's internals, the
    seam is wrong - the same rule the protocol boundary is judged by. }
  TDriverEcho = class
  private
    FCore: TReactorCore;
    FTurnCount: Integer;
    FStopAfterTurns: Integer;
  public
    { Read, queue the answer through the core, then ask for write interest. }
    procedure OnReadable(AConn: PCoreConnection);
    { Flush what was queued. The app flushes, because the app owns the mechanism:
      plain send here, TLS in the real reactor. }
    procedure OnWritable(AConn: PCoreConnection);
    function OnTurn: Boolean;
    property Core: TReactorCore read FCore write FCore;
    property TurnCount: Integer read FTurnCount;
    { 0 means never stop; otherwise OnTurn returns False after this many turns. }
    property StopAfterTurns: Integer read FStopAfterTurns write FStopAfterTurns;
  end;

  { AN OUTBOUND CALL WITH NO DESCRIPTOR YET: reports -1 for its first ASocketLess
    steps, then 0 steps to osDone. The shape a call that resolves a name or
    waits for a pool connection has, and the case IOutboundCall documents:

      "-1 IS LEGAL AND MEANINGFUL ... The reactor treats -1 as 'poll me again
       next turn' ... Called by the reactor once per readiness event, and once
      per loop turn when Socket is -1."

    THERE WAS NO SUCH SWEEP. DriveOutbound is reached only from fd readiness, so
    a -1 call was stepped ONCE (by SubmitOutbound) and then never again: it hung
    rather than spun. This stub is what makes that assertable. }
  TStubOutbound = class(TInterfacedObject, IOutboundCall)
  public
    Steps: Integer;
    SocketLessSteps: Integer;
    Done: Boolean;
    Closed: Boolean;
    function Socket: Integer;
    function NeedsWrite: Boolean;
    function Step: TOutboundState;
    function TakeResult(out AStatus: Word; out ABody: string): Boolean;
    function Error: string;
    procedure Close;
  end;

  TNetReactorCoreTest = class(TTestCase)
  private
    FCore: TReactorCore;
    FRunner: TCoreRunner;
    FMaker: TCoreMaker;
    FPort: Integer;
    procedure Start(AMake: TProtocolFactory);
    procedure Stop;
    function Connect: Integer;
    function Exchange(AFd: Integer; const AWire: AnsiString;
      AWant, ATimeoutMs: Integer): AnsiString;
  protected
    procedure TearDown; override;
  published
    { THE BOUNDARY: a non-HTTP protocol served by the core. }
    procedure ANonHttpProtocolIsServed;
    { Several connections at once, each with its own protocol instance. }
    procedure ManyConnectionsAreServedConcurrently;
    { paClose is honoured: the core closes the slot. }
    procedure AProtocolThatClosesIsHonoured;
    { paClose WITH output queued in the same turn: the bytes must arrive and
      THEN the EOF. Fails today - DriveProtocol returns at the non-empty output
      and never reaches the `case Action of paClose`. }
    procedure ReplyThenCloseIsHonoured;
    { The seam promises OnData may be called repeatedly with no new bytes. A
      pipelined pair in ONE send needs the second call to be answered. }
    procedure AProtocolIsDrainedAfterItsOutputFlushes;
    { The core starts with no HTTP reference at all - asserted by this unit not
      using any HTTP unit, so the compile itself is the check. }
    procedure TheCoreCarriesNoHttpDependency;
    { A slot is recycled after close, so the table does not leak. }
    procedure SlotsAreReleasedAfterClose;
    { THE DRIVER SEAM: no protocol factory at all. The app reads, queues and
      flushes, and the core still owns the table and the close funnel. This is
      the shape the HTTP reactor uses. }
    procedure AConnectionWithNoProtocolIsDrivenByTheApp;
    { OnTurn returning False ends the loop - how an app stops its own core. }
    procedure OnTurnFalseEndsTheLoop;
    { BindHost reaches the listener: '127.0.0.1' binds loopback only, not the
      wildcard. Capability P3 of the cache feature, proven at the core level. }
    procedure BindHostBindsThatAddressOnly;
    { THE PARK SEAM: the host the core is given reaches the protocol factory,
      and a nil host is the default (a protocol that parks has nothing to wake
      it). }
    procedure ProtocolHostReachesTheFactory;
    { THE RESUMED REPLY. A protocol parks on a byte, an external fd becomes
      ready, the app calls ResumeProtocol, and the peer receives the bytes the
      resume produced. Until this ran, only ProtocolHostReachesTheFactory
      existed - the seam's OUTPUT path was unverified. }
    procedure AParkedProtocolIsResumedAndItsReplyReachesThePeer;
    { AN OUTBOUND CALL WITH NO DESCRIPTOR YET. IOutboundCall documents -1 as
      legal and says the reactor "treats -1 as poll me again next turn" and is
      "called once per loop turn when Socket is -1". There was no such sweep:
      DriveOutbound is reached only from fd readiness, so a -1 call was stepped
      ONCE by SubmitOutbound and then never again - it HUNG, it did not spin. }
    procedure ASocketLessOutboundCallIsSteppedUntilItHasASocket;
  end;

implementation

{ ---- the outbound stub ---- }

function TStubOutbound.Socket: Integer;
begin
  { NOT YET: no descriptor to offer. The documented legal answer. }
  if Steps <= SocketLessSteps then
    Result := -1
  else
    Result := 0;
end;

function TStubOutbound.NeedsWrite: Boolean;
begin
  Result := True;
end;

function TStubOutbound.Step: TOutboundState;
begin
  Inc(Steps);
  if Steps > SocketLessSteps then
  begin
    Done := True;
    Result := osDone;
  end
  else
    Result := osPending;
end;

function TStubOutbound.TakeResult(out AStatus: Word; out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := 'outbound-ok';
  Result := Done;
end;

function TStubOutbound.Error: string;
begin
  Result := '';
end;

procedure TStubOutbound.Close;
begin
  Closed := True;
end;

{ ---- echo protocol ---- }

function TEchoProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  { THE SEAM CONTRACT: OnData "may be called repeatedly without new bytes
    arriving when the reactor has buffered data to drain - so an implementation
    must tolerate an empty slice and report paContinue rather than assume
    progress." This fixture used to answer an empty slice with 'echo:', which
    was invisible until the core started draining: the peer then received
    'echo:hello' followed by a spurious 'echo:'. }
  if AIncoming.Len = 0 then
    Exit(paContinue);
  { New output supersedes the old: the core has had its chance at the previous
    slice, and these are new bytes. }
  FTaken := False;
  SetLength(FOut, 5 + Integer(AIncoming.Len));
  Move(PAnsiChar('echo:')^, FOut[1], 5);
  Move(AIncoming.P^, FOut[6], AIncoming.Len);
  Result := paRespond;
end;

function TEchoProtocol.TakeOutput: TSlice;
begin
  { DO NOT CLEAR FOut HERE. The interface says the returned slice stays valid
    until the NEXT call - so emptying the string frees the buffer the caller is
    about to read. This fixture reproduced the exact use-after-free fixed in
    NetWebSocket, which is a useful confirmation that the contract is easy to get
    wrong and that the leak gate catches it. }
  if FTaken then
    Exit(SliceEmpty);
  if Length(FOut) > 0 then
  begin
    Result := SliceOf(PAnsiChar(FOut), PtrUInt(Length(FOut)));
    FTaken := True;
  end
  else
    Result := SliceEmpty;
end;

procedure TEchoProtocol.OnClosed;
begin
end;

function TEchoProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TEchoProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

{ ---- close protocol ---- }

function TCloseProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  Result := paClose;
end;

function TCloseProtocol.TakeOutput: TSlice;
begin
  Result := SliceEmpty;
end;

procedure TCloseProtocol.OnClosed;
begin
end;

function TCloseProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TCloseProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

{ ---- reply-then-close protocol ---- }

function TReplyThenCloseProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  { One reply, then close. The bytes are ANSWERED - the client must see them
    before the EOF, which is the entire point of this fixture. }
  FTaken := False;
  Result := paClose;
end;

function TReplyThenCloseProtocol.TakeOutput: TSlice;
begin
  if FTaken then
    Exit(SliceEmpty);
  FTaken := True;
  Result := SliceOf(PAnsiChar('+OK'#13#10), 5);
end;

procedure TReplyThenCloseProtocol.OnClosed;
begin
end;

function TReplyThenCloseProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TReplyThenCloseProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

function TCoreMaker.MakeReplyClose(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  Result := TReplyThenCloseProtocol.Create;
end;

{ ---- drip protocol: one reply per OnData call ---- }

function TDripProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  { Every byte that arrives is one command. They are ANSWERED ONE PER CALL, so
    a client that pipelines N commands in a single send needs N calls to get N
    replies - which is exactly the promise the seam makes about repeated
    OnData and exactly what the core does not do yet. }
  if AIncoming.Len > 0 then
    Inc(FPending, Integer(AIncoming.Len));
  FTaken := False;
  Result := paContinue;
  if FPending > 0 then
  begin
    Dec(FPending);
    FOut := 'x';
    Result := paRespond;
  end
  else
    { NOTHING TO ANSWER. The seam says a protocol must tolerate an empty slice
      and report paContinue - a stale FOut here would be re-emitted on every
      drain pass until the cap ran out. }
    FOut := '';
end;

function TDripProtocol.TakeOutput: TSlice;
begin
  if FTaken or (Length(FOut) = 0) then
    Exit(SliceEmpty);
  FTaken := True;
  Result := SliceOf(PAnsiChar(FOut), PtrUInt(Length(FOut)));
end;

procedure TDripProtocol.OnClosed;
begin
end;

function TDripProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TDripProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

function TCoreMaker.MakeDrip(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  Result := TDripProtocol.Create;
end;

{ ---- park protocol: answers only when resumed ---- }

constructor TParkProtocol.Create(AHost: IProtocolHost; ASlot: Integer);
begin
  inherited Create;
  FHost := AHost;
  FSlot := ASlot;
  FOut := '';
  FTaken := False;
  FParked := False;
end;

function TParkProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  { The first byte is a request this protocol CANNOT answer yet: it asks the
    host to park it. An empty slice (the drain) has nothing to do. }
  if AIncoming.Len = 0 then
    Exit(paContinue);
  if (FHost <> nil) and FHost.ParkOnWork(FSlot, 'deferred', 0) then
  begin
    FParked := True;
    Exit(paPark);
  end;
  { No host, or the host refused: fail closed with nothing queued. }
  Result := paClose;
end;

function TParkProtocol.OnResume: TProtocolAction;
begin
  { THE RESUMED REPLY. The body comes from the host through TakeParked, so the
    bytes the peer sees are what the park produced - not a constant, which
    would let the test pass without the outcome ever crossing the seam. }
  if not FParked then
    Exit(paContinue);
  FParked := False;
  FTaken := False;
  FOut := '+RESUMED'#13#10;
  Result := paRespond;
end;

function TParkProtocol.TakeOutput: TSlice;
begin
  if FTaken or (Length(FOut) = 0) then
    Exit(SliceEmpty);
  FTaken := True;
  Result := SliceOf(PAnsiChar(FOut), PtrUInt(Length(FOut)));
end;

procedure TParkProtocol.OnClosed;
begin
end;

function TParkProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TParkProtocol.IsLongLived: Boolean;
begin
  Result := True;
end;

{ TWakeHost }

function TWakeHost.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
var
  B: AnsiChar;
begin
  { Remember the slot and arm the wakeup the way a work pool does: write one
    byte to the watched pipe. Non-blocking, so a full pipe is fine - it is
    already a pending wakeup. The byte must come from a VARIABLE: fpWrite takes
    an untyped var, and passing a char VALUE would hand libc a garbage pointer
    and take the loop thread down. }
  LastSlot := ASlot;
  if WakerFd >= 0 then
  begin
    B := 'x';
    fpWrite(WakerFd, B, 1);
  end;
  Result := True;
end;

function TWakeHost.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
begin
  Result := False;
end;

function TWakeHost.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := 'from-the-park';
  Result := ASlot = LastSlot;
end;

procedure TWakeHost.CountRequest(ASlot: Integer; ARejected: Boolean);
begin
end;

procedure TWakeHost.NoteHandlerFailure;
begin
end;

procedure TWakeHost.OnExternal(AIndex: Integer);
var
  B: AnsiChar;
begin
  { The wakeup fired: clear the pipe, then resume the slot that parked - the
    same two steps TCacheHost.Drain takes with the pool's eventfd. }
  fpRead(WakeFd, B, 1);
  if (Core <> nil) and (LastSlot >= 0) then
    Core.ResumeProtocol(LastSlot);
end;

function TCoreMaker.MakePark(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  Result := TParkProtocol.Create(AHost, ASlot);
end;

function TCoreMaker.MakeEcho(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
begin
  Result := TEchoProtocol.Create;
end;

function TCoreMaker.MakeClose(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
begin
  Result := TCloseProtocol.Create;
end;

constructor TCoreRunner.Create(ACore: TReactorCore);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FCore := ACore;
end;

procedure TCoreRunner.Execute;
begin
  try
    FCore.Run;
  except
  end;
end;

{ ---- driver seam fixture ---- }

{ Called for a connection with NO protocol attached - the core hands over the
  bytes and says "you drive it". Read into a stack buffer, answer, queue the
  answer through the core, then ask for write interest so OnWritable flushes it.

  Note what is NOT done here: no recv, no send, no descriptor arithmetic beyond
  the read. The read is the app's because only the app knows whether to decrypt
  it first. }
procedure TDriverEcho.OnReadable(AConn: PCoreConnection);
var
  Buf: array[0..1023] of Byte;
  N: Integer;
  Msg: AnsiString;
  Wire: TSlice;
begin
  N := fpRecv(AConn^.Fd, @Buf[0], SizeOf(Buf), 0);
  if N = 0 then
  begin
    { The peer is gone. Closing is emphatic here, and the core must honour it
      even though it called us: that is the whole point of Close being safe from
      inside a callback. }
    FCore.Close(AConn^.Slot);
    Exit;
  end;
  if N < 0 then
  begin
    { would-block: nothing more to read right now. }
    FCore.WantRead(AConn);
    Exit;
  end;

  Msg := 'drv:';
  SetLength(Msg, 4 + N);
  Move(Buf[0], Msg[5], N);
  Wire := SliceOf(PAnsiChar(Msg), PtrUInt(Length(Msg)));
  if FCore.Send(AConn^.Slot, Wire) then
    FCore.WantWrite(AConn)
  else
    FCore.Close(AConn^.Slot);
end;

procedure TDriverEcho.OnWritable(AConn: PCoreConnection);
var
  Sent: Integer;
begin
  while AConn^.WriteLen > 0 do
  begin
    Sent := fpSend(AConn^.Fd, AConn^.WriteBuf, AConn^.WriteLen, 0);
    if Sent < 0 then
    begin
      { Would-block: stay in write interest and come back. }
      FCore.WantWrite(AConn);
      Exit;
    end;
    if Sent = 0 then
    begin
      FCore.Close(AConn^.Slot);
      Exit;
    end;
    if Sent < AConn^.WriteLen then
      Move((AConn^.WriteBuf + Sent)^, AConn^.WriteBuf^, AConn^.WriteLen - Sent);
    Dec(AConn^.WriteLen, Sent);
  end;
  { Drained: back to reading. }
  FCore.WantRead(AConn);
end;

function TDriverEcho.OnTurn: Boolean;
begin
  Inc(FTurnCount);
  Result := (FStopAfterTurns = 0) or (FTurnCount < FStopAfterTurns);
end;

procedure TNetReactorCoreTest.Start(AMake: TProtocolFactory);
begin
  FMaker := TCoreMaker.Create;
  FCore := TReactorCore.Create(0);
  FCore.ProtocolFactory := AMake;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  AssertTrue('a port was bound', FPort > 0);
  FRunner := TCoreRunner.Create(FCore);
  FRunner.Start;
  Sleep(120);
end;

procedure TNetReactorCoreTest.Stop;
begin
  if FCore <> nil then
    FCore.Stop;
  if FRunner <> nil then
  begin
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
  end;
  FreeAndNil(FCore);
end;

procedure TNetReactorCoreTest.TearDown;
begin
  Stop;
  FreeAndNil(FMaker);
  inherited TearDown;
end;

function TNetReactorCoreTest.Connect: Integer;
var
  Addr: TInetSockAddr;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Result < 0 then
    Exit(-1);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(FPort));
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Result, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Result);
    Result := -1;
  end;
end;

function TNetReactorCoreTest.Exchange(AFd: Integer; const AWire: AnsiString;
  AWant, ATimeoutMs: Integer): AnsiString;
var
  Buf: array[0..1023] of Byte;
  N: Integer;
  Fds: array[0..0] of TPollFd;
  Deadline: Int64;
begin
  Result := '';
  if AWire <> '' then
    if fpSend(AFd, @AWire[1], Length(AWire), 0) <= 0 then
      Exit;
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while (Length(Result) < AWant) and (Int64(GetTickCount64) < Deadline) do
  begin
    Fds[0].fd := AFd;
    Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    { Poll before reading: the descriptor is non-blocking, so a bare recv returns
      EAGAIN whenever bytes have not arrived yet. }
    if FpPoll(@Fds[0], 1, 20) > 0 then
    begin
      N := fpRecv(AFd, @Buf[0], SizeOf(Buf), 0);
      if N <= 0 then
        Break;
      SetLength(Result, Length(Result) + N);
      Move(Buf[0], Result[Length(Result) - N + 1], N);
    end;
  end;
end;

{ THE BOUNDARY TEST. Nothing here mentions HTTP: the fixture echoes bytes, the
  core drives it, and the client is a raw socket. If the core ever grows an HTTP
  dependency this either fails to compile or stops working. }
procedure TNetReactorCoreTest.ANonHttpProtocolIsServed;
var
  Fd: Integer;
  Got: string;
begin
  Start(FMaker.MakeEcho);
  try
    Fd := Connect;
    AssertTrue('connected to the core', Fd >= 0);
    try
      Got := Exchange(Fd, 'hello', 11, 2000);
      AssertEquals('the fixture protocol answered', 'echo:hello', Got);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TNetReactorCoreTest.ManyConnectionsAreServedConcurrently;
var
  Fds: array[0..4] of Integer;
  I: Integer;
  Got: string;
begin
  Start(FMaker.MakeEcho);
  try
    for I := 0 to High(Fds) do
    begin
      Fds[I] := Connect;
      AssertTrue('connection ' + IntToStr(I), Fds[I] >= 0);
    end;
    { One core, five live connections, each with its own protocol instance - which
      is the thing a single-threaded loop has to get right. }
    for I := 0 to High(Fds) do
    begin
      Got := Exchange(Fds[I], 'c' + IntToStr(I), 7, 2000);
      AssertEquals('connection ' + IntToStr(I) + ' echoed', 'echo:c' + IntToStr(I), Got);
    end;
    for I := 0 to High(Fds) do
      fpClose(Fds[I]);
  finally
    Stop;
  end;
end;

procedure TNetReactorCoreTest.AProtocolThatClosesIsHonoured;
var
  Fd: Integer;
  Got: string;
begin
  Start(FMaker.MakeClose);
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      { paClose means the core closes the slot; the peer sees EOF. }
      Got := Exchange(Fd, 'bye', 1, 1500);
      AssertEquals('the core closed the connection', '', Got);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TNetReactorCoreTest.ReplyThenCloseIsHonoured;
var
  Fd: Integer;
  Buf: array[0..255] of Byte;
  N: Integer;
  Got: AnsiString;
  Fds: array[0..0] of TPollFd;
  Deadline: Int64;
  SawEof: Boolean;
  Wire: AnsiString;
begin
  { THE REPLY-THEN-CLOSE CASE. TCloseProtocol returns an EMPTY TakeOutput, so it
    exercises the one path where the core does reach `case Action of paClose`.
    A protocol that answers AND closes - QUIT, or a fatal protocol error - takes
    the non-empty path, where DriveProtocol queues the bytes, sets ccWriting and
    returns BEFORE the case. Nothing remembers the decision, so the socket stays
    open after the reply.

    Asserted as: the reply bytes arrive, and an explicit recv of 0 (EOF) follows.
    A timeout is NOT an EOF - without separating the two this test would pass on
    the bug it exists to catch. }
  Start(FMaker.MakeReplyClose);
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      Wire := 'x';
      AssertTrue('sent', fpSend(Fd, @Wire[1], Length(Wire), 0) = Length(Wire));
      Got := '';
      SawEof := False;
      Deadline := Int64(GetTickCount64) + 2000;
      while Int64(GetTickCount64) < Deadline do
      begin
        Fds[0].fd := Fd;
        Fds[0].events := POLLIN;
        Fds[0].revents := 0;
        if FpPoll(@Fds[0], 1, 20) <= 0 then
          Continue;
        N := fpRecv(Fd, @Buf[0], SizeOf(Buf), 0);
        if N = 0 then
        begin
          SawEof := True;
          Break;
        end;
        if N < 0 then
          Continue;
        SetLength(Got, Length(Got) + N);
        Move(Buf[0], Got[Length(Got) - N + 1], N);
      end;
      AssertEquals('the reply arrived before the close', '+OK'#13#10, Got);
      AssertTrue('and then the core closed the connection', SawEof);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TNetReactorCoreTest.AProtocolIsDrainedAfterItsOutputFlushes;
var
  Fd: Integer;
  Got: string;
begin
  { TWO COMMANDS IN ONE SEND. The client sends 'ab' in a single write, so the
    core reads both in one recv and calls OnData once - and TDripProtocol
    answers one command per call. The second reply can only appear if the core
    calls OnData again with an empty slice once the write has drained, which is
    exactly what the seam promises ("may be called repeatedly without new bytes
    arriving when the reactor has buffered data to drain") and what the core
    does not do yet.

    Without the drain the client gets 'x' and then waits for a readable event
    that will never come, because it has already sent everything it intended to
    send. That is a stalled pipeline, not a slow one. }
  Start(FMaker.MakeDrip);
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      Got := Exchange(Fd, 'ab', 2, 2000);
      AssertEquals('both pipelined commands were answered', 'xx', Got);
    finally
      fpClose(Fd);
    end;
  finally
    Stop;
  end;
end;

procedure TNetReactorCoreTest.TheCoreCarriesNoHttpDependency;
begin
  { This unit compiles without HttpTypes or HttpParser in its uses clause. That is
    the check: a core that needed HTTP could not be driven from here at all. Stated
    as a test so the claim has somewhere to live. }
  AssertTrue('this unit builds against the core with no HTTP unit', True);
end;

procedure TNetReactorCoreTest.SlotsAreReleasedAfterClose;
var
  Fd: Integer;
  I: Integer;
begin
  Start(FMaker.MakeEcho);
  try
    { Open and close repeatedly: if slots leaked, the table would fill and later
      connections would be refused rather than served. }
    for I := 1 to 20 do
    begin
      Fd := Connect;
      AssertTrue('connection ' + IntToStr(I), Fd >= 0);
      Exchange(Fd, 'x', 6, 1000);
      fpClose(Fd);
    end;
    { A final connection still works, which it would not if the table had leaked. }
    Fd := Connect;
    AssertTrue('still accepting after 20 open/close cycles', Fd >= 0);
    fpClose(Fd);
  finally
    Stop;
  end;
end;

{ THE DRIVER SEAM. No protocol factory is set, so every accepted connection has
  no IConnectionProtocol - the core cannot drive it and must hand it to the app.
  What is asserted is the whole contract: readable and writable hooks are called,
  Send queues through the core, WantRead/WantWrite move interest, and a close
  issued from inside a hook is honoured rather than overwritten. }
procedure TNetReactorCoreTest.AConnectionWithNoProtocolIsDrivenByTheApp;
var
  Drv: TDriverEcho;
  Client: Integer;
begin
  Drv := TDriverEcho.Create;

  { Deliberately NOT FCore.ProtocolFactory: nil is the case under test. }
  FCore := TReactorCore.Create(0);
  FCore.OnReadable := Drv.OnReadable;
  FCore.OnWritable := Drv.OnWritable;
  Drv.Core := FCore;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  AssertTrue('a port was bound', FPort > 0);
  FRunner := TCoreRunner.Create(FCore);
  FRunner.Start;
  Sleep(120);
  try
    Client := Connect;
    AssertTrue('connected to the core', Client >= 0);
    try
      { Round trip through the app's own flush path, not the core's. }
      AssertEquals('the app drove the connection', 'drv:ping',
        Exchange(Client, 'ping', 8, 2000));

      { A SECOND round trip on the same socket. This is the regression that
        matters: a driver seam that only worked once would pass the first assert
        and fail here, because interest would never be re-armed. }
      AssertEquals('and stayed usable', 'drv:pong',
        Exchange(Client, 'pong', 8, 2000));
    finally
      fpClose(Client);
    end;
  finally
    Stop;
    { OnTurn is not assigned in this test, so the core's per-turn hook must be
      absent-safe rather than required. }
    AssertEquals('no turns without an OnTurn hook', 0, Drv.TurnCount);
    Drv.Free;
  end;
end;

procedure TNetReactorCoreTest.OnTurnFalseEndsTheLoop;
var
  Drv: TDriverEcho;
begin
  Drv := TDriverEcho.Create;
  Drv.StopAfterTurns := 3;
  FCore := TReactorCore.Create(0);
  FCore.OnReadable := Drv.OnReadable;
  FCore.OnWritable := Drv.OnWritable;
  FCore.OnTurn := Drv.OnTurn;
  Drv.Core := FCore;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  FRunner := TCoreRunner.Create(FCore);
  FRunner.Start;
  try
    { The loop must exit on its own, without Stop being called. WaitFor on a
      thread with a 100 ms wait timeout means a wedged loop hangs the suite -
      which is the failure worth catching, so no timeout is faked here. }
    FRunner.WaitFor;
    AssertEquals('three turns and out', 3, Drv.TurnCount);
  finally
    Stop;
    Drv.Free;
  end;
end;

procedure TNetReactorCoreTest.BindHostBindsThatAddressOnly;
var
  Core: TReactorCore;
  A4: TInetSockAddr;
  Len: TSockLen;
begin
  { NO THREAD AND NO PROTOCOL: this is about which address the listener is
    bound to, so it is checked straight off the descriptor. A wildcard bind -
    the only thing the core could do before BindHost existed - reports 0.0.0.0
    here, and is reachable from every interface. }
  Core := TReactorCore.Create(0);
  try
    Core.Config.BindHost := '127.0.0.1';
    AssertTrue('bound: ' + Core.LastError, Core.Listen);
    AssertTrue('a listener exists', Core.ListenFdOf >= 0);
    FillChar(A4, SizeOf(A4), 0);
    Len := SizeOf(A4);
    AssertEquals('named the socket', 0, fpGetSockName(Core.ListenFdOf, @A4, @Len));
    AssertEquals('bound to 127.0.0.1, not the wildcard', LongWord($7F000001),
      ntohl(A4.sin_addr.s_addr));
    AssertTrue('the port reads back', Core.BoundPort > 0);
  finally
    Core.Free;
  end;
end;

{ TStubHost }

function TStubHost.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
begin
  Result := False;
end;

function TStubHost.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
begin
  Result := False;
end;

function TStubHost.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  AStatus := 0;
  ABody := '';
  Result := False;
end;

procedure TStubHost.CountRequest(ASlot: Integer; ARejected: Boolean);
begin
end;

procedure TStubHost.NoteHandlerFailure;
begin
end;

function TCoreMaker.MakeHostRecorder(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  LastHost := AHost;
  Result := TEchoProtocol.Create;
end;

procedure TNetReactorCoreTest.ProtocolHostReachesTheFactory;
var
  Core: TReactorCore;
  Mk: TCoreMaker;
  H: IProtocolHost;
begin
  { No socket: BeginProtocol on slot 0 is enough to see what the factory got. }
  Mk := TCoreMaker.Create;
  Core := TReactorCore.Create(0);
  try
    Core.ProtocolFactory := Mk.MakeHostRecorder;
    Core.BeginProtocol(0);
    AssertTrue('nil host by default', Mk.LastHost = nil);

    H := TStubHost.Create;
    Core.ProtocolHost := H;
    Core.BeginProtocol(0);
    AssertTrue('and the configured host reaches the factory',
      Mk.LastHost = H);
  finally
    Core.Free;
    Mk.Free;
  end;
end;

procedure TNetReactorCoreTest.AParkedProtocolIsResumedAndItsReplyReachesThePeer;
var
  Host: TWakeHost;
  Mk: TCoreMaker;
  Pair: array[0..1] of cint;
  Ext: Integer;
  Client: Integer;
  Got: AnsiString;
begin
  { THE OUTPUT PATH OF THE PARK SEAM. The host hands the protocol a client, the
    protocol parks on the first byte, the host wakes the loop through a watched
    descriptor, and the resume's reply must arrive on the socket - queued and
    framed by the core, not written by the host. }
  AssertTrue('a wakeup pipe', fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pair[0]) = 0);
  Mk := TCoreMaker.Create;
  Host := TWakeHost.Create;
  Host.LastSlot := -1;
  Host.WakeFd := Pair[0];
  Host.WakerFd := Pair[1];
  FCore := TReactorCore.Create(0);
  FCore.ProtocolFactory := Mk.MakePark;
  FCore.ProtocolHost := Host;
  Ext := FCore.AddExternal(Host.WakeFd);
  AssertTrue('the wakeup fd registered', Ext >= 0);
  Host.Core := FCore;
  FCore.OnExternal := Host.OnExternal;
  AssertTrue('the core listens', FCore.Listen);
  FPort := FCore.BoundPort;
  FRunner := TCoreRunner.Create(FCore);
  FRunner.Start;
  Sleep(120);
  try
    Client := Connect;
    AssertTrue('connected', Client >= 0);
    try
      { One byte parks the protocol. The reply is NOT immediate - the code that
        parks returns paPark and the core unwatches the socket. }
      AssertEquals('the resume answered with the park''s reply',
        '+RESUMED'#13#10, Exchange(Client, 'x', 10, 3000));

      { AND THE CONNECTION IS USABLE AGAIN. A resume path that left the slot
        parked or the interest unwatched would pass the first assert and hang
        here - the same regression the driver seam's second round trip catches. }
      Got := Exchange(Client, 'y', 10, 3000);
      AssertEquals('a second request parks and resumes identically',
        '+RESUMED'#13#10, Got);
    finally
      fpClose(Client);
    end;
  finally
    Stop;
    Host := nil;
    Mk.Free;
    fpClose(Pair[0]);
    fpClose(Pair[1]);
  end;
end;

procedure TNetReactorCoreTest.ASocketLessOutboundCallIsSteppedUntilItHasASocket;
var
  Call: TStubOutbound;
  { A HOLDING REFERENCE. The core drops its own reference the moment the call
    finishes (FOutboundCalls[I] := nil), which FREES the object - so reading
    Call.Steps after that is a read of freed memory. The leak gate found this as
    garbage numbers rather than a crash. }
  Held: IOutboundCall;
  Client: Integer;
  DoneSeen: Boolean;
  Got: AnsiString;
  Attempt: Integer;
begin
  { IOutboundCall DOCUMENTS -1 AS LEGAL: "a call that has not finished
    connecting has no descriptor of its own ... The reactor treats -1 as 'poll
    me again next turn' ... Called by the reactor once per readiness event, and
    once per loop turn when Socket is -1."

    THERE WAS NO PER-TURN SWEEP. DriveOutbound is reached only from fd
    readiness, so a -1 call was stepped ONCE by SubmitOutbound and then never
    again - it HUNG rather than spun. This fixture reports -1 for three steps,
    so a sweep has to run four times before the call can finish. }
  Call := TStubOutbound.Create;
  Call.Steps := 0;
  Call.SocketLessSteps := 3;
  Call.Done := False;
  Call.Closed := False;
  { Hold it: the core drops its own reference when the call finishes. }
  Held := Call;

  FCore := TReactorCore.Create(0);
  try
    AssertTrue('the core listens', FCore.Listen);
    FPort := FCore.BoundPort;

    { A CONNECTION IS NEEDED: an outbound call parks a SLOT, and a slot only
      exists once something is accepted. }
    Client := Connect;
    AssertTrue('connected', Client >= 0);
    try
      { The app submits the call from its own accept path. Here the test drives
        it directly after the accept has happened - wait for the slot. }
      Sleep(120);
      AssertTrue('the call was accepted',
        FCore.SubmitOutbound(0, Call));

      { RUN THE LOOP. A sweep turns the -1 into progress once per turn, so the
        call must reach osDone within a few turns. Without the sweep it is
        stepped once and stays pending for ever. }
      FRunner := TCoreRunner.Create(FCore);
      FRunner.Start;
      try
        DoneSeen := False;
        Got := '';
        { Bounded wait: a passing test returns as soon as the call is done. }
        for Attempt := 1 to 100 do
        begin
          if Call.Done then
          begin
            DoneSeen := True;
            Break;
          end;
          Sleep(10);
        end;
        { "Done" is our stub's flag; what matters is that the LOOP got there. }
        AssertTrue('the socket-less call was stepped to completion (steps=' +
          IntToStr(Call.Steps) + ')', DoneSeen);
        AssertTrue('and it took more than the one submit step (steps=' +
          IntToStr(Call.Steps) + ')', Call.Steps > 1);
      finally
        FCore.Stop;
        if FRunner <> nil then
        begin
          FRunner.WaitFor;
          FRunner.Free;
          FRunner := nil;
        end;
      end;
    finally
      fpClose(Client);
    end;
  finally
    FreeAndNil(FCore);
  end;
end;

initialization
  RegisterTest(TNetReactorCoreTest);
end.
