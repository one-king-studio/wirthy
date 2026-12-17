unit Wirthy.HttpWebSocketUpgrade;
{ The RFC 6455 opening handshake, in the layer that already owns HTTP.

  WHY THIS LIVES IN src/http AND THE FRAMING DOES NOT. Validating `Upgrade:` and
  building a 101 is HTTP work - it reads headers and writes a response - so it
  belongs where the HTTP types are. Framing owes nothing to HTTP and lives in
  src/net. The split follows the one-way rule rather than convenience.

  THE ACCEPT KEY IS THE ONLY PART WITH ONE RIGHT ANSWER, which makes it the most
  valuable test in the feature. RFC 6455 1.3 gives a worked vector:
      key    "dGhlIHNhbXBsZSBub25jZQ=="
      accept "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
  Everything else about the handshake is header plumbing that a browser will
  reject loudly; this is the part that fails with an opaque 400 and no clue. }

{$mode delphi}{$H+}

interface

uses
  { NetWebSocketAccept carries base64 and the accept key: computing those is RFC
    6455 work, and the client in src/net needs them too, so they live at index 2. }
  SysUtils, Wirthy.Slice, Wirthy.NetWebSocketAccept, Wirthy.HttpTypes, Wirthy.HttpResponse;

const
  { The version we speak. A client asking for another version is told so with 426,
    not silently accepted: a mismatch here means the peer expects different
    framing. }
  WsVersion = '13';

