# AI and agent integration

iOS Local LLM can act as a private local inference endpoint for development
tools and AI agents. These interfaces are opt-in and remain separate from the
app's normal on-device UI.

This document describes the implemented compatibility surface. It does not
claim complete compatibility with every option in the upstream APIs.

## Local API server

Open **Home → Local API Server** to manage the listener. The workspace follows
the app's Studio theme and shows listener state separately from model state.
The default port is `11434`; connection details, certificate pin, and client
recipes are available before starting. Entering the page does not start the
local API.

Start the server explicitly, then choose or load an installed local model.
API model controls never download weights implicitly and do not offer Apple
Private Cloud. The model shares the chat runtime and retains the same memory,
thermal, cancellation, and background-cleanup policies.

Choose OpenAI, Anthropic, or Ollama to copy a pinned HTTPS setup recipe (or a
plain HTTP recipe when **Allow plain HTTP** is on). The
displayed recipe masks the API key until revealed; **Copy setup commands**
includes the actual key. Credential copies use the device-only clipboard.
Revealed credentials hide when leaving the page or backgrounding the app.
Rotating the key requires confirmation and clients must then update their key.

Every request requires either:

```http
Authorization: Bearer YOUR_IOS_LOCAL_LLM_KEY
```

or:

```http
x-api-key: YOUR_IOS_LOCAL_LLM_KEY
```

The key is generated locally, stored in Keychain, and can be rotated from the
app. Traffic uses HTTPS with a locally generated device certificate; clients
must trust that certificate or verify its public-key pin. Clients that cannot
verify a pin can enable **Allow plain HTTP** under the Local API page's Server
settings: the same bearer-authenticated routes then listen on
`http://IPHONE_IP:11434`, the connection card and copyable recipes switch to
`http://` without pinning flags, and no TLS pin is shown. Plain HTTP is off by
default and sends the API key, prompts, and replies unencrypted — use it only
on a trusted network. The listener stops when iOS backgrounds the app.

### Implemented routes

| Dialect | Method and route | Notes |
| --- | --- | --- |
| OpenAI | `GET /v1/models` | Lists locally available assistant models |
| OpenAI | `POST /v1/chat/completions` | Text chat, streaming, and supported tool calls |
| OpenAI | `POST /v1/responses` | Text input/output compatibility; no tool calling |
| Anthropic | `POST /v1/messages` | Text messages and supported tool-use blocks |
| OpenAI | `POST /v1/embeddings` | `input` string or string array, `encoding_format` `float` or `base64`; token-array input is rejected |
| Ollama | `POST /api/embed`, `POST /api/embeddings` | `input` array / legacy `prompt`; same embedder |
| Ollama | `GET /api/tags` | Lists available models |
| Ollama | `POST /api/show` | Returns local model information |
| Ollama | `POST /api/chat` | Chat and supported tool definitions |
| Ollama | `POST /api/generate` | Prompt-based text generation |

Unsupported request options are rejected explicitly rather than silently
ignored. The route implementation and decoding rules live in
`IOSLocalLLM/Services/Bridge/LocalAPIServer.swift`.

Clients must trust the device certificate or verify its public-key pin. The
examples replace CA/hostname validation with an explicit SPKI pin, so never omit
`--pinnedpubkey` when using `--insecure`. A generic SDK must be configured to
trust the certificate; changing the URL alone is insufficient.

### OpenAI-compatible example

```bash
export OPENAI_BASE_URL="https://IPHONE_IP:11434/v1"
export OPENAI_API_KEY="YOUR_IOS_LOCAL_LLM_KEY"
# Copy this pin from the iPhone screen through a trusted channel.
export IOS_LOCAL_LLM_TLS_PIN="sha256//PIN_SHOWN_ON_IPHONE"

curl --insecure --pinnedpubkey "$IOS_LOCAL_LLM_TLS_PIN" "$OPENAI_BASE_URL/models" \
  -H "Authorization: Bearer $OPENAI_API_KEY"

curl --insecure --pinnedpubkey "$IOS_LOCAL_LLM_TLS_PIN" "$OPENAI_BASE_URL/chat/completions" \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "LOCAL_MODEL_ID",
    "messages": [{"role": "user", "content": "Explain this Swift error."}],
    "stream": false
  }'
```

