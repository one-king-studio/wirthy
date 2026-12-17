unit Wirthy.HttpWebSocketUpgrade.Test;
{ The RFC 6455 opening handshake.

  THE ACCEPT KEY IS THE POINT. Everything else here is header plumbing that a
  browser rejects loudly. A wrong accept key produces a handshake that fails with
  no useful error anywhere, so it gets the RFC's own worked vector rather than a
  value this test computed itself - a test that derives its expectation from the
  code it is testing proves only self-consistency. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.NetWebSocketAccept, Wirthy.HttpTypes, Wirthy.HttpParser,
  Wirthy.HttpResponse, Wirthy.HttpWebSocketUpgrade;

type
  THttpWebSocketUpgradeTest = class(TTestCase)
  private
    FArena: TArena;
    FArenaReady: Boolean;
    FRespHeaders: array[0..15] of THeader;
    FHeaders: array[0..31] of THeader;
    FReq: TRequest;
    { Parse a raw request so the check runs against real parsed headers rather
      than a hand-built record that might not match what the parser produces. }
    function Parse(const ARaw: string): Boolean;
    function MakeRequest(const AExtraHeaders: string): string;
  protected
    { TArena.Init allocates a slab that Done must release. Without this the leak
      gate reported 65,536 unfreed bytes - one slab - and nothing else pointed at
      it. }
    procedure TearDown; override;
  published
    { ---- the one with a single right answer ---- }
    procedure TheRfcHandshakeVectorIsReproduced;

    { ---- base64, which the accept key rests on ---- }
    procedure Base64RoundTrips;
    procedure Base64EncodesKnownVectors;
    procedure Base64DecodeRejectsGarbage;

    { ---- a good handshake ---- }
    procedure AValidUpgradeIsAccepted;
    procedure TheResponseIs101WithTheRightHeaders;

    { ---- refusals ---- }
    procedure APostIsRefused;
    procedure AnHttp10RequestIsRefused;
    procedure AMissingUpgradeHeaderIsRefused;
    procedure AConnectionHeaderWithoutUpgradeTokenIsRefused;
    procedure AConnectionHeaderWithExtraTokensIsAccepted;
    procedure AMissingKeyIsRefused;
    procedure AKeyOfTheWrongLengthIsRefused;
    procedure AWrongVersionIsRefusedWith426;
  end;

implementation

procedure THttpWebSocketUpgradeTest.TearDown;
begin
  if FArenaReady then
  begin
    FArena.Done;
    FArenaReady := False;
  end;
  inherited TearDown;
end;

function THttpWebSocketUpgradeTest.Parse(const ARaw: string): Boolean;
var
  Res: TParseResult;
begin
  Res := ParseRequest(SliceOf(PAnsiChar(ARaw), PtrUInt(Length(ARaw))),
    DefaultParseLimits, @FHeaders[0], Length(FHeaders), FReq);
  Result := Res.Outcome = poAccepted;
end;

function THttpWebSocketUpgradeTest.MakeRequest(const AExtraHeaders: string): string;
begin
  Result := 'GET /chat HTTP/1.1'#13#10 +
    'Host: server.example.com'#13#10 +
    'Upgrade: websocket'#13#10 +
    'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='#13#10 +
    'Sec-WebSocket-Version: 13'#13#10 +
    AExtraHeaders +
    #13#10;
end;

{ RFC 6455 1.3, verbatim. This is the acceptance criterion from the SPEC: it is
  the one piece of the handshake that is pure computation and therefore has one
  right answer. }
procedure THttpWebSocketUpgradeTest.TheRfcHandshakeVectorIsReproduced;
begin
  AssertEquals('the RFC vector',
    's3pPLMBiTxaQ9kYGzzhZRbK+xOo=',
    WsAcceptKey('dGhlIHNhbXBsZSBub25jZQ=='));
end;

procedure THttpWebSocketUpgradeTest.Base64RoundTrips;
var
  Raw: TBytes;
  Src: AnsiString;
  Enc: string;
begin
  Src := 'the quick brown fox jumps over it';
  AssertTrue('decode', WsBase64Decode(WsBase64Encode(PByte(PAnsiChar(Src)),
    PtrUInt(Length(Src))), Raw));
  AssertEquals('length', Length(Src), Length(Raw));
  AssertTrue('content', CompareMem(@Raw[0], PAnsiChar(Src), Length(Src)));
end;

procedure THttpWebSocketUpgradeTest.Base64EncodesKnownVectors;
var
  B: array[0..2] of Byte;
begin
  { RFC 4648 vectors, so the padding rules are checked against an authority. }
  B[0] := Ord('M'); B[1] := Ord('a'); B[2] := Ord('n');
  AssertEquals('Man', 'TWFu', WsBase64Encode(@B[0], 3));
  B[0] := Ord('M'); B[1] := Ord('a');
  AssertEquals('Ma', 'TWE=', WsBase64Encode(@B[0], 2));
  B[0] := Ord('M');
  AssertEquals('M', 'TQ==', WsBase64Encode(@B[0], 1));
end;

procedure THttpWebSocketUpgradeTest.Base64DecodeRejectsGarbage;
var
  Raw: TBytes;
begin
  AssertFalse('not base64', WsBase64Decode('!!!!', Raw));
end;

procedure THttpWebSocketUpgradeTest.AValidUpgradeIsAccepted;
var
  C: TWsUpgradeCheck;
begin
  AssertTrue('request parses', Parse(MakeRequest('')));
  C := WsCheckUpgrade(FReq);
  AssertTrue('accepted: ' + C.Reason, C.Ok);
  AssertEquals('key captured', 'dGhlIHNhbXBsZSBub25jZQ==', C.ClientKey);
end;

procedure THttpWebSocketUpgradeTest.TheResponseIs101WithTheRightHeaders;
var
  C: TWsUpgradeCheck;
  Resp: TResponse;
begin
  AssertTrue('request parses', Parse(MakeRequest('')));
  C := WsCheckUpgrade(FReq);
  AssertTrue('accepted: ' + C.Reason, C.Ok);
  { TResponse is a record that needs storage and an arena: a Default() one has no
    header capacity, and SetHeader fails with "too many headers (0)". }
  FArena.Init(64 * 1024);
  FArenaReady := True;
  Resp.Init(@FRespHeaders[0], Length(FRespHeaders), @FArena, 200);
  WsBuildUpgradeResponse(C, Resp);
  { Assert on the status VALUE: comparing a constant with its own definition has
    burned this project before. 101 is Switching Protocols. }
  AssertEquals('status is 101', 101, Resp.Status);
  { Read the headers BACK from the response rather than asserting a constant
    against itself - the earlier form of this test compared two literals and
    could never have failed. }
  AssertTrue('has an Upgrade header', Resp.HasHeader('Upgrade'));
  AssertEquals('Upgrade value', 'websocket',
    SliceText(Resp.GetHeader('Upgrade')));
  AssertEquals('Connection value', 'Upgrade',
    SliceText(Resp.GetHeader('Connection')));
  AssertEquals('the accept value is computed from the key',
    's3pPLMBiTxaQ9kYGzzhZRbK+xOo=',
    SliceText(Resp.GetHeader('Sec-WebSocket-Accept')));
end;

procedure THttpWebSocketUpgradeTest.APostIsRefused;
var
  Raw: string;
  C: TWsUpgradeCheck;
begin
  { A POST body would arrive as the first WebSocket frame otherwise, which is a
    framing catastrophe. RFC 6455 requires GET. }
  Raw := 'POST /chat HTTP/1.1'#13#10 + 'Host: x'#13#10 +
    'Upgrade: websocket'#13#10 + 'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='#13#10 +
    'Sec-WebSocket-Version: 13'#13#10#13#10;
  AssertTrue('parses', Parse(Raw));
  C := WsCheckUpgrade(FReq);
  AssertFalse('refused', C.Ok);
  AssertEquals('405', 405, C.Status);
end;

procedure THttpWebSocketUpgradeTest.AnHttp10RequestIsRefused;
var
  Raw: string;
  C: TWsUpgradeCheck;
begin
  Raw := 'GET /chat HTTP/1.0'#13#10 + 'Host: x'#13#10 +
    'Upgrade: websocket'#13#10 + 'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='#13#10 +
    'Sec-WebSocket-Version: 13'#13#10#13#10;
  AssertTrue('parses', Parse(Raw));
  C := WsCheckUpgrade(FReq);
  AssertFalse('refused', C.Ok);
  AssertTrue('says why: ' + C.Reason, Pos('1.1', C.Reason) > 0);
end;

procedure THttpWebSocketUpgradeTest.AMissingUpgradeHeaderIsRefused;
var
  Raw: string;
  C: TWsUpgradeCheck;
begin
  Raw := 'GET /chat HTTP/1.1'#13#10 + 'Host: x'#13#10 +
    'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='#13#10 +
    'Sec-WebSocket-Version: 13'#13#10#13#10;
  AssertTrue('parses', Parse(Raw));
  C := WsCheckUpgrade(FReq);
  AssertFalse('refused', C.Ok);
end;

procedure THttpWebSocketUpgradeTest.AConnectionHeaderWithoutUpgradeTokenIsRefused;
var
  Raw: string;
  C: TWsUpgradeCheck;
begin
  Raw := 'GET /chat HTTP/1.1'#13#10 + 'Host: x'#13#10 +
    'Upgrade: websocket'#13#10 + 'Connection: keep-alive'#13#10 +
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='#13#10 +
    'Sec-WebSocket-Version: 13'#13#10#13#10;
  AssertTrue('parses', Parse(Raw));
  C := WsCheckUpgrade(FReq);
  AssertFalse('refused', C.Ok);
end;

{ `Connection: keep-alive, Upgrade` is legal and common. Testing for equality with
  'upgrade' rejects a browser that did everything right, so the token list is what
  gets checked. }
procedure THttpWebSocketUpgradeTest.AConnectionHeaderWithExtraTokensIsAccepted;
var
  Raw: string;
  C: TWsUpgradeCheck;
begin
  Raw := 'GET /chat HTTP/1.1'#13#10 + 'Host: x'#13#10 +
    'Upgrade: websocket'#13#10 + 'Connection: keep-alive, Upgrade'#13#10 +
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='#13#10 +
    'Sec-WebSocket-Version: 13'#13#10#13#10;
  AssertTrue('parses', Parse(Raw));
  C := WsCheckUpgrade(FReq);
  AssertTrue('accepted with an extra token: ' + C.Reason, C.Ok);
end;

procedure THttpWebSocketUpgradeTest.AMissingKeyIsRefused;
var
  Raw: string;
  C: TWsUpgradeCheck;
begin
  Raw := 'GET /chat HTTP/1.1'#13#10 + 'Host: x'#13#10 +
    'Upgrade: websocket'#13#10 + 'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Version: 13'#13#10#13#10;
  AssertTrue('parses', Parse(Raw));
  C := WsCheckUpgrade(FReq);
  AssertFalse('refused', C.Ok);
end;

{ A key of the wrong length hashes to an accept value the client will not match,
  so accepting it produces a handshake that fails for reasons nobody can see. }
procedure THttpWebSocketUpgradeTest.AKeyOfTheWrongLengthIsRefused;
var
  Raw: string;
  C: TWsUpgradeCheck;
begin
  Raw := 'GET /chat HTTP/1.1'#13#10 + 'Host: x'#13#10 +
    'Upgrade: websocket'#13#10 + 'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Key: c2hvcnQ='#13#10 +      { "short" = 5 bytes }
    'Sec-WebSocket-Version: 13'#13#10#13#10;
  AssertTrue('parses', Parse(Raw));
  C := WsCheckUpgrade(FReq);
  AssertFalse('refused', C.Ok);
  AssertTrue('says why: ' + C.Reason, Pos('16', C.Reason) > 0);
end;

procedure THttpWebSocketUpgradeTest.AWrongVersionIsRefusedWith426;
var
  Raw: string;
  C: TWsUpgradeCheck;
begin
  Raw := 'GET /chat HTTP/1.1'#13#10 + 'Host: x'#13#10 +
    'Upgrade: websocket'#13#10 + 'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='#13#10 +
    'Sec-WebSocket-Version: 8'#13#10#13#10;
  AssertTrue('parses', Parse(Raw));
  C := WsCheckUpgrade(FReq);
  AssertFalse('refused', C.Ok);
  { 426, not 400: the request is well-formed and the peer can retry. }
  AssertEquals('426 Upgrade Required', 426, C.Status);
end;

initialization
  RegisterTest(THttpWebSocketUpgradeTest);
end.
