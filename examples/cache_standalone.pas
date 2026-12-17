program cache_standalone;
{ The isolation gate for the cache.

  This program uses ONLY the cache closure — `$(call wirthy-closure,cache)` =
  async, support, net, container, work, config, log, events, cluster, cache —
  so it must compile with those -Fu roots and no http or server root on the
  search path. If the cache ever reaches into src/http, this stops compiling,
  which is what proves the plan's check: "if the cache needs anything from http
  to run, the structure is wrong".

  It serves one command through the protocol seam with NO socket: a store, a
  protocol, a slice in, bytes out. }

{$mode delphi}{$H+}

uses
  {$ifdef unix}cthreads,{$endif}
  SysUtils, Wirthy.Slice, Wirthy.CacheStore, Wirthy.CacheProtocol,
  Wirthy.NetProtocol;

var
  Store: TCacheStore;
  SCfg: TCacheStoreConfig;
  PCfg: TCacheProtocolConfig;
  Proto: TCacheProtocol;
  Wire: AnsiString;
  Got: AnsiString;
  Act: TProtocolAction;

  procedure Send(const AData: AnsiString);
  begin
    Act := Proto.OnData(SliceOf(@AData[1], PtrUInt(Length(AData))));
  end;

  function Reply: AnsiString;
  var
    S: TSlice;
  begin
    S := Proto.TakeOutput;
    SetLength(Result, S.Len);
    if S.Len > 0 then
      Move(S.P^, Result[1], S.Len);
  end;

begin
  SCfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(SCfg);
  try
    PCfg := DefaultCacheProtocolConfig(Store);
    Proto := TCacheProtocol.Create(Store, PCfg, nil, 0);
    try
      { SET then GET, straight through the seam: no socket, no reactor. }
      Wire := '*3'#13#10'$3'#13#10'SET'#13#10'$1'#13#10'k'#13#10'$5'#13#10'hello'#13#10;
      Send(Wire);
      Got := Reply;
      if Got <> '+OK'#13#10 then
        raise Exception.Create('SET failed: ' + Got);

      Wire := '*2'#13#10'$3'#13#10'GET'#13#10'$1'#13#10'k'#13#10;
      Send(Wire);
      Got := Reply;
      if Got <> '$5'#13#10'hello'#13#10 then
        raise Exception.Create('GET failed: ' + Got);

      { QUIT: +OK and paClose. }
      Wire := '*1'#13#10'$4'#13#10'QUIT'#13#10;
      Send(Wire);
      Got := Reply;
      if Got <> '+OK'#13#10 then
        raise Exception.Create('QUIT failed: ' + Got);
      if Act <> paClose then
        raise Exception.Create('QUIT must report paClose');

      WriteLn('cache standalone ok');
    finally
      Proto.Free;
    end;
  finally
    Store.Free;
  end;
end.
