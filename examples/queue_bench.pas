program queue_bench;
{$mode delphi}{$H+}
{ What the queue costs. Four numbers, each with the harness that produced it.

  LOOPBACK, ONE WORKER, the same configuration cache_bench measures for the
  cache, so the two are comparable. A TQueueWorker runs on an ephemeral port in
  a thread over a TEMP SQLite file; this thread is a blocking socket client.
  Every number therefore includes the socket and the durable write a PUSH owes
  (SQLite + WAL, the SPEC's decision 4).

  WHAT IS MEASURED, and why each is worth a number:

    1. PUSH unpipelined     the durable enqueue. One SQLite transaction per job
                            (BEGIN IMMEDIATE ... COMMIT) is the price of
                            "written before the producer is acked".
    2. PUSH pipelined x64   the same 64 in flight. The transaction cost does NOT
                            amortise (one per job, by design); what amortises is
                            the socket round trip.
    3. POP+NACK unpipelined a job processed: lease it, then give it back so the
                            backlog does not run dry.
    4. BPOP wakeup          THE WAITER REGISTRY'S NUMBER: from a PUSH landing to
                            a parked consumer being answered. A parked pop holds
                            no thread, so this is the whole cost of the blocking
                            pop.

  USAGE: queue_bench [seconds] [bind-host] }

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, BaseUnix, Sockets, Classes,
  Wirthy.QueueStore, Wirthy.QueueWorker;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

  { ONE CLIENT SOCKET WITH ITS OWN RECEIVE BUFFER. Reading a RESP reply is a
    parse, so the buffer and its cursor live together. }
  TPeer = record
    Fd: Integer;
    Buf: AnsiString;
  end;

const
  CLOCK_MONOTONIC = 1;

function clock_gettime(clk_id: TClockId; tp: PTimeSpec): cint; cdecl;
  external 'c' name 'clock_gettime';

function NowNs: Int64; inline;
var
  Ts: TTimeSpec;
begin
  if clock_gettime(CLOCK_MONOTONIC, @Ts) <> 0 then
    Exit(Int64(GetTickCount64) * 1000000);
  Result := Ts.tv_sec * 1000000000 + Ts.tv_nsec;
end;

type
  TWorkerThread = class(TThread)
  public
    W: TQueueWorker;
    procedure Execute; override;
  end;

procedure TWorkerThread.Execute;
begin
  try
    W.Run;
  except
  end;
end;

{ One RESP command, as bytes. }
function Cmd(const AParts: array of AnsiString): AnsiString;
var
  I: Integer;
begin
  Result := '*' + AnsiString(IntToStr(Length(AParts))) + #13#10;
  for I := 0 to High(AParts) do
    Result := Result + '$' + AnsiString(IntToStr(Length(AParts[I]))) + #13#10 +
      AParts[I] + #13#10;
end;

{ ---- the client --------------------------------------------------------- }

procedure PeerSend(var P: TPeer; const AData: AnsiString);
var
  Off, K: Integer;
begin
  Off := 1;
  while Off <= Length(AData) do
  begin
    K := fpSend(P.Fd, @AData[Off], Length(AData) - Off + 1, 0);
    if K <= 0 then
      raise Exception.Create('send failed');
    Inc(Off, K);
  end;
end;

{ ONE MORE BYTE in the buffer: read a chunk and return the LAST one's value. }
function PeerFill(var P: TPeer): Byte;
var
  Chunk: array[0..8191] of Byte;
  Got, OldLen: Integer;
begin
  Got := fpRecv(P.Fd, @Chunk[0], SizeOf(Chunk), 0);
  if Got <= 0 then
    raise Exception.Create('recv failed');
  OldLen := Length(P.Buf);
  SetLength(P.Buf, OldLen + Got);
  Move(Chunk[0], P.Buf[OldLen + 1], Got);
  Result := Ord(P.Buf[Length(P.Buf)]);
end;

{ ONE FULL RESP REPLY, consumed from the front of the buffer. Returns the
  body of a bulk string, the text of a simple/int reply, and '' for an array.
  ALSO reports the marker byte, so a caller can tell "a job came back" (*) from
  "there was nothing to pop" ($-1) - both return an empty string otherwise. }
function PeerReply(var P: TPeer; out AKind: Char): AnsiString;
var
  I, Pos_, Len, Count: Integer;
  T: Char;
  Line: AnsiString;

  function At(AIdx: Integer): Byte;
  begin
    while Length(P.Buf) < AIdx do
      PeerFill(P);
    Result := Ord(P.Buf[AIdx]);
  end;

  function Line_: AnsiString;
  var
    J: Integer;
  begin
    { find CRLF from Pos_, extending the buffer as needed }
    while True do
    begin
      for J := Pos_ to Length(P.Buf) - 1 do
        if (P.Buf[J] = #13) and (P.Buf[J + 1] = #10) then
        begin
          Result := Copy(P.Buf, Pos_, J - Pos_);
          Pos_ := J + 2;
          Exit;
        end;
      PeerFill(P);
    end;
  end;

begin
  Pos_ := 1;
  T := Chr(At(1));
  AKind := T;
  case T of
    '+', '-', ':':
      Result := Line_;
    '$':
      begin
        Line := Line_;
        Len := StrToInt(Copy(Line, 2, Length(Line)));
        if Len < 0 then
          Result := ''
        else
        begin
          { consume Len bytes + CRLF }
          At(Pos_ + Len);
          Result := Copy(P.Buf, Pos_, Len);
          Pos_ := Pos_ + Len + 2;
        end;
      end;
    '*':
      begin
        Line := Line_;
        Count := StrToInt(Copy(Line, 2, Length(Line)));
        Result := '';
        if Count < 0 then
          { *-1: nothing to pop }
        else
          for I := 1 to Count do
            { each element of the job array: an integer or a bulk string }
            if Chr(At(Pos_)) = '$' then
            begin
              Line := Line_;
              Len := StrToInt(Copy(Line, 2, Length(Line)));
              if Len >= 0 then
              begin
                At(Pos_ + Len);
                Pos_ := Pos_ + Len + 2;
              end;
            end
            else
              Line_;
      end;
  else
    Result := '';
  end;
  { drop the consumed bytes so the next reply starts at the front. }
  Delete(P.Buf, 1, Pos_ - 1);
end;

var
  SCfg: TQueueStoreConfig;
  Store: TQueueStore;
  Job: TQueueJob;
  Id: Int64;
  W: TQueueWorker;
  Th: TWorkerThread;
  C, C2: TPeer;
  Seconds, Arg, I: Integer;
  Refused: Integer;
  BindHost, QPath, Wire, Got, DirArg: string;
  Kind: Char;
  T0, T1: Int64;
  Deadline: Int64;
  Cmds: Int64;
  Elapsed: Double;
  Samples: array of Int64;
  SampleCount: Integer;

function ConnectTo(APort: Integer): TPeer;
var
  A: TInetSockAddr;
  Tmo: TTimeVal;
begin
  Result.Fd := fpSocket(AF_INET, SOCK_STREAM, 0);
  Result.Buf := '';
  if Result.Fd < 0 then
    raise Exception.Create('socket failed');
  { A RECEIVE TIMEOUT, so a stall FAILS instead of hanging. Without it a server
    that stops answering blocks PeerFill's fpRecv for ever and the bench's
    whole output is lost - which is exactly how its intermittent hang read
    before this existed. With it, an unanswered reply raises at the recv and
    the line that printed last says where. }
  Tmo.tv_sec := 20;
  Tmo.tv_usec := 0;
  fpSetSockOpt(Result.Fd, SOL_SOCKET, SO_RCVTIMEO, @Tmo, SizeOf(Tmo));
  FillChar(A, SizeOf(A), 0);
  A.sin_family := AF_INET;
  A.sin_port := htons(Word(APort));
  A.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Result.Fd, @A, SizeOf(A)) <> 0 then
    raise Exception.Create('connect failed');
end;

begin
  Seconds := StrToIntDef(ParamStr(1), 3);
  BindHost := ParamStr(2);
  if BindHost = '' then
    BindHost := '127.0.0.1';
  { THE DATABASE DIRECTORY IS ARGUMENT 3. Default GetTempDir - which on this
    box is /tmp, tmpfs, so no fsync is ever paid and the numbers are the page
    cache's. Pass a disk path (e.g. build/) to price the real thing: 139 us a
    Push there against 20 us on tmpfs. }
  DirArg := ParamStr(3);
  if DirArg = '' then
    DirArg := GetTempDir(False);
  QPath := IncludeTrailingPathDelimiter(DirArg) +
    'wirthy-queue-bench-' + IntToStr(GetProcessID) + '.db';
  DeleteFile(QPath);
  DeleteFile(QPath + '-wal');
  DeleteFile(QPath + '-shm');

  { ---- 0. THE STORE ALONE: no socket, no reactor, no park --------------- }
  { Every number below this line includes the socket AND the park round trip.
    This one does not, so it is the floor the PUSH numbers are measured
    against - and it is where the SQLite transaction cost is visible on its
    own. A durable PUSH is BEGIN IMMEDIATE ... COMMIT, so this is the price of
    "written before the producer is acked". }
  SCfg := DefaultQueueStoreConfig;
  { A BENCH IS NOT A BOUNDED QUEUE. MaxPending is ONE global counter: with the
    default 100,000 the pipelined arm overran it, so the later BPOP arm's PUSH
    was refused (qrFull) and the parked consumer waited its whole timeout - the
    bench hung. Raised here so every arm measures pushes, not refusals. }
  SCfg.MaxPending := 50000000;
  Store := TQueueStore.Create(QPath, SCfg);
  try
    Job := Default(TQueueJob);
    Job.Queue := 'bench';
    Job.Payload := 'payload';
    Refused := 0;
    T0 := NowNs;
    Cmds := 0;
    Deadline := GetTickCount64 + Seconds * 1000;
    while Int64(GetTickCount64) < Deadline do
    begin
      { STOP AT THE BOUND. MaxPending refuses after 100,000 jobs, and a loop
        that kept calling would price the REFUSAL (qrFull at once) rather than
        a Push - which read 1.9M jobs/s for a store that inserts at ~90k. }
      if Store.Push(Job, Id) <> qrOk then
      begin
        Inc(Refused);
        Break;
      end;
      Inc(Cmds);
    end;
    Elapsed := (NowNs - T0) / 1e9;
    WriteLn(Format('store PUSH in-proc:  %.0f jobs/s  (%d in %.2fs, ' +
      '%.0f us each)', [Cmds / Elapsed, Cmds, Elapsed,
      Elapsed * 1e6 / Cmds]));
    if Refused > 0 then
      WriteLn(Format('  (stopped at MaxPending=%d after %.2fs - the bound ' +
        'refused, so no further push is priced)', [SCfg.MaxPending, Elapsed]));
  finally
    Store.Free;
  end;
  { The in-process run left a backlog; start the socket run on a clean file. }
  DeleteFile(QPath);
  DeleteFile(QPath + '-wal');
  DeleteFile(QPath + '-shm');

  W := TQueueWorker.Create(0, QPath, SCfg);
  W.BindHost := BindHost;
  if not W.Listen then
  begin
    WriteLn(StdErr, 'queue_bench: could not listen');
    Halt(1);
  end;
  Th := TWorkerThread.Create(True);
  Th.W := W;
  Th.Start;
  Sleep(150);

  C := ConnectTo(W.BoundPort);

  { ---- 1. PUSH unpipelined: the durable enqueue --------------------------- }
  Wire := Cmd(['PUSH', 'bench', 'payload']);
  T0 := NowNs;
  Cmds := 0;
  Deadline := GetTickCount64 + Seconds * 1000;
  while Int64(GetTickCount64) < Deadline do
  begin
    PeerSend(C, Wire);
    PeerReply(C, Kind);
    Inc(Cmds);
  end;
  Elapsed := (NowNs - T0) / 1e9;
  WriteLn(Format('PUSH unpipelined:     %.0f jobs/s  (%d jobs in %.2fs)',
    [Cmds / Elapsed, Cmds, Elapsed]));

  { ---- 2. PUSH pipelined, 64 per batch ----------------------------------- }
  Wire := '';
  for Arg := 1 to 64 do
    Wire := Wire + Cmd(['PUSH', 'bench', 'payload']);
  T0 := NowNs;
  Cmds := 0;
  Deadline := GetTickCount64 + Seconds * 1000;
  while Int64(GetTickCount64) < Deadline do
  begin
    PeerSend(C, Wire);
    for Arg := 1 to 64 do
      PeerReply(C, Kind);
    Inc(Cmds, 64);
  end;
  Elapsed := (NowNs - T0) / 1e9;
  WriteLn(Format('PUSH pipelined x64:   %.0f jobs/s  (%d jobs in %.2fs)',
    [Cmds / Elapsed, Cmds, Elapsed]));

  { ---- 3. POP + NACK unpipelined: one job processed ----------------------- }
  { The queue holds a backlog from the pushes above, so this is the steady
    state: pop a job, give it back (so the backlog does not run dry), repeat. }
  T0 := NowNs;
  Cmds := 0;
  Deadline := GetTickCount64 + Seconds * 1000;
  while Int64(GetTickCount64) < Deadline do
  begin
    PeerSend(C, Cmd(['POP', 'bench']));
    PeerReply(C, Kind);
    PeerSend(C, Cmd(['NACK', '1']));
    PeerReply(C, Kind);
    Inc(Cmds);
  end;
  Elapsed := (NowNs - T0) / 1e9;
  WriteLn(Format('POP+NACK unpipelined: %.0f jobs/s  (%d jobs in %.2fs)',
    [Cmds / Elapsed, Cmds, Elapsed]));

  { ---- 4. BPOP wakeup: a parked consumer answered by a PUSH -------------- }
  { A SECOND connection parks on BPOP; this one pushes; the time from the push
    to the parked consumer's reply is the waiter registry's latency.

    A SEPARATE QUEUE NAME, so it starts EMPTY. Draining the backlog was the
    first version and it hung: a POP LEASES its job for VisibilityMs (30 s by
    default), so a drain slower than that lease reaps its own jobs and
    re-delivers them - a loop that never terminates, and it grew with the
    backlog the faster push became. An empty queue needs no drain at all. }
  C2 := ConnectTo(W.BoundPort);

  SampleCount := 200;
  SetLength(Samples, SampleCount);
  for Arg := 0 to SampleCount - 1 do
  begin
    { THE WAKE QUEUE IS EMPTY, so the BPOP parks immediately and the only
      thing measured is the push -> parked-consumer round trip. }
    PeerSend(C2, Cmd(['BPOP', 'wake', '5000']));
    Sleep(2);
    T0 := NowNs;
    PeerSend(C, Cmd(['PUSH', 'wake', 'w']));
    PeerReply(C, Kind);
    PeerReply(C2, Kind);
    Samples[Arg] := NowNs - T0;
  end;
  for Arg := 1 to SampleCount - 1 do
  begin
    T1 := Samples[Arg];
    I := Arg - 1;
    while (I >= 0) and (Samples[I] > T1) do
    begin
      Samples[I + 1] := Samples[I];
      Dec(I);
    end;
    Samples[I + 1] := T1;
  end;
  WriteLn(Format('BPOP wakeup p50:      %d us',
    [Samples[SampleCount div 2] div 1000]));
  WriteLn(Format('BPOP wakeup p99:      %d us  (push -> parked consumer)',
    [Samples[(SampleCount * 99) div 100] div 1000]));

  fpClose(C.Fd);
  fpClose(C2.Fd);
  W.Stop;
  Th.WaitFor;
  Th.Free;
  W.Free;
  DeleteFile(QPath);
  DeleteFile(QPath + '-wal');
  DeleteFile(QPath + '-shm');
end.
