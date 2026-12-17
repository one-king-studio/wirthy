unit Wirthy.HttpOutboundExchange;
{ THttpExchange as an IOutboundCall, so the reactor can drive an upstream request.

  WHY AN ADAPTER RATHER THAN MAKING THttpExchange IMPLEMENT THE INTERFACE. The
  exchange lives in src/http and knows it is speaking HTTP; IOutboundCall lives in
  src/net and deliberately knows nothing. Making the exchange implement it would
  put a net-level interface on an http-level class for the benefit of one caller,
  and the reactor would then depend on the exchange. This wrapper is the seam.

  IT ADDS NOTHING BUT A TRANSLATION. Every method delegates: Socket, NeedsWrite
  and Step go straight through, and TakeResult reads the exchange's completed
  response. That is the point - the behaviour is the exchange's, tested by its own
  suite, and this file has no logic that could drift from it. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.NetOutbound, Wirthy.HttpTypes, Wirthy.HttpExchange, Wirthy.HttpClient;

type
  TTunnelExchange = class(TInterfacedObject, IOutboundCall)
  private
    FExchange: THttpExchange;
    FStatus: Word;
    FBody: string;
    FResultTaken: Boolean;
  public
    constructor Create(const AUrl: string; AMethod: THttpMethod;
      ATimeoutMs: Integer);
    destructor Destroy; override;

    { The exchange, so a caller can add request headers BEFORE the first Step.
      Deliberately exposed as the concrete class: this adapter exists to be
      configured, and hiding the exchange behind another interface would only add
      a layer. }
    property Exchange: THttpExchange read FExchange;

    function Socket: Integer;
    function NeedsWrite: Boolean;
    function Step: TOutboundState;
    function TakeResult(out AStatus: Word; out ABody: string): Boolean;
    function Error: string;
    procedure Close;
  end;

implementation

constructor TTunnelExchange.Create(const AUrl: string; AMethod: THttpMethod;
  ATimeoutMs: Integer);
begin
  inherited Create;
  FExchange := THttpExchange.Create(AUrl, ATimeoutMs, AMethod, '');
  FStatus := 0;
  FResultTaken := False;
end;

destructor TTunnelExchange.Destroy;
begin
  FreeAndNil(FExchange);
  inherited Destroy;
end;

function TTunnelExchange.Socket: Integer;
begin
  if FExchange = nil then
    Exit(-1);
  Result := FExchange.Socket;
end;

function TTunnelExchange.NeedsWrite: Boolean;
begin
  Result := (FExchange <> nil) and FExchange.NeedsWrite;
end;

function TTunnelExchange.Step: TOutboundState;
var
  S: THttpState;
begin
  if FExchange = nil then
    Exit(osFailed);
  S := FExchange.Step;
  case S of
    hsDone:    Result := osDone;
    hsFailed:  Result := osFailed;
    { hsConnecting, hsTlsHandshake, hsSending, hsReading are all "not yet". The
      exchange's own Step never blocks, which is the property that lets it map
      straight onto this seam. }
    { EVERY state is listed with no `else`: -Sew rejects unreachable code, and
      an exhaustive case makes a new THttpState member a compile error rather than
      a silent fallthrough to "pending". }
    hsConnecting, hsTlsHandshake, hsSending, hsReading: Result := osPending;
  end;
end;

function TTunnelExchange.TakeResult(out AStatus: Word;
  out ABody: string): Boolean;
begin
  Result := False;
  AStatus := 0;
  ABody := '';
  if (FExchange = nil) or FResultTaken then
    Exit;
  FResultTaken := True;
  if FExchange.State <> hsDone then
    Exit;
  AStatus := FExchange.Response.Status;
  ABody := FExchange.Response.Body;
  Result := True;
end;

function TTunnelExchange.Error: string;
begin
  if FExchange = nil then
    Result := 'call was released'
  else
    Result := FExchange.Error;
end;

procedure TTunnelExchange.Close;
begin
  { Idempotent: the reactor calls this after a failure, after TakeResult, and
    again on shutdown. The exchange's Close is already safe to repeat. }
  if FExchange <> nil then
    FExchange.Close;
end;

end.
