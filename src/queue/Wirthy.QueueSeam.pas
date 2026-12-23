unit Wirthy.QueueSeam;
{ THE SEAM between the queue's driver and the loop.

  WHY IT IS ITS OWN UNIT. The same reason the cache has Wirthy.CacheDiskSeam:
  a driver parses bytes and serialises replies; it does not open databases. If
  the driver's unit imported Wirthy.QueueStore, every build of the driver would
  link SQLite. So the driver depends on THIS - a small enum, a few status codes
  and one interface - and the host (the queue worker) owns the store and decides
  where the call runs.

  WHY THE HOST, NOT THE DRIVER, RUNS THE OPERATION. docs/research/blocking-io.md
  is the rule: THE REACTOR NEVER BLOCKS. A SQLite call is synchronous wherever
  it runs, so it runs on the work pool and the connection PARKS until the
  outcome is ready. That is the same bridge the cache's disk mode uses.

  THE ANSWER CROSSES AS A STATUS CODE because IProtocolHost.TakeParked hands
  back a Word and a string. The codes carry the ANSWER, not just success:
  a blocking pop that timed out is not an error, and a full queue is neither. }

{$mode delphi}{$H+}

interface

const
  { 200: the operation completed; the body is its result. }
  QueueOpOk = 200;
  { 404: POP found nothing, ACK/NACK found no such job. NOT an error - the
    driver renders it as the command's own "nothing" reply. }
  QueueOpEmpty = 404;
  { 409: MaxPending refused the push. The caller answers QUEUE FULL. }
  QueueOpFull = 409;
  { 410: the job went to the dead-letter state (Nack at MaxAttempts). }
  QueueOpDead = 410;
  { 500: the store raised; the body is the engine's own message. }
  QueueOpError = 500;

type
  { WHAT THE DRIVER ASKS THE LOOP FOR. One entry per store operation. }
  TQueueOpKind = (
    qoPush,     { queue, payload, headers, due time -> body is the new id }
    qoPop,      { queue, visibility ms -> body is the job: 8-byte id, 8-byte
                  attempts, then the payload. QueueOpEmpty when nothing is
                  ready. }
    qoBlockPop, { THE BLOCKING POP: the host holds the connection until a job
                  arrives or TimeoutMs passes, then answers like qoPop. This is
                  the one operation a queue has and a cache does not - the
                  connection is parked for the WHOLE wait, not re-polled. }
    qoAck,      { id -> body '1' when a row went }
    qoNack,     { id, retry-at -> body '1', or QueueOpDead at MaxAttempts }
    qoCount,    { queue -> body the pending job count }
    qoReap);    { -> body how many rows the reaper touched (the worker's turn
                  hook; a driver never asks for it) }

  { ONE PARK REQUEST. A record rather than a parameter list because the operand
    count differs per op and a six-argument call is a place to swap two of
    them. AId is in/out: qoAck and qoNack send it, qoPush returns it. }
  TQueueOp = record
    Kind: TQueueOpKind;
    Queue: string;
    Payload: AnsiString;
    Headers: AnsiString;
    DueAtMs: Int64;      { qoPush: absolute monotonic deadline, 0 = now }
    VisibilityMs: Int64; { qoPop/qoBlockPop: the lease length, 0 = default }
    RetryAtMs: Int64;    { qoNack: absolute monotonic deadline, 0 = now }
    TimeoutMs: Int64;    { qoBlockPop: how long to wait, 0 = until a job comes }
    Id: Int64;
  end;

  { What a queue driver asks the loop for: run this store operation off the
    reactor thread on the connection's behalf. False when it cannot take it
    (no host, no store, queue full) - the driver then answers its own refusal
    rather than parking on something nobody will resume. }
  IQueueHost = interface
    ['{7B1F4D90-2C6A-4E13-9A58-3D0C6E9B2F71}']
    function ParkOnQueueOp(ASlot: Integer; const AOp: TQueueOp): Boolean;
    { RUN THIS OPERATION NOW, on the caller's thread, and report its outcome.
      Every op except BPOP is synchronous: with synchronous=NORMAL a store
      operation is ~30 us on a real disk, cheap enough for the reactor thread,
      and it removes the two thread hand-offs a park costs (measured: PUSH
      8.6k/s parked versus ~53k/s in-process). False means the host cannot run
      it (no store) - the caller then refuses as before.

      BPOP does NOT use this for the wait: the driver tries a plain POP inline
      and only parks when it finds nothing. }
    function RunQueueOpNow(const AOp: TQueueOp; out AStatus: Word;
      out ABody: string): Boolean;
  end;

implementation

end.
