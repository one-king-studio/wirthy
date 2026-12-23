unit Wirthy.NetReactorCore;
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
  SysUtils, BaseUnix, Sockets, Wirthy.Slice, Wirthy.NetMultiplexer, Wirthy.NetListen,
  Wirthy.NetProtocol, Wirthy.NetOutbound, Wirthy.NetBufferPool;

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

  { How many descriptors the app may hand the core to dispatch (a completion
    queue's wake fd, a signalfd).

    RAISED FROM 8 FOR THE EVENT BUS. The supervisor watches ONE fd per worker,
    and ResolveWorkerCount permits up to 256, so 8 would have silently capped a
    cluster at eight workers - with the failure appearing only once someone asked
    for more than that. 256 Integer entries is 1 KiB, so the old "a handful is all
    any server needs" held only until the bus existed. }
  CoreMaxExternal = 256;

  { Their tag range, above every outbound tag so the four ranges stay disjoint. }
  CoreExternalTagBase = PtrUInt($20000);

  { How many empty-slice drain passes one connection may take in a single write
    turn. The seam says a protocol may be asked again with no new bytes to flush
    what it already holds (OnData's contract), so the core does that once the
    write drains - but a protocol that always reports "more to send" would
    otherwise spin the loop for ever. Bounded, the way src/server's own drain
    loop is bounded at the same number. }
  CoreProtocolDrainCap = 16;

type
  { Forward: the refuse hook takes the core, so the class must be visible first. }
  TReactorCore = class;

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
    { True when WriteBuf came from GetMem rather than the pool, so it must be
      FreeMem'd. EXPLICIT, deliberately not encoded in WriteCap's sign: the pool
      takes a capacity as an argument, and handing it a negative one corrupts its
      size-class accounting silently rather than failing. The HTTP layer used the
      sign for years; this flag is what lets it stop. }
    WriteDirect: Boolean;
    { True while parked on an outbound call. }
    WaitingOutbound: Boolean;
    { THE PROTOCOL ASKED TO CLOSE, AND THERE WAS OUTPUT TO FLUSH FIRST.

      paClose means "flush whatever is pending, then close" (Wirthy.NetProtocol).
      DriveProtocol takes the output before it reaches `case Action of paClose`,
      so when a protocol answers AND closes in one turn - QUIT, or a fatal
      protocol error - the decision used to be dropped on the floor and the
      socket stayed open after the reply. This remembers it until the write
      drains, and DriveProtocolWritable acts on it there.

      src/server carries its own copy of this (CloseAfterWrite) because it had
      to work around the missing one; that copy is now redundant and can be
      deleted by whoever owns that file. }
    PendingClose: Boolean;
    { This connection's index in the table. STORED, not derived: the app's
      callbacks are handed a PCoreConnection, and it must be able to key its own
      slot-indexed parallel arrays without every seam growing a second
      parameter. The core owns the table, so it is the only thing that can know
      this cheaply. }
    Slot: Integer;
    { What this connection is waiting for. Maintained by the core on the app's
      behalf, so an app that drives a connection itself asks for interest with
      WantRead/WantWrite and never touches a descriptor. }
    WantRead: Boolean;
    WantWrite: Boolean;
  end;

  PCoreConnection = ^TCoreConnection;

  TCoreListener = procedure(const AConn: PCoreConnection) of object;

  { How the core behaves. FIELDS, not constructor parameters: an app sets what it
    cares about before Run and pays nothing for the rest, and a new policy does
    not change the constructor's signature for every existing caller.

    Defaults are Create's: 4096 backlog, no reserve fd, no TCP_NODELAY, accept
    retry on the next turn, sweep once a second. }
  TCoreConfig = record
    AcceptBacklog: Integer;
    { Keep one descriptor back so EMFILE becomes accept-and-reject rather than a
      listener that stays readable forever. }
    ReserveFd: Boolean;
    { TCP_NODELAY on every accepted socket. A policy choice, so off by default in
      the core - but a server almost always wants it ON: without it a small
      header segment waits on the peer's delayed ACK, measured on this codebase
      at 1,220 rps and 41 ms per request. }
    TcpNoDelay: Boolean;
    { How long the listener stays unwatched after descriptor exhaustion. TIME, not
      state: reopening the reserve succeeds as soon as the rejected fd is closed,
      so a state test resumes immediately and spins at 99% CPU - measured twice
      on this project. 0 means "resume next turn", which is only safe when
      something else certainly freed a descriptor. }
    AcceptRetryMs: Int64;
    { WHICH ADDRESS THE LISTENER BINDS. '' is today's behaviour: :: with the
      IPv4 fallback, i.e. every interface. A literal such as '127.0.0.1' binds
      exactly that address and does NOT fall back - a server that silently
      served 0.0.0.0 because loopback was refused would be an exposure rather
      than a fallback.

      This exists for anything with no authentication in front of it: the cache
      binds loopback by default, and before this the core had no way to say so.
      src/http is untouched because its BindHost is '' (see NetListen). }
    BindHost: string;
  end;

  { The app drives this connection's I/O itself. Called on a readable (or
    writable) event for a slot that has no IConnectionProtocol attached: the app
    reads, writes and asks for more interest, and the core respects a close
    issued from inside the callback. }
  TDriverEvent = procedure(AConn: PCoreConnection) of object;

  { Once per turn, before the wait. Where an app does its own time-based work.
    Returning False asks the core to leave the loop - how an app that owns its own
    exit condition stops its own core without polling it. }
  TCoreTurn = function: Boolean of object;

  { A descriptor the core owns and dispatches back to the app, for readiness that
    arrives on a fd the core did not create (a completion queue's wake fd). }
  TCoreExternal = procedure(AIndex: Integer) of object;

  { An outbound call an app submitted has finished. The core cannot answer: the
    reply's shape is the app's (HTTP builds a 502, a cache would build its own
    frame). TakeResultOk is False for a failed call or when the result could not
    be taken. The slot is still open and unwatched; the hook may Close it or
    queue a reply with Send. }
  TOutboundDone = procedure(ASlot: Integer; AState: TOutboundState;
    ATakeResultOk: Boolean; AStatus: Word; const ABody: string) of object;

  { The table is full, or the descriptors ran out and a connection is still
    pending. The core does not speak any protocol, so it cannot answer by itself;
    the app supplies the bytes (HTTP: a 503) or just closes. The core closes the
    fd afterwards whatever the hook did, so a hook that does nothing still
    refuses. }
  TCoreRefuseHook = procedure(AOwner: TReactorCore; AFd: Integer) of object;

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
    { THE HOST HANDED TO THE FACTORY. Nil by default (the core owns no work
      pool, no outbound table and no file machinery - see BeginProtocol's nil
      host note). An app that owns those supplies its own IProtocolHost here,
      and then a protocol that returns paPark has something to park ON and the
      core can resume it. }
    FProtocolHost: IProtocolHost;
    FRunning: Boolean;
    FOnAccept: TCoreListener;
    FOnClose: TCoreListener;
    FReadChunk: Integer;
    FEvents: array[0..255] of TIoEvent;
    FAcceptPaused: Boolean;
    { Why the last Listen failed, or '' when it succeeded. The core cannot log
      this itself - src/net is index 2 and src/log is index 5 - so it hands the
      text up and the caller decides what to do with it. }
    FLastError: string;
    { When the pause began. TIME-based, not state-based: see TCoreConfig. }
    FAcceptPausedAtMs: Int64;
    FListenFamily: TListenFamily;
    { The driver seam: for a connection with no IConnectionProtocol, the app owns
      the I/O and these say so. }
    FOnReadable: TDriverEvent;
    FOnWritable: TDriverEvent;
    FOnTurn: TCoreTurn;
    FOnExternal: TCoreExternal;
    FOnRefuse: TCoreRefuseHook;
    FOnOutboundDone: TOutboundDone;
    FExtFds: array[0..CoreMaxExternal - 1] of Integer;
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
    { STEP EVERY OUTBOUND CALL THAT HAS NO DESCRIPTOR YET, once per loop turn.
      IOutboundCall documents -1 as legal ("the reactor treats -1 as 'poll me
      again next turn'") and there was NO such sweep: DriveOutbound is reached
      only from fd readiness, so a -1 call was stepped once by SubmitOutbound
      and then never again. It hung rather than spun. }
    procedure StepSocketLessOutbounds;
    function FreeOutboundSlot: Integer;
    function QueueOutput(ASlot: Integer; const AData: TSlice): Boolean;
    procedure RaiseAccept;
  public
    constructor Create(APort: Integer);
    destructor Destroy; override;

    { Bind and listen. Dual-stack, IPv4 fallback.

      On failure the reason is available from LastError. HANDED UP RATHER THAN
      PRINTED: src/net is index 2 and src/log is index 5, so logging here would
      be a wrong-way dependency. This is architecture.md's rule applied - pass a
      value, not a dependency. A property rather than an out parameter so the
      thirty existing call sites keep compiling. }
    function Listen: Boolean;
    { Adopt a listener someone else created: a shared one from a cluster, or one
      built with settings this class does not expose. Takes ownership. }
    function AdoptListener(AFd: Integer): Boolean;
    { The loop. Returns when Stop is called, or when OnTurn returns False. }
    procedure Run;
    procedure Stop;

  public
    { Policy, set BEFORE Run. A FIELD, not a property: FPC will not accept
      field-wise assignment to a read-only property of record type, and
      Config.TcpNoDelay := True is the natural way to use it. }
    Config: TCoreConfig;
    property ListenFamily: TListenFamily read FListenFamily;

    { Start a connection's protocol. Exposed so a caller can prime one it created
      itself, which is what a test does. }
    function BeginProtocol(ASlot: Integer): Boolean;

    property BoundPort: Integer read FBoundPort;
    property ProtocolFactory: TProtocolFactory
      read FProtocolFactory write FProtocolFactory;
    { THE HOST the factory is given. Set before Run. Nil = the core's own
      no-host state (a protocol that parks has nothing to wake it). }
    property ProtocolHost: IProtocolHost
      read FProtocolHost write FProtocolHost;
    { RESUME A PARKED PROTOCOL: call its IResumableProtocol.OnResume and take
      the output, queueing it as the ordinary path would. Called by the app
      when whatever the protocol parked on completes (a work-pool outcome, an
      outbound call). A protocol that does not implement the interface is a
      no-op. }
    procedure ResumeProtocol(ASlot: Integer);
    property OnAccept: TCoreListener read FOnAccept write FOnAccept;
    property OnClose: TCoreListener read FOnClose write FOnClose;

    { THE DRIVER SEAM. A connection with a protocol attached is driven by the
      core. A connection WITHOUT one is driven by the app: these are called on
      readiness and the app reads, writes and asks for interest through
      WantRead/WantWrite. Everything else about the loop - the table, the free
      list, the close funnel, the sweep - stays the core's. }
    property OnReadable: TDriverEvent read FOnReadable write FOnReadable;
    property OnWritable: TDriverEvent read FOnWritable write FOnWritable;
    { Once per turn, before the wait. False ends the loop. }
    property OnTurn: TCoreTurn read FOnTurn write FOnTurn;
    { A descriptor the core watches and dispatches back by index. }
    function AddExternal(AFd: Integer): Integer;
    { Register AFd at a SPECIFIC index, replacing whatever was there. A
      restarted child gets a NEW descriptor but must keep its OLD index: the
      handler dispatches on the index, so a fresh index would send the new
      worker's readiness to another worker's slot. }
    function AddExternalAt(AIndex: Integer; AFd: Integer): Boolean;
    { Release an external slot so a REPLACEMENT descriptor can take the same
      index. Needed when a watched process is restarted: the new fd must be
      dispatched to the same handler slot as the old one, or the index stops
      meaning "which worker" - and the handler would act on the wrong one. }
    function RemoveExternal(AIndex: Integer): Boolean;
    property OnExternal: TCoreExternal read FOnExternal write FOnExternal;
    { Descriptor exhaustion with a connection still pending. Nil closes it. }
    property OnRefuse: TCoreRefuseHook read FOnRefuse write FOnRefuse;
    { An outbound call finished; the app answers. See TOutboundDone. }
    property OnOutboundDone: TOutboundDone
      read FOnOutboundDone write FOnOutboundDone;

    { What the app wants watched, and what it wants to stop watching. The
      multiplexer is core state, so the app never sees it. A close issued from
      inside a driver callback is honoured: the fd is not re-armed after. }
    procedure WantRead(AConn: PCoreConnection);
    procedure WantWrite(AConn: PCoreConnection);
    procedure Unwatch(AConn: PCoreConnection);
    { Close a slot. Idempotent, and safe to call from inside a driver callback. }
    procedure Close(ASlot: Integer);
    { The descriptor for a slot, or -1. For a protocol that needs to sendfile. }
    function FdOf(ASlot: Integer): Integer;
    { Stop accepting without tearing the loop down: close the listener and stop
      watching it. What a graceful shutdown needs - existing connections keep
      being served. Idempotent. }
    procedure StopAccepting;
    { The listener's descriptor, or -1. }
    function ListenFdOf: Integer;
    { Why the last Listen failed, or '' when it succeeded. The core cannot log
      this itself - src/net is index 2 and src/log is index 5 - so it hands the
      text up and the caller decides. }
    property LastError: string read FLastError;
    { The core's buffer pool. THE APP MUST NOT KEEP A SECOND ONE: a buffer
      acquired from one pool and released to another corrupts both, because each
      tracks its own outstanding grants in its own size classes. An app that needs
      pooled buffers - the HTTP reactor does, for its read buffers - uses this. }
    property Pool: TBufferPool read FPool;
    { Connections currently in a slot. }
    function ActiveCount: Integer;
    function ConnectionAt(ASlot: Integer): PCoreConnection;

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
  { The conservative defaults: behave exactly as before this record existed, so
    every existing caller - including the five tests - is unaffected. }
  Config.AcceptBacklog := AcceptBacklog;
  Config.ReserveFd := True;
  Config.TcpNoDelay := False;
  Config.AcceptRetryMs := 0;
  { Empty: every interface, exactly as before this field existed. A managed
    field needs the explicit assignment - the record is not zero-filled. }
  Config.BindHost := '';
  FListenFamily := lfIPv4Only;
  for I := 0 to CoreMaxExternal - 1 do
    FExtFds[I] := -1;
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

procedure TReactorCore.Stop;
begin
  { FRunning only. The listener is closed by the LOOP, on the reactor thread,
    never here: AcceptAll may be walking that fd in the current event array. }
  FRunning := False;
end;

function TReactorCore.AdoptListener(AFd: Integer): Boolean;
begin
  Result := False;
  if AFd < 0 then
    Exit;
  FListenFd := AFd;
  FBoundPort := Integer(BoundPortOf(AFd));
  SetNonBlocking(FListenFd);
  FMultiplexer.Watch(FListenFd, [BW_IORead], 0);
  if Config.ReserveFd then
    FReserveFd := fpOpen('/dev/null', O_RDONLY);
  Result := True;
end;

function TReactorCore.AddExternal(AFd: Integer): Integer;
var
  I: Integer;
begin
  Result := -1;
  if AFd < 0 then
    Exit;
  for I := 0 to CoreMaxExternal - 1 do
    if FExtFds[I] < 0 then
    begin
      FExtFds[I] := AFd;
      FMultiplexer.Watch(AFd, [BW_IORead], CoreExternalTagBase + PtrUInt(I));
      Exit(I);
    end;
end;

function TReactorCore.RemoveExternal(AIndex: Integer): Boolean;
begin
  Result := False;
  if (AIndex < 0) or (AIndex >= CoreMaxExternal) then
    Exit;
  if FExtFds[AIndex] < 0 then
    Exit;
  { Unwatch BEFORE releasing the slot: the fd may already be closed by the
    caller, and a closed descriptor left in the multiplexer is a readiness
    event for whatever reuses the number. The caller closes the fd. }
  FMultiplexer.Unwatch(FExtFds[AIndex]);
  FExtFds[AIndex] := -1;
  Result := True;
end;

function TReactorCore.AddExternalAt(AIndex: Integer; AFd: Integer): Boolean;
begin
  Result := False;
  if (AIndex < 0) or (AIndex >= CoreMaxExternal) or (AFd < 0) then
    Exit;
  { Whatever was at this index is unwatched first: leaving it would dispatch
    the OLD descriptor's readiness as this worker's. }
  if FExtFds[AIndex] >= 0 then
    FMultiplexer.Unwatch(FExtFds[AIndex]);
  FExtFds[AIndex] := AFd;
  FMultiplexer.Watch(AFd, [BW_IORead], CoreExternalTagBase + PtrUInt(AIndex));
  Result := True;
end;

procedure TReactorCore.WantRead(AConn: PCoreConnection);
begin
  if (AConn = nil) or (AConn^.State = ccFree) or (AConn^.Fd < 0) then
    Exit;
  AConn^.WantRead := True;
  AConn^.WantWrite := False;
  AConn^.State := ccReading;
  FMultiplexer.Watch(AConn^.Fd, [BW_IORead], PtrUInt(AConn^.Slot + 1));
end;

procedure TReactorCore.WantWrite(AConn: PCoreConnection);
begin
  if (AConn = nil) or (AConn^.State = ccFree) or (AConn^.Fd < 0) then
    Exit;
  AConn^.WantWrite := True;
  AConn^.WantRead := False;
  AConn^.State := ccWriting;
  FMultiplexer.Watch(AConn^.Fd, [BW_IOWrite], PtrUInt(AConn^.Slot + 1));
end;

procedure TReactorCore.Unwatch(AConn: PCoreConnection);
begin
  if (AConn = nil) or (AConn^.State = ccFree) or (AConn^.Fd < 0) then
    Exit;
  AConn^.WantRead := False;
  AConn^.WantWrite := False;
  FMultiplexer.Unwatch(AConn^.Fd);
end;

procedure TReactorCore.Close(ASlot: Integer);
begin
  CloseSlot(ASlot);
end;

function TReactorCore.FdOf(ASlot: Integer): Integer;
begin
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit(-1);
  Result := FConns[ASlot].Fd;
end;

{ Re-watch the listener after a descriptor-exhaustion pause. Called by the loop
  when the pause has lasted long enough - on TIME, not on a state test, because
  the reserve reopens successfully even while real descriptors are still
  exhausted. }
procedure TReactorCore.RaiseAccept;
begin
  if not FAcceptPaused then
    Exit;
  if (Config.AcceptRetryMs > 0) and
     (Int64(GetTickCount64) - FAcceptPausedAtMs < Config.AcceptRetryMs) then
    Exit;
  FAcceptPaused := False;
  if Config.ReserveFd and (FReserveFd < 0) then
    FReserveFd := fpOpen('/dev/null', O_RDONLY);
  if FListenFd >= 0 then
    FMultiplexer.Watch(FListenFd, [BW_IORead], 0);
end;

function TReactorCore.ListenFdOf: Integer;
begin
  Result := FListenFd;
end;

{ Close the listener and stop watching it, ON THE CORE'S THREAD, because the loop
  may be walking that fd in the current event array. The loop keeps turning so
  in-flight connections still finish - which is exactly what a drain needs. }
procedure TReactorCore.StopAccepting;
begin
  if FListenFd >= 0 then
  begin
    FMultiplexer.Unwatch(FListenFd);
    fpClose(FListenFd);
    FListenFd := -1;
  end;
  FAcceptPaused := False;
end;

function TReactorCore.Listen: Boolean;
var
  Err: string;
  Fam: TListenFamily;
  Bound: Word;
begin
  Result := False;
  FLastError := '';
  { BindHost '' is every interface (the dual-stack path); a literal binds exactly
    that address. See TCoreConfig.BindHost. }
  FListenFd := ListenOnHost(Word(FPort), Config.BindHost, Config.AcceptBacklog,
    Bound, Fam, Err);
  if FListenFd < 0 then
  begin
    { HANDED UP, NOT PRINTED. src/net is index 2 and src/log is index 5, so a
      WriteLn(StdErr, ...) here is the closest thing this library has to an
      escape hatch - and replacing it with the logger would need the wrong-way
      edge. The caller knows the port and the context; it can log once, with a
      level. }
    FLastError := Format('bind failed on port %d: %s', [FPort, Err]);
    Exit;
  end;
  FListenFamily := Fam;
  if Bound <> 0 then
    FBoundPort := Bound
  else
    FBoundPort := FPort;
  SetNonBlocking(FListenFd);
  FMultiplexer.Watch(FListenFd, [BW_IORead], 0);
  { The EMFILE reserve: one descriptor kept back so that running out of fds still
    lets the loop accept-and-reject rather than spin on a listener it can never
    drain. }
  if Config.ReserveFd then
    FReserveFd := fpOpen('/dev/null', O_RDONLY);
  Result := True;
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
    { A direct allocation has no size class, so the pool must not see it.
      WriteDirect is the honest flag, but a caller may still encode a direct
      allocation as a NEGATIVE capacity (the convention the HTTP layer used
      before this flag existed). Treat both as direct: handing the pool a
      negative capacity corrupts its size-class accounting silently rather than
      failing, so this branch is a safety net, not a style choice. }
    if FConns[ASlot].WriteDirect or (FConns[ASlot].WriteCap < 0) then
      FreeMem(FConns[ASlot].WriteBuf)
    else
      Pool.Release(FConns[ASlot].WriteBuf, FConns[ASlot].WriteCap);
    FConns[ASlot].WriteBuf := nil;
  end;
  FConns[ASlot].ReadLen := 0;
  FConns[ASlot].ReadCap := 0;
  FConns[ASlot].WriteLen := 0;
  FConns[ASlot].WriteCap := 0;
  FConns[ASlot].WriteDirect := False;
  FConns[ASlot].WaitingOutbound := False;
  FConns[ASlot].PendingClose := False;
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
  { THE CLOSE FUNNEL'S NOTIFICATION, for every connection that had a driver -
    a protocol OR the app - so an app that keeps parallel arrays can release
    them. Fired while the slot index is still valid, and only on the first
    close: P^.State is still not ccFree here, but ReleaseSlot below sets it, so
    a second CloseSlot returns at the guard above. }
  if Assigned(FOnClose) then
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
  Opt: cint;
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
          begin
            { The app answers in its own protocol - the core cannot. It closes
              whatever the hook leaves open. }
            if Assigned(FOnRefuse) then
            begin
              try
                FOnRefuse(Self, Slot);
              except
              end;
            end;
            fpClose(Slot);
          end;
          FReserveFd := fpOpen('/dev/null', O_RDONLY);
        end;
        { ALWAYS pause: the listener stays readable while a connection is
          pending, so the only safe move is to stop watching it briefly.
          TIMED, because the reserve reopening successfully is not evidence that
          real descriptors are free. }
        FMultiplexer.Unwatch(FListenFd);
        if not FAcceptPaused then
          FAcceptPausedAtMs := Int64(GetTickCount64);
        FAcceptPaused := True;
        Exit;
      end;
      { Anything else concerns one connection, not the listener. }
      Continue;
    end;

    if FFreeHead < 0 then
    begin
      { Table full: refuse rather than grow. Answered by the app when there is a
        hook, closed otherwise - the honest protocol-agnostic fallback. }
      if Assigned(FOnRefuse) then
      begin
        try
          FOnRefuse(Self, Fd);
        except
        end;
      end;
      fpClose(Fd);
      Continue;
    end;

    Slot := FFreeHead;
    FFreeHead := FFreeNext[Slot];
    P := @FConns[Slot];
    FillChar(P^, SizeOf(TCoreConnection), 0);
    P^.Fd := Fd;
    P^.State := ccReading;
    P^.Slot := Slot;
    P^.WantRead := True;
    SetNonBlocking(Fd);
    if Config.TcpNoDelay then
    begin
      { Without this, Nagle holds a small header segment waiting for the peer's
        delayed ACK: measured on this codebase at 1,220 rps and 41 ms/request. }
      Opt := 1;
      fpSetSockOpt(Fd, IPPROTO_TCP, TCP_NODELAY, @Opt, SizeOf(Opt));
    end;

    if Assigned(FOnAccept) then
      FOnAccept(P);
    { A connection the app closed from OnAccept has no business being armed, and
      BeginProtocol on a freed slot would attach a protocol to the table's next
      occupant. }
    if P^.State = ccFree then
      Continue;
    BeginProtocol(Slot);
    { Re-arm, because OnAccept may have changed what is wanted. Respects write
      interest: a TLS handshake can want the socket writable before the first
      byte is read (tsWantWrite at accept), and forcing read interest here would
      stall it forever. }
    if (P^.Fd >= 0) and (P^.State <> ccFree) then
    begin
      if P^.WantWrite then
        FMultiplexer.Watch(P^.Fd, [BW_IOWrite], PtrUInt(Slot + 1))
      else
        FMultiplexer.Watch(P^.Fd, [BW_IORead], PtrUInt(Slot + 1));
    end;
  end;
end;

function TReactorCore.BeginProtocol(ASlot: Integer): Boolean;
var
  Proto: IConnectionProtocol;
begin
  Result := False;
  if not Assigned(FProtocolFactory) then
    Exit;
  { NIL HOST: the core owns no work pool, no outbound table and no file
    machinery, so it has nothing to hand a protocol that wants to park. An app
    that needs parking creates its protocols itself (the reactor does) and
    supplies its own IProtocolHost. A protocol created here that returns paPark
    has asked for something nobody can deliver - it will sit parked, which is
    the honest outcome for a factory the app wired without a host. }
  Proto := FProtocolFactory(FProtocolHost, ASlot);
  if Proto = nil then
    Exit;
  FProtocols[ASlot] := Proto;
  Result := True;
end;

procedure TReactorCore.ResumeProtocol(ASlot: Integer);
var
  P: PCoreConnection;
  R: IResumableProtocol;
  Action: TProtocolAction;
  OutSlice: TSlice;
begin
  if (ASlot < 0) or (ASlot >= CoreMaxConnections) then
    Exit;
  P := @FConns[ASlot];
  if (P^.State = ccFree) or (FProtocols[ASlot] = nil) then
    Exit;
  { A protocol that never parks has nothing to say. }
  if not Supports(FProtocols[ASlot], IResumableProtocol, R) then
    Exit;
  Action := R.OnResume;
  OutSlice := FProtocols[ASlot].TakeOutput;
  if OutSlice.Len > 0 then
  begin
    if not QueueOutput(ASlot, OutSlice) then
    begin
      CloseSlot(ASlot);
      Exit;
    end;
    if Action = paClose then
      P^.PendingClose := True;
    P^.State := ccWriting;
    FMultiplexer.Watch(P^.Fd, [BW_IOWrite], PtrUInt(ASlot + 1));
    Exit;
  end;
  case Action of
    paClose: CloseSlot(ASlot);
    paPark:
      begin
        P^.State := ccWaiting;
        FMultiplexer.Unwatch(P^.Fd);
      end;
    paUpgrade, paContinue, paRespond:
      begin
        P^.State := ccReading;
        FMultiplexer.Watch(P^.Fd, [BW_IORead], PtrUInt(ASlot + 1));
      end;
  end;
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
    { REMEMBER THE DECISION. This is the path that used to drop it: with output
      queued we return before the `case Action` below, so a protocol that
      answers AND closes in one turn - QUIT, a fatal protocol error - would see
      its bytes flushed and the socket left open. paClose is documented as
      "flush whatever is pending, then close", so record it and let
      DriveProtocolWritable act on it once the write drains. }
    if Action = paClose then
      P^.PendingClose := True;
    P^.State := ccWriting;
    FMultiplexer.Watch(P^.Fd, [BW_IOWrite], PtrUInt(ASlot + 1));
    Exit;
  end;

  case Action of
    paClose: CloseSlot(ASlot);
    paPark:
      begin
        { Parked on something the app owns: stop reading it until the app says
          otherwise. ccWaiting is exactly this state - the core must not read a
          connection whose protocol is waiting. }
        P^.State := ccWaiting;
        FMultiplexer.Unwatch(P^.Fd);
      end;
    paUpgrade, paContinue, paRespond:
      ;   { paUpgrade returned above; the rest keep reading }
  end;
end;

procedure TReactorCore.DriveProtocolWritable(ASlot: Integer);
var
  P: PCoreConnection;
  Sent: Integer;
  OutSlice: TSlice;
  Action: TProtocolAction;
  Tries: Integer;
begin
  P := @FConns[ASlot];
  Tries := 0;
  while True do
  begin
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

    { EVERYTHING IS FLUSHED. If the protocol asked to close while there was still
      output pending, this is the moment: the bytes are on the wire and the next
      thing the peer should see is EOF. Honouring it here rather than in
      DriveProtocol is what makes reply-then-close work - see PendingClose. }
    if P^.PendingClose then
    begin
      CloseSlot(ASlot);
      Exit;
    end;

    { THE EMPTY-SLICE DRAIN. The seam promises OnData "may be called repeatedly
      without new bytes arriving when the reactor has buffered data to drain",
      so once the write is out the core asks the protocol again with an empty
      slice - which is what lets a pipelined batch that arrived in ONE recv get
      every reply it is owed. Without this a client that sent everything it
      meant to send reads the first reply and waits for a readable event that
      can never come: a stalled pipeline, not a slow one.

      BOUNDED, because a protocol that keeps saying "more to send" would
      otherwise spin the loop. At the cap the connection goes back to write
      interest so the next event continues the drain rather than losing it. }
    if Tries >= CoreProtocolDrainCap then
    begin
      P^.State := ccWriting;
      FMultiplexer.Watch(P^.Fd, [BW_IOWrite], PtrUInt(ASlot + 1));
      Exit;
    end;
    Inc(Tries);
    Action := FProtocols[ASlot].OnData(SliceEmpty);
    case Action of
      paContinue:
        Break;
      paRespond:
        ;   { loop round: the TakeOutput above will queue whatever it produced }
      paClose:
        begin
          { Reply-then-close FROM THE DRAIN: the reply, if there is one, still
            goes out first - the same rule PendingClose applies to the read path. }
          OutSlice := FProtocols[ASlot].TakeOutput;
          if OutSlice.Len > 0 then
          begin
            if not QueueOutput(ASlot, OutSlice) then
            begin
              CloseSlot(ASlot);
              Exit;
            end;
            P^.PendingClose := True;
            P^.State := ccWriting;
            FMultiplexer.Watch(P^.Fd, [BW_IOWrite], PtrUInt(ASlot + 1));
            Exit;
          end;
          CloseSlot(ASlot);
          Exit;
        end;
      paUpgrade:
        begin
          OutSlice := FProtocols[ASlot].TakeOutput;
          SwapProtocol(ASlot, OutSlice);
          Exit;
        end;
      paPark:
        begin
          P^.State := ccWaiting;
          FMultiplexer.Unwatch(P^.Fd);
          Exit;
        end;
    end;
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

procedure TReactorCore.StepSocketLessOutbounds;
var
  I: Integer;
  Call: IOutboundCall;
begin
  { ONCE PER LOOP TURN, the calls that have NO descriptor to watch. A readiness
    event can never arrive for one - there is nothing registered - so without
    this sweep it is stepped once by SubmitOutbound and then left pending for
    ever. IOutboundCall documents exactly this contract ("treated as poll me
    again next turn") and the sweep was missing, which made -1 a hang rather
    than the spin the comment warns about.

    A CALL WITH A DESCRIPTOR IS SKIPPED: its own readiness drives it, and
    stepping it here as well would double-step it on a busy turn. }
  for I := 0 to CoreMaxOutbound - 1 do
  begin
    Call := FOutboundCalls[I];
    if Call = nil then
      Continue;
    if Call.Socket >= 0 then
      Continue;
    DriveOutbound(I);
  end;
end;

procedure TReactorCore.DriveOutbound(AIndex: Integer);
var
  Call: IOutboundCall;
  Slot: Integer;
  P: PCoreConnection;
  St: TOutboundState;
  Status: Word;
  Body: string;
  TakeResultOk: Boolean;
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
          TakeResultOk := Call.TakeResult(Status, Body)
        else
          TakeResultOk := False;
        { UNWATCH BEFORE CLOSING. The kernel drops a closed fd from the interest
          list by itself, but the multiplexer's registration map is ours to keep
          honest: leaving it stale means a REUSED fd number looks registered, and
          the next Watch issues MOD on an fd the kernel never added - ENOENT, a
          raised exception, and a dead reactor. The inbound socket is un-watched
          when the call is submitted, so only this one is left. }
        if Call.Socket >= 0 then
          FMultiplexer.Unwatch(Call.Socket);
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
          { THE APP ANSWERS. The core cannot: a 502 is HTTP, and a cache would
            want a different frame entirely. The hook is told the outcome, and
            may close the slot or queue a reply through Send. }
          if Assigned(FOnOutboundDone) then
          begin
            try
              FOnOutboundDone(Slot, St, TakeResultOk, Status, Body);
            except
            end;
          end;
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

procedure TReactorCore.Run;
var
  N, I: Integer;
  Tag: PtrUInt;
  Ready: TIoReady;
  Slot: Integer;

  { Route readiness to whichever driver owns this connection: the attached
    protocol, or the app. Local routines because they are the loop's business and
    nothing else may call them. }
  procedure DriveRead(ASlot: Integer);
  var
    P: PCoreConnection;
  begin
    P := @FConns[ASlot];
    if FProtocols[ASlot] <> nil then
    begin
      DriveProtocol(ASlot);
      Exit;
    end;
    if Assigned(FOnReadable) then
    begin
      FOnReadable(P);
      { The app may have closed it, or asked for different interest. Re-arming is
        the app's call (WantRead/WantWrite), so nothing to do here. }
    end
    else
      { No driver at all: nobody can make progress, so closing is the honest
        answer rather than watching a descriptor forever. }
      CloseSlot(ASlot);
  end;

  procedure DriveWrite(ASlot: Integer);
  var
    P: PCoreConnection;
  begin
    P := @FConns[ASlot];
    if FProtocols[ASlot] <> nil then
    begin
      DriveProtocolWritable(ASlot);
      Exit;
    end;
    if Assigned(FOnWritable) then
      FOnWritable(P)
    else
      CloseSlot(ASlot);
  end;

begin
  FRunning := True;
  while FRunning do
  begin
    { The app's turn first, before the wait: shutdown drain, deadlines, anything
      time-based. False means the app has decided the loop is over. }
    if Assigned(FOnTurn) then
      if not FOnTurn() then
        Break;

    { THEN THE OUTBOUND CALLS THAT HAVE NO DESCRIPTOR TO WATCH. They can never
      get a readiness event, so without this they are stepped once at submit and
      then hang. Before the wait, so a call that finishes here does not sit out
      one more 100 ms timeout. }
    StepSocketLessOutbounds;

    N := FMultiplexer.Wait(@FEvents[0], Length(FEvents), 100);

    { A paused listener is re-armed once the descriptor pressure has eased - on
      TIME, never because the reserve happened to reopen. }
    if FAcceptPaused then
      RaiseAccept;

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

      if (Tag >= CoreExternalTagBase) and
         (Tag < CoreExternalTagBase + PtrUInt(CoreMaxExternal)) then
      begin
        if Assigned(FOnExternal) then
          FOnExternal(Integer(Tag - CoreExternalTagBase));
        Continue;
      end;

      Slot := Integer(Tag) - 1;
      if (Slot < 0) or (Slot >= CoreMaxConnections) then
        Continue;
      if FConns[Slot].State = ccFree then
        Continue;
      { PARKED BY THE APP: never touch it. A slot in ccWaiting has been handed to
        a worker or an outbound call, and any readiness event for it in this
        batch is STALE - the fd was un-watched when it was parked. Driving it
        would read bytes meant for nobody, and the hangup branch below would
        close a slot whose completion is still in flight, so the completion then
        writes into a recycled connection.

        Cleanup is the COMPLETION's job, not the event's: DrainWork or the
        outbound hook resumes the slot and closes it if the write fails. The idle
        sweep never reaped a parked connection either, so this matches the
        behaviour the old loop had. }
      if FConns[Slot].State = ccWaiting then
        Continue;

      if (BW_IOError in Ready) or (BW_IOHangup in Ready) then
      begin
        if BW_IORead in Ready then
          DriveRead(Slot);
        if (FConns[Slot].State <> ccFree) and (FConns[Slot].WriteLen = 0) then
          CloseSlot(Slot);
        Continue;
      end;

      if BW_IORead in Ready then
        DriveRead(Slot)
      else if BW_IOWrite in Ready then
        DriveWrite(Slot);
    end;

  end;
end;

end.
