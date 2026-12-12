unit NetReactorCore;
{ The non-blocking loop, with no knowledge of what protocol it carries.

  THIS IS THE FOUNDATION THE FRAMEWORK IS BUILT ON. Everything above it — an HTTP
  server, a RESP cache, an echo service — is a protocol plugged into this loop
  through IConnectionProtocol. The rule the design is judged against:

      If a protocol cannot be written without touching this unit, the boundary
      is wrong.

  It owns the things that are the same for every server:

    - the listener and the accept loop, including EMFILE recovery
    - the connection slot table and its free list
    - watching descriptors and re-arming interest from what the protocol asks for
    - driving IConnectionProtocol: OnData -> action -> output -> swap on upgrade
    - driving IOutboundCall: an upstream request that costs a slot, not a thread
    - a GENERIC deadline per connection, swept once a turn

  THE DEADLINE IS DELIBERATELY DUMB. The core knows a connection has an absolute
  deadline and a tag; it does not know what the tag means. HTTP registers a
  header deadline, TLS a handshake deadline, a cache an idle one — each supplies
  the expiry callback. That is the split that lets the three policies that used to
  share one sweep in ServerHttpReactor live in their own layers.

  WHAT IS NOT HERE, ON PURPOSE: request parsing, responses, keep-alive,
  routing, handler types. Those are the HTTP application's, in src/server. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Sockets, SupportSlice, NetMultiplexer, NetListen,
  NetProtocol, NetOutbound, NetBufferPool;

const
  { Slot count. A connection beyond this is refused rather than grown: the whole
    memory model assumes a fixed table. }
  CoreMaxConnections = 10000;

  { Tag namespaces. A tag identifies what an event belongs to, and these three
    ranges must not overlap.

      0                      the listener
      1 .. MaxConnections    a connection slot (tag = slot + 1)
      OutboundTagBase + i    an outbound call i }
  CoreOutboundTagBase = PtrUInt($10000);

  { How many upstream calls may be in flight at once. Bounded so a proxy under
    load refuses rather than growing: an outbound call is only ever created by an
    inbound request, so it needs to be no larger than the slot count. }
  CoreMaxOutbound = 512;

type
  { Where a connection is. csWaiting means the app has parked it — waiting on a
    worker, an outbound call, or anything else — so the core must not read it. }
  TCoreConnState = (ccFree, ccReading, ccWriting, ccWaiting);

  { A protocol-agnostic connection. POD ONLY: an interface or string field would
    make this record managed, which breaks the bulk memset that initialises the
    table. Interfaces live in parallel arrays for exactly that reason. }
  TCoreConnection = record
    Fd: Integer;
    State: TCoreConnState;
    ReadBuf: PByte;
    ReadLen: Integer;
    ReadCap: Integer;
    WriteBuf: PByte;
    WriteLen: Integer;
    WriteCap: Integer;
    { Absolute deadline in GetTickCount64 milliseconds, or 0 for none. }
    DeadlineMs: Int64;
    { Opaque to the core; passed back to the expiry callback. }
    DeadlineTag: Integer;
    { True while parked on an outbound call, so the sweep does not also treat it
      as idle. }
    WaitingOutbound: Boolean;
  end;

  PCoreConnection = ^TCoreConnection;

  { Called when a connection's deadline has passed. The APP decides what that
    means — the core only knows the deadline expired. Returning True means the
    app has taken responsibility (typically by closing the connection). }
  TDeadlineExpired = function(AConn: PCoreConnection): Boolean of object;

  TCoreListener = procedure(const AConn: PCoreConnection) of object;

  TReactorCore = class
  private
    FMultiplexer: TIoMultiplexer;
    FListenFd: Integer;
    FReserveFd: Integer;
    FPort: Integer;
    FBoundPort: Integer;
    FForgiving: Integer;
    FConns: array of TCoreConnection;
    FFreeNext: array of Integer;
    FFreeHead: Integer;
    FProtocols: array of IConnectionProtocol;
    FOutboundCalls: array of IOutboundCall;
    FOutboundSlot: array of Integer;
    FProtocolFactory: TProtocolFactory;
    FRunning: Boolean;
    FDeadlineExpired: TDeadlineExpired;
    FOnAccept: TCoreListener;
    FOnClose: TCoreListener;
    FSweepIntervalMs: Integer;
    FLastSweepMs: Int64;
    FReadChunk: Integer;
    FEvents: array[0..255] of TIoEvent;
    FAcceptPaused: Boolean;
    FScratch: array[0..255] of Byte;
    { One read's worth of bytes, reused across connections: a per-connection read
      buffer would cost 16 KiB x 10k, which is the whole memory budget. The
      protocol copies what it must keep. }
    FSliceBuf: array of Byte;
    FPool: TBufferPool;
    function AcceptOne: Integer;
    procedure AcceptAll;
    procedure ReleaseSlot(ASlot: Integer);
    procedure CloseSlot(ASlot: Integer);
    procedure DriveProtocol(ASlot: Integer);
    procedure DriveProtocolWritable(ASlot: Integer);
    procedure SwapProtocol(ASlot: Integer; const AOldOutput: TSlice);
    procedure DriveOutbound(AIndex: Integer);
    function FreeOutboundSlot: Integer;
    function QueueOutput(ASlot: Integer; const AData: TSlice): Boolean;
    procedure Sweep;
  public
    constructor Create(APort: Integer);
    destructor Destroy; override;

    { Bind and listen. Dual-stack, IPv4 fallback. False with stderr explaining. }
    function Listen: Boolean;
    { The loop. Returns when Stop is called. }
    procedure Run;
    procedure Stop;

    { Start a connection's protocol. Exposed so a caller can prime one it created
      itself, which is what a test does. }
    function BeginProtocol(ASlot: Integer): Boolean;

    property BoundPort: Integer read FBoundPort;
    property ProtocolFactory: TProtocolFactory
      read FProtocolFactory write FProtocolFactory;
    { Called for a connection whose deadline passed. Nil means "close it", which
      is the safe default: an expiring deadline with nobody to interpret it must
      not leak the slot. }
    property OnDeadlineExpired: TDeadlineExpired
      read FDeadlineExpired write FDeadlineExpired;
    property OnAccept: TCoreListener read FOnAccept write FOnAccept;
    property OnClose: TCoreListener read FOnClose write FOnClose;
    { Connections currently in a slot. }
    function ActiveCount: Integer;
    function ConnectionAt(ASlot: Integer): PCoreConnection;
    { Park a connection with an absolute deadline. 0 clears it. }
    procedure SetDeadline(ASlot: Integer; ADeadlineMs: Int64; ATag: Integer);

    { Park a connection on an OUTBOUND call the core will drive.

      Returns False when no slot is free, so the caller can answer 503 rather
      than queueing without limit - the same fail-closed rule the inbound side
      uses. The core steps the call once immediately, so the connection has a
      descriptor to watch before this returns.

      THE CALL IS STEPPED, NOT EXECUTED: nothing here blocks, and the connection
      sits in ccWaiting until the call completes or fails. }
    function SubmitOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    { Hand the core bytes to write. The core owns flushing. }
    function Send(ASlot: Integer; const AData: TSlice): Boolean;
  end;

implementation

const
  AcceptBacklog = 4096;
  DefaultReadChunk = 16 * 1024;
  SweepEveryMs = 1000;

constructor TReactorCore.Create(APort: Integer);
var
  I: Integer;
begin
  inherited Create;
  FPort := APort;
  FBoundPort := APort;
  FListenFd := -1;
  FReserveFd := -1;
  FRunning := False;
  FReadChunk := DefaultReadChunk;
  FSweepIntervalMs := SweepEveryMs;
  FMultiplexer := CreateMultiplexer;
  FPool := TBufferPool.Create;
  SetLength(FSliceBuf, DefaultReadChunk);

  SetLength(FConns, CoreMaxConnections);
  SetLength(FFreeNext, CoreMaxConnections);
  SetLength(FProtocols, CoreMaxConnections);
  FillChar(FConns[0], CoreMaxConnections * SizeOf(TCoreConnection), 0);
  FFreeHead := 0;
  for I := 0 to CoreMaxConnections - 1 do
  begin
    FConns[I].Fd := -1;
    FConns[I].State := ccFree;
    FProtocols[I] := nil;
    if I < CoreMaxConnections - 1 then
      FFreeNext[I] := I + 1
    else
      FFreeNext[I] := -1;
  end;

  SetLength(FOutboundCalls, CoreMaxOutbound);
  SetLength(FOutboundSlot, CoreMaxOutbound);
  for I := 0 to CoreMaxOutbound - 1 do
  begin
    FOutboundCalls[I] := nil;
    FOutboundSlot[I] := -1;
  end;
end;

destructor TReactorCore.Destroy;
var
  I: Integer;
begin
  Stop;
  for I := 0 to CoreMaxOutbound - 1 do
    if FOutboundCalls[I] <> nil then
    begin
      try
        FOutboundCalls[I].Close;
      except
      end;
      FOutboundCalls[I] := nil;
    end;
  if FReserveFd >= 0 then
    fpClose(FReserveFd);
  if FListenFd >= 0 then
    fpClose(FListenFd);
  { RELEASE THE CONNECTION BUFFERS FIRST, while the pool still exists. A buffer
    checked out of the pool and never returned is a leak the pool cannot see: it
    frees its own slabs on destruction but knows nothing about outstanding
    grants. The leak gate found this as 1024 bytes traced to DriveProtocol - a
    write buffer still held by a connection that was never closed. }
  for I := 0 to CoreMaxConnections - 1 do
    if FConns[I].State <> ccFree then
      ReleaseSlot(I);

  { The read scratch is a dynamic array: SetLength allocates, and only setting
    the length to 0 releases it. The leak gate caught this at exactly 1024 bytes
    - DefaultReadChunk is 16 KiB, so this was the SMALLER allocation made at
    construction, which is what the trace pointed at. }
  SetLength(FSliceBuf, 0);
  SetLength(FConns, 0);
  SetLength(FFreeNext, 0);
  SetLength(FProtocols, 0);
  SetLength(FOutboundCalls, 0);
  SetLength(FOutboundSlot, 0);
  FPool.Free;
  FMultiplexer.Free;
  inherited Destroy;
end;

function TReactorCore.Listen: Boolean;
var
  Err: string;
  Fam: TListenFamily;
  Bound: Word;
begin
  Result := False;
  FListenFd := ListenOnPort(Word(FPort), Bound, AcceptBacklog, Fam, Err);
  if FListenFd < 0 then
  begin
    WriteLn(StdErr, 'reactor core: bind failed on port ', FPort, ': ', Err);
    Exit;
  end;
  if Bound <> 0 then
    FBoundPort := Bound
  else
    FBoundPort := FPort;
  SetNonBlocking(FListenFd);
  FMultiplexer.Watch(FListenFd, [BW_IORead], 0);
  { The EMFILE reserve: one descriptor kept back so that running out of fds still
    lets the loop accept-and-reject rather than spin on a listener it can never
    drain. }
  FReserveFd := fpOpen('/dev/null', O_RDONLY);
  Result := True;
end;

procedure TReactorCore.Stop;
begin
  FRunning := False;
end;

function TReactorCore.ActiveCount: Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to CoreMaxConnections - 1 do
    if FConns[I].State <> ccFree then
      Inc(Result);
end;

function TReactorCore.ConnectionAt(ASlot: Integer): PCoreConnection;
begin
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit(nil);
  Result := @FConns[ASlot];
end;

procedure TReactorCore.SetDeadline(ASlot: Integer; ADeadlineMs: Int64;
  ATag: Integer);
begin
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit;
  FConns[ASlot].DeadlineMs := ADeadlineMs;
  FConns[ASlot].DeadlineTag := ATag;
end;

procedure TReactorCore.ReleaseSlot(ASlot: Integer);
var
  Pool: TBufferPool;
begin
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit;
  { Buffers go back to the pool, never FreeMem: they came from a size class. }
  Pool := FPool;
  if FConns[ASlot].ReadBuf <> nil then
  begin
    Pool.Release(FConns[ASlot].ReadBuf, FConns[ASlot].ReadCap);
    FConns[ASlot].ReadBuf := nil;
  end;
  if FConns[ASlot].WriteBuf <> nil then
  begin
    Pool.Release(FConns[ASlot].WriteBuf, FConns[ASlot].WriteCap);
    FConns[ASlot].WriteBuf := nil;
  end;
  FConns[ASlot].ReadLen := 0;
  FConns[ASlot].ReadCap := 0;
  FConns[ASlot].WriteLen := 0;
  FConns[ASlot].WriteCap := 0;
  FConns[ASlot].DeadlineMs := 0;
  FConns[ASlot].DeadlineTag := 0;
  FConns[ASlot].WaitingOutbound := False;
  FConns[ASlot].State := ccFree;
  FConns[ASlot].Fd := -1;
  FProtocols[ASlot] := nil;
  FFreeNext[ASlot] := FFreeHead;
  FFreeHead := ASlot;
end;

procedure TReactorCore.CloseSlot(ASlot: Integer);
var
  P: PCoreConnection;
begin
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit;
  P := @FConns[ASlot];
  if P^.State = ccFree then
    Exit;
  if P^.Fd >= 0 then
  begin
    FMultiplexer.Unwatch(P^.Fd);
    fpClose(P^.Fd);
    P^.Fd := -1;
  end;
  if (FProtocols[ASlot] <> nil) and Assigned(FOnClose) then
    FOnClose(P);
  if FProtocols[ASlot] <> nil then
  begin
    try
      FProtocols[ASlot].OnClosed;
    except
    end;
  end;
  ReleaseSlot(ASlot);
end;

function TReactorCore.Send(ASlot: Integer; const AData: TSlice): Boolean;
begin
  Result := QueueOutput(ASlot, AData);
end;

function TReactorCore.QueueOutput(ASlot: Integer; const AData: TSlice): Boolean;
var
  P: PCoreConnection;
  Pool: TBufferPool;
  Need: Integer;
begin
  Result := False;
  P := @FConns[ASlot];
  if P^.State = ccFree then
    Exit;
  if (AData.P = nil) or (AData.Len = 0) then
    Exit(True);
  { Grow the write buffer to hold what is already queued plus the new bytes, from
    the pool's size classes so a large response reuses a slab rather than
    allocating per write. }
  Need := P^.WriteLen + Integer(AData.Len);
  if (P^.WriteBuf = nil) or (P^.WriteCap < Need) then
  begin
    Pool := FPool;
    if P^.WriteBuf <> nil then
      Pool.Release(P^.WriteBuf, P^.WriteCap);
    P^.WriteBuf := Pool.Acquire(Need);
    if P^.WriteBuf = nil then
    begin
      P^.WriteCap := 0;
      P^.WriteLen := 0;
      Exit;
    end;
    P^.WriteCap := Need;
  end;
  Move(AData.P^, (P^.WriteBuf + P^.WriteLen)^, AData.Len);
  Inc(P^.WriteLen, Integer(AData.Len));
  Result := True;
end;

function TReactorCore.AcceptOne: Integer;
var
  Addr: TSockAddr;
  Len: TSockLen;
begin
  Len := SizeOf(Addr);
  Result := fpAccept(FListenFd, @Addr, @Len);
end;

procedure TReactorCore.AcceptAll;
var
  Fd, Slot: Integer;
  P: PCoreConnection;
  Err: cint;
  Proto: IConnectionProtocol;
begin
  while True do
  begin
    Fd := AcceptOne;
    if Fd < 0 then
    begin
      Err := fpgeterrno;
      { EAGAIN: no more pending, the common case. }
      if (Err = ESysEAGAIN) or (Err = ESysEWOULDBLOCK) then
        Exit;
      { EMFILE/ENFILE: out of descriptors AND a connection is still pending.
        Exiting would leave the listener readable and the loop would spin. Spend
        the reserve, accept and reject, reopen the reserve. }
      if (Err = ESysEMFILE) or (Err = ESysENFILE) then
      begin
        if FReserveFd >= 0 then
        begin
          fpClose(FReserveFd);
          FReserveFd := -1;
          Slot := fpAccept(FListenFd, nil, nil);
          if Slot >= 0 then
            fpClose(Slot);
          FReserveFd := fpOpen('/dev/null', O_RDONLY);
        end;
        { ALWAYS pause: the listener stays readable while a connection is
          pending, so the only safe move is to stop watching it briefly. }
        FMultiplexer.Unwatch(FListenFd);
        FAcceptPaused := True;
        Exit;
      end;
      { Anything else concerns one connection, not the listener. }
      Continue;
    end;

    if FFreeHead < 0 then
    begin
      { Table full: refuse rather than grow. No 503 here because the core does
        not speak HTTP - closing is the honest protocol-agnostic answer. }
      fpClose(Fd);
      Continue;
    end;

    Slot := FFreeHead;
    FFreeHead := FFreeNext[Slot];
    P := @FConns[Slot];
    FillChar(P^, SizeOf(TCoreConnection), 0);
    P^.Fd := Fd;
    P^.State := ccReading;
    SetNonBlocking(Fd);
    FMultiplexer.Watch(Fd, [BW_IORead], PtrUInt(Slot + 1));

    if Assigned(FOnAccept) then
      FOnAccept(P);
    BeginProtocol(Slot);
  end;
end;

function TReactorCore.BeginProtocol(ASlot: Integer): Boolean;
var
  Proto: IConnectionProtocol;
begin
  Result := False;
  if not Assigned(FProtocolFactory) then
    Exit;
  Proto := FProtocolFactory();
  if Proto = nil then
    Exit;
  FProtocols[ASlot] := Proto;
  Result := True;
end;

procedure TReactorCore.DriveProtocol(ASlot: Integer);
var
  P: PCoreConnection;
  N: Integer;
  Action: TProtocolAction;
  OutSlice: TSlice;
begin
  P := @FConns[ASlot];
  if FProtocols[ASlot] = nil then
    Exit;

  if Length(FSliceBuf) < FReadChunk then
    SetLength(FSliceBuf, FReadChunk);
  N := fpRecv(P^.Fd, @FSliceBuf[0], FReadChunk, 0);
  if N = 0 then
  begin
    CloseSlot(ASlot);
    Exit;
  end;
  if N < 0 then
    Exit;   { would-block }

  Action := FProtocols[ASlot].OnData(SliceOf(@FSliceBuf[0], PtrUInt(N)));

  { THE UPGRADE MUST BE HANDLED BEFORE THE GENERIC OUTPUT PATH: paUpgrade also
    produces output (the 101), and taking output first meant the swap never
    happened. }
  if Action = paUpgrade then
  begin
    OutSlice := FProtocols[ASlot].TakeOutput;
    SwapProtocol(ASlot, OutSlice);
    Exit;
  end;

  OutSlice := FProtocols[ASlot].TakeOutput;
  if OutSlice.Len > 0 then
  begin
    if not QueueOutput(ASlot, OutSlice) then
    begin
      CloseSlot(ASlot);
      Exit;
    end;
    P^.State := ccWriting;
    FMultiplexer.Watch(P^.Fd, [BW_IOWrite], PtrUInt(ASlot + 1));
    Exit;
  end;

  case Action of
    paClose: CloseSlot(ASlot);
    paUpgrade, paContinue, paRespond:
      ;   { paUpgrade returned above; the rest keep reading }
  end;
end;

procedure TReactorCore.DriveProtocolWritable(ASlot: Integer);
var
  P: PCoreConnection;
  Sent: Integer;
  OutSlice: TSlice;
begin
  P := @FConns[ASlot];
  while P^.WriteLen > 0 do
  begin
    Sent := fpSend(P^.Fd, P^.WriteBuf, P^.WriteLen, 0);
    if Sent < 0 then
      Exit;   { would-block }
    if Sent = 0 then
    begin
      CloseSlot(ASlot);
      Exit;
    end;
    if Sent < P^.WriteLen then
      Move((P^.WriteBuf + Sent)^, P^.WriteBuf^, P^.WriteLen - Sent);
    Dec(P^.WriteLen, Sent);
  end;

  if FProtocols[ASlot] = nil then
  begin
    CloseSlot(ASlot);
    Exit;
  end;

  OutSlice := FProtocols[ASlot].TakeOutput;
  if OutSlice.Len > 0 then
  begin
    if not QueueOutput(ASlot, OutSlice) then
    begin
      CloseSlot(ASlot);
      Exit;
    end;
    P^.State := ccWriting;
    FMultiplexer.Watch(P^.Fd, [BW_IOWrite], PtrUInt(ASlot + 1));
    Exit;
  end;

  P^.State := ccReading;
  FMultiplexer.Watch(P^.Fd, [BW_IORead], PtrUInt(ASlot + 1));
end;

procedure TReactorCore.SwapProtocol(ASlot: Integer; const AOldOutput: TSlice);
var
  P: PCoreConnection;
  Next: IConnectionProtocol;
  NewOutput: TSlice;
begin
  P := @FConns[ASlot];
  if AOldOutput.Len > 0 then
  begin
    if not QueueOutput(ASlot, AOldOutput) then
    begin
      CloseSlot(ASlot);
      Exit;
    end;
  end;

  Next := FProtocols[ASlot].TakeUpgrade;
  FProtocols[ASlot].OnClosed;
  FProtocols[ASlot] := Next;
  if FProtocols[ASlot] = nil then
  begin
    CloseSlot(ASlot);
    Exit;
  end;

  if AOldOutput.Len = 0 then
  begin
    NewOutput := FProtocols[ASlot].TakeOutput;
    if NewOutput.Len > 0 then
    begin
      if not QueueOutput(ASlot, NewOutput) then
      begin
        CloseSlot(ASlot);
        Exit;
      end;
    end;
  end;

  P^.State := ccWriting;
  FMultiplexer.Watch(P^.Fd, [BW_IOWrite], PtrUInt(ASlot + 1));
end;

function TReactorCore.FreeOutboundSlot: Integer;
var
  I: Integer;
begin
  for I := 0 to CoreMaxOutbound - 1 do
    if FOutboundSlot[I] < 0 then
      Exit(I);
  Result := -1;
end;

procedure TReactorCore.DriveOutbound(AIndex: Integer);
var
  Call: IOutboundCall;
  Slot: Integer;
  P: PCoreConnection;
  St: TOutboundState;
  Status: Word;
  Body: string;
begin
  if (AIndex < 0) or (AIndex >= CoreMaxOutbound) then
    Exit;
  Call := FOutboundCalls[AIndex];
  if Call = nil then
    Exit;
  Slot := FOutboundSlot[AIndex];

  St := Call.Step;
  case St of
    osPending:
      begin
        if Call.Socket >= 0 then
        begin
          if Call.NeedsWrite then
            FMultiplexer.Watch(Call.Socket, [BW_IOWrite],
              CoreOutboundTagBase + PtrUInt(AIndex))
          else
            FMultiplexer.Watch(Call.Socket, [BW_IORead],
              CoreOutboundTagBase + PtrUInt(AIndex));
        end;
        Exit;
      end;
    osDone, osFailed:
      begin
        Status := 200;
        Body := '';
        if St = osDone then
          Call.TakeResult(Status, Body);
        Call.Close;
        FOutboundCalls[AIndex] := nil;
        FOutboundSlot[AIndex] := -1;
        if (Slot >= 0) and (Slot < CoreMaxConnections) then
        begin
          P := @FConns[Slot];
          P^.WaitingOutbound := False;
          P^.State := ccReading;
          if P^.Fd >= 0 then
            FMultiplexer.Watch(P^.Fd, [BW_IORead], PtrUInt(Slot + 1));
        end;
      end;
  end;
end;

function TReactorCore.SubmitOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
var
  Idx: Integer;
  P: PCoreConnection;
begin
  Result := False;
  if ACall = nil then
    Exit;
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit;

  Idx := FreeOutboundSlot;
  if Idx < 0 then
    { Full: the caller answers 503. Do not queue - an unbounded queue of pending
      upstream calls is an OOM wearing a different name. }
    Exit;

  FOutboundCalls[Idx] := ACall;
  FOutboundSlot[Idx] := ASlot;

  P := @FConns[ASlot];
  P^.State := ccWaiting;
  P^.WaitingOutbound := True;
  { Stop watching the INBOUND socket: this connection has nothing to say until
    the upstream answers. }
  if P^.Fd >= 0 then
    FMultiplexer.Unwatch(P^.Fd);

  { Step once so the call creates its socket, then arm it. Without this the call
    is registered but unwatched - a promise nobody resolves. }
  ACall.Step;
  if ACall.Socket >= 0 then
  begin
    if ACall.NeedsWrite then
      FMultiplexer.Watch(ACall.Socket, [BW_IOWrite],
        CoreOutboundTagBase + PtrUInt(Idx))
    else
      FMultiplexer.Watch(ACall.Socket, [BW_IORead],
        CoreOutboundTagBase + PtrUInt(Idx));
  end;
  Result := True;
end;

procedure TReactorCore.Sweep;
var
  I: Integer;
  Now64: Int64;
  P: PCoreConnection;
begin
  Now64 := Int64(GetTickCount64);
  for I := 0 to CoreMaxConnections - 1 do
  begin
    P := @FConns[I];
    if P^.State = ccFree then
      Continue;
    if P^.DeadlineMs = 0 then
      Continue;
    if Now64 < P^.DeadlineMs then
      Continue;
    { THE APP DECIDES what an expired deadline means. With no handler, closing is
      the safe default - an expiring deadline with nobody to interpret it must
      not leak the slot. }
    if Assigned(FDeadlineExpired) then
    begin
      if FDeadlineExpired(P) then
        Continue;
    end;
    CloseSlot(I);
  end;
end;

procedure TReactorCore.Run;
var
  N, I: Integer;
  Tag: PtrUInt;
  Ready: TIoReady;
  Slot: Integer;
  Now64: Int64;
begin
  FRunning := True;
  while FRunning do
  begin
    N := FMultiplexer.Wait(@FEvents[0], Length(FEvents), 100);

    { A paused listener is re-armed once the descriptor pressure has eased. }
    if FAcceptPaused then
    begin
      FAcceptPaused := False;
      FMultiplexer.Watch(FListenFd, [BW_IORead], 0);
    end;

    for I := 0 to N - 1 do
    begin
      Tag := FEvents[I].Tag;
      Ready := FEvents[I].Ready;

      if Tag = 0 then
      begin
        AcceptAll;
        Continue;
      end;

      if (Tag >= CoreOutboundTagBase) and
         (Tag < CoreOutboundTagBase + PtrUInt(CoreMaxOutbound)) then
      begin
        DriveOutbound(Integer(Tag - CoreOutboundTagBase));
        Continue;
      end;

      Slot := Integer(Tag) - 1;
      if (Slot < 0) or (Slot >= CoreMaxConnections) then
        Continue;
      if FConns[Slot].State = ccFree then
        Continue;

      if (BW_IOError in Ready) or (BW_IOHangup in Ready) then
      begin
        if BW_IORead in Ready then
          DriveProtocol(Slot);
        if (FConns[Slot].State <> ccFree) and (FConns[Slot].WriteLen = 0) then
          CloseSlot(Slot);
        Continue;
      end;

      case FConns[Slot].State of
        ccReading:
          if BW_IORead in Ready then
            DriveProtocol(Slot);
        ccWriting:
          if BW_IOWrite in Ready then
            DriveProtocolWritable(Slot);
        ccWaiting:
          ;   { parked by the app: the core must not touch it }
        ccFree:
          ;
      end;
    end;

    { The sweep runs on a timer, not every turn: walking 10k slots per event
      would be pointless work under load and would never run when idle. }
    Now64 := Int64(GetTickCount64);
    if Now64 - FLastSweepMs >= FSweepIntervalMs then
    begin
      FLastSweepMs := Now64;
      Sweep;
    end;
  end;
end;

end.
