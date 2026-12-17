program http_client;
{ A minimal HTTP client: GET a URL and print the status, headers and body.

  Usage: ./http-client <url> [--async]

  WHY TWO MODES. Both APIs are shipped and they are genuinely different:

    default   THttpClient.Get - one call, blocks the caller until done. Right
              for a CLI, a script, or a worker thread.

    --async   THttpExchange   - the same request driven in STEPS, interleaved
              with a poll loop. This is what a reactor would do, and it is here
              so the async path has a runnable example rather than only tests.

  Neither is "better". The point of having both is that the blocking one is
  simple and the stepping one does not stall whatever else is running - and a
  reader can compare them side by side in one file. }

{$mode delphi}{$H+}

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, BaseUnix, Sockets,
  Wirthy.HttpClient, Wirthy.HttpExchange, Wirthy.NetTcpConnect;

var
  ExitCode: Integer;

procedure PrintResponse(const AStatus: Word; const AHeaders, ABody: string);
begin
  WriteLn('status:  ', AStatus);
  WriteLn('headers:');
  if AHeaders = '' then
    WriteLn('  (none)')
  else
    Write(AHeaders);
  WriteLn('body:');
  if ABody = '' then
    WriteLn('  (empty)')
  else
    WriteLn(ABody);
end;

{ The blocking path: one call, the whole exchange. }
function RunSync(const AUrl: string): Integer;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  Result := 1;
  C := THttpClient.Create(10000, 30000);
  try
    Err := '';
    Ok := C.Get(AUrl, R, Err);
    { A transport failure is NOT a non-2xx status. Keeping them distinct is the
      whole reason Get reports both a Boolean and a status. }
    if not Ok then
    begin
      WriteLn(StdErr, 'request failed: ', Err);
      Exit;
    end;
    PrintResponse(R.Status, R.Headers, R.Body);
    Result := 0;
  finally
    C.Free;
  end;
end;

{ The stepping path: advance until it would wait, poll, repeat. }
function RunAsync(const AUrl: string): Integer;
var
  E: THttpExchange;
  Fds: array[0..0] of TPollFd;
  S: THttpState;
  Deadline: Int64;
begin
  Result := 1;
  E := THttpExchange.Create(AUrl, 10000);
  try
    Deadline := Int64(GetTickCount64) + 15000;
    while Int64(GetTickCount64) < Deadline do
    begin
      S := E.Step;
      if S = hsDone then
      begin
        PrintResponse(E.Response.Status, E.Response.Headers, E.Response.Body);
        Exit(0);
      end;
      if S = hsFailed then
      begin
        WriteLn(StdErr, 'request failed: ', E.Error);
        Exit;
      end;

      { THE POINT OF THE ASYNC API: between steps this process is free to do
        anything else. Here that is a poll; in a reactor it would be the whole
        event loop, with other connections making progress in the same thread. }
      if E.Socket >= 0 then
      begin
        Fds[0].fd := E.Socket;
        if E.NeedsWrite then
          Fds[0].events := POLLOUT
        else
          Fds[0].events := POLLIN;
        Fds[0].revents := 0;
        FpPoll(@Fds[0], 1, 100);
      end
      else
        Sleep(1);
    end;
    WriteLn(StdErr, 'request timed out');
  finally
    E.Free;
  end;
end;

var
  Url: string;
  AsyncMode: Boolean;
  I: Integer;

begin
  ExitCode := 2;
  Url := '';
  AsyncMode := False;

  for I := 1 to ParamCount do
  begin
    if ParamStr(I) = '--async' then
      AsyncMode := True
    else if Url = '' then
      Url := ParamStr(I);
  end;

  if Url = '' then
  begin
    WriteLn(StdErr, 'usage: ', ExtractFileName(ParamStr(0)), ' <url> [--async]');
    WriteLn(StdErr, '  e.g. ', ExtractFileName(ParamStr(0)),
      ' http://example.com/ --async');
    Halt(2);
  end;

  try
    if AsyncMode then
      ExitCode := RunAsync(Url)
    else
      ExitCode := RunSync(Url);
  except
    on E: Exception do
    begin
      { A crash here is a bug, not a bad URL - say so rather than exiting with a
        bare status. }
      WriteLn(StdErr, 'error: ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;

  Halt(ExitCode);
end.
