unit Wirthy.HttpLifecycle;
{ A request's lifecycle as one hot, in-progress stream.

  WHY A SUBJECT AND NOT A COLD OBSERVABLE. TObservable<T> is lazy: subscribing
  RUNS the source. Two middlewares subscribing to a cold observable would each
  re-run the request. A TSubject is hot and multicast - values are pushed as
  stages occur, late subscribers see only what happens next, and the subject
  decides when it completes. The request is already in flight; nothing should be
  able to re-execute it.

  WHY rsResponded IS NOT THE END. A handler may fire follow-up work (a webhook, a
  cache warm, an analytics write) after the bytes are on the wire. So the lifecycle
  outlives the response: rsFollowup and rsCompleted come after rsResponded. That
  is the whole reason this is a stream rather than a callback - the connection and
  the request have different lifetimes, and only the connection cares about the
  socket.

  THE INVARIANT THAT MATTERS: rsCompleted fires exactly once, on EVERY path -
  success, rejection, timeout, client disconnect, exception. A subject that never
  completes leaks its subscribers and everything they hold. Finish is therefore
  idempotent (so an error path can call it without checking) and the destructor
  calls it as a last resort, but a test asserts the owner does it properly rather
  than relying on the backstop.

  THREADING. The reactor is single-threaded, so a lifecycle is normally driven
  from one thread. TSubject is internally locked, so a follow-up stage posted from
  a worker through TAsyncBridge is also safe - it lands on the reactor thread and
  then advances the subject there. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, Wirthy.AsyncBase, Wirthy.AsyncObservable, Wirthy.AsyncSubject;

type
  TRequestStage = (
    rsReceived,    { headers parsed; a body stream is available }
    rsMatched,     { a route was selected }
    rsHandling,    { the handler began }
    rsResponded,   { response bytes queued - NOT the end }
    rsFollowup,    { background work started after the response }
    rsCompleted    { genuinely done; the subject completes here }
  );

  { Observes stages. Implemented by middleware and by metrics. }
  TStageObserver = procedure(const AStage: TRequestStage) of object;

  { Subscribes a method reference to a lifecycle. Owned by the caller. }
  TStageListener = class(TInterfacedObject, IObserver<TRequestStage>)
  private
    FNotify: TStageObserver;
    FCompleted: Boolean;
    FError: Exception;
  public
    constructor Create(const ANotify: TStageObserver);
    procedure OnNext(const AValue: TRequestStage);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
    property Completed: Boolean read FCompleted;
    property Error: Exception read FError;
  end;

  TLifecycle = class
  private
    FSubject: TSubject<TRequestStage>;
    FStage: TRequestStage;
    FFinished: Boolean;
    FOnTerminal: TStageObserver;
    { The anchored observer, called DIRECTLY - no subject, no listener object,
      no subscription. EnsureLifecycle is on the per-request path, and building a
      TSubject (with two critical sections) plus a TStageListener plus a closure
      subscription for a single observer cost 12.6% of throughput on /health,
      measured with --no-observer. On a single-threaded reactor that mutex
      protects nothing.

      Single observer by contract: the reactor has exactly one, and Subscribe
      remains for anyone who needs fan-out. }
    FAnchored: TStageObserver;
  public
    constructor Create;
    destructor Destroy; override;

    { Attach an observer. A lifecycle already finished hands back a closed
      subscription and sends nothing - a late subscriber must not see a stale
      replay. }
    function Subscribe(const ANotify: TStageObserver): ISubscription;

    { Subscribe an ANCHORED observer: the lifecycle holds the subscription for
      its own lifetime.

      Needed because a dropped ISubscription is NOT a safe way to keep an
      observer attached: TClosureSubscription.Destroy frees its lock and does not
      fire the unsubscribe action, so discarding the interface happens to keep
      the observer registered - correct today by accident, wrong the moment the
      library makes destruction unsubscribe. Anchoring states the intent. }
    procedure Attach(const ANotify: TStageObserver);

    { Advance to AStage and broadcast. Out-of-order stages are allowed (a
      middleware may skip), but nothing may advance AFTER Finish has run. }
    procedure Advance(const AStage: TRequestStage);

    { Complete the stream. IDEMPOTENT: safe to call from a success path, an
      error path, and a finally block without anyone checking first. This is the
      one call that must not be conditional. }
    procedure Finish;

    { A hook run exactly once, at Finish, on whatever thread calls it. Used to
      return the request's arena and release per-request state. }
    procedure SetTerminal(const ATerminal: TStageObserver);

    property Current: TRequestStage read FStage;
    property Finished: Boolean read FFinished;
  end;

function StageName(const AStage: TRequestStage): string;

implementation

function StageName(const AStage: TRequestStage): string;
begin
  { Initialise first, then a case with NO else: every enum value is covered, so
    an else would be unreachable code - which -Sew treats as an error. }
  Result := 'unknown';
  case AStage of
    rsReceived: Result := 'received';
    rsMatched: Result := 'matched';
    rsHandling: Result := 'handling';
    rsResponded: Result := 'responded';
    rsFollowup: Result := 'followup';
    rsCompleted: Result := 'completed';
  end;
end;

constructor TStageListener.Create(const ANotify: TStageObserver);
begin
  inherited Create;
  FNotify := ANotify;
  FCompleted := False;
  FError := nil;
end;

procedure TStageListener.OnNext(const AValue: TRequestStage);
begin
  if Assigned(FNotify) then
    FNotify(AValue);
end;

procedure TStageListener.OnError(const AError: Exception);
begin
  FError := AError;
  FCompleted := True;
end;

procedure TStageListener.OnComplete;
begin
  FCompleted := True;
end;

constructor TLifecycle.Create;
begin
  inherited Create;
  { No subject here. It is created lazily by Subscribe; the reactor's path uses
    Attach and must not pay for a TSubject it never broadcasts to. }
  FSubject := nil;
  FAnchored := nil;
  FStage := rsReceived;
  FFinished := False;
  FOnTerminal := nil;
end;

destructor TLifecycle.Destroy;
begin
  { A last-resort completion, not the contract. If the owner forgot Finish, this
    keeps the subscribers from leaking - but a test asserts the owner does it, so
    the backstop never becomes the habit. Complete is idempotent in the subject. }
  if not FFinished then
  begin
    { Deliver rsCompleted as well as completing, so a subscriber sees the same
      terminal stage whether the owner finished properly or the backstop did.
      A backstop that only completed the subject would make an abandoned request
      indistinguishable from a clean one. }
    FStage := rsCompleted;
    FFinished := True;
    if Assigned(FAnchored) then
      FAnchored(rsCompleted);
    if Assigned(FSubject) then
    begin
      FSubject.OnNext(rsCompleted);
      FSubject.OnComplete;
    end;
  end;
  if Assigned(FSubject) then
    FSubject.Free;
  inherited;
end;

function TLifecycle.Subscribe(const ANotify: TStageObserver): ISubscription;
begin
  { Built on first use: an app that only Attach()es never allocates a subject. }
  if FSubject = nil then
    FSubject := TSubject<TRequestStage>.Create;
  { A finished lifecycle sends nothing: the subject itself returns a closed
    subscription to a late observer, which is exactly the semantics we want. }
  Result := FSubject.Subscribe(TStageListener.Create(ANotify));
end;

procedure TLifecycle.Attach(const ANotify: TStageObserver);
begin
  { A direct reference, not a subscription: see FAnchored. A finished lifecycle
    accepts the reference but will never call it, because Finish already ran. }
  FAnchored := ANotify;
end;

procedure TLifecycle.Advance(const AStage: TRequestStage);
begin
  { Advancing after Finish would deliver values to no one and hide a sequencing
    bug. Raise instead: a late Advance means the owner's ordering is wrong, and
    silently dropping it would make that invisible. }
  if FFinished then
    raise Exception.CreateFmt(
      'TLifecycle: Advance(%s) after Finish - a completed request has no stages',
      [StageName(AStage)]);
  FStage := AStage;
  if Assigned(FAnchored) then
    FAnchored(AStage);
  if Assigned(FSubject) then
    FSubject.OnNext(AStage);
end;

procedure TLifecycle.Finish;
begin
  if FFinished then
    Exit;
  { Order matters: broadcast rsCompleted BEFORE terminating the subject, or the
    final value is dropped by the already-closed subject. }
  FStage := rsCompleted;
  if Assigned(FAnchored) then
    FAnchored(rsCompleted);
  if Assigned(FSubject) then
  begin
    FSubject.OnNext(rsCompleted);
    FSubject.OnComplete;
  end;
  FFinished := True;

  if Assigned(FOnTerminal) then
    FOnTerminal(rsCompleted);
end;

procedure TLifecycle.SetTerminal(const ATerminal: TStageObserver);
begin
  FOnTerminal := ATerminal;
end;

end.
