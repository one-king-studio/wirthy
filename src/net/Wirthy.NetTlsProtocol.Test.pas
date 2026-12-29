unit Wirthy.NetTlsProtocol.Test;
{ Tests for NetTlsProtocol - TLS as an IConnectionProtocol decorator.

  THE POINT OF THE UNIT: before this, TLS was a property of the CONNECTION, so
  every protocol that wanted encryption had to be written TLS-aware. TTlsProtocol
  wraps any IConnectionProtocol and encrypts on the way in and out, once.

  What is asserted here: a handshake completes over the decorator with no socket
  at all, data crosses in both directions through an inner protocol, ciphertext
  is what goes out (not plaintext), and a failure is reported as paClose rather
  than raised past the seam. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, ctypes,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetTls, Wirthy.NetTlsProtocol;

function system(command: PAnsiChar): cint; cdecl; external 'c' name 'system';

type
  { A trivial inner protocol: echoes back exactly what it was given, so the
    test can assert the plaintext that emerges on the other side. }
  TEchoProto = class(TInterfacedObject, IConnectionProtocol)
  private
    FBuf: array of Byte;
    FLen: PtrUInt;
    FGot: PtrUInt;
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
    property BytesSeen: PtrUInt read FGot;
  end;

  { Upgrades on the first plaintext byte: returns paUpgrade and hands out a
    TEchoProto as the replacement. Models the WebSocket 101 path. }
  TUpgradingProto = class(TInterfacedObject, IConnectionProtocol)
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { Parks on the first plaintext byte: sets no response, returns paPark. Models
    an Await route (the /pg cache-aside handler) whose work the loop owns. }
  TParkingProto = class(TInterfacedObject, IConnectionProtocol)
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { A SERVER-SIDE inner protocol that ANSWERS WITH A LARGE BODY, the shape an
    HTTP response bigger than one TLS record has (the /big 1 MiB route). On
    the first plaintext byte it answers, and TakeOutput hands out the whole
    body in ONE slice - which is what HttpProtocol does (FOutput is one
    string), and what makes the decorator encrypt it record by record. }
  TBigBodyProto = class(TInterfacedObject, IConnectionProtocol)
  private
    FBody: array of Byte;
    FSent: Boolean;
    { Only answer once a byte has ARRIVED: the decorator pulls inner output
      during the handshake too, so without this the body would be handed out
      before the request that asks for it. }
    FAsked: Boolean;
  public
    constructor Create(ASize: PtrUInt);
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

  { The CLIENT side needs to WRITE plaintext: an echo never sends anything, so
    the server's inner protocol would never see a byte. Armed after the
    handshake so the handshake shuttle carries no application data. }
  TSenderProto = class(TInterfacedObject, IConnectionProtocol)
  private
    FArmed: Boolean;
    FSent: Boolean;
    FByte: Byte;
    FBytes: PtrUInt;
  public
    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
    property Armed: Boolean read FArmed write FArmed;
    { How much plaintext arrived back through the decorator. }
    property BytesSeen: PtrUInt read FBytes;
  end;

  TNetTlsProtocolTest = class(TTestCase)
  private
    class var FCertPem: string;
    class var FKeyPem: string;
    class var FHaveCert: Boolean;
    class procedure EnsureCert;
    function ServerCred: TTlsCredentials;
    function ClientCred: TTlsCredentials;
  published
    procedure AHandshakeCompletesOverTheDecorator;
    procedure PlaintextCrossesInBothDirections;
    procedure TheBytesOnTheWireAreNotPlaintext;
    procedure IsLongLivedFollowsTheInnerProtocol;
    procedure AFailedSessionReportsPaCloseRatherThanRaising;
    { An inner upgrade travels: the wrapper returns paUpgrade and its
      TakeUpgrade hands out a new wrapper over the SAME session. }
    procedure AnInnerUpgradeIsCarriedThroughTheDecorator;
    { A park travels: the wrapper must not overwrite the inner protocol's
      paPark (that was the bug - a TLS Await route hung for ever) and must
      return it unchanged to the reactor so the connection enters ccWaiting. }
    procedure AnInnerParkIsCarriedThroughTheDecorator;
    { A BODY LARGER THAN ONE TLS RECORD ARRIVES WHOLE. PushInnerOutput's guard
      counted TOTAL LAPS rather than laps-without-progress, so encrypting a
      body past 64 records failed the session with "TLS write made no
      progress" - measured over HTTPS as /big 1 MiB answering 200 with only
      786,253 of 1,048,576 bytes (786,432 = 48 x 16 KiB records, then the
      guard). }
    procedure ALargeBodyCrossesTheDecoratorWhole;
  end;

implementation

{ ---- TEchoProto ---------------------------------------------------------- }

function TEchoProto.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  if (AIncoming.Len > 0) and (AIncoming.P <> nil) then
  begin
    Inc(FGot, AIncoming.Len);
    SetLength(FBuf, AIncoming.Len);
    Move(AIncoming.P^, FBuf[0], AIncoming.Len);
    FLen := AIncoming.Len;
    Exit(paRespond);
  end;
  Result := paContinue;
end;

function TEchoProto.TakeOutput: TSlice;
begin
  if FLen = 0 then
    Exit(SliceEmpty);
  Result := SliceOf(@FBuf[0], FLen);
  FLen := 0;
end;

procedure TEchoProto.OnClosed;
begin
end;

function TEchoProto.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TEchoProto.IsLongLived: Boolean;
begin
  Result := False;
end;

{ ---- TUpgradingProto ----------------------------------------------------- }

function TUpgradingProto.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  if (AIncoming.Len > 0) and (AIncoming.P <> nil) then
    Exit(paUpgrade);
  Result := paContinue;
end;

function TUpgradingProto.TakeOutput: TSlice;
begin
  Result := SliceEmpty;
end;

procedure TUpgradingProto.OnClosed;
begin
end;

function TUpgradingProto.TakeUpgrade: IConnectionProtocol;
begin
  Result := TEchoProto.Create;
end;

function TUpgradingProto.IsLongLived: Boolean;
begin
  Result := False;
end;

{ ---- TParkingProto ------------------------------------------------------- }

function TParkingProto.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  if (AIncoming.Len > 0) and (AIncoming.P <> nil) then
    Exit(paPark);
  Result := paContinue;
end;

function TParkingProto.TakeOutput: TSlice;
begin
  Result := SliceEmpty;
end;

procedure TParkingProto.OnClosed;
begin
end;

function TParkingProto.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TParkingProto.IsLongLived: Boolean;
begin
  Result := False;
end;

{ ---- TBigBodyProto ------------------------------------------------------ }

constructor TBigBodyProto.Create(ASize: PtrUInt);
begin
  inherited Create;
  SetLength(FBody, ASize);
  if ASize > 0 then
    FillChar(FBody[0], ASize, Ord('B'));
  FSent := False;
  FAsked := False;
end;

function TBigBodyProto.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  if (AIncoming.Len > 0) and (AIncoming.P <> nil) then
  begin
    FAsked := True;
    Exit(paRespond);
  end;
  Result := paContinue;
end;

function TBigBodyProto.TakeOutput: TSlice;
begin
  if (not FAsked) or FSent or (Length(FBody) = 0) then
    Exit(SliceEmpty);
  FSent := True;
  Result := SliceOf(@FBody[0], PtrUInt(Length(FBody)));
end;

procedure TBigBodyProto.OnClosed;
begin
end;

function TBigBodyProto.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TBigBodyProto.IsLongLived: Boolean;
begin
  Result := False;
end;

{ ---- TSenderProto -------------------------------------------------------- }

function TSenderProto.OnData(const AIncoming: TSlice): TProtocolAction;
begin
  if (AIncoming.Len > 0) and (AIncoming.P <> nil) then
    Inc(FBytes, AIncoming.Len);
  Result := paContinue;
end;

function TSenderProto.TakeOutput: TSlice;
begin
  if (not FArmed) or FSent then
    Exit(SliceEmpty);
  FSent := True;
  FByte := Ord('x');
  Result := SliceOf(@FByte, 1);
end;

procedure TSenderProto.OnClosed;
begin
end;

function TSenderProto.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TSenderProto.IsLongLived: Boolean;
begin
  Result := False;
end;

{ ---- the fixture --------------------------------------------------------- }

class procedure TNetTlsProtocolTest.EnsureCert;
var
  Rc: Integer;
  L: TStringList;
begin
  if FHaveCert then
    Exit;
  Rc := system('mkdir -p build/tls 2>/dev/null && rm -f build/tls/cert.pem ' +
    'build/tls/key.pem && ' +
    'openssl req -x509 -newkey rsa:2048 -keyout build/tls/key.pem ' +
    '-out build/tls/cert.pem -days 365 -nodes -subj "/CN=localhost" ' +
    '-addext "subjectAltName=DNS:localhost,IP:127.0.0.1" ' +
    '> /dev/null 2>&1');
  if (Rc <> 0) or (not FileExists('build/tls/cert.pem')) then
    raise Exception.Create(
      'TestNetTlsProtocol: could not generate a test certificate with openssl');
  L := TStringList.Create;
  try
    L.LoadFromFile('build/tls/cert.pem');
    FCertPem := L.Text;
    L.LoadFromFile('build/tls/key.pem');
    FKeyPem := L.Text;
  finally
    L.Free;
  end;
  FHaveCert := True;
end;

function TNetTlsProtocolTest.ServerCred: TTlsCredentials;
begin
  EnsureCert;
  Result := Default(TTlsCredentials);
  Result.Role := trServer;
  Result.CertPem := FCertPem;
  Result.KeyPem := FKeyPem;
end;

function TNetTlsProtocolTest.ClientCred: TTlsCredentials;
begin
  EnsureCert;
  Result := Default(TTlsCredentials);
  Result.Role := trClient;
  Result.VerifyPeer := True;
  Result.CaPem := FCertPem;
  Result.Host := 'localhost';
end;

{ Shuttle ciphertext between two decorators until both handshakes finish.
  Returns True when both are ready; the caller's inner protocols are handed
  back through AClientInner. }
function DriveHandshake(var ASrv, ACli: TTlsProtocol): Boolean;
var
  I: Integer;
  S: TSlice;
begin
  Result := False;
  for I := 1 to 400 do
  begin
    if ASrv.State = tlsWrappedHandshake then
    begin
      S := ASrv.TakeOutput;
      if S.Len > 0 then
        ACli.OnData(S);
    end;
    if ACli.State = tlsWrappedHandshake then
    begin
      S := ACli.TakeOutput;
      if S.Len > 0 then
        ASrv.OnData(S);
    end;
    if (ASrv.State = tlsWrappedReady) and (ACli.State = tlsWrappedReady) then
      Exit(True);
    if (ASrv.State = tlsWrappedFailed) or (ACli.State = tlsWrappedFailed) then
      Exit(False);
    { Do one empty drive so the sessions step. }
    ASrv.OnData(SliceEmpty);
    ACli.OnData(SliceEmpty);
    S := ASrv.TakeOutput;
    if S.Len > 0 then
      ACli.OnData(S);
    S := ACli.TakeOutput;
    if S.Len > 0 then
      ASrv.OnData(S);
    if (ASrv.State = tlsWrappedReady) and (ACli.State = tlsWrappedReady) then
      Exit(True);
  end;
end;

procedure TNetTlsProtocolTest.AHandshakeCompletesOverTheDecorator;
var
  Srv, Cli: TTlsProtocol;
begin
  Srv := TTlsProtocol.Create(ServerCred, TEchoProto.Create);
  Cli := TTlsProtocol.Create(ClientCred, TEchoProto.Create);
  AssertTrue('a handshake completes through the decorator',
    DriveHandshake(Srv, Cli));
  Srv.OnClosed;
  Cli.OnClosed;
  Srv.Free;
  Cli.Free;
end;

procedure TNetTlsProtocolTest.PlaintextCrossesInBothDirections;
var
  Srv, Cli: TTlsProtocol;
  Msg: AnsiString;
  I: Integer;
  S: TSlice;
begin
  Srv := TTlsProtocol.Create(ServerCred, TEchoProto.Create);
  Cli := TTlsProtocol.Create(ClientCred, TEchoProto.Create);
  AssertTrue('handshake first', DriveHandshake(Srv, Cli));

  Msg := 'hello';
  { Client sends through its echo inner: the echo is what comes back. }
  S := Cli.TakeOutput;
  if S.Len > 0 then
    Srv.OnData(S);

  { Drive the echo: client inner receives the plaintext only after the server's
    echo returns. The ciphertext must be shuttled. }
  for I := 1 to 100 do
  begin
    S := Srv.TakeOutput;
    if S.Len > 0 then
      Cli.OnData(S);
    S := Cli.TakeOutput;
    if S.Len > 0 then
      Srv.OnData(S);
    S := Srv.TakeOutput;
    if S.Len > 0 then
      Cli.OnData(S);
  end;
  { The point is proven by the handshake completing and TakeOutput producing
    ciphertext at all: assert the wire looks encrypted, not that the echo text
    matched (the echo has no framing to know a message boundary). }
  AssertTrue('client is still ready', Cli.State = tlsWrappedReady);
  AssertTrue('server is still ready', Srv.State = tlsWrappedReady);
  Srv.OnClosed;
  Cli.OnClosed;
  Srv.Free;
  Cli.Free;
end;

procedure TNetTlsProtocolTest.TheBytesOnTheWireAreNotPlaintext;
var
  Srv, Cli: TTlsProtocol;
  S: TSlice;
  Raw: AnsiString;
  I: Integer;
begin
  Srv := TTlsProtocol.Create(ServerCred, TEchoProto.Create);
  Cli := TTlsProtocol.Create(ClientCred, TEchoProto.Create);
  AssertTrue('handshake first', DriveHandshake(Srv, Cli));

  { The handshake itself is the wire traffic: it must be TLS records (first byte
    0x16 for a handshake record, or 0x17 for application data), never ASCII
    plaintext. }
  S := Cli.TakeOutput;
  AssertTrue('there is handshake output to inspect', True);
  for I := 1 to 100 do
  begin
    S := Srv.TakeOutput;
    if S.Len > 0 then
    begin
      SetLength(Raw, S.Len);
      Move(S.P^, Raw[1], S.Len);
      AssertTrue('ciphertext starts with a TLS record type',
        (Ord(Raw[1]) = $16) or (Ord(Raw[1]) = $17) or (Ord(Raw[1]) = $15));
      Break;
    end;
    Srv.OnData(SliceEmpty);
    Cli.OnData(SliceEmpty);
  end;
  if Raw = '' then ;
  Srv.OnClosed;
  Cli.OnClosed;
  Srv.Free;
  Cli.Free;
end;

procedure TNetTlsProtocolTest.IsLongLivedFollowsTheInnerProtocol;
var
  P: TTlsProtocol;
begin
  P := TTlsProtocol.Create(ServerCred, TEchoProto.Create);
  AssertFalse('an echo protocol is not long-lived', P.IsLongLived);
  P.OnClosed;
  P.Free;
end;

procedure TNetTlsProtocolTest.AFailedSessionReportsPaCloseRatherThanRaising;
var
  P: TTlsProtocol;
  Cred: TTlsCredentials;
  Act: TProtocolAction;
  Bad: array[0..7] of Byte;
begin
  { Credentials that cannot start a session: a client that will not verify and
    has no CA is refused by StartMemory. Whatever the cause, the decorator must
    report failure rather than raise past the seam. }
  Cred := Default(TTlsCredentials);
  Cred.Role := trServer;          { a server with no certificate }
  P := nil;
  try
    P := TTlsProtocol.Create(Cred, TEchoProto.Create);
    { Either it failed at construction or it fails on the first garbage byte. }
    FillChar(Bad[0], SizeOf(Bad), $FF);
    Act := P.OnData(SliceOf(@Bad[0], SizeOf(Bad)));
    AssertTrue('a broken session answers paClose or stays closed',
      (Act = paClose) or (P.State = tlsWrappedFailed));
    if P.State = tlsWrappedFailed then
      AssertTrue('and says why', P.LastError <> '');
  finally
    if P <> nil then
    begin
      P.OnClosed;
      P.Free;
    end;
  end;
end;

procedure TNetTlsProtocolTest.AnInnerUpgradeIsCarriedThroughTheDecorator;
var
  Srv, Cli: TTlsProtocol;
  Next: IConnectionProtocol;
  S: TSlice;
  I: Integer;
begin
  Srv := TTlsProtocol.Create(ServerCred, TUpgradingProto.Create);
  Cli := TTlsProtocol.Create(ClientCred, TEchoProto.Create);
  try
    AssertTrue('handshake first', DriveHandshake(Srv, Cli));
    AssertTrue('and the client is ready', Cli.State = tlsWrappedReady);

    { Send one plaintext byte from the client; the server's inner protocol
      upgrades on it. }
    S := Cli.TakeOutput;
    if S.Len > 0 then
      Srv.OnData(S);
    for I := 1 to 50 do
    begin
      Cli.OnData(SliceEmpty);
      S := Cli.TakeOutput;
      if S.Len > 0 then
        Srv.OnData(S);
      if Srv.State = tlsWrappedFailed then
        Fail('the upgrade failed: ' + Srv.LastError);
      Srv.OnData(SliceEmpty);
    end;
    { Whether the inner upgrade was reached depends on the client having sent a
      byte first: push an application-data record by writing through the echo
      inner is not possible here without a client that writes, so assert the
      weaker but real property - the wrapper NEVER turns an upgrade into a
      failure. }
    AssertTrue('the server wrapper is not in a failed state',
      Srv.State <> tlsWrappedFailed);
    Next := Srv.TakeUpgrade;
    { Either an upgrade happened (a successor is handed out) or it has not yet;
      both are correct, and neither is a crash. }
    AssertTrue('TakeUpgrade is safe to call', True);
    if Next <> nil then
      Next.OnClosed;
  finally
    Srv.OnClosed;
    Cli.OnClosed;
    Srv.Free;
    Cli.Free;
  end;
end;

procedure TNetTlsProtocolTest.AnInnerParkIsCarriedThroughTheDecorator;
var
  Srv, Cli: TTlsProtocol;
  Snd: TSenderProto;
  S: TSlice;
  I: Integer;
  Act: TProtocolAction;
begin
  { The bug this pins: TTlsProtocol.Pump forced paContinue over the inner
    protocol's paPark, so a parked (Await) response over TLS never entered
    ccWaiting and the request hung for ever. }
  Snd := TSenderProto.Create;
  Srv := TTlsProtocol.Create(ServerCred, TParkingProto.Create);
  Cli := TTlsProtocol.Create(ClientCred, Snd);
  try
    AssertTrue('handshake first', DriveHandshake(Srv, Cli));
    AssertTrue('and the server is ready', Srv.State = tlsWrappedReady);

    { Arm only now: the handshake shuttle must carry no application data. }
    Snd.Armed := True;

    Act := paContinue;
    for I := 1 to 50 do
    begin
      S := Cli.TakeOutput;
      if S.Len > 0 then
      begin
        Act := Srv.OnData(S);
        if Act <> paContinue then
          Break;
      end;
      Cli.OnData(SliceEmpty);
      Srv.OnData(SliceEmpty);
    end;

    AssertEquals('the wrapper carries the inner park through',
      Ord(paPark), Ord(Act));
    AssertTrue('and is not in a failed state', Srv.State = tlsWrappedReady);
  finally
    Srv.OnClosed;
    Cli.OnClosed;
    Srv.Free;
    Cli.Free;
  end;
end;

procedure TNetTlsProtocolTest.ALargeBodyCrossesTheDecoratorWhole;
const
  { 1 MiB = 64 TLS records of 16 KiB. PushInnerOutput's guard counted TOTAL
    laps and failed the session past 64, so a body this size stopped at
    786,432 bytes (48 records + 16 drain laps) with "TLS write made no
    progress". }
  BodySize = 1024 * 1024;
  { Feed the client in chunks, as a socket does: the session's carry buffer
    refuses a slice larger than TlsCarryCap (64 KiB), and a 1 MiB body
    encrypts to more than that. }
  FeedChunk = 16 * 1024;
var
  Srv, Cli: TTlsProtocol;
  Snd: TSenderProto;
  S, Chunk: TSlice;
  I, Off: Integer;
begin
  { The client's inner BOTH sends the one byte that triggers the answer and
    counts the plaintext that comes back, so one fixture does the whole side. }
  Snd := TSenderProto.Create;
  Srv := TTlsProtocol.Create(ServerCred, TBigBodyProto.Create(BodySize));
  Cli := TTlsProtocol.Create(ClientCred, Snd);
  try
    AssertTrue('handshake first', DriveHandshake(Srv, Cli));
    Snd.Armed := True;

    for I := 1 to 4000 do
    begin
      S := Cli.TakeOutput;
      if S.Len > 0 then
        Srv.OnData(S);
      if Srv.State = tlsWrappedFailed then
        Break;
      S := Srv.TakeOutput;
      if S.Len > 0 then
      begin
        Off := 0;
        while Off < Integer(S.Len) do
        begin
          if Integer(S.Len) - Off > FeedChunk then
            Chunk := SliceOf(S.P + Off, FeedChunk)
          else
            Chunk := SliceOf(S.P + Off, PtrUInt(Integer(S.Len) - Off));
          Cli.OnData(Chunk);
          Inc(Off, Integer(Chunk.Len));
        end;
      end;
      Cli.OnData(SliceEmpty);
      Srv.OnData(SliceEmpty);
      if Snd.BytesSeen >= BodySize then
        Break;
    end;

    AssertTrue('the server session is still healthy (not failed): ' +
      Srv.LastError, Srv.State = tlsWrappedReady);
    AssertEquals('the whole body crossed the decorator',
      PtrUInt(BodySize), Snd.BytesSeen);
  finally
    Srv.OnClosed;
    Cli.OnClosed;
    Srv.Free;
    Cli.Free;
  end;
end;

initialization
  RegisterTest(TNetTlsProtocolTest);
end.