The requested model must be installed and must match a model ID or repository
ID known to the app. Memory and thermal safety gates may refuse or shorten
work even when a request is otherwise valid.

## Tool calling

The OpenAI chat and Anthropic message decoders accept supported function/tool
definitions and normalize them into the app's internal tool-call format.
Tool-choice and parallel-call behavior differ by dialect. The Responses
compatibility route is currently text-only.

Treat a model's emitted tool call as untrusted input:

- validate the tool name and JSON arguments;
- preserve risk levels and approval requirements;
- do not execute shell or filesystem mutations merely because a model asks;
- return structured errors rather than fabricating successful results.

`IOSLocalLLM/Services/ToolRunner.swift` contains local output parsing.
`IOSLocalLLM/Services/Bridge/LocalAPIServer.swift` contains HTTP tool schemas and
response encoding.

## Paired Mac agent channel

The Mac bridge is a separate, pairing-authenticated channel for grounding an
iPhone assistant in the paired Mac's current context.

The wire protocol uses versioned JSON envelopes for:

- `tool_call`
- `tool_result`
- `tools_list`
- `heartbeat`
- protocol-level `error`

Risk levels are:

- `SAFE_READ`
- `LOW_RISK_ACTION`
- `MEDIUM_RISK_ACTION`
- `HIGH_RISK_ACTION`

The current iPhone flow focuses on safe read-only context, such as the
frontmost app, window title, selected text, and workspace path. A user can
request that context per message with `/mac`; the app does not continuously
observe the Mac.

The canonical iOS protocol types are in
`IOSLocalLLM/Services/Bridge/Agent/AgentProtocol.swift`. Changes must remain
compatible with the matching LocalCoderBridge implementation.

## Privacy and security boundaries

- All agent/local API features are disabled until the user enables or pairs
  them.
- The local API uses a distinct bearer key from Mac pairing.
- The paired agent channel pins identities and uses its own credentials.
- Prompt content, tool arguments, selected text, and model output must not be
  written to ordinary logs.
- Network compatibility does not imply cloud inference. Generation remains
  local unless a separately identified feature explicitly says otherwise.
- Do not expose the local HTTPS listener to an untrusted Wi-Fi network or the
  public internet.

## Guidance for integrations

An external agent should:

1. Query `/v1/models` before selecting a model.
2. Expect model availability to change as users download, unload, or delete
   models.
3. Handle `401`, `404`, validation failures, memory refusals, cancellation,
   and thermal throttling.
4. Prefer streaming for long responses and tolerate an early terminal event.
5. Avoid retry loops that could worsen memory or thermal pressure.
6. Keep user approval outside the model for any consequential tool action.

### Native LFM3 functions

LFM3 models receive function schemas in their native `<tools>` prompt section.
Complete `<tool_call><function=...><parameter=...>` responses are decoded into
the existing local/API call types. Unknown functions, missing required
arguments, duplicate parameters, invalid scalar types, incomplete calls, and
calls inside reasoning are rejected. API calls return to the client for
execution; local calls keep the existing consent, file-picker, web, parental,
and tool-depth policies. OpenAI, Anthropic, and Ollama response formats remain
the same. Audio/Omni checkpoints are non-reasoning; their voice output is
native 24 kHz PCM. The compatibility HTTP routes remain text-based; realtime
WebSocket audio and video input are outside this change.

## MCP client

OnDevice LLM includes an opt-in **Model Context Protocol (MCP) client** under
**Settings → Models & Assistant → MCP Servers** (and the chat overflow menu).
It connects the on-device assistant to external, user-configured MCP servers
without bundling a runtime or spawning child processes.

