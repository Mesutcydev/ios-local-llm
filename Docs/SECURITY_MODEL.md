# Security model

## Protected assets

- prompts, conversations, images, audio, memories, and local documents;
- Hugging Face tokens, local API bearer tokens, and MCP server credentials/OAuth tokens;
- downloaded models and generated output;
- paired-device authorization and tool execution consent; and
- app availability under memory and thermal pressure.

## Trust boundaries

```text
untrusted model/download source ──HTTPS──> app sandbox
untrusted LAN client ──HTTP + bearer token──> opt-in Local API
paired Mac client ──authenticated protocol──> explicit tool-risk policy
app sandbox ──optional CloudKit──> user's private iCloud database
app ──optional web search──> configured third-party provider
app ──opt-in MCP client (Streamable HTTP / SSE)──> user-configured MCP server
```

On-device inference does not make every input trustworthy. Model files,
documents, web content, prompts, tool arguments, and LAN traffic can all be
hostile.

## Security properties

- The Local API and Mac bridge are opt-in and authenticated.
- Tool requests carry explicit risk levels; clients must not treat model text
  as authorization.
- Sensitive tokens belong in Keychain-backed storage and must never enter
  logs, screenshots, issues, or commits.
- File imports and downloads stay inside app-controlled locations and are
  validated before model loading.
- Memory warnings, critical thermal state, backgrounding, and cancellation can
  stop heavy work and release model resources.

## Known limitations

- The Local API uses bearer-authenticated HTTPS by default and is intended
  only for a trusted local network. **Allow plain HTTP** in the server's
  settings opts into unencrypted HTTP for clients that cannot verify the
  certificate pin; the bearer token then protects authorization only and does
  not encrypt LAN traffic. Do not expose the port to the public internet, and
  use a trusted tunnel when transport confidentiality is required.
- External MCP servers are opt-in and untrusted. Enabling **Allow plain HTTP on
  local network** sends traffic unencrypted on the local network only; public
  HTTP and cloud metadata addresses remain blocked. MCP tool schemas and outputs
  are treated as untrusted external data protected by SHA-256 schema pinning
  (rug-pull detection), prompt-injection sanitization, taint tracking, and
  explicit per-call user approval by default.
- Third-party model and search endpoints observe normal network metadata and
  receive user-requested queries or downloads as documented.
- AI output is untrusted data. Generated code and tool arguments require human
  review and application-level authorization.
- Denial-of-service resistance is bounded by iOS lifecycle, RAM, storage, and
  thermal limits rather than a hardened internet-facing server design.

## Reporting

Follow [SECURITY.md](../SECURITY.md). Avoid public issues for vulnerabilities.
