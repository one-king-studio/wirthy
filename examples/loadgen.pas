program loadgen;
{ A tiny HTTP load generator, to prove the reactor serves many concurrent
  connections from ONE thread.

  Each client connection is its own OS thread doing blocking I/O. That is
  deliberate: the CLIENT may be thread-per-connection because it is not what we
  are measuring. The SERVER must stay at one thread while all of these are open.

  Usage:
    ./loadgen <port> <connections> <requests-per-conn> [hold-ms]

  Reports: completed requests, failures, elapsed, requests/second. }

{$mode delphi}{$H+}

uses
  {$ifdef unix}cthreads,{$endif}
  SysUtils, Classes, BaseUnix, Sockets, SyncObjs;

type
  TWorker = class(TThread)
  private
    FPort: Integer;
    FRequests: Integer;
    FHoldMs: Integer;
    FOk: Integer;
    FFail: Integer;
    FBytes: Int64;
  protected
    procedure Execute; override;
  public
    constructor Create(APort, ARequests, AHoldMs: Integer);
    property Ok: Integer read FOk;
    property Fail: Integer read FFail;
  end;

constructor TWorker.Create(APort, ARequests, AHoldMs: Integer);
begin
  inherited Create(True);
  FPort := APort;
  FRequests := ARequests;
  FHoldMs := AHoldMs;
  FOk := 0;
  FFail := 0;
  FBytes := 0;
  FreeOnTerminate := False;
end;

{ Scan a header block for Content-Length and return it, or -1. ASCII
  case-insensitive, no allocation. }
function ContentLengthOf(ABuf: PByte; ALen: Integer): Integer;
var
  I, J: Integer;
  Name: string;
  V: Integer;
  Match: Boolean;
const
  Key = 'content-length:';
begin
  Result := -1;
  I := 0;
  while I < ALen do
  begin
    { Look for the key at the start of a line. }
    Match := True;
    for J := 1 to Length(Key) do
    begin
      if (I + J - 1 >= ALen) or
         (LowerCase(Chr(ABuf[I + J - 1])) <> Key[J]) then
      begin
        Match := False;
        Break;
      end;
    end;
    if Match then
    begin
      Inc(I, Length(Key));
      while (I < ALen) and ((ABuf[I] = 32) or (ABuf[I] = 9)) do
        Inc(I);
      V := 0;
      while (I < ALen) and (ABuf[I] >= 48) and (ABuf[I] <= 57) do
      begin
        V := V * 10 + (ABuf[I] - 48);
        Inc(I);
      end;
      Exit(V);
    end;
    Inc(I);
  end;
end;

function ConnectTo(APort: Integer): Integer;
var
  Addr: TInetSockAddr;
  One: cint;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Result < 0 then
    Exit;
  One := 1;
  fpSetSockOpt(Result, SOL_SOCKET, SO_REUSEADDR, @One, SizeOf(One));
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(APort));
  Addr.sin_addr.s_addr := htonl($7F000001);  { 127.0.0.1 }
  if fpConnect(Result, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Result);
    Result := -1;
  end;
end;

procedure TWorker.Execute;
var
  Req: AnsiString;
  Buf: array[0..8191] of Byte;
  Fd, N, K: Integer;
  Sent, Want: Integer;
  HdrEnd, BodyLen, Have: Integer;
  ScanFrom, I: Integer;
  Got: Int64;
