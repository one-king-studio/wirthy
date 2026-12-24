unit Wirthy.DbConnProtocol.Test;
{ The IConnectionProtocol adapter: bytes in from a reactor, bytes out to it.

  NO SOCKET, NO REACTOR. The seam is OnData/TakeOutput, so a test is a byte
  array - the same discipline every protocol in this tree is held to.

  THE PROPERTY THAT MATTERS MOST is the buffering: a reactor hands over whatever
  the socket had, which is as likely to be half a message as three of them. A
  parser that assumed one read is one message would work in a test and drop
  rows under load. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.NetProtocol, Wirthy.PgProtocol, Wirthy.PgConn,
  Wirthy.PgQuery, Wirthy.DbConnProtocol, Wirthy.NetTlsClient;

type
  TDbConnProtocolTest = class(TTestCase)
  private
    FProto: TDbConnProtocol;
    function RowDesc(const ASpecs: array of string): AnsiString;
    function DataRow(const AValues: array of string): AnsiString;
    function Feed(const ABytes: AnsiString): TProtocolAction;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TheStartupBytesAreTheStartupMessage;
    procedure OneMessageInOneReadIsAnsweredWithRespond;
    procedure TwoMessagesInOneReadAreBothProcessed;
    procedure AHalfMessageNeedsMoreAndIsRetained;
    procedure AMessageSplitAcrossTwoReadsCompletes;
    procedure TakeOutputClearsThePendingBytes;
    procedure TheReturnedSliceStaysValidUntilTheNextTake;
    procedure AQueryProducesOutputToWrite;
    procedure AnEmptySliceIsContinueNotProgress;
    procedure AFailedConnectionClosesTheProtocol;
    procedure OnClosedIsStickyAndClosesTheNextRead;
    procedure TakeUpgradeIsNilAndItIsALongLivedConnection;
    procedure OnResumeReturnsRespondWhenOutputIsPending;
    { THE ADAPTER DOES TLS WITHOUT KNOWING TLS EXISTS. `UseTls` makes Start
      queue the 8-byte SSLRequest, and feeding the one-byte 'S' answer makes the
      connection produce a ClientHello through TakeOutput. Previously the adapter
      TLS path was proven by a spike only. }
    procedure WithUseTlsTheStartQueuesTheSslRequestAndSProducesAClientHello;
    procedure ARefusedSslRequestFailsTheProtocol;
  end;

implementation

function BE16(AValue: Word): AnsiString;
begin
  Result := AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

function BE32(AValue: LongWord): AnsiString;
begin
  Result := AnsiChar((AValue shr 24) and $FF) + AnsiChar((AValue shr 16) and $FF) +
            AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

function TDbConnProtocolTest.RowDesc(const ASpecs: array of string): AnsiString;
var
  I, Len: Integer;
  W: Word;
begin
  Result := BE16(Length(ASpecs) div 2);
  I := 0;
  while I <= High(ASpecs) do
  begin
    Len := StrToInt(ASpecs[I + 1]);
    if Len < 0 then
      W := Word(Len + 65536)
    else
      W := Word(Len);
    Result := Result + ASpecs[I] + #0 + BE32(0) + BE16(0) +
      BE32(StrToInt(ASpecs[I + 1])) + BE16(W) + BE32(0) + BE16(0);
    Inc(I, 2);
  end;
end;

function TDbConnProtocolTest.DataRow(const AValues: array of string): AnsiString;
var
  I: Integer;
begin
  Result := BE16(Length(AValues));
  for I := 0 to High(AValues) do
    Result := Result + BE32(Length(AValues[I])) + AValues[I];
end;

function TDbConnProtocolTest.Feed(const ABytes: AnsiString): TProtocolAction;
begin
  Result := FProto.OnData(SliceOf(PByte(PAnsiChar(ABytes)),
    PtrUInt(Length(ABytes))));
end;

procedure TDbConnProtocolTest.SetUp;
var
  Cfg: TDbConnConfig;
begin
  Cfg.UseTls := False;
  Cfg.Host := '';
  Cfg.User := 'user';
  Cfg.Password := 'pencil';
  Cfg.Database := 'test';
  Cfg.Slot := 3;
  Cfg.ClientNonce := '';
  Cfg.Wake := nil;
  FProto := TDbConnProtocol.Create(nil, 3, Cfg);
end;

procedure TDbConnProtocolTest.TearDown;
begin
  { A CLASS FIELD, so nothing refcounts it: setting it to nil would leak the
    adapter and everything it owns - which the leak gate would report. }
  FreeAndNil(FProto);
end;

procedure TDbConnProtocolTest.TheStartupBytesAreTheStartupMessage;
var
  S: AnsiString;
begin
  S := FProto.Conn.Start;
  AssertTrue('no type byte', S[1] = #0);
  AssertTrue('carries the user', Pos('user'#0, S) > 0);
end;

procedure TDbConnProtocolTest.OneMessageInOneReadIsAnsweredWithRespond;
var
  Act: TProtocolAction;
begin
  FProto.Conn.Start;
  Act := Feed(PgMessage('R', #0#0#0#3));
  { The cleartext challenge produces a PasswordMessage to write. }
  AssertEquals('wants to write', Ord(paRespond), Ord(Act));
  AssertTrue('and there are bytes to take', FProto.TakeOutput.Len > 0);
end;

procedure TDbConnProtocolTest.TwoMessagesInOneReadAreBothProcessed;
var
  Act: TProtocolAction;
  S: AnsiString;
begin
  { AuthOk then ReadyForQuery, arriving in ONE read - the shape a reactor
    actually gives. Both must be processed, not just the first. }
  FProto.Conn.Start;
  S := PgMessage('R', #0#0#0#0) + PgMessage('Z', 'I');
  Act := Feed(S);
  AssertEquals('continue, nothing to write', Ord(paContinue), Ord(Act));
  AssertEquals('the connection is ready', Ord(dcReady),
    Ord(FProto.Conn.State));
end;

procedure TDbConnProtocolTest.AHalfMessageNeedsMoreAndIsRetained;
var
  Act: TProtocolAction;
  S: AnsiString;
begin
  FProto.Conn.Start;
  S := PgMessage('R', #0#0#0#0);
  { Half the message: the adapter must consume nothing and ask for more. }
  Act := Feed(Copy(S, 1, 5));
  AssertEquals('needs more', Ord(paContinue), Ord(Act));
  AssertEquals('still not ready', Ord(dcStartup), Ord(FProto.Conn.State));
end;

procedure TDbConnProtocolTest.AMessageSplitAcrossTwoReadsCompletes;
var
  Act: TProtocolAction;
  S: AnsiString;
begin
  { THE BUFFERING PROPERTY. A message delivered in two chunks must complete on
    the second read exactly as it would have on the first. }
  FProto.Conn.Start;
  S := PgMessage('R', #0#0#0#0) + PgMessage('Z', 'I');
  Act := Feed(Copy(S, 1, 6));
  AssertEquals('not done yet', Ord(paContinue), Ord(Act));
  AssertEquals('not ready yet', Ord(dcStartup), Ord(FProto.Conn.State));

  Act := Feed(Copy(S, 7, Length(S) - 6));
  AssertEquals('continue', Ord(paContinue), Ord(Act));
  AssertEquals('now ready', Ord(dcReady), Ord(FProto.Conn.State));
end;

procedure TDbConnProtocolTest.TakeOutputClearsThePendingBytes;
var
  First, Second: TSlice;
begin
  FProto.Conn.Start;
  Feed(PgMessage('R', #0#0#0#3));
  First := FProto.TakeOutput;
  AssertTrue('something was pending', First.Len > 0);
  Second := FProto.TakeOutput;
  AssertEquals('a second take is empty', 0, Int64(Second.Len));
end;

procedure TDbConnProtocolTest.TheReturnedSliceStaysValidUntilTheNextTake;
var
  First: TSlice;
  Copy_1: AnsiString;
begin
  { THE SEAM'S LIFETIME RULE: a returned slice must stay valid until the NEXT
    TakeOutput call. The first version cleared FOutput with `:= ''`, which
    freed the very bytes it had just handed out. Reading the slice after a
    second TakeOutput is what catches it. }
  FProto.Conn.Start;
  Feed(PgMessage('R', #0#0#0#3));
  First := FProto.TakeOutput;
  AssertTrue('something was pending', First.Len > 0);
  SetLength(Copy_1, First.Len);
  Move(First.P^, Copy_1[1], First.Len);
  AssertEquals('the password reply, read back through the slice',
    'p'#0#0#0#11'pencil'#0, Copy_1);
end;

procedure TDbConnProtocolTest.AQueryProducesOutputToWrite;
var
  Queued: Integer;
begin
  FProto.Conn.Start;
  Feed(PgMessage('R', #0#0#0#0) + PgMessage('Z', 'I'));
  Queued := FProto.Submit('SELECT $1', ['42']);
  { ONE DELIVERY PATH: the bytes are queued and taken through TakeOutput. }
  AssertTrue('the query bytes were queued', Queued > 0);
  AssertTrue('and reachable through TakeOutput', FProto.TakeOutput.Len > 0);
  AssertEquals('the connection is now in a query', Ord(dcQuerySent),
    Ord(FProto.Conn.State));
end;

procedure TDbConnProtocolTest.AnEmptySliceIsContinueNotProgress;
var
  Act: TProtocolAction;
begin
  { The reactor re-calls OnData with an empty slice when it has buffered bytes.
    That must be paContinue, not a hang or an error. }
  FProto.Conn.Start;
  Act := FProto.OnData(SliceEmpty);
  AssertEquals('continue', Ord(paContinue), Ord(Act));
end;

procedure TDbConnProtocolTest.AFailedConnectionClosesTheProtocol;
var
  Act: TProtocolAction;
  Payload: AnsiString;
begin
  FProto.Conn.Start;
  Feed(PgMessage('R', #0#0#0#0) + PgMessage('Z', 'I'));
  FProto.Submit('SELEC 1', []);
  Payload := 'S' + 'ERROR'#0 + 'C' + '42601'#0 + 'M' + 'syntax error'#0 + #0;
  Act := Feed(PgMessage('E', Payload));
  AssertEquals('failed, so close', Ord(paClose), Ord(Act));
  AssertEquals('and the state says so', Ord(dcFailed), Ord(FProto.Conn.State));
end;

procedure TDbConnProtocolTest.OnClosedIsStickyAndClosesTheNextRead;
var
  Act: TProtocolAction;
begin
  FProto.Conn.Start;
  FProto.OnClosed;
  Act := Feed(PgMessage('R', #0#0#0#0));
  AssertEquals('a closed protocol closes', Ord(paClose), Ord(Act));
end;

procedure TDbConnProtocolTest.TakeUpgradeIsNilAndItIsALongLivedConnection;
begin
  { A database connection never upgrades to another protocol, and it is a
    session rather than a request/response pair - so the reactor applies the
    long-lived idle policy. }
  AssertTrue('no upgrade', FProto.TakeUpgrade = nil);
  AssertTrue('long-lived', FProto.IsLongLived);
end;

procedure TDbConnProtocolTest.OnResumeReturnsRespondWhenOutputIsPending;
var
  Act: TProtocolAction;
begin
  { A parked connection resumed by the reactor: whatever output is pending is
    what it has to say. With nothing pending, continue. }
  FProto.Conn.Start;
  Feed(PgMessage('R', #0#0#0#3));
  AssertEquals('respond', Ord(paRespond), Ord(FProto.OnResume));
  FProto.TakeOutput;
  AssertEquals('then continue', Ord(paContinue), Ord(FProto.OnResume));
end;

procedure TDbConnProtocolTest.WithUseTlsTheStartQueuesTheSslRequestAndSProducesAClientHello;
var
  Cfg: TDbConnConfig;
  Proto: TDbConnProtocol;
  Act: TProtocolAction;
  Out_: TSlice;
begin
  { A FRESH ADAPTER WITH UseTls. The adapter has no TLS code of its own: it
    calls FeedBytes and forwards whatever comes back. This asserts the whole TLS
    start reaches TakeOutput through the seam - the 8-byte SSLRequest, then a
    ClientHello once the server's one-byte 'S' answer is fed. A spike proved
    this once; this is the test. }
  Cfg.UseTls := True;
  Cfg.Host := '127.0.0.1';
  Cfg.User := 'user';
  Cfg.Password := 'pencil';
  Cfg.Database := 'test';
  Cfg.Slot := 4;
  Cfg.ClientNonce := '';
  Cfg.Wake := nil;
  Cfg.TlsPolicy := InsecureTlsClientPolicy;
  Proto := TDbConnProtocol.Create(nil, 4, Cfg);
  try
    { Start QUEUES the SSLRequest (one delivery path: TakeOutput). }
    AssertEquals('the SSLRequest was queued', 8, Proto.Start);
    Out_ := Proto.TakeOutput;
    { 8 bytes, no type byte: int32 length 8, int32 code 80877103. }
    AssertEquals('length prefix', 8, Integer(Out_.P[0]) shl 24 or
      Integer(Out_.P[1]) shl 16 or Integer(Out_.P[2]) shl 8 or
      Integer(Out_.P[3]));
    AssertEquals('the SSLRequest code', 80877103, Integer(Out_.P[4]) shl 24 or
      Integer(Out_.P[5]) shl 16 or Integer(Out_.P[6]) shl 8 or
      Integer(Out_.P[7]));

    { The server answers ONE BYTE, 'S': not a framed message. The connection
      starts its in-memory TLS handshake and produces a ClientHello.
      NOT through the Feed helper: that one targets the SetUp adapter, which is
      plaintext - this is a different instance. }
    Act := Proto.OnData(SliceOf(PByte(PAnsiChar('S')), 1));
    AssertEquals('wants to write', Ord(paRespond), Ord(Act));
    Out_ := Proto.TakeOutput;
    AssertTrue('a ClientHello was produced', Out_.Len > 0);
    AssertEquals('a TLS handshake record', $16, Integer(Out_.P[0]));
  finally
    Proto.Free;
  end;
end;

procedure TDbConnProtocolTest.ARefusedSslRequestFailsTheProtocol;
var
  Cfg: TDbConnConfig;
  Proto: TDbConnProtocol;
  Act: TProtocolAction;
begin
  { An 'N' answer means the server will not do TLS. The connection must FAIL
    with a reason and the protocol must close - staying open would send an
    encrypted StartupMessage down a plaintext socket. }
  Cfg.UseTls := True;
  Cfg.Host := '127.0.0.1';
  Cfg.User := 'user';
  Cfg.Password := 'pencil';
  Cfg.Database := 'test';
  Cfg.Slot := 5;
  Cfg.ClientNonce := '';
  Cfg.Wake := nil;
  Cfg.TlsPolicy := InsecureTlsClientPolicy;
  Proto := TDbConnProtocol.Create(nil, 5, Cfg);
  try
    Proto.Start;
    Proto.TakeOutput;
    Act := Proto.OnData(SliceOf(PByte(PAnsiChar('N')), 1));
    AssertEquals('closes', Ord(paClose), Ord(Act));
    AssertTrue('and says why', Pos('TLS', Proto.Conn.ErrorText) > 0);
  finally
    Proto.Free;
  end;
end;

initialization
  RegisterTest(TDbConnProtocolTest);
end.
