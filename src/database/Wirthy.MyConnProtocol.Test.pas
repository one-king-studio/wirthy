unit Wirthy.MyConnProtocol.Test;
{ The MySQL IConnectionProtocol adapter: bytes in from a reactor, bytes out.

  NO SOCKET, NO REACTOR. The seam is OnData/TakeOutput, so a test is a byte
  array - the same discipline every protocol in this tree is held to.

  THE PROPERTY THAT MATTERS MOST is the buffering: a reactor hands over whatever
  the socket had, which is as likely to be half a packet as three of them. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.MyProtocol, Wirthy.MyConn,
  Wirthy.MyConnProtocol, Wirthy.NetTlsClient;

type
  TMyConnProtocolTest = class(TTestCase)
  private
    FProto: TMyConnProtocol;
    function Feed(const ABytes: AnsiString): TProtocolAction;
    function Greeting: AnsiString;
    function OkPayload: AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TheGreetingInOneReadProducesTheHandshakeResponse;
    procedure AHalfPacketNeedsMoreAndIsRetained;
    procedure APacketSplitAcrossTwoReadsCompletes;
    procedure TakeOutputClearsThePendingBytes;
    procedure AServerErrorClosesTheProtocol;
    procedure OnClosedIsSticky;
    procedure TakeUpgradeIsNilAndItIsALongLivedConnection;
    procedure AnEmptySliceIsContinueNotProgress;
    { THE ADAPTER DOES TLS WITHOUT KNOWING TLS EXISTS. `UseTls` makes the
      greeting produce an SSLRequest AND a ClientHello through TakeOutput - the
      adapter simply forwards FeedBytes' answer. This is the test the handoff
      asked for: the previous TLS evidence for the adapter was a spike. }
    procedure WithUseTlsTheGreetingProducesSslRequestAndClientHello;
  end;

implementation

const
  GreetingBytes =
    #10'9.7.4'#0 +
    #$5E#$00#$00#$00 + 'b6-cH' + #$02 + #$12 +
    #$02 + #$00 + #$FF + #$FF + #$FF + #$02 + #$00 + #$FF + #$DF +
    #$15 + #$00#$00#$00#$00#$00#$00#$00#$00#$00#$00 +
    '<7J)F:'#10#$17'q[bQ'#0 +
    'caching_sha2_password'#0;

function TMyConnProtocolTest.Greeting: AnsiString;
begin
  Result := MyFrame(0, GreetingBytes);
end;

function TMyConnProtocolTest.OkPayload: AnsiString;
begin
  Result := MyFrame(2, #$00#$00#$00#$02#$00#$00#$00);
end;

function TMyConnProtocolTest.Feed(const ABytes: AnsiString): TProtocolAction;
begin
  Result := FProto.OnData(SliceOf(PByte(PAnsiChar(ABytes)), PtrUInt(Length(ABytes))));
end;

procedure TMyConnProtocolTest.SetUp;
var
  Cfg: TMyConnConfig;
begin
  Cfg.UseTls := False;
  Cfg.Host := '';
  Cfg.User := 'root';
  Cfg.Password := '';
  Cfg.Database := '';
  Cfg.Slot := 1;
  Cfg.Wake := nil;
  FProto := TMyConnProtocol.Create(nil, 1, Cfg);
end;

procedure TMyConnProtocolTest.TearDown;
begin
  FreeAndNil(FProto);
end;

procedure TMyConnProtocolTest.TheGreetingInOneReadProducesTheHandshakeResponse;
var
  Act: TProtocolAction;
begin
  { NO START CALL: MySQL's server speaks first, so the first bytes in are the
    greeting and the first bytes out are the handshake response. }
  Act := Feed(Greeting);
  AssertEquals('wants to write', Ord(paRespond), Ord(Act));
  AssertTrue('there are bytes to take', FProto.TakeOutput.Len > 0);
  AssertEquals('authenticating', Ord(mcAuthenticating), Ord(FProto.Conn.State));
end;

procedure TMyConnProtocolTest.AHalfPacketNeedsMoreAndIsRetained;
var
  Act: TProtocolAction;
  G: AnsiString;
begin
  G := Greeting;
  Act := Feed(Copy(G, 1, 6));
  AssertEquals('needs more', Ord(paContinue), Ord(Act));
  AssertEquals('still waiting for the greeting', Ord(mcGreeting),
    Ord(FProto.Conn.State));
end;

procedure TMyConnProtocolTest.APacketSplitAcrossTwoReadsCompletes;
var
  Act: TProtocolAction;
  G: AnsiString;
begin
  G := Greeting;
  Act := Feed(Copy(G, 1, 20));
  AssertEquals('not yet', Ord(paContinue), Ord(Act));
  Act := Feed(Copy(G, 21, Length(G) - 20));
  AssertEquals('now it answers', Ord(paRespond), Ord(Act));
end;

procedure TMyConnProtocolTest.TakeOutputClearsThePendingBytes;
var
  First, Second: TSlice;
begin
  Feed(Greeting);
  First := FProto.TakeOutput;
  AssertTrue('something was pending', First.Len > 0);
  Second := FProto.TakeOutput;
  AssertEquals('a second take is empty', 0, Int64(Second.Len));
end;

procedure TMyConnProtocolTest.AServerErrorClosesTheProtocol;
var
  Act: TProtocolAction;
begin
  Feed(Greeting);
  FProto.TakeOutput;
  { an ERR packet during auth }
  Act := Feed(MyFrame(2, #$FF#$15#$04'#42000' + 'Access denied'));
  AssertEquals('failed, so close', Ord(paClose), Ord(Act));
  AssertEquals('and the state says so', Ord(mcFailed), Ord(FProto.Conn.State));
end;

procedure TMyConnProtocolTest.OnClosedIsSticky;
begin
  FProto.OnClosed;
  AssertEquals('a closed protocol closes', Ord(paClose), Ord(Feed('')));
end;

procedure TMyConnProtocolTest.TakeUpgradeIsNilAndItIsALongLivedConnection;
begin
  AssertTrue('no upgrade', FProto.TakeUpgrade = nil);
  AssertTrue('long-lived', FProto.IsLongLived);
end;

procedure TMyConnProtocolTest.AnEmptySliceIsContinueNotProgress;
begin
  AssertEquals('continue', Ord(paContinue), Ord(Feed('')));
end;

procedure TMyConnProtocolTest.WithUseTlsTheGreetingProducesSslRequestAndClientHello;
var
  Act: TProtocolAction;
  Out_: TSlice;
  Cfg: TMyConnConfig;
  Proto: TMyConnProtocol;
begin
  { A FRESH ADAPTER WITH UseTls, because the shared FProto in SetUp is
    plaintext. The adapter itself has no TLS code - it calls FeedBytes and
    forwards whatever comes back - so this asserts that the whole TLS start
    (SSLRequest + the first ClientHello flight) reaches TakeOutput through the
    seam unchanged. A spike proved this once; this is the test. }
  Cfg.UseTls := True;
  Cfg.Host := '127.0.0.1';
  Cfg.User := 'root';
  Cfg.Password := '';
  Cfg.Database := '';
  Cfg.Slot := 2;
  Cfg.Wake := nil;
  Cfg.TlsPolicy := InsecureTlsClientPolicy;
  Proto := TMyConnProtocol.Create(nil, 2, Cfg);
  try
    Act := Proto.OnData(SliceOf(PByte(PAnsiChar(Greeting)),
      PtrUInt(Length(Greeting))));
    AssertEquals('wants to write', Ord(paRespond), Ord(Act));
    Out_ := Proto.TakeOutput;
    { 4-byte frame + 32-byte SSLRequest payload, then a TLS handshake record. }
    AssertTrue('the SSLRequest and a ClientHello were queued',
      Out_.Len > 36);
    AssertEquals('SSLRequest payload length', 32,
      Integer(Out_.P[0]) or (Integer(Out_.P[1]) shl 8) or
      (Integer(Out_.P[2]) shl 16));
    AssertEquals('SSLRequest is sequence 1', 1, Integer(Out_.P[3]));
    AssertEquals('a TLS handshake record follows', $16, Integer(Out_.P[36]));
    AssertTrue('and the connection is handshaking',
      (Proto.Conn.State = mcTlsRequest) or
      (Proto.Conn.State = mcTlsHandshake));
  finally
    Proto.Free;
  end;
end;

initialization
  RegisterTest(TMyConnProtocolTest);
end.
