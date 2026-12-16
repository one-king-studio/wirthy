unit NetProtocol;
{ The protocol seam: what a connection's bytes MEAN, separated from the fd they
  arrived on.

  WHY THIS EXISTS. `ServerHttpReactor` currently knows a great deal about HTTP -
  40 references to TRequest/TResponse/ParseRequest across the unit - so the
  accept loop, the buffer policy and the request parser are one thing. Every
  protocol added later (WebSocket, SSE, gRPC, raw TCP) would be another branch
  inside the same loop. `docs/design/connection-layers.md` names that as the
  mistake to avoid:

      The correct shape is the opposite: the reactor knows nothing about HTTP.

  THE SEAM IS DELIBERATELY SMALL. A protocol is handed bytes and asked what the
  reactor should do next. It never calls recv, never sees a descriptor, and
  never touches a thread. That is what makes it testable with a byte array, and
  it is why the security-sensitive part (the HTTP parser) already has no
  dependency on the server.

  NOTHING HERE KNOWS ABOUT HTTP. This unit sits at `src/net`, which is index 2 -
  it may use `src/support` and nothing else of ours. A reactor that adopts this
  seam keeps its HTTP knowledge in an adapter that lives above it. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Slice, NetOutbound;

type
  { What a protocol wants the reactor to do next. The reactor is a dumb executor
    of these; it makes no protocol decisions. }
  TProtocolAction = (
    { Need more bytes. Leave the connection open and wait. }
    paContinue,
    { Output is queued; keep the connection open after flushing it. }
    paRespond,
    { Finished: flush whatever is pending, then close. }
    paClose,
    { Output is queued AND this connection now speaks a different protocol; the
      reactor swaps the handler and keeps the fd, buffers and arena. This is the
      upgrade, and it is why WebSocket needs no special case in the loop. }
    paUpgrade,
    { Parked: the protocol is waiting for something the LOOP owns - a worker,
      an upstream socket, a file - and must not be read from until it wakes.
      The reactor unwatches the descriptor and does not call OnData again until
      whatever it was waiting for completes, then calls OnResume.

      A protocol that needs this implements IResumableProtocol; one that does
      not - an echo server, a WebSocket - never returns paPark and pays
      nothing. }
    paPark);

  { One protocol implementation, one connection.

    Ownership: the connection owns the implementation and frees it when the
    connection closes or upgrades away. `TakeUpgrade` transfers ownership of the
    replacement to the connection.

    Threading: every method is called on the reactor thread, for this connection
    only. Implementations may assume they are never entered concurrently, and
    must not block - blocking work belongs on the offload pool. }

  IConnectionProtocol = interface
    ['{7D3F1A62-5C84-4E1B-9A77-2B4C8D6E0F31}']
    { Consume the bytes that just arrived. Returns what the reactor should do.

      AIncoming is valid only for the duration of the call: it points into the
      connection's read buffer, which the reactor may reuse or compact
      immediately afterwards. Copy anything that must outlive the call.

      May be called repeatedly without new bytes arriving when the reactor has
      buffered data to drain - so an implementation must tolerate an empty
      slice and report paContinue rather than assume progress. }
    function OnData(const AIncoming: TSlice): TProtocolAction;

    { The bytes to write, in order, or an empty slice.

      The reactor may take this once per turn and must write ALL of it before
      asking again; a partial write leaves the remainder queued by the
      implementation, not by the reactor. That keeps retry logic where the
      framing is understood.

      A returned slice must stay valid until the next call to TakeOutput or
      until the protocol is freed. }
    function TakeOutput: TSlice;

    { The peer half-closed, or the connection is being torn down. Release
      resources; do not call back into the reactor. }
    procedure OnClosed;

    { The protocol to hand the connection after paUpgrade, or nil if this
      protocol never upgrades. Ownership of the returned instance transfers to
      the connection, which frees it on close. }
    function TakeUpgrade: IConnectionProtocol;

    { True for long-lived protocols (WebSocket, SSE) rather than
      request/response (HTTP), so the reactor can apply the right idle policy
      without knowing what the protocol is. }
    function IsLongLived: Boolean;
  end;

  { A protocol that can be PARKED and RESUMED.

    A SEPARATE interface, not a method on IConnectionProtocol, and the reason is
    cost: only a protocol that waits for something the loop owns (a worker, an
    upstream socket, a file) ever returns paPark, so only those need a resume
    entry point. Adding it to IConnectionProtocol would give every echo server
    and every WebSocket a method it never implements.

    The reactor calls OnResume when whatever the protocol parked on completes -
    for a worker, when the work pool reports the outcome - and the protocol
    answers with an action just as OnData did. Output is taken afterwards, the
    same way it is after OnData. }
  IResumableProtocol = interface
    ['{B41E7C2D-9A63-4F58-8C1E-5D2A6B0F9E47}']
    function OnResume: TProtocolAction;
  end;

  { What the LOOP owns and a protocol cannot: the offload pool, the outbound
    driver, and the write path's zero-copy file machinery.

    WHY AN INTERFACE AND NOT A WIDENED PROTOCOL. A protocol is bytes-in,
    bytes-out (see the header of NetProtocol); a worker pool, an upstream
    descriptor and a sendfile are the loop's business. This is the smallest
    surface a protocol can ask the loop for, and it is handed in at creation so
    the dependency is visible in the type.

    NIL IS LEGAL: a protocol created without a host (every unit test) must
    refuse a park request rather than dereference nothing. Each method returns
    False when the host cannot take it, which the protocol answers as a 503. }
  IProtocolHost = interface
    ['{6F2C81A5-3E47-4D9B-B0C7-9A15D8E3F206}']
    { Hand this request to the work pool. False when the pool is full. }
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    { Park on an outbound call the loop will drive. False when the outbound
      table is full. }
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    { Park on a file the loop will stream. False when it cannot be opened. }
    function ParkOnFile(ASlot: Integer; const APath: string; AStatus: Word;
      const AContentType: string): Boolean;
    { Whatever the connection parked on is finished: hand back the result for
      the protocol to serialise. False when there is nothing to take. }
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;

    { THE LOOP'S REQUEST COUNTERS. A protocol parses and dispatches, so only it
      knows a request was accepted or rejected - but the counters an operator
      reads (and the app prints) live in the loop. ARejected is the parser's
      poRejected outcome; anything else is a served request. }
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    { A handler raised. The protocol contains the exception (it must, or one
      connection takes the process down); the COUNT is the loop's, because that
      is where an operator sees it. }
    procedure NoteHandlerFailure;
  end;

  { Makes a protocol for one connection. Declared HERE rather than in the server
    layer: the reactor core creates protocols, and the core is protocol-agnostic,
    so the factory type must be too.

    AHost is the loop's own surface (see IProtocolHost). It may be nil: a
    protocol that is never asked to park does not need one, and a test that
    drives a protocol directly passes nil.

    ASlot is the connection's slot. The loop's per-connection arrays are
    slot-indexed, so a protocol that parks must be able to name its own slot
    back to the host - which is why the factory receives it, rather than the
    protocol guessing. }
  TProtocolFactory = function(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol of object;

{ A protocol implementation that does nothing, for tests and for a connection
  that must exist before its protocol is chosen.

  Exported rather than private because "does nothing, safely" is exactly what a
  test fixture needs, and re-implementing six methods in every test is noise
  that hides the one method under test. }
type
  TNullProtocol = class(TInterfacedObject, IConnectionProtocol)
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

implementation

function TNullProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  { Consumes nothing and asks for more. Correct for a connection with no
    protocol yet: it stalls safely rather than guessing. }
  Result := paContinue;
end;

function TNullProtocol.TakeOutput: TSlice;
begin
  Result := SliceEmpty;
end;

procedure TNullProtocol.OnClosed;
begin
end;

function TNullProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TNullProtocol.IsLongLived: Boolean;
begin
  Result := False;
end;

end.
