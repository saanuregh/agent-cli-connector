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

Zig toolchain: 0.17.1 (minimum 0.17.0). Bindings: Go 1.26 (the `go.mod` directive; tested with Go 1.27.4), Rust
1.99.1, Node 24.

Hand-check models: Claude `haiku`, the Codex account default at low effort, and Pi `openrouter/~deepseek/deepseek-flash-latest` (a bare `deepseek/deepseek-flash` is ambiguous in Pi: it can resolve to the direct `deepseek` provider, which needs its own API key).

## Reference implementations (parity audits)

| Project | Version | What was compared |
| --- | --- | --- |
| [t3code](https://github.com/pingdotgg/t3code) | `main` at commit `d93ad270` (2026-12-11) | Claude, Codex, and Pi adapters and provider services; host-backend gaps (background work, continuation, sign-in, reconnect, rewind) |
| [paseo](https://github.com/getpaseo/paseo) | `main` at commit `7467476a` (2026-12-11) | Claude, Codex, and Pi providers; host-backend gaps |
| [claude-agent-sdk-typescript](https://github.com/anthropics/claude-agent-sdk-typescript) | 0.3.341 (bundles Claude Code 2.1.341) | Every option, `Query` method, control request, and message type; `forkSession` ported offline and tested against the SDK's own output |

The projects above pin their own SDK versions, which were read for wire details: t3code uses
`@anthropic-ai/claude-agent-sdk` ^0.3.321 and paseo uses 0.3.326.
