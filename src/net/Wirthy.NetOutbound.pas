unit Wirthy.NetOutbound;
{ An OUTBOUND call the reactor can drive: the mirror of IConnectionProtocol.

  WHY THIS EXISTS. The reactor serves inbound connections well and is completely
  blind to outbound ones. A proxy, a cache fill, a webhook - anything that must
  call another service - had only two options: block a worker thread (the
  offload pool), or give the reactor an HTTP-shaped hole in its event loop.

  The first is what `TOffloadHook` does and it is fine for a database query. It is
  wrong for a PROXY, where the whole point is that thousands of upstream calls
  are in flight on one thread: a pool of N workers caps you at N concurrent
  upstreams and every one of them is a thread.

  The second is what this seam prevents. The reactor must not learn what HTTP is
  to drive an outbound socket - it already knows how to watch a descriptor and
  call a Step, so that is all it is given.

  SHAPE, DELIBERATELY PARALLEL TO IConnectionProtocol: `Socket` says what to watch,
  `NeedsWrite` says which interest, `Step` advances without blocking. The
  difference is that an outbound call has a RESULT rather than output bytes, and
  exactly one connection is waiting on it.

  THREADING: every method is called on the reactor thread. An implementation must
  not block - a call that blocks defeats the entire reason for existing. }

{$mode delphi}{$H+}

interface

type
  { Where an outbound call is. Only osDone and osFailed are terminal. }
  TOutboundState = (
    { Still working; the reactor re-arms and calls Step again. }
    osPending,
    { Finished successfully. TakeResult is valid. }
    osDone,
    { Finished in failure. AError says why, and the reactor answers 502. }
    osFailed);

  IOutboundCall = interface
    ['{3E9A1C47-8B2D-4F65-A1C8-7D4E2B9A6035}']
    { The descriptor to watch, or -1 when there is nothing to watch yet.

      -1 IS LEGAL AND MEANINGFUL: a call that has not finished connecting has no
      descriptor of its own to offer beyond the socket it is connecting on, and
      an implementation may report -1 while it resolves a name or waits for a
      pool. The reactor treats -1 as "poll me again next turn", which is why a
      call must make progress or fail - a call that returns -1 forever is a
      spin. }
    function Socket: Integer;

    { Which interest to arm: True means writability, False readability. Ignored
      when Socket returns -1. }
    function NeedsWrite: Boolean;

    { Advance until it would have to wait. NEVER blocks.

      Called by the reactor once per readiness event, and once per loop turn when
      Socket is -1. Returns the state after the step. }
    function Step: TOutboundState;

    { The result, valid only after Step returned osDone. Called ONCE and the
      call is then released.

      AStatus is the upstream's HTTP status and ABody its body, which is what a
      proxy forwards. The interface carries HTTP-shaped values because that is
      what the only implementation needs today; a non-HTTP implementation can
      report 200 and put whatever it likes in ABody. Widening this later is a
      smaller change than a variant record nobody uses. }
    function TakeResult(out AStatus: Word; out ABody: string): Boolean;

    { Why the call failed, for the log and the 502 body. }
    function Error: string;

    { Release the descriptor. Idempotent: the reactor may call it after a
      failure, after TakeResult, and again on shutdown. }
    procedure Close;
  end;

implementation

end.
