program queue_standalone;
{ The isolation gate for the queue.

  This program uses ONLY the queue closure — `$(call wirthy-closure,queue)` =
  async, support, net, container, work, config, log, events, cluster, cache,
  queue — so it must compile with those -Fu roots and no http or server root on
  the search path. If the queue ever reaches into src/http, this stops
  compiling, which is what proves the plan's check: "if the queue needs
  anything from http to run, the structure is wrong".

  It runs the store's state machine through the protocol seam with NO socket
  and NO reactor: a store, a driver with a nil host (so the driver answers its
  own refusal rather than parking), and bytes in and out. The park path is the
  driver suite's and the socket suite's; what this proves is that the queue's
  own closure compiles and runs. }

{$mode delphi}{$H+}

uses
  {$ifdef unix}cthreads,{$endif}
  SysUtils, Wirthy.Slice, Wirthy.QueueStore, Wirthy.QueueDriver,
  Wirthy.NetProtocol;

var
  Store: TQueueStore;
  SCfg: TQueueStoreConfig;
  DCfg: TQueueDriverConfig;
  Driver: TQueueDriver;
  Path: string;
  Wire, Got: AnsiString;
  Job, Popped: TQueueJob;
  Id: Int64;

  procedure Send(const AData: AnsiString);
  begin
    { the action is not asserted here - the driver suite covers paPark; what
      this gate proves is that the closure compiles and the seam runs. }
    Driver.OnData(SliceOf(@AData[1], PtrUInt(Length(AData))));
  end;

  function Reply: AnsiString;
  var
    S: TSlice;
  begin
    S := Driver.TakeOutput;
    SetLength(Result, S.Len);
    if S.Len > 0 then
      Move(S.P^, Result[1], S.Len);
  end;

begin
  Path := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-queue-standalone-' + IntToStr(GetProcessID) + '.db';
  SCfg := DefaultQueueStoreConfig;
  Store := TQueueStore.Create(Path, SCfg);
  try
    { THE STORE'S STATE MACHINE, straight through: push leases nothing, a pop
      leases the job, an ack deletes it. No host, so this is the non-park path
      - a nil host means the driver answers "queue unavailable" instead of
      parking on something nobody would resume. }
    Wire := '*3'#13#10'$4'#13#10'PUSH'#13#10'$1'#13#10'q'#13#10'$4'#13#10'work'#13#10;
    DCfg := DefaultQueueDriverConfig;
    Driver := TQueueDriver.Create(DCfg, nil, 0);
    try
      Send(Wire);
      Got := Reply;
      if Pos('-ERR queue unavailable', Got) <> 1 then
        raise Exception.Create(
          'a driver with no host must refuse to park, got: ' + Got);

      { AND THE STORE ITSELF WORKS in this closure: a push is durable, a pop
        leases it, an ack removes it - the whole state machine, no reactor. }
      Job := Default(TQueueJob);
      Job.Queue := 'q';
      Job.Payload := 'work';
      if Store.Push(Job, Id) <> qrOk then
        raise Exception.Create('the push failed');
      if Store.Pop('q', 0, Popped) <> qrOk then
        raise Exception.Create('the pop failed');
      if Popped.Payload <> 'work' then
        raise Exception.Create('the payload came back wrong');
      if Store.Ack(Popped.Id) <> qrOk then
        raise Exception.Create('the ack failed');
      if Store.Count <> 0 then
        raise Exception.Create('the acked job is still pending');
    finally
      Driver.Free;
    end;
    WriteLn('queue standalone ok');
  finally
    Store.Free;
    DeleteFile(Path);
    DeleteFile(Path + '-wal');
    DeleteFile(Path + '-shm');
  end;
end.
