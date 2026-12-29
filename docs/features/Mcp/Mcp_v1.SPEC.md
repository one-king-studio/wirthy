# Component Specification: Mcp v1 (stateless MCP over Streamable HTTP)

**Related Feature:** [FEATURE.md](FEATURE.md)
**Status:** specced — no code.
**Unit:** `src/mcp/Wirthy.Mcp.pas` (a proposed library **above `http`**, below
`server`), `uses: support, json, auth, http`.

## Purpose

One HTTP endpoint that speaks JSON-RPC 2.0 to MCP clients — **stateless**, so a
request is authenticated from its bearer token alone and the MCP surface shares
the API's and WebSocket's single auth layer.

## Settled decisions

| # | Decision | Why |
| --- | --- | --- |
| 1 | **Stateless: never assign `Mcp-Session-Id`** | The transport spec says a server **MAY** assign one; not doing so is what makes MCP share the API's auth with no session store. Every request verifies the token |
| 2 | **One endpoint, POST only (GET and DELETE → 405)** | The spec allows 405 for the GET stream and for session termination. A stateless server has neither |
| 3 | **A notification or response body → 202 Accepted, no body** | Spec MUST. (The tree has no 202 status constant or phrase — the first TODO task) |
| 4 | **A request → `application/json`** | The spec allows JSON or SSE; JSON is the small answer and a stateless server has nothing to stream. SSE is the add when a long tool needs it |
| 5 | **The auth guard is the Auth middleware link** | `/mcp` is an ordinary route behind the same guard as `/mcp`, `/api` and `/ws` — no MCP-specific auth |
| 6 | **MCP is an OAuth 2.1 resource server** | 401 + `WWW-Authenticate: Bearer resource_metadata="…"` (RFC 9728); the token's `aud` must be the configured resource (RFC 8707) |
| 7 | **`Origin` is validated, and the listener binds localhost by default** | Spec MUST (DNS rebinding). An allow-list of origins is configuration |
| 8 | **JSON-RPC 2.0 only** — request/notification/response, the error object | Not a general JSON-RPC router. `id` echoed (string, number, or null) |
| 9 | **`initialize`, `tools/list`, `tools/call` first** | The minimum a client finds useful; the tool registry is the application's (`TMcpTool`: name, description, input schema, handler) |
| 10 | **No resources/prompts/sampling/roots, no resumable SSE** | Named non-goals; the protocol's other capabilities are a follow-on |

## Contracts

```pascal
unit Wirthy.Mcp;

type
  { A tool the application exposes. The handler takes the JSON-RPC `arguments`
    object and returns a result value (or an error). }
  TMcpTool = record
    Name: string;
    Description: string;
    InputSchema: TSerializable;      { a JSON schema as TSerializable }
    Handler: TMCPToolHandler;
  end;

  TMcpServerConfig = record
    ServerName: string;
    ServerVersion: string;
    { The resource URI this server is (RFC 8707 `aud` check) and the pointer the
      401 advertises (RFC 9728). }
    ResourceUri: string;
    ResourceMetadataUrl: string;
    AllowedOrigins: TStringArray;    { '' = any origin allowed ONLY when none set }
  end;

  TMcpServer = class
  public
    constructor Create(const AConfig: TMcpServerConfig);
    { Register a tool or a whole list. }
    procedure AddTool(const ATool: TMcpTool);
    { THE ROUTE HANDLER - assign it to POST /mcp. The auth guard is the app's
      middleware; the handler reads the principal from Auth's slot-keyed store. }
    function Handle(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext): Boolean;
  end;

  { JSON-RPC 2.0 framing. }
  function JsonRpcResult(const AId: TSerializable; const AResult: TSerializable): TSerializable;
  function JsonRpcError(const AId: TSerializable; ACode: Integer;
    const AMessage: string): TSerializable;
```

**The transport, in the handler:**

| input | answer |
| --- | --- |
| a JSON-RPC **notification** or **response** (no `id`) | **202**, no body |
| a JSON-RPC **request** | `200`, `Content-Type: application/json`, one JSON object |
| not JSON / not JSON-RPC | `400` (or a JSON-RPC error with no `id`) |
| GET | `405 Method Not Allowed` |
| DELETE | `405 Method Not Allowed` (no session to terminate) |
| an `Origin` not in the allow-list | `403` |

## Architecture

- **Owns:** the JSON-RPC 2.0 framing, the endpoint's dispatch by method
  (`initialize`, `tools/list`, `tools/call`), Origin validation, the 202/JSON/405
  answers.
- **Needs:** `support` (`TSerializable`, `Json`), `auth` (the guard and its
  principal store), `http` (route handler, `TResponse`). Sits **above** `http` in
  `WIRTHY_LIBS`.
- **Stateless:** nothing survives between requests but the tool registry (read
  only).

## The auth chain, end to end (the point of the feature)

1. A client calls `POST /mcp` with no token → the **Auth** middleware answers
   **401** with `WWW-Authenticate: Bearer resource_metadata="…"`.
2. The client discovers the **OAuth** authorization server (RFC 8414) and
   registers (7591), does PKCE, gets an ES256 **JWT** whose `aud` is this MCP
   resource.
3. The client calls `POST /mcp` with `Authorization: Bearer <jwt>` → the **same**
   middleware verifies it (signature, `exp`, `aud`) → the principal → the MCP
   handler answers.
4. No `Mcp-Session-Id` is set or expected; the next request validates the token
   again.

`/ws` is behind the same link, so a WebSocket client authenticates with the
same token on the upgrade request.

## Testing requirements

- [ ] `InitializeReturnsCapabilities` — one JSON-RPC response with `protocolVersion`.
- [ ] `AToolLists` / `AToolCalls` — `tools/list`, `tools/call` round-trip.
- [ ] `ANotificationIs202WithNoBody` — the spec MUST.
- [ ] `ARequestIsJsonNotSse` — `application/json`, one object.
- [ ] `AGetIs405` and `ADeleteIs405`.
- [ ] `ABadOriginIsRefused` — the DNS-rebinding MUST.
- [ ] `NoTokenIs401WithResourceMetadata` — the WWW-Authenticate header names the
      metadata URL.
- [ ] `ATokenForAnotherAudienceIs401` — the RFC 8707 check.
- [ ] `TheSameGuardCoversMcpAndWs` — one middleware, two routes.
- [ ] `AMalformedBodyIsAJsonRpcError`.

## Security considerations

- **Origin validation** (spec MUST) and localhost binding by default.
- **Stateless**: no session id means no session fixation, and nothing to steal
  but the token.
- The `aud` check is what stops a token minted for one resource being replayed
  at another.
- **Never echo `/mcp` with the auth guard removed**; it is one middleware link.

## Success criteria

- [ ] The three core methods work over one POST endpoint, stateless.
- [ ] A notification is 202; a GET is 405.
- [ ] Auth/401/`WWW-Authenticate` and the `aud` check work as specified.
- [ ] `make check` green.

## Future considerations

- **SSE** for a long-running tool call (the spec's `text/event-stream` answer).
- **Resources and prompts**; `sampling`; `notifications/*`.
- **Stateful sessions** if a tool needs server-side memory between requests
  (`Mcp-Session-Id`, and then a session store — the opposite trade).
