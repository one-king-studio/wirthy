unit Wirthy.NetTlsProtocol;
{ TLS as an IConnectionProtocol that WRAPS another protocol.

  WHAT THIS FIXES. Until now TLS was a property of the connection: the reactor
  read the socket through a TLS-aware ConnRecv/ConnSend, so every protocol that
  wanted encryption had to be written TLS-aware. This unit puts TLS where the
  seam says it belongs - a decorator:

      reactor -> TTlsProtocol -> THttpProtocol (or a cache, or anything)

  One implementation; every protocol gets TLS by being wrapped.

  WHY IT COULD NOT EXIST BEFORE. ITlsSession is driven by mbedTLS's fd-backed
  BIO (its callbacks call fpRecv/fpSend on a socket), while IConnectionProtocol
  is handed bytes by the reactor and never touches an fd. This unit is driven by
  ITlsMemorySession instead (NetTls.pas), which feeds and drains ciphertext in
  memory - the reason that was built first.

  UPGRADES TRAVEL THROUGH. An inner protocol may upgrade (the WebSocket
  handshake, 101 in the clear inside a TLS session). TakeUpgrade returns a NEW
  TTlsProtocol that adopts the SAME mbedTLS session - the keys are not
  renegotiated - and wraps the inner replacement. The session is DETACHED from
  this object first, so the reactor's OnClosed on the old wrapper cannot close a
  session its successor is still using.

  THREADING AND OWNERSHIP. Every method is called on the reactor thread, for one
  connection, never re-entrantly. The wrapper OWNS the inner protocol and frees
  it when the wrapper is freed. It never touches an fd.

  NOTHING RAISES PAST THE SEAM: an mbedTLS failure becomes paClose and is
  reported through LastError. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetTls;

type
  TTlsProtoState = (tlsWrappedHandshake, tlsWrappedReady, tlsWrappedFailed,
    tlsWrappedClosed);

  { Asks a WRAPPED protocol whether its TLS handshake is still in flight.

    WHY AN INTERFACE AND NOT A CAST. `FProtocols[I] as TTlsProtocol` is not
    legal Pascal here: an interface has no static relationship to its
    implementor, so the cast is rejected. One Supports call is the idiom this
    seam already uses (IResumableProtocol, IHttpHooks) and it costs one query
    per slot per sweep. A protocol that does not implement this is not TLS. }
  ITlsHandshakeProbe = interface
    ['{A7E4C21B-58D3-4B96-9C0F-2D6E8A1B4C73}']
    function HandshakePending: Boolean;
  end;

  TTlsProtocol = class(TInterfacedObject, IConnectionProtocol, IResumableProtocol,
    ITlsHandshakeProbe)
  private
    FInner: IConnectionProtocol;
    FTls: ITlsMemorySession;
    { Ciphertext to hand the reactor. FOut ACCUMULATES; FHand is what was last
      handed out, kept apart so a slice returned by TakeOutput stays valid until
      the NEXT TakeOutput - the seam's contract - even while more output piles
      up behind it. }
    FOut: array of Byte;
    FOutLen: PtrUInt;
    FHand: array of Byte;
    { Plaintext scratch for one Read. 16 KiB is one mbedTLS record. }
    FPlain: array of Byte;
    FState: TTlsProtoState;
    FErr: string;
    FInnerLongLived: Boolean;
    { Set when the inner protocol returned paUpgrade. TakeUpgrade reads it. }
    FUpgradeReady: Boolean;
    { True once the session was handed to a successor wrapper, so OnClosed
      must not close it. }
    FSessionMoved: Boolean;
    procedure CollectCiphertext;
    function PushInnerOutput: Boolean;
    function StepHandshake: Boolean;
    function DrainPlaintext(var AAction: TProtocolAction): Boolean;
    function Pump(var AAction: TProtocolAction): Boolean;
  public
    constructor Create(const ACredentials: TTlsCredentials;
      AInner: IConnectionProtocol);
    { A successor for an UPGRADED inner protocol: adopts the handshaken
      session instead of starting a new one. }
    constructor CreateAdopting(AInner: IConnectionProtocol;
      ASession: ITlsMemorySession);
    function OnData(const AIncoming: TSlice): TProtocolAction;
    { IResumableProtocol: FORWARDED TO THE INNER PROTOCOL. A TLS connection can
      park on something the loop owns (an offloaded request), so whatever the
      inner protocol answers on resume is encrypted and handed out here. A
      wrapper whose inner cannot resume answers paContinue - nothing to say. }
    function OnResume: TProtocolAction;
    { ITlsHandshakeProbe: True while the handshake is still in flight, so the
      reactor's sweep can apply the handshake deadline without knowing what a
      TTlsProtocol is. }
    function HandshakePending: Boolean;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
    property State: TTlsProtoState read FState;
    property LastError: string read FErr;
  end;

implementation

const
  PlainChunk = 16 * 1024;
  { A turn that makes no progress after this many laps is not going to. }
  PumpGuard = 64;

constructor TTlsProtocol.Create(const ACredentials: TTlsCredentials;
  AInner: IConnectionProtocol);
begin
  inherited Create;
  FInner := AInner;
  FInnerLongLived := (AInner <> nil) and AInner.IsLongLived;
  FTls := NewTlsMemorySession;
  SetLength(FPlain, PlainChunk);
  try
    { StartMemory performs ONE step. The rest happen per readiness event, never
      in a loop - the same rule NetTls states, for the same reason. }
    case FTls.StartMemory(ACredentials) of
      tsDone: FState := tlsWrappedReady;
      tsWantRead, tsWantWrite: FState := tlsWrappedHandshake;
      tsFailed:
        begin
          FState := tlsWrappedFailed;
          FErr := FTls.LastError;
        end;
    end;
  except
    on E: Exception do
    begin
      { A session that cannot start must not raise out through the factory. }
      FState := tlsWrappedFailed;
      FErr := E.Message;
    end;
  end;
  CollectCiphertext;
end;

constructor TTlsProtocol.CreateAdopting(AInner: IConnectionProtocol;
  ASession: ITlsMemorySession);
begin
  inherited Create;
  FInner := AInner;
  FInnerLongLived := (AInner <> nil) and AInner.IsLongLived;
  FTls := ASession;
  { The handshake is already done - the session came from a live wrapper. }
  FState := tlsWrappedReady;
  SetLength(FPlain, PlainChunk);
  CollectCiphertext;
end;

procedure TTlsProtocol.CollectCiphertext;
var
  N: PtrUInt;
  Need: PtrUInt;
begin
  while FTls.CiphertextPending > 0 do
  begin
    Need := FOutLen + 4096;
    if Need > PtrUInt(Length(FOut)) then
    begin
      if Length(FOut) = 0 then
        SetLength(FOut, 4096)
      else
        SetLength(FOut, Length(FOut) * 2);
    end;
    N := 0;
    if not FTls.TakeCiphertext(@FOut[FOutLen], PtrUInt(Length(FOut)) - FOutLen, N) then
      Break;
    if N = 0 then
      Break;
    Inc(FOutLen, N);
  end;
end;

function TTlsProtocol.PushInnerOutput: Boolean;
var
  OutSlice: TSlice;
  Off: PtrUInt;
  Count, Guard: Integer;
  St: TTlsStep;
begin
  Result := True;
  if FInner = nil then
    Exit;
  OutSlice := FInner.TakeOutput;
  if (OutSlice.Len = 0) or (OutSlice.P = nil) then
    Exit;
  Off := 0;
  Guard := 0;
  { PROGRESS, NOT TOTAL LAPS. This guard used to count EVERY lap - the ones
    that produced a record AND the ones that only drained the session's output
    buffer - so encrypting a body past 64 laps failed the session with "TLS
    write made no progress" even though every lap had made progress. Measured:
    /big 1 MiB over https answered 200 with 786,253 of 1,048,576 bytes
    (786,432 = 48 records of 16 KiB + 16 drain laps = the 64th lap). The
    counter now resets whenever a record is written, so it bounds only a run of
    laps that genuinely make no progress. }
  while Off < OutSlice.Len do
  begin
    Inc(Guard);
    if Guard > PumpGuard then
    begin
      FState := tlsWrappedFailed;
      FErr := 'TLS write made no progress';
      Exit(False);
    end;
    Count := 0;
    St := FTls.Write(OutSlice.P + Off, Integer(OutSlice.Len - Off), Count);
    case St of
      tsDone:
        begin
          if Count <= 0 then
            Exit(True);
          Inc(Off, PtrUInt(Count));
          Guard := 0;   { a record went out: this is progress }
        end;
      tsWantWrite:
        begin
          { The session's output buffer is full. Drain it into FOut so the
            reactor can flush, then retry the remainder. }
          CollectCiphertext;
        end;
      tsWantRead:
        begin
          { Should not happen on a write; treat as "come back later". }
          CollectCiphertext;
          Exit(True);
        end;
    else
      begin
        FState := tlsWrappedFailed;
        FErr := FTls.LastError;
        Exit(False);
      end;
    end;
  end;
  CollectCiphertext;
end;

function TTlsProtocol.StepHandshake: Boolean;
var
  St: TTlsStep;
begin
  Result := True;
  if FState <> tlsWrappedHandshake then
    Exit;
  St := FTls.Step;
  case St of
    tsDone: FState := tlsWrappedReady;
    tsWantRead: ;
    tsWantWrite: ;
    tsFailed:
      begin
        FState := tlsWrappedFailed;
        FErr := FTls.LastError;
        Result := False;
      end;
  end;
  CollectCiphertext;
end;

function TTlsProtocol.DrainPlaintext(var AAction: TProtocolAction): Boolean;
var
  Count: Integer;
  St: TTlsStep;
  Guard: Integer;
begin
  Result := True;
  Guard := 0;
  while FState = tlsWrappedReady do
  begin
    Inc(Guard);
    if Guard > PumpGuard then
      Break;
    Count := 0;
    St := FTls.Read(@FPlain[0], Length(FPlain), Count);
    if (St = tsDone) and (Count > 0) then
    begin
      if FInner <> nil then
      begin
        AAction := FInner.OnData(SliceOf(@FPlain[0], PtrUInt(Count)));
        if AAction = paUpgrade then
        begin
          { The inner protocol upgraded. Its parting output (the 101) still has
            to be encrypted and flushed BEFORE the swap, so push it now and stop
            draining. TakeUpgrade will hand out the successor. }
          FUpgradeReady := True;
          if not PushInnerOutput then
            Exit(False);
          CollectCiphertext;
          Exit(True);
        end;
        if not PushInnerOutput then
          Exit(False);
      end;
      Continue;
    end;
    if St = tsWantRead then
      Break;
    if St = tsDone then
    begin
      { tsDone with no bytes: the peer sent a clean close_notify. }
      FState := tlsWrappedClosed;
      AAction := paClose;
      Break;
    end;
    { tsFailed: a transport EOF without close_notify reads here - a possible
      truncation - and must close, not look like a normal end. }
    FState := tlsWrappedFailed;
    FErr := FTls.LastError;
    Exit(False);
  end;
  CollectCiphertext;
end;

function TTlsProtocol.Pump(var AAction: TProtocolAction): Boolean;
var
  Guard: Integer;
  Before: PtrUInt;
begin
  Result := True;
  AAction := paContinue;
  Guard := 0;
  repeat
    Inc(Guard);
    if Guard > PumpGuard then
      Break;
    Before := FOutLen;
    if FState = tlsWrappedHandshake then
    begin
      if not StepHandshake then
        Exit(False);
    end;
    if FState = tlsWrappedReady then
    begin
      if not DrainPlaintext(AAction) then
        Exit(False);
    end;
    if FState in [tlsWrappedFailed, tlsWrappedClosed] then
      Exit(FState = tlsWrappedClosed);
    if FUpgradeReady then
      Exit(True);
    { PROGRESS IS NEW CIPHERTEXT: if FOutLen did not grow, this pass produced
      nothing to send and there is nothing left to do.

      The old condition also required `AAction <> paRespond`, which is FALSE
      after the inner protocol has answered - so the loop ran to its 64-lap
      guard on EVERY request. That is the TLS throughput regression the full
      bench found (TLS cost -17.8% on the pre-Phase-4 baseline, -40.6% after
      the decorator): ~62 wasted mbedtls_ssl_read calls per request. It was
      always there, but only --ws connections paid it before Phase 4. }
  until FOutLen = Before;
  { KEEP paPark. This used to force paContinue unconditionally, which DISCARDED
    the inner protocol's park: a cache-aside handler that set TResponse.Await
    returned paPark, the wrapper turned it into paContinue, so the connection
    never entered ccWaiting and the producer's ResolveParked was a silent no-op
    - the client hung. Measured as: /health over TLS 200, GET /pg over TLS
    times out at 10 s with 0 bytes. }
  if (not FUpgradeReady) and (AAction <> paPark) then
    AAction := paContinue;
end;

function TTlsProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  if FState in [tlsWrappedFailed, tlsWrappedClosed] then
    Exit(paClose);

  if (AIncoming.Len > 0) and (AIncoming.P <> nil) then
  begin
    { COPY in - AIncoming is valid only for this call. }
    if not FTls.FeedCiphertext(AIncoming.P, AIncoming.Len) then
    begin
      { The carry buffer is full: refuse to buffer without bound and ask the
        reactor to flush first. }
      CollectCiphertext;
      Exit(paRespond);
    end;
  end;

  if not Pump(Result) then
    Exit(paClose);
  if FState = tlsWrappedFailed then
    Exit(paClose);
  if FUpgradeReady then
    Exit(paUpgrade);
  { THE INNER PROTOCOL PARKED (it set TResponse.Await and returned paPark):
    hand that back to the reactor so the connection enters ccWaiting. Nothing
    is being sent - a parked response has no bytes yet. }
  if Result = paPark then
    Exit(paPark);
  if FOutLen > 0 then
    Exit(paRespond);
  Result := paContinue;
end;

function TTlsProtocol.TakeOutput: TSlice;
begin
  { PULL THE INNER PROTOCOL WHEN OUR BUFFER IS EMPTY. OnData already does this
    during a read, but a STREAMED body is pulled by the reactor's write path:
    after the first flush it calls TakeOutput again, and with no readable event
    there is no OnData to trigger the next chunk. Without this the body stopped
    after the head - measured as 0 of 9000 bytes over TLS. }
  if (FOutLen = 0) and (FState in [tlsWrappedReady, tlsWrappedHandshake]) and
     (not FUpgradeReady) then
  begin
    PushInnerOutput;
    CollectCiphertext;
  end;
  if FOutLen = 0 then
    Exit(SliceEmpty);
  { Move the accumulated ciphertext into the HANDED buffer: the slice stays
    valid until the next TakeOutput even while FOut starts filling again. }
  SetLength(FHand, FOutLen);
  Move(FOut[0], FHand[0], FOutLen);
  Result := SliceOf(@FHand[0], FOutLen);
  FOutLen := 0;
end;

procedure TTlsProtocol.OnClosed;
begin
  FState := tlsWrappedClosed;
  if FInner <> nil then
    FInner.OnClosed;
  { A session handed to a SUCCESSOR wrapper must not be closed here - the
    successor is still using it. }
  if (FTls <> nil) and (not FSessionMoved) then
    FTls.Close;
end;

function TTlsProtocol.TakeUpgrade: IConnectionProtocol;
var
  Next: IConnectionProtocol;
  Sess: ITlsMemorySession;
begin
  Result := nil;
  if (not FUpgradeReady) or (FInner = nil) then
    Exit;
  Next := FInner.TakeUpgrade;
  if Next = nil then
    Exit;
  { DETACH the session before the reactor calls OnClosed on this wrapper: the
    successor owns the keys now. }
  Sess := FTls;
  FTls := nil;
  FSessionMoved := True;
  Result := TTlsProtocol.CreateAdopting(Next, Sess);
end;

function TTlsProtocol.OnResume: TProtocolAction;
var
  R: IResumableProtocol;
  Action: TProtocolAction;
begin
  { FORWARD TO THE INNER PROTOCOL, then encrypt whatever it produced. The
    wrapper never parks itself - the loop's park is on the inner protocol's
    behalf - so this is a straight pass-through plus the same output push the
    read path does. }
  if FState in [tlsWrappedFailed, tlsWrappedClosed] then
    Exit(paClose);
  if (FInner = nil) or (not Supports(FInner, IResumableProtocol, R)) then
    Exit(paContinue);

  Action := R.OnResume;
  if Action = paUpgrade then
  begin
    FUpgradeReady := True;
    PushInnerOutput;
    CollectCiphertext;
    Exit(paUpgrade);
  end;
  if not PushInnerOutput then
    Exit(paClose);
  CollectCiphertext;
  if FOutLen > 0 then
  begin
    if Action = paClose then
      Exit(paClose);
    Exit(paRespond);
  end;
  Result := Action;
end;

function TTlsProtocol.IsLongLived: Boolean;
begin
  Result := FInnerLongLived;
end;

function TTlsProtocol.HandshakePending: Boolean;
begin
  Result := FState = tlsWrappedHandshake;
end;

end.
