# MCPCore

Zero-dependency Swift 6 implementation of the Model Context Protocol (MCP) client stack (MIT licensed; used by iOS Local LLM / OnDevice LLM and reusable in any Swift 6 Apple-platform app).

## Supported Specifications & Features

- Protocol revisions: `2025-11-25`, `2025-06-18`, `2025-03-26`, and `2024-11-05` legacy SSE fallback
- Transports: Streamable HTTP (`POST`, streaming SSE responses, `Mcp-Session-Id`, `MCP-Protocol-Version`, optional background `GET` SSE with `Last-Event-ID`, `DELETE` teardown) and Legacy HTTP+SSE
- Capabilities: `initialize` / `notifications/initialized`, `ping`, paginated `tools/list` and `tools/call` (with progress and cooperative cancellation), `resources/list` / `resources/templates/list` / `resources/read` / subscribe / unsubscribe, `prompts/list` / `prompts/get`, `completion/complete`, `logging/setLevel`, and bidirectional `roots/list`, `sampling/createMessage`, and `elicitation/create`
- Auth: None, Bearer token, Custom Headers, and OAuth 2.1 + PKCE S256 (RFC 9728, RFC 8414/OIDC discovery, RFC 7591 dynamic client registration, RFC 8707 `resource` indicator, token refresh)
- Timeouts: `requestTimeout` for ordinary requests; `toolCallTimeout` for a silent `tools/call`, restarted by each progress notification up to `maxToolCallDuration`. A timed-out call is cancelled on the server
- `LinuxVMCompanionClient`: status, screen frames and user input for servers that share a Linux VM (see [the route contract](../../Docs/AGENT_INTEGRATION.md#live-preview-of-a-linux-vm))
- Safety: strict URL/LAN/metadata policy, same-origin redirect enforcement, optional SHA-256 leaf TLS pinning, tool-name namespacing, canonical schema hashing (rug-pull detection), token-budgeted schema compaction, and untrusted-content sanitization

## Build & Test

```bash
swift test --package-path Packages/MCPCore
```
