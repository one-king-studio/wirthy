unit Wirthy.HttpFileBody;
{ A FILE served through a BOUNDED BUFFER, as a TBodyProduce.

  WHY NOT SENDFILE. A protocol hands bytes out through TakeOutput - user space -
  so the kernel-to-socket copy sendfile performs is not reachable from it. This
  reads at most AMax bytes per call (the caller caps that at its write buffer),
  so RSS stays flat whatever the file's size, and it works identically under TLS,
  where sendfile was already impossible because the bytes must be encrypted.

  THE LENGTH IS KNOWN BEFORE THE FIRST READ, from fstat, so the response carries
  Content-Length and NO chunk framing: the wire format is then byte-identical to
  the sendfile path it replaces for /static.

  THE DESCRIPTOR IS RELEASED AS SOON AS THE LAST BYTE IS READ, and closed by the
  destructor if the client vanished first - the same idempotent rule the demo's
  TFileStreamState follows. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, BaseUnix, Wirthy.HttpResponse;

type
  TFileBody = class
  private
    Fd: Integer;
    FTotal: Int64;
    FLeft: Int64;
  public
    constructor Create(const APath: string);
    destructor Destroy; override;
    { True when the file opened. False means the caller should fall through to
      its handler rather than serve a body it cannot read. }
    function Opened: Boolean;
    { The TBodyLength: reports the size so the response gets Content-Length. }
    function Length(out ASize: Int64): Boolean;
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBodyState;
  end;

implementation

constructor TFileBody.Create(const APath: string);
var
  St: Stat;
begin
  inherited Create;
  Fd := fpOpen(APath, O_RDONLY);
  FTotal := 0;
  FLeft := 0;
  if Fd >= 0 then
  begin
    { fpFStat, not FileSize: the latter takes a `File` var and an fd is not one.
      The size up front is what lets the response carry Content-Length and skip
      chunk framing entirely. }
    if fpFStat(Fd, St) = 0 then
    begin
      FTotal := St.st_size;
      FLeft := FTotal;
    end;
  end;
end;

destructor TFileBody.Destroy;
begin
  if Fd >= 0 then
  begin
    fpClose(Fd);
    Fd := -1;
  end;
  inherited Destroy;
end;

function TFileBody.Opened: Boolean;
begin
  Result := Fd >= 0;
end;

function TFileBody.Length(out ASize: Int64): Boolean;
begin
  { ALWAYS True, even for an empty file: a 0-byte file is a legitimate
    Content-Length: 0, not a reason to fall back to chunked framing. }
  ASize := FTotal;
  Result := True;
end;

function TFileBody.Produce(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBodyState;
var
  N: Integer;
begin
  AWritten := 0;
  if Fd < 0 then
    Exit(bsDone);
  if FLeft <= 0 then
  begin
    { The bytes are on their way out; release the descriptor NOW rather than at
      some later checkpoint. }
    fpClose(Fd);
    Fd := -1;
    Exit(bsDone);
  end;
  if AMax <= 0 then
    Exit(bsMore);
  if Int64(AMax) > FLeft then
    N := Integer(FLeft)
  else
    N := AMax;
  N := fpRead(Fd, ABuf^, N);
  if N < 0 then
    Exit(bsError);
  if N = 0 then
  begin
    { EOF before the declared length: the file shrank under us. The client was
      already promised FTotal bytes, so the honest signal is an error, not a
      silent short body. }
    fpClose(Fd);
    Fd := -1;
    Exit(bsError);
  end;
  Dec(FLeft, N);
  AWritten := N;
  if FLeft > 0 then
    Result := bsMore
  else
    Result := bsDone;
end;

end.