- **Protocol & transports (`Packages/MCPCore`):** Supports MCP revisions
  `2025-11-25`, `2025-06-18`, `2025-03-26`, and `2024-11-05`. Uses **Streamable
  HTTP** (`POST`, SSE streaming responses, `Mcp-Session-Id`,
  `MCP-Protocol-Version`, optional `GET` SSE with `Last-Event-ID`, `DELETE`
  teardown) with automatic fallback to **legacy HTTP+SSE** in `Auto` mode.
- **Capabilities:** Tools (`tools/list` + `tools/call` with progress and
  cooperative cancellation), Resources & templates (`resources/list`,
  `resources/templates/list`, `resources/read`, subscribe/unsubscribe), Prompts
  (`prompts/list`, `prompts/get`), Completions (`completion/complete`), Logging
  (`logging/setLevel`), and user-gated server-to-client requests (`roots/list`,
  `sampling/createMessage`, `elicitation/create`).
- **Authentication:** None, Bearer token, custom headers, and **OAuth 2.1 +
  PKCE (S256)** with RFC 9728 Protected Resource Metadata discovery, RFC 8414 /
  OIDC Authorization Server discovery, RFC 7591 Dynamic Client Registration (or
  manual Client ID), RFC 8707 `resource` indicator, `ASWebAuthenticationSession`
  via `ios-local-llm://mcp-oauth/callback`, and token refresh. All credentials
  live in a dedicated Keychain namespace (`com.mesutcydev.ioslocalllm.mcp.credentials`)
  that is cleared completely by **Wipe All Data**.
- **LAN HTTP & TLS pinning:** HTTPS is required by default. Plaintext `http://`
  is a per-server opt-in restricted strictly to loopback, `.local`, and private
  LAN IP ranges. Public plaintext HTTP and cloud metadata addresses are always
  blocked. Optional SHA-256 leaf certificate pinning matches the Mac Bridge
  format (`sha256:<hex>`).
- **Safety & context policy:** Tool names are namespaced (`mcp_<server>_<tool>`),
  schemas are compacted within a context-window budget (disabled automatically
  on compact <1,536-token prompt budgets), tool definitions are SHA-256 hashed
  for rug-pull detection, outputs are sanitized for prompt-injection markers,
  and calls default to **Ask every time** (with mandatory re-approval whenever
  a conversation contains private local context or a schema changed).
  `sampling/createMessage` requires explicit approval, uses only a local
  downloaded model via `RemoteInferenceGate`, and never uses Apple Private
  Cloud. Active MCP sessions close when the app backgrounds; the servers that
  were connected reconnect when it returns.
- **Timeouts:** `tools/call` may stay silent for 5 minutes. Each
  `notifications/progress` for the call restarts that limit, up to 30 minutes in
  total. On a timeout the client sends `notifications/cancelled`. Other requests
  time out after 60 seconds.

### Live preview of a Linux VM

If a connected server offers the VM tools (`vm_exec`, `vm_read_file`,
`browser_open`, …) and the companion routes below, the chat shows a live card
while a model uses them. The routes sit next to the MCP endpoint
(`https://host/mcp` → `https://host/api/v1/vm`) and use the server's own
credentials, TLS pin and LAN rules.

| Route | Purpose |
| --- | --- |
| `GET /api/v1/vm` | `{"machine": {"state", "browser_url", "browser_title", "screen_available", "screen_rev", "history": […]}}` |
| `GET /api/v1/vm/screen?w=<px>&format=jpeg` | Current frame, with `ETag`; answers `304` when nothing changed |
| `POST /api/v1/vm/control` | `{"token", "expires_in"}`, requested only after the person confirms **Take control** |
| `POST /api/v1/vm/input` | `{"token", "action": "tap" \| "scroll" \| "type" \| "key" \| "back" \| "reload", …}`; tap coordinates run from 0 to 1000 |

A `404` turns the card off for that server. Frames, commands and typed text stay
in memory and are never logged. The person can turn the preview off per server.
