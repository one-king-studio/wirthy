# Feature: Mcp (the Model Context Protocol server surface)

**Status:** specced — no code. **See:** [Mcp_v1.SPEC.md](Mcp_v1.SPEC.md) — the design.

## Overview

A **stateless MCP server** on the Streamable HTTP transport: one endpoint that
speaks JSON-RPC 2.0, and authentication that is **the same layer as the API and
WebSocket** — the bearer token [`Auth`](../Auth/FEATURE.md) verifies and
[`OAuth`](../OAuth/FEATURE.md) issues.

Stateless means: **no `Mcp-Session-Id` is ever assigned.** The MCP transport spec
says a server *MAY* assign a session id — this one does not, so every request is
independently authenticated from its token, which is what lets the MCP surface
share the API's auth exactly.

## Problem Statement

There is no JSON-RPC layer and no MCP surface in the tree (`grep jsonrpc` → 0).
What the transport requires, from
`modelcontextprotocol/specification` `basic/transports.mdx` (2025-06-18):

| requirement | spec wording |
| --- | --- |
| one HTTP endpoint, POST only | a single MCP endpoint supporting POST |
| `Accept: application/json, text/event-stream` | the client MUST list both |
| body = one JSON-RPC request, notification or response | — |
| **notification/response → 202 Accepted, no body** | MUST |
| request → `text/event-stream` or `application/json` | MUST (either) |
| GET → SSE stream, **or 405** | MUST (either) |
| **Origin header MUST be validated** | DNS-rebinding protection |
| session id | **MAY** assign — this server does not |

## The auth story (the operator's requirement)

- **Stateless MCP** — no session to look up; the token carries the identity.
- **Same layer as the API**: the one middleware link from `Auth` guards the MCP
  endpoint as an ordinary route, exactly as it guards `/ws`.
- **Same layer as the WebSocket**: `/ws` and `/mcp` are both ordinary routes
  behind the same guard; a WS principal is captured at the upgrade.
- **MCP is an OAuth 2.1 resource server**: it answers 401 with
  `WWW-Authenticate: Bearer resource_metadata="…"` (RFC 9728), and validates
  the token's `aud` is *this* resource (RFC 8707).

## Goals

- **Stateless**: no `Mcp-Session-Id`, no session store, no server-side state
  between requests.
- **JSON-RPC 2.0** framing only: request / notification / response, the error
  object shape, `id` echoed. Not a JSON-RPC router for anything else.
- **The streamable transport**: POST (202 for notifications; JSON or SSE for a
  request), GET → 405 (no server-initiated stream in v1), DELETE → 405.
- **Origin validation** (DNS rebinding), and bind localhost by default.
- **`initialize` + `tools/list` + `tools/call`** — the minimum a client needs
  to be useful; the tool registry is the app's.
- **Auth**: the Auth guard; 401 with the RFC 9728 `resource_metadata` pointer.

## Non-Goals

- **Stateful sessions** (`Mcp-Session-Id`) and **resumable SSE** (`Last-Event-ID`).
- **Server-initiated SSE** (the GET stream) — answered 405, which the spec allows.
- **Resources / prompts / sampling / roots** — tools first; the protocol
  versions are a follow-on.
- **A JSON-RPC router for arbitrary APIs** — this is the MCP surface.

## Status

FEATURE and SPEC written; no code. It is the **resource server** for
[`Auth`](../Auth/FEATURE.md), and the consumer of [`OAuth`](../OAuth/FEATURE.md)
discovery.

## Success criteria

- [ ] A client: `initialize` → `tools/list` → `tools/call` over one endpoint.
- [ ] A notification returns **202 with no body**.
- [ ] No token → **401** with `WWW-Authenticate: Bearer resource_metadata="…"`.
- [ ] A token minted for another resource → 401 (the `aud` check).
- [ ] An `Origin` header from an unknown host → refused.
- [ ] The same middleware guard covers `/mcp` and `/ws`.
- [ ] `make check` green.
