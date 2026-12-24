unit Wirthy.DbTls;
{ A CLIENT-SIDE TLS UPGRADE over a byte stream: the reactor-and-client
  independent piece the database state machines share.

  WHY A MEMORY SESSION AND NOT AN FD. A reactor protocol is handed BYTES
  (OnData) and returns BYTES (TakeOutput); it never owns a descriptor. The
  mbedTLS fd-backed session calls fpRecv/fpSend itself, which a reactor
  protocol must not do. `ITlsMemorySession` (`Wirthy.NetTls`) feeds and drains
  ciphertext IN MEMORY, so a state machine can sit behind it - the same reason
  `TTlsProtocol` exists for the inbound direction.

  THE HANDSHAKE IS PUMPED, NEVER LOOPED. `Start` performs one step; then each
  `FeedCipher` performs one step per readiness event. A loop inside would stall
  a reactor thread waiting for bytes that have not arrived.

  ROLE: trClient. The credentials come from `ResolveClientCredentials` over a
  `TTlsClientPolicy` - so verification is ON unless a caller explicitly asked
  for an insecure one. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.NetTls;

type
  TDbTls = class
  private
    FSession: ITlsMemorySession;
    FDone: Boolean;
    FErr: string;
    function DrainCipher: AnsiString;
    function DrainPlain: AnsiString;
  public
    constructor Create;
    destructor Destroy; override;

    { Begin the client handshake. Returns the first ciphertext to write (the
      ClientHello); False with AErr when the session cannot start. }
    function Start(const ACredentials: TTlsCredentials; out AErr: string): AnsiString;

    { Feed ciphertext from the socket; returns the ciphertext to write next,
      which may be '' when nothing is due. False with AErr on a TLS failure. }
    function FeedCipher(AData: PByte; ALen: PtrUInt; out AErr: string): AnsiString;

    { True once the handshake completed. }
    property HandshakeDone: Boolean read FDone;
    property LastError: string read FErr;

    { Encrypt plaintext for the socket. Returns the ciphertext, possibly ''. }
    function WritePlain(const AData: AnsiString): AnsiString;

    { Decrypt whatever plaintext is available. }
    function ReadPlain: AnsiString;
  end;

implementation

const
  Chunk = 16384;

constructor TDbTls.Create;
begin
  inherited Create;
  FDone := False;
  FErr := '';
  FSession := nil;
end;

destructor TDbTls.Destroy;
begin
  if FSession <> nil then
    FSession.Close;
  FSession := nil;
  inherited Destroy;
end;

function TDbTls.DrainCipher: AnsiString;
var
  Buf: array[0..Chunk - 1] of Byte;
  N: PtrUInt;
begin
  Result := '';
  if FSession = nil then
    Exit;
  while FSession.CiphertextPending > 0 do
  begin
    N := 0;
    if not FSession.TakeCiphertext(@Buf[0], SizeOf(Buf), N) then
      Break;
    if N = 0 then
      Break;
    SetLength(Result, Length(Result) + Integer(N));
    Move(Buf[0], Result[Length(Result) - Integer(N) + 1], N);
  end;
end;

function TDbTls.DrainPlain: AnsiString;
var
  Buf: array[0..Chunk - 1] of Byte;
  N: Integer;
  St: TTlsStep;
begin
  Result := '';
  if FSession = nil then
    Exit;
  repeat
    N := 0;
    St := FSession.Read(@Buf[0], SizeOf(Buf), N);
    if N > 0 then
    begin
      SetLength(Result, Length(Result) + N);
      Move(Buf[0], Result[Length(Result) - N + 1], N);
    end;
  until (N = 0) or (St = tsFailed) or (St = tsWantRead);
end;

function TDbTls.Start(const ACredentials: TTlsCredentials;
  out AErr: string): AnsiString;
var
  St: TTlsStep;
begin
  Result := '';
  AErr := '';
  FSession := NewTlsMemorySession;
  try
    St := FSession.StartMemory(ACredentials);
  except
    on E: Exception do
    begin
      FErr := E.Message;
      AErr := E.Message;
      Exit;
    end;
  end;
  case St of
    tsDone: FDone := True;
    tsWantRead, tsWantWrite: FDone := False;
    tsFailed:
    begin
      FErr := FSession.LastError;
      AErr := FErr;
      Exit;
    end;
  end;
  Result := DrainCipher;
end;

function TDbTls.FeedCipher(AData: PByte; ALen: PtrUInt;
  out AErr: string): AnsiString;
var
  St: TTlsStep;
begin
  Result := '';
  AErr := '';
  if FSession = nil then
  begin
    AErr := 'the TLS session was not started';
    Exit;
  end;
  if (ALen > 0) and (not FSession.FeedCiphertext(AData, ALen)) then
  begin
    FErr := 'TLS ciphertext buffer overflow';
    AErr := FErr;
    Exit;
  end;
  if not FDone then
  begin
    St := FSession.Step;
    case St of
      tsDone: FDone := True;
      tsWantRead, tsWantWrite: ;
      tsFailed:
      begin
        FErr := FSession.LastError;
        AErr := FErr;
        Exit;
      end;
    end;
  end;
  Result := DrainCipher;
end;

function TDbTls.WritePlain(const AData: AnsiString): AnsiString;
var
  N: Integer;
  St: TTlsStep;
  Off: Integer;
begin
  Result := DrainCipher;
  if (FSession = nil) or (Length(AData) = 0) then
    Exit;
  Off := 1;
  while Off <= Length(AData) do
  begin
    N := 0;
    St := FSession.Write(PAnsiChar(@AData[Off]), Length(AData) - Off + 1, N);
    if N <= 0 then
      Break;
    Inc(Off, N);
    if St = tsFailed then
      Break;
  end;
  Result := Result + DrainCipher;
end;

function TDbTls.ReadPlain: AnsiString;
begin
  Result := DrainPlain;
end;

end.
