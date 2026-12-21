# References

The versions this library was designed and verified against. Update this file when re-checking parity or
re-running the live tests against newer releases.

Status (2026-12-11): the code and the test fixtures follow the versions below. The live tests against these
versions have not run yet; they are pending a run by the maintainer.

## Harness CLIs (live tests)

| Harness | Version | Protocol source used |
| --- | --- | --- |
| Claude Code | 2.1.341 (initialize delivery from 2.1.326 and 2.1.327; tool policies from 2.1.301) | stream-json control protocol, as SDK 0.3.341 speaks it |
| Codex | codex-cli 0.177.0 | `codex app-server generate-json-schema --experimental` |
| Pi | 1.9.1 (minimum 0.99.0) | RPC mode docs shipped with Pi (`docs/rpc.md`, `rpc-commands.md`, `json.md`, `extensions.md`, `mcp.md`, `session-format.md`) |
| @tintinweb/pi-subagents (Pi extension) | 0.26.3 | `subagents:*` event bus and `subagents:rpc:*`, used by the Pi subagent live test |

## Agent Client Protocol

The `acp` provider follows the ACP schemas below, read from the spec repository
([agentclientprotocol/agent-client-protocol](https://github.com/agentclientprotocol/agent-client-protocol)) at commit
`6cfd016a` (2026-12-11).

| Protocol version | Schema release | Status |
| --- | --- | --- |
| 1 | `schema-v1.38.0` (`schema/v1/schema.json`), including the unstable `session/options` and legacy `session/set_model` | Stable. |
| 2 | `schema-v2.0.0-beta.7` (`schema/v2/schema.json`) | Preview, not frozen; requested by default, with version 1 as the fallback (`max_protocol_version: 1` opts out). |

Live tests (2026-12-14) against `@agentclientprotocol/claude-agent-acp` 0.117.1 with model `haiku` passed on both
versions: a turn, an interrupt, and a history replay. The agent negotiated version 1 in the v1 shape when asked for 1,
and version 2 in the v2 shape when asked for 2. Other agents (Gemini CLI, Copilot, Cursor, Goose, codex-acp) have not
been run.

Host tool forms (2026-12-21): through ACP version 1, `@agentclientprotocol/claude-agent-acp` 0.118.1,
`@agentclientprotocol/codex-acp` 2.16.1, and Copilot CLI 1.0.129 each called a tool of a stdio MCP server named
`host`; the titles, names, kinds, and `_meta` they used are the forms `PermissionRequest.host_tool` accepts. Only
Copilot asked permission for it. Gemini CLI and OpenCode did not run (no API key; a local database error).

Zig toolchain: 0.17.1 (minimum 0.17.0). Bindings: Go 1.26 (the `go.mod` directive; tested with Go 1.27.4), Rust
1.99.1, Node 24.

Hand-check models: Claude `haiku`, the Codex account default at low effort, and Pi `openrouter/~deepseek/deepseek-flash-latest` (a bare `deepseek/deepseek-flash` is ambiguous in Pi: it can resolve to the direct `deepseek` provider, which needs its own API key).

## Reference implementations (parity audits)

| Project | Version | What was compared |
| --- | --- | --- |
| [t3code](https://github.com/pingdotgg/t3code) | `main` at commit `d93ad270` (2026-12-11) | Claude, Codex, and Pi adapters and provider services; host-backend gaps (background work, continuation, sign-in, reconnect, rewind) |
| [t3code](https://github.com/pingdotgg/t3code) | `main` at commit `8d445f54` (2026-12-14) | ACP client (`packages/effect-acp`): combined v1/v2 initialize, version detection by result shape, permission option choice, cancel timing |
| [t3code](https://github.com/pingdotgg/t3code) | `main` at commit `3292698d` (2026-12-21) | ACP host tools (`acp-mcp-bridge`, HTTP MCP, per-agent tool-call forms), usage, stderr redaction, `thinking` effort, terminal caps, legacy elicitation names, agent-started turns, cancel resend |
| [paseo](https://github.com/getpaseo/paseo) | `main` at commit `7467476a` (2026-12-11) | Claude, Codex, and Pi providers; host-backend gaps |
| [paseo](https://github.com/getpaseo/paseo) | `main` at commit `a0e1cfce` (2026-12-14) | ACP agents through `@agentclientprotocol/sdk` 0.17.1 (v1): resume and replay, MCP transport filtering, interrupt |
| [claude-agent-sdk-typescript](https://github.com/anthropics/claude-agent-sdk-typescript) | 0.3.341 (bundles Claude Code 2.1.341) | Every option, `Query` method, control request, and message type; `forkSession` ported offline and tested against the SDK's own output |

The projects above pin their own SDK versions, which were read for wire details: t3code uses
`@anthropic-ai/claude-agent-sdk` ^0.3.321 and paseo uses 0.3.326.