type
  TWsUpgradeCheck = record
    Ok: Boolean;
    { Why it was refused, for the log. The response uses a status code - this is
      the human detail the status cannot carry. }
    Reason: string;
    { The status to answer with on refusal: 400 for a malformed request, 426 for
      a version mismatch, 405 when the verb is not GET. }
    Status: Word;
    { The client's Sec-WebSocket-Key, echoed into the accept hash. }
    ClientKey: string;
    { The subprotocol the client offered FIRST, if any. RFC 6455 4.1: a server
      that picks one must send exactly one of the offered values back, and the
      application - not this unit - decides which. Exposed rather than
      negotiated here because "which protocol" is policy. }
    OfferedProtocol: string;
    { The value to echo back, chosen by the application. Empty means none was
      negotiated, which is legal: RFC 6455 only forbids echoing something the
      client did not offer. }
    ChosenProtocol: string;
  end;

{ Choose a subprotocol from the client's offer.

  Returns the value to echo, or '' for none. The caller supplies its preference
  order; this picks the first of ITS list that the client also offered, which is
  the server-preferred rule browsers expect (the client's order is only a hint).

  Getting this wrong is a silent failure: a client that asked for 'chat' and
  receives 'superchat' will drop the connection with no useful message, so the
  echo must be one of the values the client actually sent. }
function WsChooseSubprotocol(const AOffered: string;
  const APreferred: array of string): string;

{ Validate an upgrade request. Does not write anything. }
function WsCheckUpgrade(const AReq: TRequest): TWsUpgradeCheck;

{ Build the 101 Switching Protocols response into AResp.

  Takes ownership of nothing and allocates only the response body, which is empty
  by definition: the connection stops being HTTP the moment this is sent. }
procedure WsBuildUpgradeResponse(const ACheck: TWsUpgradeCheck;
  var AResp: TResponse);

{ The refusal response for a failed check, so a caller does not have to map the
  status by hand. }
procedure WsBuildRefusal(const ACheck: TWsUpgradeCheck; var AResp: TResponse);

implementation

uses
  sha1;
function WsChooseSubprotocol(const AOffered: string;
  const APreferred: array of string): string;
var
  Offered: TStringArray;
  I, J: Integer;
begin
  Result := '';
  if (AOffered = '') or (Length(APreferred) = 0) then
    Exit;
  Offered := AOffered.Split([',']);
  for I := 0 to Length(APreferred) - 1 do
    for J := 0 to Length(Offered) - 1 do
      if SameText(Trim(Offered[J]), APreferred[I]) then
        Exit(APreferred[I]);
end;

function HasToken(const AValue: string; const AToken: string): Boolean;
var
  Parts: TStringArray;
  I: Integer;
begin
  Result := False;
  Parts := AValue.Split([',']);
  for I := 0 to Length(Parts) - 1 do
    if SameText(Trim(Parts[I]), AToken) then
      Exit(True);
end;

function HeaderValue(const AReq: TRequest; const AName: string;
  out AValue: string): Boolean;
var
  I: Integer;
  N: string;
begin
  Result := False;
  AValue := '';
  for I := 0 to Integer(AReq.HeaderCount) - 1 do
  begin
    N := SliceText(AReq.Headers[I].Name);
    if SameText(N, AName) then
    begin
      AValue := SliceText(AReq.Headers[I].Value);
      Exit(True);
    end;
  end;
end;

function WsCheckUpgrade(const AReq: TRequest): TWsUpgradeCheck;
var
  V: string;
  Raw: TBytes;
begin
  Result.Ok := False;
  Result.Reason := '';
  Result.Status := 400;
  Result.ClientKey := '';

  { RFC 6455 4.1: the method MUST be GET and the version at least 1.1. }
  if AReq.Verb <> mGet then
  begin
    Result.Reason := 'upgrade requires GET';
    Result.Status := 405;
    Exit;
  end;
  if (AReq.VersionMajor < 1) or
     ((AReq.VersionMajor = 1) and (AReq.VersionMinor < 1)) then
  begin
    Result.Reason := 'upgrade requires HTTP/1.1 or later';
    Exit;
  end;

  if not HeaderValue(AReq, 'Upgrade', V) or (not SameText(Trim(V), 'websocket')) then
  begin
    Result.Reason := 'Upgrade header is not websocket';
    Exit;
  end;

  if not HeaderValue(AReq, 'Connection', V) or (not HasToken(V, 'Upgrade')) then
  begin
    Result.Reason := 'Connection header does not include Upgrade';
    Exit;
  end;

  if not HeaderValue(AReq, 'Sec-WebSocket-Version', V) then
  begin
    Result.Reason := 'missing Sec-WebSocket-Version';
    Exit;
  end;
  if Trim(V) <> WsVersion then
  begin
    { 426, not 400: the request is well-formed, it asks for a version we do not
      speak. The peer can retry with the right one. }
    Result.Reason := 'unsupported Sec-WebSocket-Version ' + Trim(V);
    Result.Status := 426;
    Exit;
  end;

  if not HeaderValue(AReq, 'Sec-WebSocket-Key', V) then
  begin
    Result.Reason := 'missing Sec-WebSocket-Key';
    Exit;
  end;
  Result.ClientKey := Trim(V);

  { The key must be base64 of exactly 16 bytes (RFC 6455 4.1). Checking this is
    not pedantry: a key of the wrong length hashes to an accept value the client
    will not match, so accepting it produces a handshake that fails for reasons
    nobody can see. }
  if not WsBase64Decode(Result.ClientKey, Raw) then
  begin
    Result.Reason := 'Sec-WebSocket-Key is not valid base64';
    Exit;
  end;
  if Length(Raw) <> 16 then
  begin
    Result.Reason := Format('Sec-WebSocket-Key decodes to %d bytes, expected 16',
      [Length(Raw)]);
    Exit;
  end;

  { The offered subprotocols, first one first. Optional: a client that wants
    none sends no header, and that is legal. }
  if HeaderValue(AReq, 'Sec-WebSocket-Protocol', V) then
    Result.OfferedProtocol := V
  else
    Result.OfferedProtocol := '';

  Result.Ok := True;
end;

procedure WsBuildUpgradeResponse(const ACheck: TWsUpgradeCheck;
  var AResp: TResponse);
begin
  AResp.Status := 101;
  { The 101 status line carries a reason phrase, but these three headers are what
    actually complete the handshake - a client ignores the phrase. }
  AResp.SetHeader('Upgrade', 'websocket');
  AResp.SetHeader('Connection', 'Upgrade');
  AResp.SetHeader('Sec-WebSocket-Accept', WsAcceptKey(ACheck.ClientKey));
  { Echo the subprotocol ONLY if the application chose one. RFC 6455 4.1 requires
    the echoed value to be one the CLIENT offered, so an application that names
    something else gets a client that drops the connection with no message -
    WsChooseSubprotocol exists to make that mistake hard. Sending the header when
    nothing was negotiated is equally wrong: a client that asked for none would
    then be told it had one. }
  if ACheck.ChosenProtocol <> '' then
    AResp.SetHeader('Sec-WebSocket-Protocol', ACheck.ChosenProtocol);
  { BodyMode stays bmEmpty: a 101 has no body by definition, and sending one would
    be the first bytes of a protocol that is no longer HTTP. }
end;

procedure WsBuildRefusal(const ACheck: TWsUpgradeCheck; var AResp: TResponse);
begin
  AResp.Status := ACheck.Status;
  if ACheck.Status = 426 then
    { Tell the peer which version to come back with; a bare 426 is a guessing
      game. }
    AResp.SetHeader('Sec-WebSocket-Version', WsVersion);
  AResp.SetBodyText(ACheck.Reason + #10);
end;

end.
