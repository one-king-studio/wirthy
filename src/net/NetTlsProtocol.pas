unit NetTlsProtocol;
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

  WHAT IT DOES NOT DO YET: surface an inner protocol's UPGRADE (the WebSocket
  handshake). A TLS decorator that upgrades must re-wrap the replacement in a
  session that keeps the keys; that is a separate piece of work. An inner
  paUpgrade is therefore reported as paClose with FErr set, rather than
  silently dropping TLS.

  THREADING AND OWNERSHIP. Every method is called on the reactor thread, for one
  connection, never re-entrantly. The wrapper OWNS the inner protocol and frees
  it when the wrapper is freed. It never touches an fd.

  NOTHING RAISES PAST THE SEAM: an mbedTLS failure becomes paClose and is
  reported through LastError. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Slice, NetProtocol, NetTls;

type
  TTlsProtoState = (tlsWrappedHandshake, tlsWrappedReady, tlsWrappedFailed,
    tlsWrappedClosed);

  TTlsProtocol = class(TInterfacedObject, IConnectionProtocol)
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
    procedure CollectCiphertext;
    function PushInnerOutput: Boolean;
    function StepHandshake: Boolean;
    function DrainPlaintext(var AAction: TProtocolAction): Boolean;
    function Pump(var AAction: TProtocolAction): Boolean;
  public
    constructor Create(const ACredentials: TTlsCredentials;
      AInner: IConnectionProtocol);
    function OnData(const AIncoming: TSlice): TProtocolAction;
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
          { A TLS decorator cannot hand the reactor a plaintext replacement:
            the replacement would need the same keys. Refuse loudly. }
          FState := tlsWrappedFailed;
          FErr := 'an upgraded protocol cannot be carried over the TLS ' +
            'decorator yet';
          Exit(False);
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
  until (FOutLen = Before) and (AAction <> paRespond);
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
  if FOutLen > 0 then
    Exit(paRespond);
  Result := paContinue;
end;

function TTlsProtocol.TakeOutput: TSlice;
begin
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
  if FTls <> nil then
    FTls.Close;
end;

function TTlsProtocol.TakeUpgrade: IConnectionProtocol;
begin
  { TLS never upgrades the connection itself. }
  Result := nil;
end;

function TTlsProtocol.IsLongLived: Boolean;
begin
  Result := FInnerLongLived;
end;

end.
