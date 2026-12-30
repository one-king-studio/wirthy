unit Wirthy.ServerHttpReactor;
{ A single-threaded reactor serving many concurrent connections, using the HTTP
  parser. The proof-of-concept for the 10k-per-thread thesis.

  Owns: the listening socket, the accept loop, a connection table addressed by
  slot index (the multiplexer's Tag), pooled per-connection buffers, and the HTTP
  request loop.

  LIVES IN src/server, NOT src/net. src/net stays HTTP-free so the connection
  layer can host WebSocket or raw TCP unchanged; this unit is the HTTP tenant.

  MEMORY SHAPE. Buffers come from a size-classed pool and are acquired LAZILY:
  an accepted connection holds no buffer until its first byte arrives, and a
  read buffer grows in bounded steps (1 KiB -> 4 KiB -> 16 KiB) instead of being
  oversized up front. Measured before pooling: 96 MB at 10,000 connections.
  See docs/research/poc-10k-connections.md.

  The 16 KiB ceiling is the fail-closed point: a request whose header block
  exceeds it gets 431, not an unbounded allocation.

  SINGLE-THREADED: no locks, no sharing. One reactor (and one pool) per thread. }

{$mode delphi}{$H+}{$POINTERMATH ON}

interface

uses
  SysUtils, BaseUnix, Sockets, Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.NetMultiplexer,
  Wirthy.NetBufferPool, Wirthy.NetAsyncBridge, Wirthy.AsyncBase, Wirthy.AsyncScheduler, Wirthy.WorkPool,
  Wirthy.Arena, Wirthy.HttpResponse, Wirthy.HttpLifecycle, Wirthy.HttpRouter, Wirthy.HttpContext,
  Wirthy.ContainerRegistry, Wirthy.NetTls, Wirthy.HttpMiddleware, Wirthy.NetProtocol, Wirthy.NetOutbound, Wirthy.NetListen,
  Wirthy.NetTlsCert, Wirthy.NetTlsProtocol, Wirthy.NetReactorCore, Wirthy.HttpRespond, Wirthy.HttpRequestState,
  Wirthy.HttpDispatch, Wirthy.HttpProtocol,
  Wirthy.LogCore, Wirthy.LogFacade,
  Wirthy.EventBus, Wirthy.EventIpc;

const
  ConnectionCount = 10000;

  { A keep-alive connection may sit idle this long before it is reaped. Generous
    because a browser holding a socket for the next click is normal. }
  IdleTimeoutMs = 60000;
  { A request must COMPLETE within this long of its first byte. This is the
    slowloris guard: without it a client trickling one byte per second holds a
    slot, a buffer and an fd indefinitely. Deliberately much shorter than the
    idle timeout. }
  HeaderTimeoutMs = 10000;

  { A TLS handshake must COMPLETE within this long of the connection being
    accepted.

    HeaderTimeoutMs cannot cover this: its clock starts at the first HTTP byte,
    which by definition arrives after the handshake. Without a separate deadline a
    client that completes a TCP connection and then sends nothing - or trickles a
    handshake one byte at a time - holds a descriptor and ~44 KiB of mbedTLS
    session state indefinitely. The idle reaper does not catch it either, because
    DriveTls refreshes LastActiveMs on every want-read/want-write, so a drip
    resets the very clock that would close it.

    Much shorter than the idle timeout: a legitimate handshake is milliseconds on
    a working network, and TLS has its own retry. }
  HandshakeTimeoutMs = 10000;

  { HttpMaxResponseBytes used to be declared here. It now lives in
    src/http/HttpResponse.pas, next to the response shape it caps, because the
    response serialiser is being extracted to src/http and a src/http unit
    cannot `uses` a src/server one. One definition, not two. }


  { Per-request arena for response headers and small bodies. Fixed size, never
    grown - see the note in the constructor. }
  RequestArenaBytes = 64 * 1024;
  { The header scratch array is per-PARSE, not per-connection: one connection at
    a time is being parsed on this thread, so a single shared array serves all
    10,000 connections. Saving 64 * 32 bytes * 10,000 = 20 MB.

    MUST EQUAL HttpTypes.DefaultParseLimits.MaxHeaderCount. The parser checks the
    caller's capacity first, so if this is smaller it silently becomes the real
    limit and tuning MaxHeaderCount does nothing. }
  MaxHeaders = 64;

  { The connection state names are the CORE's now, aliased so the ~45 sites that
    name them keep reading as before. TCoreConnState uses exactly these names. }
  csFree = ccFree;
  csReading = ccReading;
  csWriting = ccWriting;
  csWaiting = ccWaiting;

type

  { TTlsConnState and TConnHttpState now live in HttpTypes: they describe HTTP's
    view of a connection, not the connection, and the reactor's own per-slot
    record is the core's protocol-agnostic TCoreConnection. }

  { Shutdown is a PHASE, not a boolean. The old Stop set FRunning := False and
    Destroy then closed every descriptor - including ones with a response
    half-written, which the client sees as a truncated body with no
    Connection: close. Indistinguishable from a network fault, which is worse
    than a refused connection because it corrupts a response that looked
    successful. }
  TShutdownPhase = (spRunning, spDraining, spDone);

  { TRequestHandler, TResponseHandler and TContextHandler now live in
    src/http/HttpContext.pas (extraction step 3): they describe what an HTTP
    handler IS, and the dispatcher that calls them is a src/http unit. This
    unit still `uses HttpContext`, so every existing reference resolves
    unchanged. }

  { TOffloadHook, TOutboundHook, TFileHook and TConnEvent now live in
    src/http/HttpContext.pas: the dispatcher that consults them is a src/http
    unit. This unit still `uses HttpContext`, so every reference resolves. }

  { Creates the protocol for a NEW connection, or nil to leave the connection on
    the built-in HTTP path.

    A factory rather than a prototype because a protocol instance is per
    connection: handing the same object to two connections would make one
    connection's framing depend on another's bytes. }
  { TProtocolFactory is declared in NetProtocol: the reactor CORE creates
    protocols, and it lives at src/net, so the factory type does too. }

  { HTTP's per-connection state, keyed by slot. Everything here is HTTP's, not
    the loop's: TLS position, zero-copy file streaming, the pending reply's
    disposition, and the three clocks the sweep policies read.

    A PARALLEL ARRAY, not part of the connection record, and that is what lets
    the record itself be the core's protocol-agnostic TCoreConnection. It
    follows the idiom this unit already uses six times - FTlsSessions,
    FProtocols, FStreamModes, FStreamProducers, FRequestScopes, FConnScopes.

    POD ONLY, for the same reason: no interface, no string, nothing managed. }
  { TConnHttpState and PConnHttp now live in HttpTypes. See the note there. }

  { The connection record is the CORE's. This alias is what keeps the ~250
    P^.Fd / P^.ReadBuf / P^.State / P^.WriteLen sites compiling unchanged: those
    fields are named identically in both records, which is why the split is
    cheap. HTTP's own per-slot state is TConnHttpState, reached via HttpFor(P). }
  PConnection = PCoreConnection;

  TReactor = class;

  { The reactor as an IProtocolHost: the loop's own machinery, which a
    protocol cannot reach. A SEPARATE object because TReactor is not a
    TInterfacedObject and must not become one - it is created and freed by
    value. The back-pointer is a PLAIN field, not an interface reference: a
    counted cycle between the reactor and its host would leak both. }
  TReactorHost = class(TInterfacedObject, IProtocolHost)
  public
    Reactor: TReactor;
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;
  end;

  TReactor = class
  private
    { THE LOOP IS THE CORE'S. It owns the listener, the connection table, the
      free list, the buffer pool, the multiplexer and the accept path; this unit
      owns HTTP and registers hooks. There is deliberately NO parallel copy of
      any of that state here - two tables or two pools would diverge silently. }
    FCore: TReactorCore;
    FPort: Integer;
    { The port actually bound, which differs from FPort when 0 was requested
      (kernel-assigned). Tests depend on this. }
    FBoundPort: Integer;
    FConnCount: Integer;
    FHighWater: Integer;
    { THE DISPATCH CASCADE. EXTRACTION STEP 3: the handler shapes, the middleware
      chain, the response scratch and the parked link fields all live in
      THttpDispatcher now. The reactor keeps ONE handle and forwards its four
      properties, so the public surface is unchanged. }
    FDispatcher: THttpDispatcher;
    { The handler the reactor was CONSTRUCTED with, kept because Phase 3
      creates an HTTP protocol for every connection and a protocol needs a
      handler - the dispatcher holds it too, but the factory is built before
      any connection and must be able to read it. }
    FDefaultHandler: TRequestHandler;
    { Per-request lifecycle, indexed by SLOT and nil between requests. Per slot
      because a slot is reused by many connections while a TSubject is one-shot:
      a lifecycle can serve exactly one request, so it is created at dispatch and
      freed at Finish.

      An array of pointers, not objects inline, so 10,000 idle slots cost 80 KB
      of pointers and no subjects at all. }
    { Per-request lifecycle and the two service scopes, keyed by slot.
      EXTRACTION STEP 2: this used to be three parallel arrays plus two config
      fields on the reactor. All five live in TRequestState now, so the reactor
      holds one object and the stage machine is testable without a socket. }
    FRequestState: TRequestState;

    { TLS sessions, per slot, in a PARALLEL array rather than a field of
      TConnection. An interface field in the record would make it managed, which
      would change every bulk copy and keep the record from being POD - the
      property the whole design rests on. }
    { Which family the listener actually got. Read-only, for a caller that wants
      to report it - and useful in a test that asserts dual-stack was achieved
      rather than silently fallen back from. }
    FListenFamily: TListenFamily;
    { Per-connection protocol, when a factory is set. A PARALLEL ARRAY for the
      same reason the TLS session is one: an interface field inside TConnection
      would make the record managed, breaking every bulk copy and memset in this
      unit. }
    FProtocols: array of IConnectionProtocol;
    { Streaming response state, keyed by slot: see the note in TConnection. }
    FStreamModes: array of TBodyMode;
    { HTTP's own per-connection state, keyed by slot. See TConnHttpState: the
      connection record itself is the core's now, so TLS state, file streaming
      and the three clocks live here. }
    FHttp: array of TConnHttpState;
    FStreamProducers: array of TBodyProduce;
    { THE PARKED RESULT, keyed by slot: what a worker or an outbound call
      produced for a connection whose protocol parked. The protocol picks it up
      through IProtocolHost.TakeParked when the reactor calls OnResume, so the
      outcome crosses the seam as a value (status + body) rather than the
      reactor building the response itself - which would bypass the protocol's
      serialiser and loss its framing. }
    FParkedStatus: array of Word;
    FParkedBody: array of string;
    FParkedReady: array of Boolean;
    { The reactor as an IProtocolHost, created on first use. Interface, so the
      reference is counted - and the host's back-pointer is a plain field, so
      there is no cycle. }
    FHost: IProtocolHost;
    FProtocolFactory: TProtocolFactory;
    { Credentials are fixed at boot. Empty CertPem with FTlsEnabled means
      generate a self-signed pair once, in-process. }
    FTlsEnabled: Boolean;
    FTlsCred: TTlsCredentials;
    { Owns the generated PEM for the reactor's life: FTlsCred's strings are copies,
      and the mbedTLS shim keeps its own parsed copy, so this exists only to make
      the ownership explicit. }
    FGeneratedCert: TSelfSignedCert;
    FOffload: TOffloadHook;
    { Outbound calls are driven by the CORE now (SubmitOutbound), so the reactor
      keeps no call table of its own. FOutbound is the hook that CREATES a call;
      the core owns it from there. }
    FOutbound: TOutboundHook;
    FFileHook: TFileHook;
    FWorkPool: TWorkPool;
    { The core-assigned index for the work pool's wake fd. -1 when unused. }
    FWorkExtIndex: Integer;
    { THE BUS. IBus, not TWorkerBus, because single-worker mode gets a LOCAL bus
      with no fd at all - and the FEATURE requires the same application code to
      work at `--workers 1` and `--workers N`. Nil in a plain test.
      FBusWorker is the same object when it IS a worker bus: only that kind has
      an fd to watch and an OnReadable to call. }
    FBus: IBus;
    FBusWorker: TWorkerBus;
    FBusExtIndex: Integer;
    { The scheduler the reactor drives. Work posted from any thread lands on the
      reactor thread at the start of each loop turn. Exposed to handlers via
      AsyncScheduler so futures can resolve onto the loop. }
    FBridge: TAsyncBridge;
    { The core-assigned index for the bridge's wake fd. -1 when unused. A Post
      from a worker writes to it, which breaks the multiplexer's wait instead of
      waiting out its 100 ms timeout. }
    FBridgeExtIndex: Integer;
    { THE APPLICATION'S PER-TURN HOOK. Called once per turn from CoreOnTurn,
      after the reactor's own work: an app sweep (the cache's fill gate expires
      its overdue fills here). Nil costs one Assigned test per turn. }
    FOnTurn: TNotify;
    FOffloadThreads: Integer;
    FOffloadDirect: Boolean;
    FOnConn: TConnEvent;
    { One connection CLOSED, naming its slot: what an app's per-slot state (the
      cache fill gate's waiter registry) needs so it can drop the waiter. }
    FOnConnClosed: TConnSlotEvent;
    FTotalRequests: Int64;
    FRejected: Int64;
    { Requests whose handler raised. A non-zero count here means an app bug - or
      an oversize body - that was CONTAINED rather than allowed to kill the
      process. Worth exposing, because otherwise the only symptom is a closed
      connection. }
    FHandlerFailures: Int64;
    FRunning: Boolean;
    { Absolute millisecond deadline (GetTickCount64 base). 0 = run until Stop.
      Checked each loop turn, which the 100 ms Wait timeout already bounds. }
    FDeadlineMs: Int64;
    { Shutdown state. DrainedWhileActive counts connections closed with work in
      flight when the deadline expired, so an operator can tell a clean deploy
      from one that cut traffic off. }
    FShutdownPhase: TShutdownPhase;
    FShutdownDeadlineMs: Integer;
    FShutdownStartedMs: Int64;
    FDrainedWhileActive: Integer;
    { Set before Run. Settable rather than fixed so a test can use hundreds of
      milliseconds instead of ten seconds. }
    FHandshakeTimeoutMs: Integer;
    { Throttle for the sweep. Running it on every loop turn would be pointless
      work under load; running it only when the loop is idle would let a busy
      server never reap anything. Once a second is neither - and a test needs a
      short timeout to be observable in a short time, so the interval follows the
      timeout down. }
    FLastSweepMs: Int64;
    FSweepIntervalMs: Integer;
    { ---- the hooks the core calls. HTTP's half of the loop. ---- }
    { A connection was accepted. Initialise HTTP's per-slot state, create the
      protocol, start TLS. The core has already set the fd, the slot index and
      TCP_NODELAY. }
    procedure CoreOnAccept(const AConn: PCoreConnection);
    { The connection is closing. Release HTTP's per-slot state; the core releases
      the buffers and pushes the slot back on the free list itself. }
    procedure CoreOnClose(const AConn: PCoreConnection);
    procedure CoreOnReadable(AConn: PCoreConnection);
    procedure CoreOnWritable(AConn: PCoreConnection);
    { Once per turn. False ends the loop. All of this unit's per-turn work. }
    function CoreOnTurn: Boolean;
    { Descriptors ran out or the table is full; the core closes the fd after
      this, so the reply is ours to write. }
    procedure CoreOnRefuse(AOwner: TReactorCore; AFd: Integer);
    { A registered external fd became ready - the offload pool's wake fd. }
    procedure CoreOnExternal(AIndex: Integer);
    { An outbound call finished; build its reply. }
    procedure CoreOnOutboundDone(ASlot: Integer; AState: TOutboundState;
      ATakeResultOk: Boolean; AStatus: Word; const ABody: string);
    procedure ReleaseSlot(ASlot: Integer);
    procedure CloseConnection(ASlot: Integer);
    { Reap connections that have gone quiet. Called only when Wait timed out with
      no events, so under load it costs nothing; at 10k idle connections it is
      one linear pass a few times a second. }
    procedure SweepTimeouts;
    procedure SetHandshakeTimeout(AValue: Integer);
    { One drain step while shutting down. Returns True when the reactor may exit.
      Splitting this out keeps Run readable and makes the policy testable in one
      place. }
    function DrainStep: Boolean;
    { Drive one turn of a protocol connection: read, hand the bytes over, queue
      whatever it wants to send. Used instead of the HTTP path when a factory is
      set - the reactor contributes no framing of its own. }
    procedure DriveProtocol(ASlot: Integer);
    { Act on what a protocol just returned: upgrade first, then queue its
      output, then close/park/keep reading. Shared by the read path and by the
      post-flush DRAIN, because both reach the same decision. }
    procedure ApplyProtocolAction(ASlot: Integer;
      const AAction: TProtocolAction);
    { TRUE when the protocol's streamed body reported bsNotReady: its producer
      has nothing yet and no readable event will come for a client that is
      waiting for the body. TookOutput just returned EMPTY, which is what makes
      this the only moment the answer is knowable. }
    function StreamIsStalled(ASlot: Integer): Boolean;
    { The writable half: flush queued protocol output, then ask the protocol for
      more. Without this a protocol's SECOND response never reaches the socket -
      the first flushes and the connection then waits for a read that may never
      come. Found by the upgrade test, which saw the 101 but not the frame the
      replacement queued. }
    procedure DriveProtocolWritable(ASlot: Integer);
    { A connection that was PARKED (paPark) has something to say now: what it
      parked on completed. Ask the protocol to resume, queue whatever it
      produces, and re-arm interest. The mirror of DriveProtocol for a
      connection that is not being read. }
    procedure ResumeProtocol(ASlot: Integer);
    { Complete a paUpgrade: queue the OLD protocol's output, swap in the
      replacement, then queue the NEW protocol's output. Both must reach the
      socket and in that order - the 101 before the first frame. }
    procedure SwapProtocol(ASlot: Integer; const AOldOutput: TSlice);
    function QueueProtocolOutput(ASlot: Integer; const AOut: TSlice;
      ACloseAfter: Boolean): Boolean;
    { Send ASlice straight to the socket when it fits and nothing is queued;
      otherwise queue it and arm write interest. Returns True when everything
      is on the wire (nothing queued) and the caller may continue, False when
      the connection was parked for writing or closed.

      WHY THE DIRECT ATTEMPT: the fd-backed TLS session used to write
      ciphertext inside its own handshake step. The decorator produces
      ciphertext, so without this every flight cost an extra event-loop turn -
      queue it, arm write interest, wait for the writable event - and the A/B
      measured a 40-60% worse handshake p50 under concurrency, at identical
      aggregate throughput. }
    function SendOrQueue(ASlot: Integer; const AOut: TSlice;
      ACloseAfter: Boolean): Boolean;
    function GetBridged: Int64;
    function GetWorkCompleted: Int64;
    function GetWorkRefused: Int64;
    { Drain finished offloaded work and answer the connections waiting on it. }
    procedure DrainWork;
    procedure OnReadable(ASlot: Integer);
    procedure OnWritable(ASlot: Integer);
    { THE DEFAULT PROTOCOL: an ordinary HTTP connection when the app set no
      ProtocolFactory. Phase 3 makes every connection a protocol - there is no
      built-in byte path left - so this is what an app that never mentions
      protocols gets. }
    function MakeHttpProtocol(AHost: IProtocolHost;
      ASlot: Integer): IConnectionProtocol;
    function BuildResponse(ASlot: Integer; AStatus: Word; const ABody: string;
      AKeepAlive: Boolean): Boolean;
    { Create the slot's lifecycle if it has none. Per REQUEST, not per
      connection: TSubject is one-shot, so a lifecycle cannot serve two
      keep-alive requests and is freed at Finish instead of being reset. }
    function EnsureLifecycle(ASlot: Integer): TLifecycle;
    { Clear every field that describes a PENDING RESPONSE, before a new request
      is dispatched.

      This exists because FOUR bugs of one shape shipped: state initialised when
      a connection is accepted but not re-initialised when the connection is
      REUSED for the next keep-alive request. The signed WriteCap sentinel, the
      arena-exhausted crash, StreamDone never clearing, and a producer ignored
      unless Mode = bmStreaming were all this. Resetting in one named place
      makes the reuse contract explicit instead of relying on every branch of the
      response builder to remember. }
    procedure ResetResponseState(ASlot: Integer; P: PConnection);
    { Broadcast a stage if the slot still has a lifecycle. Null-safe so the
      default path costs one branch and a lifecycle is never a precondition for
      serving a request. }
    procedure AdvanceStage(ASlot: Integer; const AStage: TRequestStage);
    { Finish and release. Idempotent, so every close path can call it without
      checking first - which is what makes the completion invariant real. }
    procedure FinishLifecycle(ASlot: Integer);
    { Create/dispose the request's service scope. Both null-safe and idempotent. }
    function EnsureScope(ASlot: Integer): TServiceScope;
    procedure FinishScope(ASlot: Integer);
    { The connection scope above the request's. Lazily created. }
    { Consult the outbound hook and, when it claims the request, register the
      call and arm its socket. Returns True when the connection has been parked
      in csWaiting - the caller must then stop touching it. }
    function TryOutbound(ASlot: Integer; const AReq: TRequest;
      const ARes: TParseResult): Boolean;
    { The outbound call itself is driven by the core; its completion arrives
      through CoreOnOutboundDone. }
    { TLS-AWARE I/O. Every read and write goes through these, which fall back to
      fpRecv/fpSend on a plaintext connection and to session.Read/Write once the
      handshake is done.

      This is the difference between TLS that works and TLS that merely
      negotiates: without it a connection completes a handshake and then sends
      PLAINTEXT, advertising encryption it does not provide. }
    function ConnRecv(ASlot: Integer; ABuf: Pointer; ALen: Integer): Integer;
    function ConnSend(ASlot: Integer; ABuf: Pointer; ALen: Integer): Integer;
    function EnsureConnScope(ASlot: Integer): TServiceScope;
    procedure FinishConnScope(ASlot: Integer);
    { Property accessors for the two handles that live in TRequestState now
      (EXTRACTION STEP 2). They forward, so the public surface is unchanged. }
    function GetOnStage: TStageObserver;
    procedure SetOnStage(const AValue: TStageObserver);
    function GetContainer: TServiceContainer;
    procedure SetContainer(const AValue: TServiceContainer);
    { Accessors for the four dispatch properties, which live on THttpDispatcher
      now (extraction step 3). They forward, so the public surface is unchanged. }
    function GetRouter: TRouter;
    procedure SetRouter(const AValue: TRouter);
    function GetMiddleware: TMiddlewareChain;
    procedure SetMiddleware(const AValue: TMiddlewareChain);
    function GetResponseHandler: TResponseHandler;
    procedure SetResponseHandler(const AValue: TResponseHandler);
    function GetContextHandler: TContextHandler;
    procedure SetContextHandler(const AValue: TContextHandler);
  public
    constructor Create(APort: Integer; AHandler: TRequestHandler);
    { HTTP's per-connection state for a slot. Never nil: the array is allocated
    with the table. }
  function HttpFor(P: PConnection): PConnHttp;
  { The connection record for a slot, from THE CORE's table. There is no second
    table: the core owns it, this unit only reads it. }
  function Conn(ASlot: Integer): PConnection;
  destructor Destroy; override;
    function Listen: Boolean;
    { Take over an ALREADY-BOUND, already-listening descriptor instead of
      creating one. Used by the cluster's shared-fd strategy, where the
      supervisor binds one socket before forking and every worker inherits it.
      The reactor does not own the descriptor; it only watches it. }
    function AdoptListener(AFd: Integer): Boolean;
    procedure Run;
    procedure Stop;

    { CLOSE A LIVE SLOT (the firewall's `close-open` action, decision 18). The
      core's close is the funnel — unwatch, close the fd, HTTP's per-slot
      cleanup, pooled buffers back, slot on the free list — so this is a
      one-line exposure rather than a second close path. Idempotent: a slot
      that is already free is a no-op in the core, so a rule that closes a
      connection that has just gone is harmless.

      MUST BE CALLED ON THE REACTOR THREAD. From a worker, Post it there. }
    procedure CloseSlot(ASlot: Integer);

    { ANSWER A PARKED SLOT. The application's half of TResponse.Await: the
      handler set Await and returned, the connection parked, and this stows the
      outcome and resumes the protocol - which serialises it through its own
      encoder, exactly as an inline response would be framed.

      MUST BE CALLED ON THE REACTOR THREAD. From a worker, Post it there.
      A slot that is not waiting (closed, or already answered) is a silent
      no-op: answering a recycled slot would reply to a connection that never
      asked. }
    procedure ResolveParked(ASlot: Integer; AStatus: Word;
      const ABody: string);

    { RUN THIS ON THE REACTOR THREAD. The async bridge's Post, exposed: safe
      from ANY thread, runs on the next turn, in order. This is how a producer
      that ran on a work-pool thread reports its result back. }
    procedure Post(const AWork: TNotify);
    { Attach the worker's bus. Its fd becomes an external the reactor watches, so
      a delivered event is dispatched by READINESS rather than polled, and its
      deferred queue is pumped once per turn.

      Optional: nil (the default, and the single-process case) costs one
      Assigned test per turn. The reactor does NOT take ownership - the caller
      owns the bus and must free it after Run returns. }
    procedure AttachBus(ABus: TWorkerBus);
    { Attach a LOCAL bus (single-worker mode): no fd, no readiness, just a deferred
      queue pumped once per turn. The same application code then works at
      --workers 1 and --workers N, which the FEATURE requires. }
    procedure AttachLocalBus(ABus: IBus);
    property Bus: IBus read FBus;
    property ConnCount: Integer read FConnCount;
    { The port actually bound. Differs from the requested port when 0 was given,
      in which case the kernel chose one - which is how tests avoid a fixed port. }
    property BoundPort: Integer read FBoundPort;
    { Dual-stack or the IPv4 fallback. Exposed so a test can assert the intended
      path rather than accept whatever happened. }
    property ListenFamily: TListenFamily read FListenFamily;
    property HighWater: Integer read FHighWater;
    property TotalRequests: Int64 read FTotalRequests;
    property Rejected: Int64 read FRejected;
    { Requests whose handler raised and were contained rather than allowed to
      kill the process. Exposed because otherwise the only symptom is a closed
      connection with no explanation. }
    property HandlerFailures: Int64 read FHandlerFailures;
    { Bytes of pooled buffer currently handed out. Properties cannot read
      another object's method directly, so these go through getters. }
    function GetBufferBytes: Int64;
    function GetBufferBlocks: Integer;
    property BufferBytes: Int64 read GetBufferBytes;
    property BufferBlocks: Integer read GetBufferBlocks;
    property OnConn: TConnEvent read FOnConn write FOnConn;
    { ONE CONNECTION CLOSED, WITH ITS SLOT. Same moment as OnConn(False), but it
      names the slot - which an app tracking per-slot state (the cache fill
      gate's waiter registry) needs in order to drop the right waiter. Nil costs
      one Assigned test per close. }
    property OnConnClosed: TConnSlotEvent read FOnConnClosed
      write FOnConnClosed;
    { ONCE PER TURN, after the reactor's own work. For an application sweep -
      the cache's fill gate expires its overdue fills here. Nil costs one
      Assigned test per turn. }
    property OnTurn: TNotify read FOnTurn write FOnTurn;
    { Observe each request's lifecycle. NIL on the default path, so a server that
      does not care pays one Assigned test per transition and no allocation. }
    property OnStage: TStageObserver read GetOnStage write SetOnStage;
    { The route table. NIL keeps the legacy direct-handler dispatch, so this is
      purely additive: an app that does not route is unaffected. When assigned,
      a route hit publishes rsMatched before rsHandling. }
    property Router: TRouter read GetRouter write SetRouter;
    { Middleware around the handler. Set BEFORE Listen: the chain is assembled
      once, and nil leaves the direct dispatch path untouched. }
    property Middleware: TMiddlewareChain read GetMiddleware write SetMiddleware;
    { Drive connections through an IConnectionProtocol instead of the built-in
      HTTP path. Set BEFORE Listen. Nil (the default) leaves every existing
      behaviour untouched, which is what makes this additive. }
    property ProtocolFactory: TProtocolFactory read FProtocolFactory
      write FProtocolFactory;
    { Optional service container. When assigned, each request gets its own scope,
      disposed at completion, and handlers receive it via TRequestContext.
      Nil keeps the no-DI path: no scope is created and nothing allocates. }
    property Container: TServiceContainer read GetContainer write SetContainer;
    { Enable TLS. Set BEFORE Run: credentials are read once at boot.
      A server with TLS enabled and an empty CertPem generates a self-signed pair
      in-process - supported, not a workaround. }
    property TlsEnabled: Boolean read FTlsEnabled write FTlsEnabled;
    property TlsCredentials: TTlsCredentials read FTlsCred write FTlsCred;
    { Set to route blocking work off the reactor thread. NIL means everything
      runs inline, which is the pre-offload behaviour. }
    property Offload: TOffloadHook read FOffload write FOffload;
    { Drive outbound calls without blocking. Consulted before Offload, so a route
      that wants the non-blocking path wins. }
    property Outbound: TOutboundHook read FOutbound write FOutbound;
    { When assigned, takes precedence over the string handler. }
    property ResponseHandler: TResponseHandler read GetResponseHandler
      write SetResponseHandler;
    { When assigned, takes precedence over ResponseHandler and receives the
      request's service scope plus any matched route params. }
    property ContextHandler: TContextHandler read GetContextHandler
      write SetContextHandler;
    { Set to serve static files with sendfile: the body goes from the page cache
      straight to the socket, so the file never enters process memory. }
    property FileHook: TFileHook read FFileHook write FFileHook;
    { Pool threads. Only consulted when Offload is set. }
    property OffloadThreads: Integer read FOffloadThreads write FOffloadThreads;
    { Read offloaded files with O_DIRECT, bypassing the page cache. Set before
      Run. Without it a warm-cache read measures memcpy rather than the disk. }
    property OffloadDirect: Boolean read FOffloadDirect write FOffloadDirect;
    { The scheduler to hand to any future or observable that must resolve ON THE
      REACTOR THREAD. Passing any other scheduler means continuations run on
      whichever thread settled them, mutating reactor state off-thread. }
    function AsyncScheduler: IAsyncScheduler;
    property AsyncBridged: Int64 read GetBridged;
    property WorkCompleted: Int64 read GetWorkCompleted;
    property WorkRefused: Int64 read GetWorkRefused;
    { Absolute GetTickCount64 deadline. 0 means run until Stop. }
    property DeadlineMs: Int64 read FDeadlineMs write FDeadlineMs;
    { How long in-flight requests may take to finish during shutdown. Set before
      Run; a policy, not a protocol constant. }
    property ShutdownDeadlineMs: Integer read FShutdownDeadlineMs
      write FShutdownDeadlineMs;
    property ShutdownPhase: TShutdownPhase read FShutdownPhase;
    { Connections closed with work in flight because the deadline expired. }
    property DrainedWhileActive: Integer read FDrainedWhileActive;
    { How long a TLS handshake may take before the connection is dropped. Set
      before Run; defaults to HandshakeTimeoutMs.

      Also drives the sweep interval, so a test can use hundreds of milliseconds
      and see the reaper act within a second rather than waiting ten. }
    property HandshakeTimeoutMs_: Integer read FHandshakeTimeoutMs
      write SetHandshakeTimeout;
  end;

{ Ask the running reactor to stop, and clear the request.

  Process-wide rather than per-instance because a SIGNAL HANDLER cannot reach an
  object: it needs a plain variable at a known address. The loop checks this once
  per turn, which the 100 ms Wait timeout bounds. }
procedure RequestStop;
procedure ClearStopRequest;

{ Usable size of a connection's write buffer, in bytes.

  UNIT-LEVEL and parameter-driven: it reads no reactor field, which is what the
  extraction's step 0 asks for
  (docs/design/server-http-reactor-extraction-plan.md). When the response
  serialiser moves to src/http, this travels with it.

  WriteCap stores a NEGATIVE value when the buffer was allocated directly
  rather than taken from the pool (a response larger than every pool class).
  Comparing that Integer against a PtrUInt byte count promotes it to a huge
  unsigned value and, under range checking, raises ERangeError - which killed
  the SECOND request on a connection while the first was fine, because the
  first short-circuited on WriteBuf = nil before the comparison ran. }
function WriteCapacity(P: PCoreConnection): PtrUInt;

implementation

var
  { Set from a signal handler, which runs on the reactor thread between bytecode
    instructions. A plain Boolean assignment is the only portable thing to do in
    a handler, and it is checked once per loop turn.

    The reactor owns this rather than the cluster because the reactor is what
    runs the loop: a stop flag the loop never reads is a stop flag that does
    nothing, which is exactly the bug that made SIGTERM hang. }
  GStopRequested: Boolean = False;

{ Ask the running reactor to stop. Safe to call from a signal handler. }
procedure RequestStop;
begin
  GStopRequested := True;
end;

procedure ClearStopRequest;
begin
  GStopRequested := False;
end;

constructor TReactor.Create(APort: Integer; AHandler: TRequestHandler);
var
  I: Integer;
begin
  inherited Create;
  FPort := APort;
  FBoundPort := APort;
  FHandshakeTimeoutMs := HandshakeTimeoutMs;
  FShutdownPhase := spRunning;
  FShutdownDeadlineMs := 5000;
  FShutdownStartedMs := 0;
  FDrainedWhileActive := 0;
  FSweepIntervalMs := 1000;
  FLastSweepMs := 0;
  { THE CORE OWNS THE LOOP: listener, table, free list, pool, multiplexer and
    the accept path. This unit registers hooks and owns HTTP. }
  FCore := TReactorCore.Create(APort);
  FCore.Config.AcceptBacklog := 4096;
  FCore.Config.ReserveFd := True;
  { Without Nagle disabled a small header segment waits for the peer's delayed
    ACK: measured on this codebase at 1,220 rps and 41 ms per request. }
  FCore.Config.TcpNoDelay := True;
  { 250 ms: at worst 4 wakeups a second while descriptors are exhausted, versus
    the 99% CPU busy-spin an immediate resume produced (measured twice). }
  FCore.Config.AcceptRetryMs := 250;
  FCore.OnAccept := CoreOnAccept;
  FCore.OnClose := CoreOnClose;
  FCore.OnReadable := CoreOnReadable;
  FCore.OnWritable := CoreOnWritable;
  FCore.OnTurn := CoreOnTurn;
  FCore.OnRefuse := CoreOnRefuse;
  FCore.OnExternal := CoreOnExternal;
  FCore.OnOutboundDone := CoreOnOutboundDone;
  { DELIBERATELY NOT FCore.ProtocolFactory. Protocols must stay behind this
    unit's TLS step; the core would drive them on raw ciphertext. }
  { -1: no external fd registered. An uninitialised 0 would compare equal to
    external index 0 if anything ever registered one, and dispatch the wrong
    event. Cheap to be explicit. }
  FWorkExtIndex := -1;
  FBridgeExtIndex := -1;
  FConnCount := 0;
  FHighWater := 0;
  FTotalRequests := 0;
  FRejected := 0;
  FHandlerFailures := 0;
  FRunning := False;
  FOffloadThreads := 4;
  FOffloadDirect := False;
  FWorkPool := nil;
  FOffload := nil;
  { Created eagerly: it is the scheduler every handler may need, and it costs one
    object. }
  FBridge := TAsyncBridge.Create;
  { One nil pointer per slot: 80 KB at 10,000 connections, and no subjects at
    all until a request actually arrives. }
  FRequestState := TRequestState.Create(ConnectionCount);
  { The dispatch cascade owns the handler shapes, the middleware chain and the
    response scratch, its 64 KiB arena included. Created here so the four
    properties can be set before Listen, which is where the chain is assembled. }
  FDispatcher := THttpDispatcher.Create(AHandler, FRequestState);
  FDefaultHandler := AHandler;
  SetLength(FProtocols, ConnectionCount);
  SetLength(FHttp, ConnectionCount);
  SetLength(FStreamModes, ConnectionCount);
  SetLength(FStreamProducers, ConnectionCount);
  SetLength(FParkedStatus, ConnectionCount);
  SetLength(FParkedBody, ConnectionCount);
  SetLength(FParkedReady, ConnectionCount);
  for I := 0 to ConnectionCount - 1 do
  begin
    FStreamModes[I] := bmEmpty;
    FStreamProducers[I] := nil;
    FParkedStatus[I] := 0;
    FParkedBody[I] := '';
    FParkedReady[I] := False;
  end;
  for I := 0 to ConnectionCount - 1 do
    FProtocols[I] := nil;
  FTlsEnabled := False;
end;

destructor TReactor.Destroy;
var
  I: Integer;
begin
  if FWorkPool <> nil then
    FWorkPool.Free;
  FBridge.Free;
  { Dropping the interface reference frees the host. Its back-pointer to this
    reactor is a plain field, so there is no cycle to leak. }
  FHost := nil;
  for I := 0 to ConnectionCount - 1 do
    if Conn(I)^.State <> csFree then
    begin
      if Conn(I)^.ReadBuf <> nil then
        FCore.Pool.Release(Conn(I)^.ReadBuf, Conn(I)^.ReadCap);
      if Conn(I)^.WriteBuf <> nil then
      begin
        { A NEGATIVE capacity means a direct allocation (a large response, or a
          protocol's output); anything else came from a pool class. }
        if Conn(I)^.WriteCap < 0 then
          FreeMem(Conn(I)^.WriteBuf)
        else
          FCore.Pool.Release(Conn(I)^.WriteBuf, Conn(I)^.WriteCap);
      end;
      fpClose(Conn(I)^.Fd);
      { CLEAR THE POINTERS. FCore.Free below walks the same table and calls its
        own ReleaseSlot, which returns any non-nil buffer to the pool again. Two
        releases of one block push the same address onto a free list twice, and
        the next two Acquires hand out the SAME memory to two connections - silent
        cross-connection corruption, not a crash. Clearing here is what makes the
        two passes independent. The leak gate cannot see this one: nothing is
        lost, it is double-freed. }
      Conn(I)^.ReadBuf := nil;
      Conn(I)^.WriteBuf := nil;
      Conn(I)^.ReadCap := 0;
      Conn(I)^.WriteCap := 0;
    end;
  { The listener and the EMFILE reserve belong to the core, which closes them in
    its own destructor. Closing them here would be a double close. }
  { PROTOCOLS FIRST, before the request state they ADOPT is freed. Since Phase
    2c a protocol's dispatcher and request state are the reactor's own (handed
    over by ApplyDispatch), so OnClosed - which calls FinishLifecycle - runs
    against FRequestState. Freeing it first was a use-after-free, which the
    range checker caught as ERangeError inside HttpRequestState.
    ReleaseSlot releases protocols on an ordinary close, but Destroy may run
    with connections still active - the leak gate caught exactly that: one
    protocol per unclosed connection, holding its own arena. Dropping the
    reference is what frees it, since this array owns it. }
  if FProtocols <> nil then
    for I := 0 to High(FProtocols) do
      if FProtocols[I] <> nil then
      begin
        FProtocols[I].OnClosed;
        FProtocols[I] := nil;
      end;
  { Lifecycles and scopes have their own backstops: TRequestState.Destroy
    finishes and disposes whatever a slot never closed. }
  FRequestState.Free;
  { The dispatcher owns the response scratch, and its destructor releases the
    last response's heap body - the same backstop this unit used to carry. }
  FDispatcher.Free;
  { The core owns the multiplexer, the pool, the listener and the table, so it
    frees them. LAST, after the per-slot interface arrays above are cleared, so a
    protocol's OnClosed never runs against a destroyed core. }
  FCore.Free;
  inherited;
end;

function TReactor.Listen: Boolean;
var
  Err: string;
  Fam: TListenFamily;
  Bound: Word;
begin
  Result := False;

  { DUAL-STACK, through the shared helper. The listener binds :: with V6ONLY
    off so it accepts IPv4 and IPv6 alike, and falls back to IPv4-only rather
    than refusing to start when IPv6 is unavailable. See NetListen for why the
    explicit V6ONLY matters: macOS defaults it the other way. }
  { BACKLOG 4096, not 1024. The accept queue is what absorbs a BURST: connections
    the kernel has completed but the reactor has not accepted yet. At 1024, a
    10,000-connection burst overflows it in the first tens of milliseconds and the
    kernel drops SYNs - which the client sees as a reset or a stall, and which
    looks exactly like a server that cannot cope even when it is only 70% busy.

    The kernel CLAMPS this to net.core.somaxconn (4096 here), so asking for more is
    pointless and asking for less is a self-inflicted limit. }
  { THE BIND IS THE CORE'S. It owns the listener and the multiplexer now, so it
    does the dual-stack bind, the set-non-blocking, the watch and the EMFILE
    reserve. The backlog is a policy, set through Config in the constructor.

    What stays here is HTTP's: the middleware chain and the TLS credentials,
    both of which are built once at boot rather than per request. }
  if not FCore.Listen then
  begin
    { The core cannot log - src/net is index 2 and src/log is index 5 - so it
      hands the reason up and this layer logs it once, with a level. }
    TLog.Error('bind failed', [LogField('port', IntToStr(FPort)),
      LogField('reason', FCore.LastError)]);
    Exit;
  end;
  FListenFamily := FCore.ListenFamily;
  FBoundPort := FCore.BoundPort;

  { BUILD THE MIDDLEWARE CHAIN ONCE, on the dispatcher. With no chain
    registered its call is nil and dispatch is a direct call, so the default
    path pays one Assigned test and nothing else. }
  FDispatcher.BuildChain;

  { SELF-SIGNED GENERATION, ONCE AT BOOT.

    Here rather than in StartTls because a 2048-bit key generation costs ~450 ms:
    doing it per connection would add half a second to every first request, and
    doing it lazily on first accept would stall the reactor thread it runs on. Boot
    is the only place where the cost is paid once and nobody is waiting.

    Generating here also turns a HARD FAILURE into a working server: previously
    enabling TLS with no certificate raised at Start and every connection died, so
    "just turn on TLS" - the common case for a developer - produced a server that
    accepted sockets and refused them all.

    An operator-supplied certificate always wins; this only fills a gap. }
  { A REACTOR IS A SERVER, always. Forcing the role here rather than trusting the
    caller fixes a bug whose symptom pointed nowhere near its cause: TTlsRole is
    (trClient, trServer), so Default(TTlsCredentials).Role is trClient. A reactor
    built with TlsEnabled := True and credentials left at their zero value ran a
    CLIENT session on an accepted socket and answered a TLS ClientHello with one
    of its own - "unexpected message" from curl AND from our own client, which
    looks exactly like a broken handshake or a bad certificate and is neither.
    ServerSettings already sets trServer, so only the direct construction path was
    affected; making it unconditional removes the distinction. }
  if FTlsEnabled then
    FTlsCred.Role := trServer;

  if FTlsEnabled and (FTlsCred.CertPem = '') then
  begin
    if not GenerateLocalhostCert(FGeneratedCert, Err) then
    begin
      TLog.Error('TLS: could not generate a self-signed certificate',
        [LogField('reason', Err)]);
      Exit;
    end;
    FTlsCred.CertPem := FGeneratedCert.CertPem;
    FTlsCred.KeyPem := FGeneratedCert.KeyPem;
    TLog.Warn('TLS: generated an EPHEMERAL self-signed certificate for '
      + 'localhost. It is not authenticated by anybody and changes on every '
      + 'restart - supply --tls-cert for anything a client must pin.');
  end;

  Result := True;
end;

function TReactor.AdoptListener(AFd: Integer): Boolean;
begin
  { The supervisor already bound and listened. Do not bind again: with N workers
    inheriting ONE descriptor, a second bind would fail (and, with SO_REUSEPORT,
    would create N separate listeners - the strategy we did NOT choose here).

    The core adopts it, so the listener and the reserve fd live in one place. }
  Result := FCore.AdoptListener(AFd);
  if not Result then
    Exit;
  FListenFamily := FCore.ListenFamily;
  FBoundPort := FCore.BoundPort;
end;

procedure TReactor.ResolveParked(ASlot: Integer; AStatus: Word;
  const ABody: string);
var
  P: PConnection;
begin
  { THE APPLICATION'S ANSWER to TResponse.Await. Stow the outcome where
    TakeParked will find it and let OnResume serialise it - the same two steps
    DrainWork takes for a work-pool outcome, and for the same reason: the
    response must be framed by the protocol's ONE serialiser, not built here.

    A slot that is not WAITING is a silent no-op. It may have closed (and been
    recycled by a new connection), or it may have been answered already;
    replying in either case would answer a connection that never asked. }
  if (ASlot < 0) or (ASlot >= ConnectionCount) then
    Exit;
  P := Conn(ASlot);
  if (P = nil) or (P^.State <> ccWaiting) then
    Exit;
  if FProtocols[ASlot] = nil then
    Exit;
  FParkedStatus[ASlot] := AStatus;
  FParkedBody[ASlot] := ABody;
  FParkedReady[ASlot] := True;
  ResumeProtocol(ASlot);
end;

procedure TReactor.Post(const AWork: TNotify);
begin
  { SAFE FROM ANY THREAD. The bridge swaps its queue under a lock and drains it
    on the reactor at the start of the next turn, so a producer that ran on a
    work-pool thread can report its result without touching reactor state. }
  FBridge.Post(AWork);
end;

procedure TReactor.Stop;
begin
  { Idempotent by construction: the phase only moves forward, so a second
    SIGTERM (or a test calling Stop three times) changes nothing. }
  if FShutdownPhase <> spRunning then
    Exit;
  FShutdownPhase := spDraining;
  FShutdownStartedMs := Int64(GetTickCount64);
  { NOTHING ELSE HAPPENS HERE, and that is deliberate.

    Stop is called from a SIGNAL HANDLER and from other threads. Closing the
    listener here - which an earlier version did - is a data race: the reactor
    thread may be inside epoll_wait or AcceptAll, holding that fd in the event
    array it is walking. Closing the same fd concurrent with AcceptAll(2) is not
    "occasionally wrong", it is undefined: the fd can be reused by another
    accept, and the reactor then watches a descriptor it does not own.

    The symptom was intermittent and would have been miserable to diagnose from
    a bug report: 1 run in 5 hung, with no output. Found by repeating the leak
    gate five times.

    The listener is closed by the LOOP, on the reactor thread, the first turn it
    sees spDraining - which is the same rule the rest of this reactor follows:
    every reactor mutation happens on one thread. }
  { FRunning stays True: the loop must keep turning to finish what is in
    flight. Run exits on the phase, not on this flag. }
end;

procedure TReactor.SetHandshakeTimeout(AValue: Integer);
begin
  FHandshakeTimeoutMs := AValue;
  { The sweep must be able to observe a sub-second timeout; a fixed 1 s interval
    would make a 200 ms test take several seconds and look flaky. Bounded below
    so a pathological value cannot turn the sweep into a per-turn scan. }
  if AValue < 50 then
    FSweepIntervalMs := 50
  else if AValue > 1000 then
    FSweepIntervalMs := 1000
  else
    FSweepIntervalMs := AValue;
end;

procedure TReactor.DriveProtocolWritable(ASlot: Integer);
var
  P: PConnection;
  Sent: Integer;
  OutSlice: TSlice;
  Action: TProtocolAction;
  Tries: Integer;
begin
  P := Conn(ASlot);

  { Flush what is queued. }
  while P^.WriteLen > 0 do
  begin
    Sent := ConnSend(ASlot, P^.WriteBuf, P^.WriteLen);
    if Sent < 0 then
      Exit;   { would-block: come back on the next writable event }
    if Sent = 0 then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
    if Sent < P^.WriteLen then
      Move((P^.WriteBuf + Sent)^, P^.WriteBuf^, P^.WriteLen - Sent);
    Dec(P^.WriteLen, Sent);
  end;

  { The buffer is drained, so ask the protocol for more. This is what makes a
    protocol able to answer more than once per connection.

    A BOUNDED PULL LOOP, for the same reason as in ApplyProtocolAction: a
    direct send puts bytes on the wire in this turn and no writable event
    follows, so without looping a streamed body's next chunk would wait for a
    readable event that may never come. The cap keeps a chatty producer from
    monopolising the loop; anything left re-arms write interest. }
  Tries := 0;
  repeat
    OutSlice := FProtocols[ASlot].TakeOutput;
    if OutSlice.Len = 0 then
    begin
      { NOTHING TO SEND AND THE PRODUCER HAS NOTHING YET: park instead of
        re-arming read interest for an event that may never come. }
      if StreamIsStalled(ASlot) then
      begin
        P^.State := csWaiting;
        FCore.Unwatch(P);
        Exit;
      end;
      Break;
    end;
    if not SendOrQueue(ASlot, OutSlice, False) then
    begin
      if P^.State = csFree then
        Exit;
      { Stay in csWriting and keep write interest armed for the next flush. }
      P^.State := csWriting;
      FCore.WantWrite(P);
      Exit;
    end;
    Inc(Tries);
  until Tries >= 16;

  { THE CAP MEANS "MORE MAY BE PENDING", NOT "DONE". A 1 MiB file is 64 chunks
    of 16 KiB, and without re-arming write interest here the connection dropped
    back to READ interest with most of the body unsent - and no readable event
    ever comes. Measured as /static 1 MiB answering 200 and then hanging after
    245,760 of 1,048,576 bytes (head + 15 chunks: exactly the cap). }
  if Tries >= 16 then
  begin
    P^.State := csWriting;
    FCore.WantWrite(P);
    Exit;
  end;

  { CLOSE AFTER THE LAST BYTE IS FLUSHED. QueueProtocolOutput records the
    protocol's paClose decision in CloseAfterWrite, and without this check the
    connection would flush a "Connection: close" response and stay open for the
    next request the client never sends - an idle socket held until the reaper
    found it. The built-in path has the same check in OnWritable. }
  if HttpFor(P)^.CloseAfterWrite then
  begin
    CloseConnection(ASlot);
    Exit;
  end;

  { A PIPELINED REQUEST MAY ALREADY BE BUFFERED IN THE PROTOCOL. After the
    first response is flushed there may be a second complete request sitting in
    the protocol's own buffer, and no further readable event will arrive for
    bytes that were already read - so without this drain the second request sat
    there forever. Measured as one lifecycle for two pipelined requests.

    OnData with an EMPTY slice is the drain the seam's contract already
    promises ("may be called with no new bytes arriving"). paContinue means the
    protocol consumed what it had and wants more; anything else is a real
    action, which ApplyProtocolAction handles exactly as the read path does. }
  Action := FProtocols[ASlot].OnData(SliceEmpty);
  if Action <> paContinue then
  begin
    HttpFor(P)^.RequestStartMs := 0;
    ApplyProtocolAction(ASlot, Action);
    Exit;
  end;

  { Nothing left: back to reading. Re-arm read interest, which is what the
    protocol path needs after every flush. }
  P^.State := csReading;
  FCore.WantRead(P);
end;

procedure TReactor.SwapProtocol(ASlot: Integer; const AOldOutput: TSlice);
var
  P: PConnection;
  Next: IConnectionProtocol;
  NewOutput: TSlice;
begin
  P := Conn(ASlot);

  { The old protocol's parting output - a 101 response, for WebSocket. Queued
    through the write buffer so it is flushed before anything the replacement
    produces. }
  if AOldOutput.Len > 0 then
  begin
    if not QueueProtocolOutput(ASlot, AOldOutput, False) then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
  end;

  { THE SWAP. TakeUpgrade already released the old protocol's reference, so the
    assignment below is the only owner; assigning over it frees the old one. }
  Next := FProtocols[ASlot].TakeUpgrade;
  FProtocols[ASlot].OnClosed;
  FProtocols[ASlot] := Next;

  if FProtocols[ASlot] = nil then
  begin
    { An upgrade with no replacement is a protocol that finished. Closing is
      correct; swapping in nil would crash on the next byte. }
    CloseConnection(ASlot);
    Exit;
  end;

  { The replacement may have output ready immediately - a greeting frame, for
    instance.

    DO NOT TAKE IT YET WHEN THE OLD OUTPUT IS STILL QUEUED. An earlier version
    called TakeOutput here and then returned without queueing it, which consumed
    the replacement's first frame and dropped it: the client saw the 101 and then
    nothing. TakeOutput is one-shot, so calling it "to see if there is anything"
    is destructive.

    With old output pending, DriveProtocolWritable asks on the next writable turn
    - after flushing - which is the right moment anyway. }
  if AOldOutput.Len = 0 then
  begin
    NewOutput := FProtocols[ASlot].TakeOutput;
    if NewOutput.Len > 0 then
    begin
      if not QueueProtocolOutput(ASlot, NewOutput, False) then
      begin
        CloseConnection(ASlot);
        Exit;
      end;
    end;
  end;

  P^.State := csWriting;
  FCore.WantWrite(P);

  { KNOWN GAP, stated rather than hidden: bytes that arrived in the SAME read as
    the upgrade request are held by the OLD protocol and are lost when it is
    freed. The seam has no "hand your unread bytes over" method, so a client
    that pipelines its first frame behind the upgrade request has that frame
    dropped. Real clients wait for the 101, so it is not hit in practice - but
    it is a seam defect, and the fix belongs on IConnectionProtocol, not here. }
end;

procedure TReactor.DriveProtocol(ASlot: Integer);
var
  P: PConnection;
  N: Integer;
  Action: TProtocolAction;
  OutSlice: TSlice;
  Buf: array[0..16383] of Byte;
begin
  P := Conn(ASlot);
  if FProtocols[ASlot] = nil then
    Exit;

  N := ConnRecv(ASlot, @Buf[0], SizeOf(Buf));
  if N = 0 then
  begin
    { EOF: the peer is gone. }
    CloseConnection(ASlot);
    Exit;
  end;
  if N < 0 then
    Exit;   { would-block; the next readable event continues }

  { THE TWO CLOCKS, on the protocol path too. SweepTimeouts reads them for
    every connection, and until now only the built-in read path set them - so a
    protocol-only server (which Phase 3 makes every server) would have had an
    idle reaper and a slowloris guard that never fired. LastActiveMs is when
    bytes last arrived; RequestStartMs is when the FIRST byte of the current
    request arrived and is cleared once the request is answered. }
  HttpFor(P)^.LastActiveMs := Int64(GetTickCount64);
  if HttpFor(P)^.RequestStartMs = 0 then
    HttpFor(P)^.RequestStartMs := HttpFor(P)^.LastActiveMs;

  Action := FProtocols[ASlot].OnData(SliceOf(@Buf[0], PtrUInt(N)));

  { The request is answered (or handed off): the slowloris clock stops until
    the next request's first byte. paContinue means the request is STILL
    ARRIVING, which is exactly the client the header budget exists to catch. }
  if Action <> paContinue then
    HttpFor(P)^.RequestStartMs := 0;

  ApplyProtocolAction(ASlot, Action);
end;

procedure TReactor.ApplyProtocolAction(ASlot: Integer;
  const AAction: TProtocolAction);
var
  P: PConnection;
  OutSlice: TSlice;
  Tries: Integer;
  Act: TProtocolAction;
begin
  P := Conn(ASlot);
  Act := AAction;

  { THE UPGRADE MUST BE HANDLED BEFORE THE GENERIC OUTPUT PATH.

    This is a bug I introduced and the socket test caught: taking output first
    and returning meant paUpgrade - which by definition also produces output, the
    101 response - never reached the swap. The client received "switching" and
    then sat on a connection still driven by the OLD protocol.

    Order here: queue the old protocol's output, swap, then queue the new
    protocol's output. Both have to reach the socket, in that order. }
  if Act = paUpgrade then
  begin
    OutSlice := FProtocols[ASlot].TakeOutput;
    SwapProtocol(ASlot, OutSlice);
    Exit;
  end;

  { OUTPUT, THEN DRAIN - in one bounded loop, because a DIRECT SEND arms no
    write interest. Two things that used to happen on a later writable event
    have to happen here instead:

      - a STREAMED body's next chunk is pulled (nothing will come back for it);
      - a PIPELINED request already buffered in the protocol is dispatched
        (no readable event arrives for bytes already read). Measured as one
        lifecycle for two pipelined requests when the drain was left in
        DriveProtocolWritable alone.

    The cap stops a chatty producer from monopolising the loop; what is left
    re-arms write interest and the next event continues it. }
  Tries := 0;
  while True do
  begin
    while Tries < 16 do
    begin
      OutSlice := FProtocols[ASlot].TakeOutput;
      if OutSlice.Len = 0 then
      begin
        if StreamIsStalled(ASlot) then
        begin
          P^.State := csWaiting;
          FCore.Unwatch(P);
          Exit;
        end;
        Break;
      end;
      if not SendOrQueue(ASlot, OutSlice, Act = paClose) then
      begin
        if P^.State = csFree then
          Exit;
        P^.State := csWriting;
        FCore.WantWrite(P);
        Exit;
      end;
      Inc(Tries);
    end;

    { THE CAP MEANS "MORE MAY BE PENDING", NOT "DONE". Falling through with
      bytes still to send would drop the connection to READ interest and wait
      for an event that never comes - the same defect as in
      DriveProtocolWritable. }
    if Tries >= 16 then
    begin
      P^.State := csWriting;
      FCore.WantWrite(P);
      Exit;
    end;

    if Act = paClose then
      Break;

    { A PARKED PROTOCOL HAS NOTHING MORE TO SAY: asking it again returns
      paContinue (its input is empty) and would overwrite the park, so the
      csWaiting arm below never runs and the connection stays watched with a
      parked protocol - the resume then finds it in the wrong state. The
      offload path hid this because its host set csWaiting itself; a handler
      that awaits has no host to do that for it. }
    if Act = paPark then
      Break;

    { Nothing more to send: drain what the protocol already has buffered. }
    Act := FProtocols[ASlot].OnData(SliceEmpty);
    if Act = paUpgrade then
    begin
      OutSlice := FProtocols[ASlot].TakeOutput;
      SwapProtocol(ASlot, OutSlice);
      Exit;
    end;
    if Act = paContinue then
      Break;
    HttpFor(P)^.RequestStartMs := 0;
  end;

  { Everything that could be sent has been, or the connection is done. }
  case Act of
    paClose:
      CloseConnection(ASlot);
    paPark:
      begin
        { Parked on a worker, an upstream call or a file: the reactor owns that
          completion, so it stops watching the socket until it wakes. }
        P^.State := csWaiting;
        FCore.Unwatch(P);
      end;
    paUpgrade, paContinue, paRespond:
      ;
  end;
end;

procedure TReactor.ResumeProtocol(ASlot: Integer);
var
  P: PConnection;
  R: IResumableProtocol;
  Action: TProtocolAction;
  OutSlice: TSlice;
begin
  P := Conn(ASlot);
  if (P = nil) or (P^.State = csFree) then
    Exit;
  if FProtocols[ASlot] = nil then
    Exit;

  { A PROTOCOL THAT NEVER PARKS has no resume entry point and nothing to say:
    the parked result belongs to a protocol that asked for the park. }
  if not Supports(FProtocols[ASlot], IResumableProtocol, R) then
    Exit;

  Action := R.OnResume;

  { A RESUMED PROTOCOL MAY UPGRADE OR CLOSE. The same order as DriveProtocol:
    the upgrade is completed before the generic output path, because paUpgrade
    also produces output (the response) and taking output first would consume it
    and never reach the swap. }
  if Action = paUpgrade then
  begin
    OutSlice := FProtocols[ASlot].TakeOutput;
    SwapProtocol(ASlot, OutSlice);
    Exit;
  end;

  { Output first, whatever the action: a protocol that answers and then closes
    must have its answer flushed before the fd goes. }
  OutSlice := FProtocols[ASlot].TakeOutput;
  if OutSlice.Len > 0 then
  begin
    if not QueueProtocolOutput(ASlot, OutSlice, Action = paClose) then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
    P^.State := csWriting;
    FCore.WantWrite(P);
    Exit;
  end;

  case Action of
    paClose:
      CloseConnection(ASlot);
    paPark:
      begin
        { It parked AGAIN - a streamed body that is not ready yet, for instance.
          Stay unwatched until whatever it waits for completes. }
        P^.State := csWaiting;
        FCore.Unwatch(P);
      end;
    paUpgrade, paContinue, paRespond:
      begin
        { Nothing more to say right now, and the connection was parked mid-
          request: re-arm the READ so the next pipelined request is served. }
        P^.State := csReading;
        FCore.WantRead(P);
      end;
  end;
end;

procedure TReactor.SweepTimeouts;
var
  I: Integer;
  Now64: Int64;
  P: PConnection;
  Probe: ITlsHandshakeProbe;
begin
  Now64 := Int64(GetTickCount64);
  for I := 0 to ConnectionCount - 1 do
  begin
    P := Conn(I);
    if P^.State = csFree then
      Continue;
    { Never reap mid-write: an in-flight response must be flushed. }
    if P^.State <> csReading then
      Continue;

    { TLS HANDSHAKE DEADLINE. Checked FIRST, because a connection mid-handshake
      has not started a request: RequestStartMs is still 0, so the slowloris
      guard below cannot see it, and DriveTls keeps refreshing LastActiveMs so
      the idle reaper cannot either. Without this the connection is immortal,
      holding a descriptor and the session's buffers.

      HandshakeDeadlineMs is 0 for a plaintext connection and is cleared when the
      handshake completes, so this is one comparison on a path that is already
      walking every slot.

      WHETHER A HANDSHAKE IS IN FLIGHT IS THE WRAPPER'S ANSWER, not a field on
      the connection: the TLS decorator owns the state machine now, and an
      interface-to-class cast is not legal Pascal. One Supports per slot per
      sweep. }
    if (HttpFor(P)^.HandshakeDeadlineMs <> 0) and
       Supports(FProtocols[I], ITlsHandshakeProbe, Probe) and
       Probe.HandshakePending and
       (Now64 - HttpFor(P)^.HandshakeDeadlineMs > FHandshakeTimeoutMs) then
    begin
      CloseConnection(I);
      Continue;
    end;

    { Slowloris guard: a request that has STARTED but not completed within the
      header budget is dropped, however slowly it trickles. }
    if (HttpFor(P)^.RequestStartMs <> 0) and
       (Now64 - HttpFor(P)^.RequestStartMs > HeaderTimeoutMs) then
    begin
      CloseConnection(I);
      Continue;
    end;

    { Keep-alive idle reaper. }
    if Now64 - HttpFor(P)^.LastActiveMs > IdleTimeoutMs then
      CloseConnection(I);
  end;
end;

function TReactor.GetBufferBytes: Int64;
begin
  Result := FCore.Pool.Outstanding;
end;

function TReactor.AsyncScheduler: IAsyncScheduler;
begin
  Result := FBridge.Scheduler;
end;

function TReactor.GetBridged: Int64;
begin
  Result := FBridge.Drains;
end;

function TReactor.GetWorkCompleted: Int64;
begin
  if FWorkPool = nil then
    Result := 0
  else
    Result := FWorkPool.Completed;
end;

function TReactor.GetWorkRefused: Int64;
begin
  if FWorkPool = nil then
    Result := 0
  else
    Result := FWorkPool.Refused;
end;

procedure TReactor.DrainWork;
var
  Outcome: TWorkOutcome;
  P: PConnection;
begin
  if FWorkPool = nil then
    Exit;
  { Clear the eventfd first: it is level-triggered, so a completion that arrives
    while we are draining must re-arm it, and reading before draining achieves
    that. }
  FWorkPool.DrainWake;

  while FWorkPool.Take(Outcome) do
  begin
    { The slot may have been closed while the work was in flight (client gone,
      or the idle sweep reaped it). Answering a freed slot would corrupt
      whatever connection now owns it. }
    if (Outcome.Slot < 0) or (Outcome.Slot >= ConnectionCount) then
      Continue;
    P := Conn(Outcome.Slot);
    if P^.State <> csWaiting then
      Continue;

    { A PARKED PROTOCOL ANSWERS THROUGH ITSELF. Stow the outcome where the
      protocol's TakeParked will find it and let OnResume serialise it, so the
      response is framed by the ONE serialiser - building it here would bypass
      the protocol's sink and lose its framing entirely. }
    if FProtocols[Outcome.Slot] <> nil then
    begin
      FParkedStatus[Outcome.Slot] := Outcome.Status;
      FParkedBody[Outcome.Slot] := Outcome.Body;
      FParkedReady[Outcome.Slot] := True;
      ResumeProtocol(Outcome.Slot);
      Continue;
    end;

    { Only now is the lifecycle certainly the one that submitted this work: a
      slot in csWaiting cannot have begun a new request, because ServeRequests is
      not called while waiting. Advancing before the state guard would publish a
      stage onto a recycled slot's lifecycle. }
    if BuildResponse(Outcome.Slot, Outcome.Status, Outcome.Body, True) then
    begin
      AdvanceStage(Outcome.Slot, rsResponded);
      P^.State := csWriting;
      FCore.WantWrite(P);
    end
    else
    begin
      { The derived body did not fit the write buffer. Close rather than send a
        truncated response that lies about its Content-Length. }
      CloseConnection(Outcome.Slot);
    end;
  end;
end;

function TReactor.GetBufferBlocks: Integer;
begin
  Result := FCore.Pool.BlocksLive;
end;

function TReactor.StreamIsStalled(ASlot: Integer): Boolean;
var
  Probe: IStreamStallProbe;
begin
  { A PROTOCOL THAT NEVER STREAMS pays one Supports and answers False. The
    probe exists because TakeOutput returns a SLICE, so there is no room in it
    for an action saying "park me" - this is the channel a bsNotReady producer
    has. }
  Result := False;
  if (ASlot < 0) or (ASlot >= ConnectionCount) then
    Exit;
  if FProtocols[ASlot] = nil then
    Exit;
  if Supports(FProtocols[ASlot], IStreamStallProbe, Probe) then
    Result := Probe.StreamStalled;
end;

procedure TReactor.ResetResponseState(ASlot: Integer; P: PConnection);
begin
  { EXTRACTION STEP 1: the connection/HTTP-state half is in HttpRespond. The
    per-slot stream arrays are the reactor's, so they are cleared here. }
  Wirthy.HttpRespond.ResetResponseState(P, HttpFor(P));
  FStreamProducers[ASlot] := nil;
  FStreamModes[ASlot] := bmEmpty;
end;

function TReactor.EnsureLifecycle(ASlot: Integer): TLifecycle;
begin
  Result := FRequestState.EnsureLifecycle(ASlot);
end;

procedure TReactor.AdvanceStage(ASlot: Integer; const AStage: TRequestStage);
begin
  FRequestState.AdvanceStage(ASlot, AStage);
end;

procedure TReactor.FinishLifecycle(ASlot: Integer);
begin
  FRequestState.FinishLifecycle(ASlot);
end;

{ Create the request's service scope if a container is configured.

  Nil when it is not: an app that uses no DI must pay nothing, the same rule
  EnsureLifecycle follows for the observer. The scope is per SLOT because a slot
  is reused by many connections and a scope serves exactly one request. }
{ Begin TLS on a freshly accepted connection.

  Does NOT handshake here: it creates the session and arms read interest. The
  handshake advances one step per readiness event in DriveTls, because a blocking
  handshake on a non-blocking fd is a CPU spin (see NetTls). }
{ The outbound call is driven by the core from here on; the reactor only supplies
  the hook that creates it. }
function TReactor.TryOutbound(ASlot: Integer; const AReq: TRequest;
  const ARes: TParseResult): Boolean;
var
  Call: IOutboundCall;
  Idx: Integer;
  P: PConnection;
  Start, Left: Integer;
begin
  Result := False;
  if not Assigned(FOutbound) then
    Exit;

  Call := nil;
  if not FOutbound(AReq, Call) then
    Exit;
  if Call = nil then
    Exit;

  { Consume the request NOW, exactly as the offload path does: the answer comes
    back later and must not be re-parsed when the next bytes arrive. }
  P := Conn(ASlot);
  Start := Integer(ARes.Consumed);
  Left := P^.ReadLen - Start;
  if Left > 0 then
    Move((P^.ReadBuf + Start)^, P^.ReadBuf^, Left);
  P^.ReadLen := Left;
  HttpFor(P)^.RequestStartMs := 0;

  { THE CORE DRIVES IT. SubmitOutbound claims an outbound slot, parks the
    connection in ccWaiting, un-watches the inbound socket, steps the call once
    so it has a descriptor, and arms that descriptor. All of that used to be
    hand-rolled here - and the hand-rolled version shipped a bug where a
    freshly created call had no socket yet, so nothing was watched and the client
    hung until it timed out. The core's version does the Step first.

    False means the outbound table is full: fail closed with 503 rather than
    growing, because an unbounded queue of pending upstream calls is an OOM with
    a nicer name. }
  if not FCore.SubmitOutbound(ASlot, Call) then
  begin
    P^.WaitingOutbound := False;
    if BuildResponse(ASlot, Status503ServiceUnavailable,
      'Service Unavailable' + #10, False) then
    begin
      AdvanceStage(ASlot, rsResponded);
      P^.State := csWriting;
      FCore.WantWrite(P);
    end
    else
      FCore.Close(ASlot);
  end;
  Result := True;
end;


{ ---- the protocol host ----------------------------------------------------

  The loop's machinery, reached through IProtocolHost. Each method is a LIFT of
  what ServeRequests already did inline, so the behaviour is unchanged while the
  caller becomes a protocol instead of the built-in path. }

function TReactorHost.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
var
  P: PConnection;
begin
  Result := False;
  if (Reactor = nil) or (Reactor.FWorkPool = nil) then
    Exit;
  P := Reactor.Conn(ASlot);
  if P = nil then
    Exit;
  if not Reactor.FWorkPool.Submit(ASlot, APath, ABusyMs) then
    Exit;
  { csWaiting is what tells the sweep and OnReadable to leave this connection
    alone until DrainWork has the outcome. }
  P^.State := csWaiting;
  Result := True;
end;

function TReactorHost.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
var
  P: PConnection;
begin
  Result := False;
  if (Reactor = nil) or (ACall = nil) then
    Exit;
  P := Reactor.Conn(ASlot);
  if P = nil then
    Exit;
  { The core claims an outbound slot, parks the connection, steps the call once
    and arms its descriptor. False means the outbound table is full. }
  if not Reactor.FCore.SubmitOutbound(ASlot, ACall) then
  begin
    P^.WaitingOutbound := False;
    Exit;
  end;
  Result := True;
end;

function TReactorHost.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  { ONE TAKE PER PARK. The flag is cleared here so a second OnResume cannot
    answer the same parked request twice - the reactor would then have sent two
    responses for one request on a keep-alive connection. }
  AStatus := 0;
  ABody := '';
  Result := False;
  if Reactor = nil then
    Exit;
  if (ASlot < 0) or (ASlot >= ConnectionCount) then
    Exit;
  if not Reactor.FParkedReady[ASlot] then
    Exit;
  Reactor.FParkedReady[ASlot] := False;
  AStatus := Reactor.FParkedStatus[ASlot];
  ABody := Reactor.FParkedBody[ASlot];
  Reactor.FParkedBody[ASlot] := '';
  Result := True;
end;

procedure TReactorHost.CountRequest(ASlot: Integer; ARejected: Boolean);
var
  P: PConnection;
begin
  if Reactor = nil then
    Exit;
  if ARejected then
  begin
    { A rejected request is counted and NOT served: it never reached a handler,
      so only the rejection counter moves. }
    Inc(Reactor.FRejected);
    Exit;
  end;
  Inc(Reactor.FTotalRequests);
  P := Reactor.Conn(ASlot);
  if P <> nil then
    Inc(Reactor.HttpFor(P)^.RequestsServed);
end;

procedure TReactorHost.NoteHandlerFailure;
begin
  { The protocol already contained the exception - one connection's handler must
    not take the process down. The COUNT is the loop's, because that is where an
    operator (and the test suite) reads it. }
  if Reactor <> nil then
    Inc(Reactor.FHandlerFailures);
end;



{ The only place a connection's bytes are read.

  Plaintext takes the direct path and costs one comparison. Under TLS the session
  owns the framing, so there is no raw socket access at all once it is ready.

  Returns the same shape as fpRecv: >0 bytes, 0 on clean EOF, -1 on would-block
  or error, with fpgeterrno set so the caller's existing branches still work. }
function TReactor.GetOnStage: TStageObserver;
begin
  Result := FRequestState.Observer;
end;

procedure TReactor.SetOnStage(const AValue: TStageObserver);
begin
  FRequestState.Observer := AValue;
end;

function TReactor.GetContainer: TServiceContainer;
begin
  Result := FRequestState.Container;
end;

procedure TReactor.SetContainer(const AValue: TServiceContainer);
begin
  FRequestState.Container := AValue;
end;

{ The four dispatch properties forward to the dispatcher (extraction step 3).
  The public surface of this class is unchanged by the extraction. }

function TReactor.GetRouter: TRouter;
begin
  Result := FDispatcher.Router;
end;

procedure TReactor.SetRouter(const AValue: TRouter);
begin
  FDispatcher.Router := AValue;
end;

function TReactor.GetMiddleware: TMiddlewareChain;
begin
  Result := FDispatcher.Middleware;
end;

procedure TReactor.SetMiddleware(const AValue: TMiddlewareChain);
begin
  FDispatcher.Middleware := AValue;
end;

function TReactor.GetResponseHandler: TResponseHandler;
begin
  Result := FDispatcher.ResponseHandler;
end;

procedure TReactor.SetResponseHandler(const AValue: TResponseHandler);
begin
  FDispatcher.ResponseHandler := AValue;
end;

function TReactor.GetContextHandler: TContextHandler;
begin
  Result := FDispatcher.ContextHandler;
end;

procedure TReactor.SetContextHandler(const AValue: TContextHandler);
begin
  FDispatcher.ContextHandler := AValue;
end;

function TReactor.MakeHttpProtocol(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
var
  P: THttpProtocol;
begin
  { The ordinary HTTP protocol, for an app that never set a ProtocolFactory.

    NO HANDLER IS PASSED. The protocol's own dispatcher is only a placeholder:
    ApplyDispatch in CoreOnAccept replaces it with the reactor's SHARED one,
    which already carries every handler shape the app configured - so the
    dispatcher the protocol actually runs on has the real handlers. The default
    reactor handler (FDefaultHandler, a TRequestHandler) is a different shape
    from the response handler the constructor expects, and passing it would be
    a type error rather than a behaviour. }
  P := THttpProtocol.Create(DefaultParseLimits, nil);
  { Host and slot, so a park/count request names its own connection - the same
    binding the test makers do. }
  P.Host := AHost;
  P.Slot := ASlot;
  Result := P;
end;

function TReactor.HttpFor(P: PConnection): PConnHttp;
begin
  { Keyed on the slot index, which the accept path sets. Guarded because a
    zeroed record would read slot 0 and silently share another connection's
    state - worse than a crash. }
  if (P = nil) or (P^.Slot < 0) or (P^.Slot >= ConnectionCount) then
    Exit(@FHttp[0]);
  Result := @FHttp[P^.Slot];
end;

function TReactor.Conn(ASlot: Integer): PConnection;
begin
  { One funnel for every table access in this unit. Today it points at the local
    table; the migration's last step changes this one line to ask the core. }
  if (ASlot < 0) or (ASlot >= ConnectionCount) then
    Exit(nil);
  Result := FCore.ConnectionAt(ASlot);
end;

function TReactor.ConnRecv(ASlot: Integer; ABuf: Pointer; ALen: Integer): Integer;
var
  P: PConnection;
begin
  { PLAIN SOCKET I/O. Phase 4 moved TLS into a decorator: the bytes on this
    descriptor are ciphertext when the connection is wrapped, and the protocol
    itself (TTlsProtocol) encrypts and decrypts. The reactor never speaks TLS
    again - there is no session table and no TLS branch here. }
  P := Conn(ASlot);
  Result := fpRecv(P^.Fd, ABuf, ALen, 0);
end;

function TReactor.ConnSend(ASlot: Integer; ABuf: Pointer; ALen: Integer): Integer;
var
  P: PConnection;
begin
  P := Conn(ASlot);
  Result := fpSend(P^.Fd, ABuf, ALen, 0);
end;

function TReactor.EnsureConnScope(ASlot: Integer): TServiceScope;
begin
  Result := FRequestState.EnsureConnScope(ASlot);
end;

procedure TReactor.FinishConnScope(ASlot: Integer);
begin
  FRequestState.FinishConnScope(ASlot);
end;

function TReactor.EnsureScope(ASlot: Integer): TServiceScope;
begin
  Result := FRequestState.EnsureScope(ASlot);
end;

procedure TReactor.FinishScope(ASlot: Integer);
begin
  FRequestState.FinishScope(ASlot);
end;

procedure TReactor.ReleaseSlot(ASlot: Integer);
begin
  { The close funnel is the CORE's now: it unwatches the fd, closes it, calls
    CoreOnClose (HTTP's per-slot cleanup), releases the pooled buffers and pushes
    the slot back on the free list. Doing any of that here as well would be a
    double free. }
  FCore.Close(ASlot);
end;

procedure TReactor.CloseConnection(ASlot: Integer);
begin
  { Idempotent in the core: a slot already free is a no-op. CoreOnClose fires
    FOnConn(False), so it must not be fired again here. }
  FCore.Close(ASlot);
end;

procedure TReactor.CloseSlot(ASlot: Integer);
begin
  { ONE FUNNEL, NOT TWO (decision 18). CloseConnection already IS the core's
    close: unwatch, close the fd, CoreOnClose (HTTP's per-slot cleanup), the
    pooled buffers back, the slot on the free list. Exposing it under the name
    the firewall's callback wants is the whole addition - a second close path
    here would be a double free waiting for the first caller who used both. }
  CloseConnection(ASlot);
end;


procedure TReactor.CoreOnAccept(const AConn: PCoreConnection);
var
  Slot: Integer;
  Host: TReactorHost;
  Hooks: IHttpHooks;
begin
  Slot := AConn^.Slot;

  { The core has already accepted the fd, set it non-blocking, applied
    TCP_NODELAY from Config, assigned the slot and adopted the record. What is
    left is HTTP's: the per-slot state, the protocol, and TLS. }
  FHttp[Slot] := Default(TConnHttpState);
  FHttp[Slot].LastActiveMs := Int64(GetTickCount64);
  { The handshake budget starts HERE, at accept, and is never refreshed: a TLS
    connection gets a fixed window to become usable. 0 means TLS is off, so the
    comparison in the sweep never fires. }
  if FTlsEnabled then
    FHttp[Slot].HandshakeDeadlineMs := FHttp[Slot].LastActiveMs
  else
    FHttp[Slot].HandshakeDeadlineMs := 0;
  FStreamProducers[Slot] := nil;
  FStreamModes[Slot] := bmEmpty;

  Inc(FConnCount);
  if FConnCount > FHighWater then
    FHighWater := FConnCount;

  { A PROTOCOL, ALWAYS. Phase 3: there is no built-in byte path left, so every
    connection is a protocol - the app's factory if it set one, and an ordinary
    HTTP protocol if it did not. Created after the fd is known and before any
    byte arrives.

    The HOST is the reactor's own, created on first use: it is what a protocol
    asks for a worker, an outbound call or a file, and it is the only surface
    the loop exposes (IProtocolHost, declared in src/net). }
  if FHost = nil then
  begin
    Host := TReactorHost.Create;
    Host.Reactor := Self;
    FHost := Host;
  end;
  if Assigned(FProtocolFactory) then
    FProtocols[Slot] := FProtocolFactory(FHost, Slot)
  else
    FProtocols[Slot] := MakeHttpProtocol(FHost, Slot);

  { APPLY THE THREE HOOKS the reactor owns. A protocol that can consult them
    (IHttpHooks) gets the same hooks the built-in path used, so a route that
    offloads, proxies or serves a static file behaves identically on either
    path. A protocol that does not implement the interface pays one Supports
    per accept and never parks. }
  if Supports(FProtocols[Slot], IHttpHooks, Hooks) then
  begin
    Hooks.ApplyHooks(FOffload, FOutbound, FFileHook);
    { ADOPT THE SHARED CASCADE AND REQUEST STATE. One dispatcher and one
      request state serve every connection on this thread - that is what
      gives the protocol path the router, the middleware chain, the lifecycle
      observer and the container the reactor was configured with. Without
      this a protocol would answer from a bare handler and every one of those
      settings would be silently absent on the protocol path. }
    Hooks.ApplyDispatch(FDispatcher, FRequestState);
  end;

  { TLS WRAPS THE PROTOCOL. Phase 4: no session table, no fd-driven handshake
    and no TLS branch in the I/O helpers - a decorator that encrypts what the
    inner protocol produces. The wrapper is created AFTER the inner one, so the
    handshake begins on the first readable event like any other protocol. }
  if FTlsEnabled then
    FProtocols[Slot] := TTlsProtocol.Create(FTlsCred, FProtocols[Slot]);

  if Assigned(FOnConn) then
    FOnConn(True);
end;

procedure TReactor.CoreOnClose(const AConn: PCoreConnection);
var
  Slot: Integer;
begin
  Slot := AConn^.Slot;
  if (Slot < 0) or (Slot >= ConnectionCount) then
    Exit;

  FHttp[Slot] := Default(TConnHttpState);

  { The parallel arrays are released AS A SET. A connection that dies mid-stream
    leaves bmStreaming in a slot about to be recycled, and the next occupant
    would inherit it. }
  FStreamProducers[Slot] := nil;
  FStreamModes[Slot] := bmEmpty;

  { THE COMPLETION FUNNEL. Every path that ends a connection passes through
    here, so finishing unconditionally is what makes rsCompleted an invariant
    rather than a habit. Finish is idempotent, so a request already completed
    when its response was flushed is not completed twice. }
  FinishLifecycle(Slot);
  FinishScope(Slot);
  { The connection scope dies with the SOCKET, not with a request - the only
    place in the funnel that matches its lifetime. After the request scope, so a
    request service shuts down before the connection service it may depend on. }
  FinishConnScope(Slot);
  { THE PROTOCOL OWNS THE TLS SESSION NOW. Its OnClosed closes it - the TLS
    wrapper's OnClosed calls FTls.Close - so there is no session table here to
    release, and no separate close to run before the slot is reused. }
  if FProtocols[Slot] <> nil then
  begin
    FProtocols[Slot].OnClosed;
    FProtocols[Slot] := nil;
  end;

  { The core releases the buffers and pushes the slot onto the free list; doing
    either here would double-free. }
  Dec(FConnCount);
  if Assigned(FOnConn) then
    FOnConn(False);
  { THE SLOT IS STILL VALID HERE - the core frees and recycles it AFTER this
    returns - so a per-slot registry can drop its waiter for the connection that
    just went away. Fired after OnConn so the existing hook's ordering holds. }
  if Assigned(FOnConnClosed) then
    FOnConnClosed(Slot);
end;

procedure TReactor.CoreOnReadable(AConn: PCoreConnection);
begin
  OnReadable(AConn^.Slot);
end;

procedure TReactor.CoreOnWritable(AConn: PCoreConnection);
begin
  OnWritable(AConn^.Slot);
end;

{ Once per turn, before the core waits. All of this unit's time-based work lives
  here; the core deliberately knows none of it. Returning False ends the loop,
  which is how a drain finishes without polling. }
function TReactor.CoreOnTurn: Boolean;
var
  Now64: Int64;
begin
  Result := True;
  Now64 := Int64(GetTickCount64);

  { BEFORE ANYTHING ELSE, deliver whatever the application logged last turn.

    This call is the OTHER HALF of fire-and-forget: Emit only enqueues, so
    without a drain per turn the queue fills and records are dropped and nothing
    is ever written - which is precisely the bug that shipped in the first
    version of this wiring. BOUNDED (64) because an unbounded drain would let a
    log flood extend one turn without limit, which is the same stall in a
    different shape. Whatever is left waits for the noise to pass.

    TLog is a no-op when no service is registered, so a test that builds a
    reactor without a container pays one nil test. }
  TLog.Drain(64);

  { THEN THE BUS. OnReadable only decoded events into the bus's deferred queue;
    this is where the listeners actually run, once per turn and bounded, so a
    burst of events cannot extend one turn without limit - the same rule the log
    drain follows, for the same reason. }
  if FBus <> nil then
    FBus.Pump(64);

  { SHUTDOWN FIRST, so no new work is taken on once Stop has been called.
    DrainStep returns True only when it is safe to leave; breaking any earlier is
    what used to truncate in-flight responses. }
  if FShutdownPhase = spDraining then
    if DrainStep then
      Exit(False);

  { A deadline makes --once-ms real. }
  if (FDeadlineMs <> 0) and (Now64 >= FDeadlineMs) then
    Exit(False);

  { The process-wide stop request, set by a signal handler. Routing it through
    Stop - rather than breaking here - is what puts SIGTERM on the same phase
    transition as an explicit shutdown, so there is one exit path. }
  if GStopRequested then
    Stop;

  { THE BRIDGE: every continuation posted from any thread runs here, on this
    thread. One call per turn drains to quiescence, so a chained stage resolves
    in this turn rather than one per turn. }
  FBridge.DrainOnce;

  { The timeout sweep, at most once a second. It must NOT run only on idle
    turns: a client that trickles bytes keeps events arriving, and that is
    exactly the client the handshake and header deadlines exist to catch. }
  if (Now64 - FLastSweepMs >= FSweepIntervalMs) or (FLastSweepMs = 0) then
  begin
    FLastSweepMs := Now64;
    SweepTimeouts;
  end;

  { THE APPLICATION'S TURN, LAST. After the reactor's own work, so an app
    sweep sees what this turn produced - a fill that completed here has been
    answered - and so it can never delay the bridge or the timeout sweep. Nil
    costs one Assigned test per turn. }
  if Assigned(FOnTurn) then
    FOnTurn();
end;

{ Descriptors ran out, or the table is full, and a connection is still pending.
  The core has accepted the fd and closes it afterwards; the reply is ours
  because a 503 is HTTP and the core does not speak it. }
procedure TReactor.CoreOnRefuse(AOwner: TReactorCore; AFd: Integer);
var
  Msg: AnsiString;
begin
  Msg := 'HTTP/1.1 503 Service Unavailable'#13#10 +
    'Content-Length: 0'#13#10 +
    'Connection: close'#13#10#13#10;
  fpSend(AFd, PAnsiChar(Msg), Length(Msg), 0);
end;

{ A registered external fd became ready. There is one: the offload pool's wake
  fd, which the core dispatches by index so a worker's completion arrives as an
  ordinary readiness event on this thread. }
procedure TReactor.CoreOnExternal(AIndex: Integer);
begin
  if AIndex = FWorkExtIndex then
    DrainWork
  else if AIndex = FBridgeExtIndex then
  begin
    { A CONTINUATION WAS POSTED FROM OUTSIDE THE LOOP (TReactor.Post). The
      bridge's eventfd broke the multiplexer's wait so this turn runs now
      instead of up to 100 ms later; clear the counter and let CoreOnTurn's
      DrainOnce do the work. }
    FBridge.DrainWake;
  end
  else if (AIndex = FBusExtIndex) and (FBusWorker <> nil) then
  begin
    { Events arrived from the supervisor. Read them into the bus's deferred
      queue; the listeners run on Pump, so a listener never runs inside the
      readiness handler - the same rule as the log drain.

      FBusWorker, not FBus: OnReadable exists only on the IPC transport. A local
      bus has no fd and is never dispatched here. }
    FBusWorker.OnReadable;
  end;
end;

{ An outbound call finished. The core cannot answer - a 502 is HTTP - so the
  reply is built here and queued for the core to flush. }
procedure TReactor.CoreOnOutboundDone(ASlot: Integer; AState: TOutboundState;
  ATakeResultOk: Boolean; AStatus: Word; const ABody: string);
var
  P: PConnection;
begin
  if (ASlot < 0) or (ASlot >= ConnectionCount) then
    Exit;
  P := Conn(ASlot);
  if (P = nil) or (P^.State = ccFree) then
    Exit;

  P^.WaitingOutbound := False;

  { A PARKED PROTOCOL ANSWERS THROUGH ITSELF. Stow the outcome for TakeParked
    and let OnResume serialise it, so the response is framed by the ONE
    serialiser rather than by BuildResponse here, which would bypass the
    protocol's sink entirely. }
  if FProtocols[ASlot] <> nil then
  begin
    if ATakeResultOk then
    begin
      FParkedStatus[ASlot] := AStatus;
      FParkedBody[ASlot] := ABody;
    end
    else
    begin
      { Not a stowed 502: the protocol answers its OWN 502 when TakeParked
        reports nothing, so the framing stays its own. }
      FParkedStatus[ASlot] := 0;
      FParkedBody[ASlot] := '';
    end;
    FParkedReady[ASlot] := ATakeResultOk;
    if not ATakeResultOk then
    begin
      { There is no result to take. Resume anyway so the protocol answers 502
        through its own serialiser - TakeParked returning False is exactly the
        signal it uses. }
      ResumeProtocol(ASlot);
      Exit;
    end;
    ResumeProtocol(ASlot);
    Exit;
  end;

  if not ATakeResultOk then
  begin
    { A failed call, or a result that could not be taken, is a 502 - never a
      silent close, which would leave the client guessing. }
    if BuildResponse(ASlot, Status502BadGateway, 'Bad Gateway' + #10, False) then
    begin
      AdvanceStage(ASlot, rsResponded);
      P^.State := csWriting;
      FCore.WantWrite(P);
    end
    else
      FCore.Close(ASlot);
    Exit;
  end;

  if BuildResponse(ASlot, AStatus, ABody, True) then
  begin
    AdvanceStage(ASlot, rsResponded);
    P^.State := csWriting;
    FCore.WantWrite(P);
  end
  else
    FCore.Close(ASlot);
end;

function WriteCapacity(P: PCoreConnection): PtrUInt;
begin
  { Negative means a direct allocation sized -WriteCap; positive means a pooled
    class size. Normalise to a byte count so every comparison is unsigned and
    well defined. }
  if P^.WriteCap < 0 then
    Result := PtrUInt(-Int64(P^.WriteCap))
  else
    Result := PtrUInt(P^.WriteCap);
end;

function TReactor.BuildResponse(ASlot: Integer; AStatus: Word;
  const ABody: string; AKeepAlive: Boolean): Boolean;
var
  P: PConnection;
  CloseAfterWrite: Boolean;
begin
  { EXTRACTION STEP 1: the serialiser itself is in src/http/HttpRespond.pas and
    takes the connection, the HTTP state and the pool as parameters. This method
    is the reactor-side adapter for the ~10 call sites that still address a slot;
    it adds nothing but the lookup. The remaining work of the step is to move
    those call sites onto the pure routine and delete this. }
  P := Conn(ASlot);
  Result := Wirthy.HttpRespond.BuildResponse(P, HttpFor(P), FCore.Pool,
    AStatus, ABody, AKeepAlive, CloseAfterWrite);
end;

{ Hand the protocol bytes to the socket's write queue.

  A raw byte queue, not an HTTP response: the reactor must not add framing here.
  CloseAfterWrite is set from the action, so the option to close is a protocol
  decision the reactor merely executes. }
function TReactor.QueueProtocolOutput(ASlot: Integer; const AOut: TSlice;
  ACloseAfter: Boolean): Boolean;
var
  P: PConnection;
begin
  Result := False;
  if AOut.Len = 0 then
    Exit(True);
  if AOut.Len > PtrUInt(HttpMaxResponseBytes) then
    Exit;
  P := Conn(ASlot);

  { RELEASE ANY EXISTING BUFFER FIRST. A flush empties WriteLen but leaves the
    allocation in place, so a second response on the same connection would
    otherwise overwrite the pointer and leak the first buffer. The leak gate
    caught exactly that: one 10-byte protocol response per connection, which is
    the size of the first frame the upgrade test sends.

    Same capacity convention as ReleaseSlot: positive means pooled, negative
    means a direct allocation. }
  if P^.WriteBuf <> nil then
  begin
    if P^.WriteCap > 0 then
      FCore.Pool.Release(P^.WriteBuf, P^.WriteCap)
    else
      FreeMem(P^.WriteBuf);
    P^.WriteBuf := nil;
    P^.WriteCap := 0;
  end;

  { POOLED WHEN IT FITS A CLASS, direct otherwise - the same convention the
    reactor's own sink and BuildResponse use. PPooled/ViaPool carries which
    happened into the capacity: positive means pooled, negative means direct. }
  if Integer(AOut.Len) <= BufClassLarge then
  begin
    P^.WriteBuf := FCore.Pool.Acquire(Integer(AOut.Len));
    if P^.WriteBuf = nil then
      Exit;
    P^.WriteCap := FCore.Pool.ClassSize(Integer(AOut.Len));
  end
  else
  begin
    P^.WriteBuf := GetMem(AOut.Len);
    if P^.WriteBuf = nil then
      Exit;
    P^.WriteCap := -Integer(AOut.Len);
  end;
  Move(AOut.P^, P^.WriteBuf^, AOut.Len);
  P^.WriteLen := Integer(AOut.Len);
  HttpFor(P)^.CloseAfterWrite := ACloseAfter;
  Result := True;
end;

function TReactor.SendOrQueue(ASlot: Integer; const AOut: TSlice;
  ACloseAfter: Boolean): Boolean;
var
  P: PConnection;
  Sent: Integer;
  Rest: TSlice;
begin
  { True  = everything is on the wire, nothing queued; the caller continues.
    False = bytes were queued (the caller arms write interest) or the
            connection was closed. }
  Result := True;
  if AOut.Len = 0 then
    Exit(True);
  if AOut.Len > PtrUInt(HttpMaxResponseBytes) then
    Exit(False);
  P := Conn(ASlot);

  { DIRECT SEND FIRST, when nothing else is queued. This is the fast path that
    restores the old fd-backed TLS latency: the decorator produces ciphertext
    and this puts it on the socket in the same turn instead of queueing it and
    waiting for a writable event. Measured: p50 handshake 9.8 s -> 15.5 s
    without it, at identical aggregate throughput. }
  if (P^.WriteLen = 0) and (AOut.P <> nil) then
  begin
    Sent := ConnSend(ASlot, AOut.P, Integer(AOut.Len));
    if Sent = Integer(AOut.Len) then
    begin
      HttpFor(P)^.CloseAfterWrite := ACloseAfter;
      Exit(True);
    end;
    if Sent > 0 then
    begin
      { PARTIAL: queue only the remainder, so nothing is sent twice. }
      Rest.P := AOut.P + PtrUInt(Sent);
      Rest.Len := AOut.Len - PtrUInt(Sent);
      Result := QueueProtocolOutput(ASlot, Rest, ACloseAfter);
      Result := False;
      Exit;
    end;
    if Sent = 0 then
    begin
      { Peer closed. }
      CloseConnection(ASlot);
      Result := False;
      Exit;
    end;
    { Sent < 0: would-block falls through to queueing; a hard error closes. }
    if (fpgeterrno <> ESysEAGAIN) and (fpgeterrno <> ESysEWOULDBLOCK) then
    begin
      CloseConnection(ASlot);
      Result := False;
      Exit;
    end;
  end;

  Result := QueueProtocolOutput(ASlot, AOut, ACloseAfter);
  if Result then
    Result := False;   { queued: the caller must arm write interest }
end;

procedure TReactor.OnReadable(ASlot: Integer);
var
  P: PConnection;
begin
  P := Conn(ASlot);

  { EVERY CONNECTION IS A PROTOCOL, and TLS is a decorator around it. Phase 3
    deleted the built-in byte path; Phase 4 deleted the handshake guard - the
    readiness IS the next handshake message and the wrapper consumes it in
    OnData, exactly as it consumes application bytes. The reactor transports
    bytes and interprets none of them. }
  DriveProtocol(ASlot);
end;

procedure TReactor.OnWritable(ASlot: Integer);
var
  P: PConnection;
begin
  P := Conn(ASlot);

  { EVERY CONNECTION IS A PROTOCOL, and TLS is a decorator around it. Phase 4
    deleted the handshake guard: DriveProtocolWritable asks the wrapper for
    output, and the wrapper's own TakeOutput drives the handshake (it is the
    state machine) - so a handshake step that wants to WRITE is just a chunk of
    ciphertext the write path flushes. }
  DriveProtocolWritable(ASlot);
end;

function TReactor.DrainStep: Boolean;
var
  I: Integer;
  Now64: Int64;
  Active: Integer;
  P: PConnection;
begin
  Result := False;
  Now64 := Int64(GetTickCount64);
  Active := 0;

  { STOP ACCEPTING, on THIS thread - the core closes the listener itself, on the
    loop's thread, because closing it from Stop would race the accept path. }
  FCore.StopAccepting;

  for I := 0 to ConnectionCount - 1 do
  begin
    P := Conn(I);
    if P^.State = csFree then
      Continue;

    { IDLE: nothing queued to write, no request in progress and no buffered
      bytes. Closing it now is free - a keep-alive connection between requests
      has nothing to lose. Without this, every idle browser socket would hold
      the deploy open for the whole deadline.

      RequestStartMs IS PART OF THE PREDICATE. On the protocol path a half-sent
      request lives inside the protocol's own buffer, not in P^.ReadBuf - so
      ReadLen is 0 and the connection looked idle. A protocol connection with a
      request in flight was closed as idle and never counted, which read as "a
      clean deploy" in DrainedWhileActive. The clock is the path-independent
      signal: it is set when the first byte of a request arrives and cleared
      when that request is answered. }
    if (P^.WriteLen = 0) and (P^.State = csReading) and (P^.ReadLen = 0) and
       (HttpFor(P)^.RequestStartMs = 0) then
    begin
      CloseConnection(I);
      Continue;
    end;

    { NOT IDLE: a response is being written, a request is half-read, work is
      offloaded, or TLS is handshaking. Those are allowed to finish. }
    Inc(Active);
  end;

  if Active = 0 then
  begin
    FShutdownPhase := spDone;
    Exit(True);
  end;

  if (Now64 - FShutdownStartedMs) > FShutdownDeadlineMs then
  begin
    { THE DEADLINE. Whatever is left is closed here, counted so an operator can
      tell a clean deploy from one that cut a request off. A stalled peer must
      not be able to hold the process open indefinitely - that is the same
      problem as a stalled TLS handshake, and it gets the same answer. }
    for I := 0 to ConnectionCount - 1 do
    begin
      P := Conn(I);
      if P^.State = csFree then
        Continue;
      Inc(FDrainedWhileActive);
      CloseConnection(I);
    end;
    FShutdownPhase := spDone;
    Exit(True);
  end;

  { Still draining. Return False so the loop turns again and the stragglers get
    another chance to finish. }
  Result := False;
end;

procedure TReactor.AttachBus(ABus: TWorkerBus);
begin
  FBus := ABus;
  FBusWorker := ABus;
  FBusExtIndex := -1;
  if (ABus = nil) or (ABus.Fd < 0) then
    Exit;
  { Registered with the CORE, so a delivered event is a readiness event on this
    thread rather than something polled. The index is remembered because the
    core dispatches externals by index, not by fd. }
  FBusExtIndex := FCore.AddExternal(ABus.Fd);
  if FBusExtIndex < 0 then
    TLog.Error('bus: no external slot; events will not be received');
end;

procedure TReactor.AttachLocalBus(ABus: IBus);
begin
  { NO FD, so no external to register and no readiness to dispatch: a local bus
    delivers to its own deferred queue and Pump runs the listeners once a turn.
    This is what makes `--workers 1` work with the same application code as
    `--workers N`. }
  FBus := ABus;
  FBusWorker := nil;
  FBusExtIndex := -1;
end;

procedure TReactor.Run;
begin
  { The offload pool's completion descriptor is registered with the CORE as an
    external fd, so a worker's completion arrives as an ordinary readiness event
    on the reactor thread. A worker never touches reactor state. }
  if Assigned(FOffload) and (FWorkPool = nil) then
  begin
    FWorkPool := TWorkPool.Create(FOffloadThreads);
    FWorkPool.Direct := FOffloadDirect;
    FWorkExtIndex := FCore.AddExternal(FWorkPool.WakeFd);
  end;

  { THE BRIDGE'S WAKE FD, registered the same way. A continuation posted from a
    worker breaks the multiplexer's wait instead of waiting out its 100 ms
    timeout - measured as a 100.49 ms response on a ~1 ms producer before this. }
  if FBridgeExtIndex < 0 then
    FBridgeExtIndex := FCore.AddExternal(FBridge.WakeFd);

  FRunning := True;
  { THE LOOP IS THE CORE'S. It owns the listener, the table, the event array and
    the wait; this unit's per-turn work is CoreOnTurn and its per-event work is
    the hooks. Everything the old loop did by hand - accept, tag dispatch,
    outbound completion, the accept-pause backoff - now lives on the other side
    of the seam. }
  FCore.Run;
  FRunning := False;
end;

end.
