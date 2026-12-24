unit Wirthy.PgAuth.Test;
{ The Postgres authentication exchange, driven by bytes with no socket.

  THE ONE VECTOR THAT MATTERS is RFC 7677 section 3's: a complete
  SCRAM-SHA-256 exchange with the client nonce, server nonce, salt, iteration
  count, client proof and server signature all published. If the proof or the
  signature matches, the composition of PBKDF2, HMAC and SHA-256 is right in
  the order the RFC prescribes; if it does not, one of them is wired backwards.

  WHAT A PUBLISHED VECTOR CANNOT CAUGHT ON ITS OWN: a bug for the WRONG
  password, a nonce prefix that goes unverified, or an attribute the parser
  silently ignores. So there is a negative test for each of those too - the
  happy path is the easy half. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.PgAuth;

type
  TPgAuthTest = class(TTestCase)
  private
    function PayloadOf(const ABytes: AnsiString): TSlice;
    { Drive the whole exchange with the RFC 7677 vector and return whether it
      authenticated. AClientNonce is injectable so the vector reproduces. }
    function RunRfc7677(out AReplyFirst, AReplyFinal: string): TPgAuthResult;
  published
    { ---- the auth message classification ---- }
    procedure ParsesAuthenticationOk;
    procedure ParsesAuthenticationCleartext;
    procedure ParsesAuthenticationMd5WithSalt;
    procedure ParsesAuthenticationSaslMechanisms;
    procedure ParsesSaslContinueAndFinal;
    procedure RefusesAnUnknownAuthCode;
    procedure RefusesAPayloadShorterThanTheCode;

    { ---- cleartext ---- }
    procedure CleartextSendsThePasswordVerbatim;

    { ---- MD5 ---- }
    procedure Md5PasswordIsTheDocumentedDoubleHash;
    procedure Md5UsesTheSaltTheServerSent;

    { ---- the RFC 7677 SCRAM-SHA-256 vector ---- }
    procedure ScramMatchesTheRfc7677ClientProof;
    procedure ScramVerifiesTheRfc7677ServerSignature;
    procedure ScramRejectsATamperedServerSignature;
    procedure ScramRejectsTheWrongPassword;

    { ---- the checks a happy path never exercises ---- }
    procedure ScramRefusesAServerNonceWithoutTheClientPrefix;
    procedure ScramRefusesAMandatoryExtension;
    procedure ScramRefusesAnImpossibleIterationCount;
    procedure ScramRefusesAServerFirstThatIsNotAttributes;

    { ---- the startup choices ---- }
    procedure SaslInitialResponseCarriesMechanismAndLength;
    procedure SaslResponseCarriesTheClientFinalVerbatim;

    { ---- the full exchange through the state machine ---- }
    procedure FullExchangeReportsDoneOnlyAfterOk;
  end;

implementation

function TPgAuthTest.PayloadOf(const ABytes: AnsiString): TSlice;
begin
  if Length(ABytes) = 0 then
    Exit(SliceEmpty);
  Result := SliceOf(PByte(PAnsiChar(ABytes)), PtrUInt(Length(ABytes)));
end;

const
  { RFC 7677 section 3, verbatim. }
  RfcUser = 'user';
  RfcPassword = 'pencil';
  RfcClientNonce = 'rOprNGfwEbeRWgbNEkqO';
  RfcClientFirst = 'n,,n=user,r=rOprNGfwEbeRWgbNEkqO';
  RfcServerFirst =
    'r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=' +
    'W22ZaJ0SNY7soEsUEjb6gQ==,i=4096';
  RfcClientFinal =
    'c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,' +
    'p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=';
  RfcServerFinal = 'v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=';

function TPgAuthTest.RunRfc7677(out AReplyFirst, AReplyFinal: string): TPgAuthResult;
var
  Auth: TPgAuth;
  R: TPgAuthResult;
  Err: string;
begin
  Auth := TPgAuth.Create(RfcUser, RfcPassword, RfcClientNonce);
  try
    R := Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), AReplyFirst, Err);
    if R <> arNeedReply then
      Exit(R);
    { AReplyFirst is the SASLInitialResponse payload: mechanism NUL length
      client-first. The client-first is the tail. }
    R := Auth.Handle(PayloadOf(#0#0#0#11 + RfcServerFirst), AReplyFinal, Err);
  finally
    Auth.Free;
  end;
  Result := R;
end;

{ ===== classification ===== }

procedure TPgAuthTest.ParsesAuthenticationOk;
var
  Msg: TPgAuthMessage;
  Err: string;
begin
  AssertTrue('ok', PgParseAuthMessage(PayloadOf(#0#0#0#0), Msg, Err));
  AssertEquals('kind', Ord(akOk), Ord(Msg.Kind));
  AssertEquals('code', 0, Msg.Code);
  AssertEquals('no data', 0, Int64(Msg.Data.Len));
end;

procedure TPgAuthTest.ParsesAuthenticationCleartext;
var
  Msg: TPgAuthMessage;
  Err: string;
begin
  AssertTrue('cleartext', PgParseAuthMessage(PayloadOf(#0#0#0#3), Msg, Err));
  AssertEquals('kind', Ord(akCleartext), Ord(Msg.Kind));
  AssertEquals('code', 3, Msg.Code);
end;

procedure TPgAuthTest.ParsesAuthenticationMd5WithSalt;
var
  Msg: TPgAuthMessage;
  Err: string;
begin
  AssertTrue('md5', PgParseAuthMessage(PayloadOf(#0#0#0#5#$01#$02#$03#$04), Msg, Err));
  AssertEquals('kind', Ord(akMd5Password), Ord(Msg.Kind));
  AssertEquals('code', 5, Msg.Code);
  AssertEquals('salt length', 4, Int64(Msg.Data.Len));
  AssertEquals('salt byte 0', 1, Msg.Data.P[0]);
  AssertEquals('salt byte 3', 4, Msg.Data.P[3]);
end;

procedure TPgAuthTest.ParsesAuthenticationSaslMechanisms;
var
  Msg: TPgAuthMessage;
  Err: string;
begin
  { The SASL mechanism list is NUL-separated names with a final NUL. }
  AssertTrue('sasl',
    PgParseAuthMessage(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Msg, Err));
  AssertEquals('kind', Ord(akSasl), Ord(Msg.Kind));
  AssertEquals('code', 10, Msg.Code);
  AssertTrue('names present', Msg.Data.Len > 0);
end;

procedure TPgAuthTest.ParsesSaslContinueAndFinal;
var
  Msg: TPgAuthMessage;
  Err: string;
begin
  AssertTrue('continue', PgParseAuthMessage(
    PayloadOf(#0#0#0#11 + 'r=abc,s=def,i=4096'), Msg, Err));
  AssertEquals('continue kind', Ord(akSaslContinue), Ord(Msg.Kind));

  AssertTrue('final', PgParseAuthMessage(
    PayloadOf(#0#0#0#12 + 'v=Zm9v'), Msg, Err));
  AssertEquals('final kind', Ord(akSaslFinal), Ord(Msg.Kind));
end;

procedure TPgAuthTest.RefusesAnUnknownAuthCode;
var
  Msg: TPgAuthMessage;
  Err: string;
begin
  { Code 31 is not a mechanism this client speaks. It is REFUSED, not treated
    as ok - the failure mode of "anything unknown means continue" is that an
    unsupported requirement is silently passed over. }
  AssertFalse('unknown', PgParseAuthMessage(PayloadOf(#0#0#0#31), Msg, Err));
  AssertTrue('says why', Err <> '');
end;

procedure TPgAuthTest.RefusesAPayloadShorterThanTheCode;
var
  Msg: TPgAuthMessage;
  Err: string;
begin
  AssertFalse('three bytes', PgParseAuthMessage(PayloadOf(#0#0#0), Msg, Err));
  AssertFalse('empty', PgParseAuthMessage(SliceEmpty, Msg, Err));
end;

{ ===== cleartext ===== }

procedure TPgAuthTest.CleartextSendsThePasswordVerbatim;
var
  Auth: TPgAuth;
  Reply, Err: string;
begin
  Auth := TPgAuth.Create('alice', 'secret', 'unused');
  try
    AssertEquals('needs a reply', Ord(arNeedReply),
      Ord(Auth.Handle(PayloadOf(#0#0#0#3), Reply, Err)));
    { The PasswordMessage payload is the password NUL-TERMINATED on the wire.
      The NUL is the protocol's, not the caller's - which is why it is produced
      here, where the mechanism is known: a SASL response in the same reply
      slot must NOT be terminated. }
    AssertEquals('password verbatim, NUL-terminated', 'secret'#0, Reply);
  finally
    Auth.Free;
  end;
end;

{ ===== MD5 ===== }

procedure TPgAuthTest.Md5PasswordIsTheDocumentedDoubleHash;
var
  Auth: TPgAuth;
  Reply, Err: string;
  Salt: AnsiString;
begin
  { md5("md5" + md5(password + user) + salt). The outer hash is over the 32
    ASCII hex characters of the inner, not over its 16 raw bytes - the classic
    one-line mistake, and the reason the vector is spelled out. }
  Salt := #$01#$02#$03#$04;
  Auth := TPgAuth.Create('alice', 'secret', 'unused');
  try
    AssertEquals('needs a reply', Ord(arNeedReply),
      Ord(Auth.Handle(PayloadOf(#0#0#0#5 + Salt), Reply, Err)));
    AssertEquals('exact vector, NUL-terminated',
      'md598a0412b9c31436fc53776e863350083'#0, Reply);
    AssertEquals('and PgMd5Password is the bare text', Reply,
      PgMd5Password('alice', 'secret', PayloadOf(Salt)) + #0);
  finally
    Auth.Free;
  end;
end;

procedure TPgAuthTest.Md5UsesTheSaltTheServerSent;
var
  A, B: string;
begin
  A := PgMd5Password('alice', 'secret', PayloadOf(#$01#$02#$03#$04));
  B := PgMd5Password('alice', 'secret', PayloadOf(#$04#$03#$02#$01));
  AssertTrue('a different salt changes the answer', A <> B);
end;

{ ===== the RFC 7677 SCRAM-SHA-256 vector ===== }

procedure TPgAuthTest.ScramMatchesTheRfc7677ClientProof;
var
  First, Final: string;
begin
  AssertEquals('exchange needs a reply', Ord(arNeedReply),
    Ord(RunRfc7677(First, Final)));
  { First is the SASLInitialResponse payload: mechanism NUL, int32 length, then
    the client-first-message. }
  AssertEquals('client-first is the tail of the initial response',
    RfcClientFirst, Copy(First, Length(First) - Length(RfcClientFirst) + 1,
    Length(RfcClientFirst)));
  AssertEquals('client proof', RfcClientFinal, Final);
end;

procedure TPgAuthTest.ScramVerifiesTheRfc7677ServerSignature;
var
  Auth: TPgAuth;
  Reply, Err: string;
begin
  Auth := TPgAuth.Create(RfcUser, RfcPassword, RfcClientNonce);
  try
    AssertEquals('sasl', Ord(arNeedReply),
      Ord(Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Reply, Err)));
    AssertEquals('continue', Ord(arNeedReply),
      Ord(Auth.Handle(PayloadOf(#0#0#0#11 + RfcServerFirst), Reply, Err)));
    { The signature VERIFIES here, but the exchange is not over: the server
      still has to send AuthenticationOk. A client that treated a verified
      signature as done would start pipelining queries before the server had
      finished saying yes. }
    { THE SIGNATURE VERIFIES AND THERE IS NOTHING TO SEND. arAwaitOk is not
      arNeedReply with an empty string: framing an empty 'p' message is what a
      live Postgres 19 rejected as `invalid frontend message type 112`. }
    AssertEquals('signature verified, nothing to send', Ord(arAwaitOk),
      Ord(Auth.Handle(PayloadOf(#0#0#0#12 + RfcServerFinal), Reply, Err)));
    AssertEquals('and no reply is framed', '', Reply);
    AssertEquals('no error', '', Err);
    AssertTrue('and the signature is recorded', Auth.HaveServerSignature);
  finally
    Auth.Free;
  end;
end;

procedure TPgAuthTest.ScramRejectsATamperedServerSignature;
var
  Auth: TPgAuth;
  Reply, Err: string;
  Bad: AnsiString;
begin
  { A server signature that does not verify means the peer does not know the
    password - authenticate it and an impostor is in. }
  Auth := TPgAuth.Create(RfcUser, RfcPassword, RfcClientNonce);
  try
    Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Reply, Err);
    Auth.Handle(PayloadOf(#0#0#0#11 + RfcServerFirst), Reply, Err);
    Bad := 'v=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
    AssertEquals('rejected', Ord(arFailed),
      Ord(Auth.Handle(PayloadOf(#0#0#0#12 + Bad), Reply, Err)));
    AssertTrue('says why', Err <> '');
  finally
    Auth.Free;
  end;
end;

procedure TPgAuthTest.ScramRejectsTheWrongPassword;
var
  Auth: TPgAuth;
  Reply, Err: string;
begin
  { The proof is a function of the password, so the vector's server signature
    must NOT verify under a different password. Without this test a proof that
    ignored the password entirely would still match the published vector. }
  Auth := TPgAuth.Create(RfcUser, 'not-the-pencil', RfcClientNonce);
  try
    Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Reply, Err);
    Auth.Handle(PayloadOf(#0#0#0#11 + RfcServerFirst), Reply, Err);
    AssertTrue('the proof differs',
      Reply <> RfcClientFinal);
    AssertEquals('and the server signature fails', Ord(arFailed),
      Ord(Auth.Handle(PayloadOf(#0#0#0#12 + RfcServerFinal), Reply, Err)));
  finally
    Auth.Free;
  end;
end;

{ ===== the checks a happy path never exercises ===== }

procedure TPgAuthTest.ScramRefusesAServerNonceWithoutTheClientPrefix;
var
  Auth: TPgAuth;
  Reply, Err: string;
begin
  { The server returns the client nonce concatenated with its own. A server
    whose reply does not start with ours is either confused or replaying, and
    the proof would be computed over a nonce we never chose. }
  Auth := TPgAuth.Create(RfcUser, RfcPassword, RfcClientNonce);
  try
    Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Reply, Err);
    AssertEquals('refused', Ord(arFailed), Ord(Auth.Handle(
      PayloadOf(#0#0#0#11 + 'r=DIFFERENTNONCE,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096'),
      Reply, Err)));
    AssertTrue('says why', Err <> '');
  finally
    Auth.Free;
  end;
end;

procedure TPgAuthTest.ScramRefusesAMandatoryExtension;
var
  Auth: TPgAuth;
  Reply, Err: string;
begin
  { 'm=' is SCRAM's mandatory extension: a server that sends one requires the
    client to understand it, and this client does not. Ignoring it would be
    answering a question without reading it. }
  Auth := TPgAuth.Create(RfcUser, RfcPassword, RfcClientNonce);
  try
    Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Reply, Err);
    AssertEquals('refused', Ord(arFailed), Ord(Auth.Handle(PayloadOf(
      #0#0#0#11 + 'm=x,r=rOprNGfwEbeRWgbNEkqOxyz,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096'),
      Reply, Err)));
  finally
    Auth.Free;
  end;
end;

procedure TPgAuthTest.ScramRefusesAnImpossibleIterationCount;
var
  Auth: TPgAuth;
  Reply, Err: string;
begin
  Auth := TPgAuth.Create(RfcUser, RfcPassword, RfcClientNonce);
  try
    Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Reply, Err);
    { Zero iterations is not a KDF: PBKDF2 is defined with c >= 1, and a zero
      would leave the salted password equal to the password itself. }
    AssertEquals('zero refused', Ord(arFailed),
      Ord(Auth.Handle(PayloadOf(#0#0#0#11 +
        'r=rOprNGfwEbeRWgbNEkqOxyz,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=0'), Reply, Err)));
  finally
    Auth.Free;
  end;
end;

procedure TPgAuthTest.ScramRefusesAServerFirstThatIsNotAttributes;
var
  Auth: TPgAuth;
  Reply, Err: string;
begin
  Auth := TPgAuth.Create(RfcUser, RfcPassword, RfcClientNonce);
  try
    Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Reply, Err);
    AssertEquals('no attributes', Ord(arFailed),
      Ord(Auth.Handle(PayloadOf(#0#0#0#11 + 'not-a-scram-message'), Reply, Err)));
  finally
    Auth.Free;
  end;
end;

{ ===== the payload builders ===== }

procedure TPgAuthTest.SaslInitialResponseCarriesMechanismAndLength;
var
  P: AnsiString;
begin
  { SASLInitialResponse is: mechanism NUL-terminated, int32 length of the
    initial response, then the response bytes. }
  P := PgSaslInitialResponse('SCRAM-SHA-256', 'n,,n=user,r=abc');
  { 'n,,n=user,r=abc' is 15 bytes, so the int32 is #0#0#0#15. }
  AssertEquals('exact bytes', 'SCRAM-SHA-256'#0#0#0#0#15'n,,n=user,r=abc', P);
end;

procedure TPgAuthTest.SaslResponseCarriesTheClientFinalVerbatim;
begin
  { SASLResponse has no header at all: the whole payload is the message. }
  AssertEquals('verbatim', 'c=biws,p=xyz', PgSaslResponse('c=biws,p=xyz'));
end;

{ ===== the state machine ===== }

procedure TPgAuthTest.FullExchangeReportsDoneOnlyAfterOk;
var
  Auth: TPgAuth;
  Reply, Err: string;
begin
  Auth := TPgAuth.Create(RfcUser, RfcPassword, RfcClientNonce);
  try
    AssertEquals('sasl', Ord(arNeedReply),
      Ord(Auth.Handle(PayloadOf(#0#0#0#10 + 'SCRAM-SHA-256'#0#0), Reply, Err)));
    AssertEquals('continue', Ord(arNeedReply),
      Ord(Auth.Handle(PayloadOf(#0#0#0#11 + RfcServerFirst), Reply, Err)));
    AssertEquals('final - verified, nothing to send', Ord(arAwaitOk),
      Ord(Auth.Handle(PayloadOf(#0#0#0#12 + RfcServerFinal), Reply, Err)));
    { AuthenticationOk is the message that ENDS the exchange. The server
      signature verifying is not the same moment - a server may still answer
      Ok with an error between. }
    AssertEquals('ok ends it', Ord(arDone),
      Ord(Auth.Handle(PayloadOf(#0#0#0#0), Reply, Err)));
    AssertEquals('no reply to an Ok', '', Reply);
  finally
    Auth.Free;
  end;
end;

initialization
  RegisterTest(TPgAuthTest);
end.