begin
  Req := 'GET /probe HTTP/1.1'#13#10'Host: localhost'#13#10'Connection: keep-alive'#13#10#13#10;

  Fd := ConnectTo(FPort);
  if Fd < 0 then
  begin
    Inc(FFail);
    Exit;
  end;

  try
    for K := 1 to FRequests do
    begin
      { Send the WHOLE request. fpSend may write partially, especially under
        10,000-way contention; treating a short write as complete is how this
        generator reported 10,000 phantom server failures. }
      Sent := 0;
      Want := Length(Req);
      while Sent < Want do
      begin
        N := fpSend(Fd, @Req[Sent + 1], Want - Sent, 0);
        if N <= 0 then
          Break;
        Inc(Sent, N);
      end;
      if Sent <> Want then
      begin
        Inc(FFail);
        Break;
      end;

      { Read ONE complete response: headers, then Content-Length bytes. A single
        recv is not a response. }
      Have := 0;
      HdrEnd := -1;
      BodyLen := 0;
      ScanFrom := 0;
      while HdrEnd < 0 do
      begin
        if Have >= SizeOf(Buf) then
          Break;
        N := fpRecv(Fd, @Buf[Have], SizeOf(Buf) - Have, 0);
        if N <= 0 then
          Break;
        Inc(Have, N);
        FBytes := FBytes + N;
        { Look for the end of the header block. }
        I := ScanFrom;
        while I + 3 < Have do
        begin
          if (Buf[I] = 13) and (Buf[I + 1] = 10) and
             (Buf[I + 2] = 13) and (Buf[I + 3] = 10) then
          begin
            HdrEnd := I + 4;
            Break;
          end;
          Inc(I);
        end;
        if HdrEnd < 0 then
          ScanFrom := Have - 3;
      end;

      if HdrEnd < 0 then
      begin
        Inc(FFail);
        Break;
      end;

      { Parse Content-Length from the header block, case-insensitively. }
      BodyLen := ContentLengthOf(@Buf[0], HdrEnd);
      if BodyLen < 0 then
        BodyLen := 0;

      { Drain the declared body. }
      while (Have - HdrEnd) < BodyLen do
      begin
        if Have >= SizeOf(Buf) then
          Break;
        N := fpRecv(Fd, @Buf[Have], SizeOf(Buf) - Have, 0);
        if N <= 0 then
          Break;
        Inc(Have, N);
        FBytes := FBytes + N;
      end;

      if (Have - HdrEnd) >= BodyLen then
        Inc(FOk)
      else
      begin
        Inc(FFail);
        Break;
      end;
    end;

    if FHoldMs > 0 then
      Sleep(FHoldMs);
  finally
    fpClose(Fd);
  end;
end;

var
  Port, Conns, Reqs, HoldMs: Integer;
  I: Integer;
  Workers: array of TWorker;
  StartMs, EndMs: Int64;
  Ok, Fail: Int64;


begin
  if ParamCount < 3 then
  begin
    WriteLn(StdErr, 'usage: loadgen <port> <connections> <requests-per-conn> [hold-ms]');
    ExitCode := 2;
    Exit;
  end;

  Port := StrToIntDef(ParamStr(1), 8080);
  Conns := StrToIntDef(ParamStr(2), 100);
  Reqs := StrToIntDef(ParamStr(3), 10);
  HoldMs := 0;
  if ParamCount >= 4 then
    HoldMs := StrToIntDef(ParamStr(4), 0);

  SetLength(Workers, Conns);
  for I := 0 to Conns - 1 do
    Workers[I] := TWorker.Create(Port, Reqs, HoldMs);

  StartMs := Int64(GetTickCount64);

  for I := 0 to Conns - 1 do
    Workers[I].Start;
  for I := 0 to Conns - 1 do
  begin
    Workers[I].WaitFor;
  end;

  EndMs := Int64(GetTickCount64);

  Ok := 0;
  Fail := 0;
  for I := 0 to Conns - 1 do
  begin
    Inc(Ok, Workers[I].Ok);
    Inc(Fail, Workers[I].Fail);
    Workers[I].Free;
  end;

  WriteLn(Format('connections=%d  ok=%d  fail=%d  elapsed=%.3fs  rps=%.0f',
    [Conns, Ok, Fail, (EndMs - StartMs) / 1000,
     Ok / ((EndMs - StartMs + 1) / 1000)]));
  if Fail > 0 then
    ExitCode := 1;
end.
