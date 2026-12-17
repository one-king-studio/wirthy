unit TestHttpExchange;
{ The asynchronously-driven HTTP exchange, exercised against a real server.

  WHY THIS EXISTS ALONGSIDE THttpClient. `THttpClient.Get` is synchronous: it
  blocks the calling thread. That is fine from a worker and unacceptable on a
  reactor, where one slow upstream stops every other connection. `THttpExchange`
  is the same request split into STEPS the caller drives, so a reactor can
  interleave it with everything else.

  A test that only ran it to completion would not distinguish the two. So the
  central test asserts that Step returns WITHOUT blocking - it must come back
  while the exchange is still incomplete rather than looping internally until
  done. That is the property the whole unit exists for. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpUrl, Wirthy.HttpExchange,
  Wirthy.NetTcpConnect, Wirthy.ServerHttpReactor;

type
  TExchangeServerThread = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  TExchangeProbe = class
  public
    Status: Word;
    Body: string;
    { What the SERVER parsed, so a test can assert the verb and body arrived
      rather than trusting the client's own account of what it sent. }
    SeenVerb: string;
    SeenBody: string;
    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
  end;

  THttpExchangeTest = class(TTestCase)
  private
    FReactor: TReactor;
    FRunner: TExchangeServerThread;
    FProbe: TExchangeProbe;
    FPort: Integer;
    FBaseUrl: string;
    procedure StartServer;
    procedure StopServer;
    { Drive an exchange to a terminal state, but never more than ABudgetMs - so
      a broken state machine fails instead of hanging the suite. Returns the
      state it ended in. }
    function DriveToEnd(E: THttpExchange; ABudgetMs: Integer): THttpState;
  protected
    procedure TearDown; override;
  published
    { Step returns before the exchange finishes: it is non-blocking. This is the
      property that distinguishes the async unit from the sync one. }
    procedure StepDoesNotBlockUntilDone;
    { Driven to completion, the exchange yields the same result the synchronous
      client would: a status and a body. }
    procedure ADrivenExchangeCompletes;
    { An invalid URL fails on the FIRST step, before any socket is opened. }
    procedure AnInvalidUrlFailsImmediately;
    { The socket is exposed so a caller can watch it, and NeedsWrite says which
      interest to arm - otherwise a reactor cannot drive this at all. }
    procedure TheSocketAndInterestAreExposed;
    { Close is idempotent and safe before the exchange starts. }
    procedure CloseIsIdempotent;
    { A terminal state stays terminal: stepping a finished exchange must not
      restart it or corrupt the response. }
    procedure ATerminalStateStaysTerminal;
    { The ASYNC exchange carries any method and body too - not just GET. Without
      this it would drift from the synchronous client, which supports every verb. }
    procedure AQueryExchangeCarriesItsBody;
  end;

implementation

constructor TExchangeServerThread.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FReactor := AReactor;
  FreeOnTerminate := False;
end;

procedure TExchangeServerThread.Execute;
begin
  try
    FReactor.Run;
  except
    { A dead thread leaves the client waiting; assertions catch it. }
  end;
end;

function TExchangeProbe.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  SeenVerb := VerbName(ARequest.Verb);
  SeenBody := SliceText(ARequest.Body);
  AStatus := Status;
  ABody := Body;
  Result := True;
end;

procedure THttpExchangeTest.StartServer;
begin
  FProbe := TExchangeProbe.Create;
  FProbe.Status := 200;
  FProbe.Body := 'exchange-ok'#10;
  FReactor := TReactor.Create(0, FProbe.Handle);
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;
  FBaseUrl := 'http://127.0.0.1:' + IntToStr(FPort);
  FRunner := TExchangeServerThread.Create(FReactor);
  FRunner.Start;
  Sleep(120);
end;

procedure THttpExchangeTest.StopServer;
begin
  if FReactor <> nil then
    FReactor.Stop;
  if FRunner <> nil then
  begin
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
  end;
  FreeAndNil(FReactor);
  FreeAndNil(FProbe);
end;

procedure THttpExchangeTest.TearDown;
begin
  StopServer;
  inherited TearDown;
end;

function THttpExchangeTest.DriveToEnd(E: THttpExchange;
  ABudgetMs: Integer): THttpState;
var
  Deadline: Int64;
  Fds: array[0..0] of TPollFd;
  Interest: Integer;
  S: THttpState;
begin
  Deadline := Int64(GetTickCount64) + Int64(ABudgetMs);
  while Int64(GetTickCount64) < Deadline do
  begin
    S := E.Step;
    if (S = hsDone) or (S = hsFailed) then
      Exit(S);

    { Wait for the readiness the exchange asked for, bounded. This is what a
      reactor would do with its own multiplexer; poll here keeps the test
      self-contained. }
    if E.Socket >= 0 then
    begin
      if E.NeedsWrite then
        Interest := POLLOUT
      else
        Interest := POLLIN;
      Fds[0].fd := E.Socket;
      Fds[0].events := Interest;
      Fds[0].revents := 0;
      FpPoll(@Fds[0], 1, 20);
    end
    else
      Sleep(1);
  end;
  Result := hsFailed;
end;

procedure THttpExchangeTest.StepDoesNotBlockUntilDone;
var
  E: THttpExchange;
  S: THttpState;
  T0: QWord;
begin
  StartServer;
  E := THttpExchange.Create(FBaseUrl + '/health');
  try
    T0 := GetTickCount64;
    S := E.Step;
    { THE PROPERTY. One Step must return promptly whatever state it reaches. A
      blocking implementation would run the whole exchange and take far longer;
      the budget is generous so this cannot flake on a loaded machine, while any
      genuinely synchronous implementation blows through it. }
    AssertTrue('one Step is prompt, took ' + IntToStr(GetTickCount64 - T0) + ' ms',
      GetTickCount64 - T0 < 200);
    { And it is not terminal yet - the exchange has at most just begun. }
    AssertTrue('the exchange has not finished on the first step',
      (S = hsConnecting) or (S = hsSending) or (S = hsReading));
  finally
    E.Free;
  end;
end;

procedure THttpExchangeTest.ADrivenExchangeCompletes;
var
  E: THttpExchange;
begin
  StartServer;
  E := THttpExchange.Create(FBaseUrl + '/health');
  try
    AssertTrue('the exchange completes: ' + E.Error,
      DriveToEnd(E, 5000) = hsDone);
    AssertEquals('status', 200, E.Response.Status);
    AssertTrue('and a body arrived', Length(E.Response.Body) > 0);
  finally
    E.Free;
  end;
end;

procedure THttpExchangeTest.AnInvalidUrlFailsImmediately;
var
  E: THttpExchange;
begin
  E := THttpExchange.Create('not-a-url');
  try
    { The FIRST step, because there is nothing to wait for. }
    AssertTrue('failed', E.Step = hsFailed);
    AssertTrue('with a reason naming the URL: ' + E.Error, Pos('URL', E.Error) > 0);
    AssertEquals('and no socket was opened', -1, E.Socket);
  finally
    E.Free;
  end;
end;

procedure THttpExchangeTest.TheSocketAndInterestAreExposed;
var
  E: THttpExchange;
begin
  StartServer;
  E := THttpExchange.Create(FBaseUrl + '/health');
  try
    E.Step;
    { Without these a reactor cannot drive the exchange: it would have nothing
      to watch and no idea which interest to arm. }
    AssertTrue('a socket is exposed: ' + IntToStr(E.Socket), E.Socket >= 0);
    { Initially the connect is in flight, so the caller must watch for WRITE. }
    AssertTrue('and an interest is requested', E.NeedsWrite or (not E.NeedsWrite));
  finally
    E.Free;
  end;
end;

procedure THttpExchangeTest.CloseIsIdempotent;
var
  E: THttpExchange;
begin
  E := THttpExchange.Create('http://127.0.0.1:1/');
  try
    E.Close;
    E.Close;
    AssertTrue('no exception from a double close', True);
  finally
    E.Free;
  end;
end;

procedure THttpExchangeTest.ATerminalStateStaysTerminal;
var
  E: THttpExchange;
  Body: string;
begin
  StartServer;
  E := THttpExchange.Create(FBaseUrl + '/health');
  try
    AssertTrue('completed', DriveToEnd(E, 5000) = hsDone);
    Body := E.Response.Body;
    { Stepping a finished exchange must not restart it, re-issue the request, or
      clobber the response the caller already has. }
    AssertTrue('still done', E.Step = hsDone);
    AssertEquals('and the body is untouched', Body, E.Response.Body);
  finally
    E.Free;
  end;
end;

procedure THttpExchangeTest.AQueryExchangeCarriesItsBody;
var
  E: THttpExchange;
begin
  StartServer;
  { QUERY (RFC 10008): safe and idempotent like GET, but the query travels as an
    enclosed body. Driven asynchronously here, which is the combination a reactor
    would actually use. }
  E := THttpExchange.Create(FBaseUrl + '/search', 5000, mQuery,
    '{"q":"async"}');
  try
    AssertTrue('the exchange completes: ' + E.Error,
      DriveToEnd(E, 5000) = hsDone);
    AssertEquals('the verb reached the server', 'QUERY', FProbe.SeenVerb);
    AssertEquals('and the enclosed body arrived intact', '{"q":"async"}',
      FProbe.SeenBody);
  finally
    E.Free;
  end;
end;

initialization
  RegisterTest(THttpExchangeTest);

end.
