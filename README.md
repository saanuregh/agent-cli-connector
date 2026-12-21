# agent-cli-connector

One API for coding-agent CLIs: [Claude Code](https://github.com/anthropics/claude-agent-sdk-typescript),
[Codex](https://github.com/openai/codex), [Pi](https://github.com/earendil-works/pi), and any agent that speaks the
[Agent Client Protocol](https://agentclientprotocol.com) (ACP), such as Gemini CLI, Copilot, Cursor, or Goose. Use it to
build chat apps, daemons, and orchestrators without learning each protocol. The library is written in Zig and runs inside your
program: from Zig directly, and from Go, Rust, and TypeScript through bindings over its C ABI.

```zig
var diag: agent.Diagnostics = .{}; // optional: receives error details
const provider = try agent.registry.create(env, "claude", null, &diag);
defer provider.deinit();
const session = try provider.start(.{ .config = .{ .cwd = dir } }, &diag);
defer session.deinit();

var turn = try session.send(.{ .text = "Add a test for parseConfig" }, &diag);
while (turn.nextEvent(.none)) |owned| {
    defer owned.destroy();
    switch (owned.event.payload) {
        .text_delta => |d| std.debug.print("{s}", .{d.delta}),
        .permission_request => |r| try session.respond(r.id, .{ .permission = .{ .decision = .allow } }, &diag),
        else => {},
    }
} else |_| {} // error.EndOfStream after the turn's turn_completed
const result = try turn.wait(arena, .none, &diag);
```

```go
client, _ := agent.Open(ctx)
sess, _ := client.Start(ctx, "claude", agent.Config{Cwd: dir},
	agent.WithHandlers(agent.Handlers{Permission: func(ctx context.Context, r *agent.PermissionRequest) agent.PermissionResponse {
		return agent.PermissionResponse{Decision: agent.PermissionDecisionAllow}
	}}))
res, err := sess.Run(ctx, agent.Text("Add a test for parseConfig")) // err: the turn never ran
if err == nil {
	err = res.Err() // the turn ran but failed or was interrupted
}
```

```rust
let client = Client::open(Options::default()).await?;
let session = client.start("claude", Config { cwd: dir.into(), ..Default::default() }).await?;
let result = session.run("Add a test for parseConfig", None).await?; // None: no timeout
```

```ts
await using client = await Client.open();
const session = await client.start("claude", { cwd: dir, onPermission: async () => "allow" });
for await (const ev of (await session.send("Add a test for parseConfig")).events()) {
  if (ev.type === "text_delta") process.stdout.write(ev.delta);
}
```

Swap `"claude"` for `"codex"`, `"pi"`, or an ACP agent such as `"acp:gemini"` and nothing else changes.

## Build

Zig (the minimum is `minimum_zig_version` in `build.zig.zon`), on Linux, macOS, or Windows (Windows is tested under
Wine). The harness CLIs must be installed (`claude`, `codex`, `pi`, or the ACP agent you configure); [REFERENCES.md](REFERENCES.md) lists the versions
this library was verified against.

With Nix, `nix develop` gives a shell with Zig, Go, Rust, and Node at the versions CI uses, plus their language
servers (`flake.nix`).

```sh
zig build -Doptimize=ReleaseFast     # zig-out/lib (static + shared), zig-out/include/agent.h, zig-out/bin/agentd
zig build test                       # tests with scripted fake harnesses; no CLI or tokens needed
zig build -Dproviders=claude,pi      # leave providers out
zig build release                    # every platform's files into zig-out/release
```

### Prebuilt libraries

The Go binding with cgo links the library it ships (see [Go: static linking](#go-static-linking)). The other bindings,
and Go without cgo, do not need a local Zig build: they fetch the library from the GitHub release for their version
(`v0.3.0` for 0.3.0), into the user cache, and check it against the release's `SHA256SUMS`. Releases carry the shared
and static library and `agentd` for `linux-x86_64`, `linux-aarch64` (glibc 2.28 or newer), `macos-x86_64`,
`macos-aarch64`, and `windows-x86_64`. Pushing a tag `v<version>` that matches `library_version` builds and
publishes them (`.github/workflows/release.yml`).

| Variable | Effect |
| --- | --- |
| `AGENT_CLI_CONNECTOR_LIB` | Shared library to load (Go, TypeScript). |
| `AGENT_CLI_CONNECTOR_LIB_DIR` | Directory with the static library to link (Rust). |
| `AGENTD_PATH` | `agentd` executable (TypeScript, Rust tests). |
| `AGENT_CLI_CONNECTOR_RELEASE_URL` | Base URL to download from instead of the GitHub release, such as a mirror. |
| `AGENT_CLI_CONNECTOR_NO_DOWNLOAD=1` | Never download; fail with what to set instead. |
| `AGENT_CLI_TOOLS`, `AGENT_CLI_TOOLS_TOKEN` | Set by the library for the ACP tool relay it starts; a program that calls `EnableToolRelay` runs as the relay when they are set (see [ACP](#provider-notes)). |

| Language | Package | Links |
| --- | --- | --- |
| Zig | `build.zig.zon` dependency, module `agent` | from source |
| Go | `bindings/go` (`github.com/saanuregh/agent-cli-connector/bindings/go`) | with cgo, the static library of its `bindings/go/lib/<os>-<arch>` module, linked in; with cgo off, another platform, or `-tags agent_use_lib`, the shared library through purego: `AGENT_CLI_CONNECTOR_LIB`, else the user cache, else a download from the matching GitHub release checked against `SHA256SUMS` (`AGENT_CLI_CONNECTOR_NO_DOWNLOAD=1` turns it off) |
| Rust | `bindings/rust` (crate `agent-cli-connector`) | the static library from `AGENT_CLI_CONNECTOR_LIB_DIR`, then `zig-out/lib`, then `zig build` when Zig is on `PATH` in a repository checkout, then a download from the GitHub release for the crate version, checked against `SHA256SUMS` (`AGENT_CLI_CONNECTOR_RELEASE_URL` replaces the base URL; `AGENT_CLI_CONNECTOR_NO_DOWNLOAD=1` turns it off) |
| TypeScript | `bindings/typescript` (package `agent-cli-connector`, Node 24) | the shared library through `koffi` (`AGENT_CLI_CONNECTOR_LIB`), or the `agentd` subprocess (`AGENTD_PATH`); without a local build, `Client.open` downloads both from the matching GitHub release into the user cache, checked against `SHA256SUMS` (`AGENT_CLI_CONNECTOR_NO_DOWNLOAD=1` turns this off) |

Any other language can load the shared library (`include/agent.h`) or run `agentd`, which speaks the same protocol
over standard input and output, one JSON message per line.

### Go: static linking

With cgo, the Go binding links the static library into the program, as `duckdb-go-bindings` does: nothing is loaded or
downloaded at run time. Each supported platform has its own Go module, `bindings/go/lib/<os>-<arch>` (`linux-amd64`,
`linux-arm64`, `darwin-amd64`, `darwin-arm64`, `windows-amd64`), holding the committed `libagent-cli-connector.a`.
On Windows, cgo needs a MinGW-w64 gcc (or `zig cc -target x86_64-windows-gnu`) as `CC`.

- `go build -tags agent_use_lib` keeps cgo but loads the shared library at run time instead.
- `CGO_ENABLED=0`, Android, or a platform without a module, loads the shared library at run time as described above.
- The macOS libraries need macOS 15 or later, the oldest Zig supports. On older macOS, build with
  `-tags agent_use_lib` and a shared library built there.
- A plain `go build` downloads only its own platform's module; `go mod tidy` downloads all five, as it considers every
  platform.
- The libraries bundle Zig's compiler-rt, which defines libc and libm functions such as `memcpy` and `sin`. On Linux
  and macOS `zig build go-libs` makes them local to the library, so other C code in the program keeps the system's.
  On Windows, `llvm-objcopy` cannot do this for COFF objects, so they stay weak definitions that the linker may use
  for other C code too.

Releasing the Go binding at version `X.Y.Z`:

1. `zig build go-libs` builds the static libraries and copies them, with `include/agent.h`, into `bindings/go`. It
   needs `llvm-objcopy` from LLVM 20 or later on `PATH` (`nix develop` provides it).
2. Commit the result. `bindings/go/go.mod` must require the platform modules at `vX.Y.Z`; `go test` checks this.
3. Tag that commit `vX.Y.Z`. The release workflow also tags it `bindings/go/vX.Y.Z` and
   `bindings/go/lib/<os>-<arch>/vX.Y.Z` for every platform, which `go get` needs.

## Concepts

| Concept | Zig | Purpose |
| --- | --- | --- |
| Harness | `Session.harness()`, `SessionInfo.harness` | The CLI behind a provider: `claude`, `codex`, `pi`, or `acp` (any ACP agent). |
| Provider | `agent.Provider` | One configured instance of a harness. Starts sessions and works without one: `check`, `listModels`, `listSessions`, `readHistory`, `deleteSession`, `archiveSession`, `unarchiveSession`, `listSubagents`, `call`, `rateLimits`, `login`, `finishLogin`, `cancelLogin`, `logout`, and its own event stream (`nextEvent`). |
| Session | `*agent.Session` | One live conversation: `send`, `run`, `wait`, `interrupt`, `setModel`, `setEffort`, `setPermissionMode`, `setTitle`, `setGoal`, `compact`, `rewind`, `fork`, `stopTask`, `rateLimits`, `call`, `state`, `respond`, `close`. |
| Input | `types.Input` | Text and parts (images, files, skills, mentions), an optional `turn_id`, `delivery`, `continuation`, and per-turn `model`, `effort`, `service_tier`, `output_schema`. |
| Turn | `agent.Turn`, which `send` returns | `nextEvent` streams the turn's own events; `wait` returns a `TurnResult`: status, final text, structured output, usage, cost, timing (`first_token_ms`, `api_duration_ms`), items, error; `interrupt`. |
| Events | `types.Event` | Typed stream: text, reasoning, and tool deltas, transcript items, plans, tasks, usage, compaction, retries, notices, requests, session ID changes. Every event has a `seq`. |
| State | `types.SessionState`, from `state` | A snapshot for a client that (re)connects: status, running and queued turns, the running turn's `items`, unfinished tasks, pending requests, latest usage, info, `capabilities`, `background_work`, and `seq`. |
| Requests | `permission_request`, `user_input_request`, `elicitation_request`, `native_request` events | Answered with `respond`, or by a `StartOptions.request_handler` callback. See [Answering requests](#answering-requests). |
| Host tools | `Config.tools` + `StartOptions.tool_handler` | Functions of your program the model can call, on every harness (ACP needs the tool relay or HTTP, see [ACP](#provider-notes)). Interrupting a turn cancels its running calls (Go: the handler's `ctx`; TypeScript: an `AbortSignal`; Rust: the `CancelToken` passed to the `Tool::new` handler). |
| Capabilities | `types.Capabilities` | What a provider or session supports. See [Capabilities](#capabilities). |
| Transcript | bindings only | Folds events into the list of transcript items a UI renders: streamed text, reasoning and tool output assembled, removals and resets applied, grouped by turn; `load` starts it from `readHistory` items, so a reloaded thread has the same shape as a live one. |

### Providers and harnesses

A provider is one instance of a harness with its options. The protocol's `initialize` and the bindings name providers
by key: `<harness>` (`claude`) or `<harness>:<name>` (`claude:work`), so one harness can run with several option sets,
such as two accounts. `ProviderInfo` reports the key as `name` and the harness as `harness`. In Zig,
`agent.registry.create` takes the same keys.

In the bindings, `client.provider(key)` returns the `Provider` object for a key (Go `client.Provider(key)`), and
`client.providers` lists what the library offers (Go `Providers()`, Rust `providers()`). `client.start(key, …)` is a
shortcut for `client.provider(key).start(…)`.

```ts
const codex = client.provider("codex");
const models = await codex.listModels();
const sessions = await codex.listSessions({ archived: false });
await codex.archiveSession(sessions[0].id);
const account = await codex.call("account/read");
const limits = await codex.rateLimits();
```

Provider events are events that belong to no session: `auth_updated` after a sign-in or sign-out,
`rate_limit_updated`, and native events. Read them with `provider.events()` (Go `Events()`, Rust `events()`, Zig
`Provider.nextEvent`); the wire sends them as `provider/event` notifications.

Closing a session stops its harness: its input is closed, and after a grace period it is terminated. Once it exits,
the processes it started end too, such as a dev server it ran in the background: its process group gets SIGTERM, then
SIGKILL, on Linux and macOS (a process that calls `setsid` leaves the group and is not tracked), and on Windows the
harness runs in a Job Object, which also ends them if the host crashes.

Sign-in: `login(LoginOptions)` returns a `LoginStart` with the `url` to open, and a `user_code` or `needs_code` when
the harness asks for one. `finishLogin(login_id, code)` sends a code the user pasted, `cancelLogin(login_id)` stops
waiting, and `logout()` signs out. The outcome arrives as `auth_updated` on the provider stream.

### The wait contract

The same in Zig, Go, Rust, and TypeScript:

- `wait` never interrupts the turn. A timeout ends only the wait.
- No timeout waits until the turn ends. A zero timeout does not wait: it returns the result of a turn that already
  ended, else fails with `timeout` at once (Zig `Io.Timeout` of zero duration, Rust `Some(Duration::ZERO)`, TypeScript
  `{ timeoutMs: 0 }`, Go a context whose deadline passed, which fails with `context.DeadlineExceeded`).
- `run(input, timeout)` sends and waits; on timeout it interrupts the turn and fails with `timeout`. Go uses the
  context's deadline; Rust and TypeScript take the timeout as an argument (Rust `Option<Duration>`, TypeScript
  `{ timeoutMs }`).
- A turn that ran returns its `TurnResult` without an error, also when it failed or was interrupted. Check
  `TurnResult.status`; `TurnResult.error` has the details. Go adds `TurnResult.Err()`, which turns a failed or
  interrupted result into an `*Error`.
- Input that never ran, because it was cancelled or the session closed, fails the wait.

### Sending while a turn runs

`Input.delivery` decides: `queue` (the default) runs the input after the turn, `steer` injects it into the running
turn, and `interrupt` stops the turn and runs the input next. Each harness maps these to native mechanisms (Claude
message priorities, Codex `turn/steer`, Pi `steer`).

`interrupt(turn_id)` stops one turn: the running one, or queued input, which is dropped. An empty ID stops the running
turn. It waits a few seconds for the harness to confirm and then fails with `timeout`; the session stays open. To force
a stop, `close()` the session and start it again with `Config.resume_id`. Queued input still runs after an interrupt.

A steer has its own turn ID. When the harness takes it in, its `turn_started` has `joined_turn_id`, the turn it joined,
and it ends with that turn's result. A steer the harness never took in, or an interrupted prompt the harness never
recorded, ends cancelled with code `prompt_dropped`. A skill cannot be steered: `send` fails with `steer_rejected` and
code `needs_own_turn`.

`Input.continuation` continues the conversation where it stopped, such as after an interrupt or a cut-off answer,
without a new user message. It needs no text or parts and `queue` delivery (`Capabilities.continue_turn`).

### Turn IDs

`send` returns the turn's ID before the harness sees the input. Set `Input.turn_id` to choose it; IDs must be unique
in the session. Every event of the turn and its `TurnResult` carry that ID, even when the harness gives the turn its
own (`TurnResult.native_turn_id`). A turn that never runs still ends with a failed `turn_completed`.
`turn_started` carries `native_turn_id`, `origin` (set when the harness started the turn itself, such as after a
background task finished), and `joined_turn_id`. A user item the harness stores with the ID has it in
`Item.input_turn_id`. Store `native_turn_id` when you need to rewind or fork at a turn after the session restarts.

### Session IDs, resume, fork, and rewind

- `Config.resume_id` continues a stored session. `Config.fork = .{ .id, .at_turn }` copies a stored session into a
  new one, cut after `at_turn` when set, and leaves the original as it is. The two cannot be combined.
  `Config.new_session_id` asks for the new session's ID where the harness allows it (Claude, a UUID).
- `Session.fork(opts, at_turn)` forks a live session; `at_turn` is a library or native turn ID. Fields `opts` leaves
  unset are inherited, and so are tools and request handlers. Tool definitions come only with the handler that runs
  them: a Zig fork with its own `tool_handler` has only the tools its config lists. An explicit empty tool list forks
  without tools (TypeScript `tools: []`, Go `WithTools()`, Rust `.tools([])`). Setting `resume_id` or `fork` in `opts`
  fails with `invalid_params`.
- `rewind(turn_id, RewindOptions{ .what })` drops the turn and every later one (`what = conversation`, the default),
  undoes the file changes made since it (`files`, needs `Capabilities.rewind_files`), or both. It returns a
  `RewindResult`: the session ID afterwards, whether it `forked`, the removed item IDs when the harness reports them,
  and `files_changed`.
- The native session ID can change while a session runs: a Claude conversation reset, a Pi rewind, a Codex rewind of
  a legacy thread, or a resume that continues under another ID. Each change emits `session_id_changed` with
  `previous_id`, `id`, and `reason` (`reset`, `rewind`, `resume`).

### Answering requests

Requests arrive as events and wait until answered or the session closes. `respond(request_id, response)` takes a
tagged `Response`: `permission`, `user_input`, `elicitation`, or `native`. A `StartOptions.request_handler` (Zig) or
a handler callback (bindings: TypeScript `onPermission`, `onUserInput`, `onElicitation`, `onNativeRequest`; Go
`Handlers`; Rust `SessionOptions::on_permission` and the like) answers instead. A request a callback answers is still
delivered, marked handled: TypeScript `ev.handled`, Go `sess.Handled(ev)`, Rust `ev.handled()`. A failing callback
answers with the safe choice: deny, cancel, or an error.

Every binding has the same helpers on the request itself, and `cancel()` on every kind:

| Request | Helpers |
| --- | --- |
| `permission_request` | `allow`, `deny`, `cancel`, `respond` |
| `user_input_request` | `answer`, `cancel`, `respond` |
| `elicitation_request` | `accept`, `decline`, `cancel`, `respond` |
| `native_request` | `reply`, `fail`, `cancel`, `respond` |

Go helpers take the session (`req.Allow(ctx, sess)`); Rust request events carry it (`ev.allow()`).

`native_request` carries a harness request without a uniform form, with its `method` and `params`. Methods with a
documented meaning are in [`types.request_method`](src/types.zig):

- `request_user_dialog`: a Claude dialog, of the kinds listed in `claude.SessionOptions.supported_dialog_kinds`.
  Reply with the dialog's result; an error answer is sent to Claude as cancelled.
- `hook_callback`: a hook registered with `claude.SessionOptions.hooks` ran. Params are
  `{callback_id, input, tool_use_id}`; reply with the hook output, such as `{"continue": false}`. An error answer is
  a hook failure.

Codex sends every app-server request without a typed form as a `native_request`.

### Events and reconnecting

- **Streams.** Each turn has its own stream (`turn.events()`). The session-wide stream (`events()`) keeps events
  only from its first call on, so a program that never reads it holds no backlog; it starts with the session's
  `session_started`. `subscribe(listener)` delivers every event to a callback in order and returns a way to stop.
- **Reconnecting.** Every event has a `seq` that increases in delivery order. A client that (re)connects calls
  `state()`, renders `SessionState.items` (the running turn's items so far, with partial text) and the pending
  requests, and then drops buffered events with a `seq` up to `SessionState.seq`. `state()` is the one live read of a
  session's info and capabilities.
- **Items.** Besides messages, reasoning, and tool calls, the library emits `plan` items (updated in place beside
  `plan_updated`), a `compaction` item that starts `in_progress`, and an `error` item (ID `error-<turn_id>`) for a
  failed or interrupted turn. `readHistory` rebuilds it where the stored session records the outcome, so a reloaded
  transcript matches a live one: Codex from the turn's status; Claude from the interrupt marker Claude Code writes
  and from an API error answer; Pi from the stop reason (`aborted` or `error`) of the turn's last answer. A failure
  the harness does not store (such as one Claude Code reports only in its result) has the item only live. A steer
  that joined a failed turn adds no item of its own. Items have `started_at_ms`,
  `completed_at_ms`, and `usage` when the harness reports them.
- **Transcript.** `Transcript` (Go `agent.Transcript`, Rust `Transcript`, TypeScript `Transcript`) folds events with
  `apply`, returns `items`, `item(id)`, and items grouped by turn (`byTurn` / `ByTurn` / `by_turn`), and starts from
  stored history with `load(readHistory(...))`.
- **Codes.** Notice, error, task, and request codes the library sets are named constants:
  [`types.notice_code`, `types.error_code`, `types.task_native_kind`, and `types.request_method`](src/types.zig).
  Codes a harness sends pass through unchanged.

### Errors

Fallible calls return an error named after its kind (`error.Unsupported`, `error.Closed`, `error.SteerRejected`, ...)
and take an optional `*agent.Diagnostics` as their last argument, the pattern `std.zon` uses: pass one to receive the
details as an `ErrorInfo` (`Diagnostics.of(&diag, err)`): `kind`, `message`, the native `code`, `rpc_code`,
`http_status`, `retryable`, `resets_at_ms`, the harness's `stderr` tail, and `data`. Pass `null` to skip them. The
details travel with the call, so they are right with any `std.Io` implementation, including ones that move tasks
between threads. The bindings raise one error type carrying the same `ErrorInfo`. A turn that ran but failed or was
interrupted is not an error (see [the wait contract](#the-wait-contract)), and the session stays usable; a session
that ends emits `session/closed` instead.

`Config` fields a harness cannot honor are listed in a `notice` with code `config_ignored` right after
`session_started`; set `Config.strict` to make `start` fail instead. A restriction a harness cannot enforce, such as
`disallowed_tools` on Codex, always fails `start`.

## Capabilities

`Provider.capabilities()` and `SessionState.capabilities` report a `types.Capabilities`. A session's can be narrower
than its provider's, such as Pi without its bridge extension. An unsupported call fails with `unsupported`.

- **Method flags** are derived from what the provider implements, and named after the method: `set_model`,
  `set_effort`, `set_permission_mode`, `set_title`, `set_goal`, `compact`, `rewind`, `stop_task`, `rate_limits`,
  `call`, `check`, `list_models`, `list_sessions`, `read_history`, `delete_session`, `list_subagents`,
  `archive_session`, `login`, `provider_call`.
- **Input flags** say which inputs work: `images`, `steer`, `queue`, `continue_turn`, `turn_output_schema`,
  `system_prompt`, `host_tools`, `mcp_servers`, `resume_session`, `fork`, `fork_at_turn`, `rewind_files`,
  `permission_modes`.
- **Feature and event flags** say what the harness sends or does: `streaming`, `reasoning_stream`,
  `permission_prompt`, `user_questions`, `elicitation`, `plans`, `tasks`, `subagents`, `cost_reporting`,
  `rate_limit_events`, `hook_events`, `goals`, `native_requests`.
- **Behavior flags** say how a feature works: `tool_output_stream`, `plan_stream`, `rewind_changes_session_id`,
  `requests_from_subagents`, `background_turns`, `steer_during_compaction`, `fork_while_running`, `fork_subagent`.

`src/types.zig` documents each flag.

## Provider matrix

| Feature | Claude | Codex | Pi | ACP |
| --- | --- | --- | --- | --- |
| Streaming text / reasoning | ✓ | ✓ | ✓ | ✓ |
| Steer / queue / interrupt | ✓ native priorities | ✓ `turn/steer`, library queue | ✓ `steer`, library queue | – / library queue / ✓ `session/cancel` |
| Continue a stopped turn (`Input.continuation`) | ✓ restarts at the stop point | ✓ empty `turn/start` | – | – |
| Permission prompts | ✓ `can_use_tool` | ✓ command, file, grant approvals | ✓ via bridge gate | ✓ `session/request_permission` |
| Permission modes | default, accept_edits, plan, read_only, bypass, dont_ask, auto | all, mapped to approval policy + sandbox | via bridge | the agent's own mode IDs, unmapped |
| Questions to the user | ✓ AskUserQuestion | ✓ `requestUserInput` | ✓ extension dialogs | – |
| MCP elicitation | ✓ | ✓ | – | ✓ `elicitation/create` |
| Host tools | ✓ in-process MCP | ✓ dynamic tools | ✓ bridge | ✓ MCP server `host`: stdio tool relay, or HTTP |
| MCP servers | ✓ | ✓ | ✓ via bridge | ✓ on the transports the agent advertises |
| Output schema (session / per turn) | session-wide only | ✓ both | ✓ both, emulated with a schema-validated tool | – |
| Service tier (`Config.service_tier`, `Input.service_tier`) | – | ✓ | ✓ via bridge | – |
| Cost reporting | ✓ | – (tokens only) | ✓ | – (context size and cost in `usage_updated` when the agent sends them) |
| Resume / fork / fork at turn | ✓ | ✓ | ✓ | ✓ / – / – |
| Rewind conversation / files | ✓ / ✓ with `enable_file_checkpointing` | ✓ `thread/revert`; legacy threads fork / – | ✓ forks into a new session file (new ID) / – | – |
| List models / sessions / history, delete sessions | ✓ | ✓ | ✓ | ✓ when the agent offers them |
| Archive sessions | ✓ SDK mark file | ✓ `thread/archive` | – | – |
| Subagents | ✓ tasks + nested items | ✓ child threads as tasks + nested items | ✓ from the `subagent` tool or pi-subagents | – |
| Background work as tasks | subagents, shells, crons, wakeups | subagent threads, background terminals | pi-subagents agents and workflows | – |
| Plan / todo list | ✓ | ✓ plus `plan_delta` | ✓ with a todo extension | ✓ |
| Rate limits / hooks / goals | ✓ / ✓ / goal events | ✓ / ✓ / ✓ `setGoal` | – | – |
| Set title / compact / stop task | ✓ / ✓ / ✓ | ✓ / ✓ (no instructions) / ✓ (subagent threads, terminals) | ✓ / ✓ / ✓ with pi-subagents | ✓ when offered / – / – |
| Native requests (`native_request`) | dialogs, host hooks | every app-server request without a typed form | – | every agent request without a typed form |
| Calls without a session (`Provider.call`) | ✓ short-lived process | ✓ app-server methods | ✓ short-lived offline process | ✓ short-lived process |
| Sign-in (`login`) | ✓ `claude auth login` | ✓ `account/login/*` | – | ✓ `authenticate` / `auth/login`, methods the agent runs itself |
| Check (install, version, auth) | ✓ | ✓ | ✓ (auth = has a usable model) | ✓ (auth from `auth/status` when offered) |
| Launch wrapper (`Config.command_prefix`) | ✓ | ✓ (`Options.command_prefix` for the shared server) | ✓ | ✓ |
| Context window before the first turn | ✓ `get_context_usage` | only a configured `model_context_window` | ✓ from the model list | – |

### Provider notes

Each provider's `root.zig` (`src/providers/<harness>/root.zig`) documents how it maps `Config` and its behavior in
full. The points a host most often needs:

**Claude**

- Newer CLIs get MCP servers, settings, disallowed tools, additional directories, and managed settings in the
  initialize request instead of argv; the CLI version is probed once per provider, and the version gates are in
  `src/providers/claude/root.zig`. `start` fails with code `initialize_fields_not_delivered` when the CLI does not
  confirm a delivered field; unconfirmed MCP servers only send a `mcp_servers_not_applied` notice.
- `read_only` runs as `dontAsk` with Read, Glob, and Grep allowed, and the host tool server refuses host tools
  without `ToolDef.read_only`.
- `claude.SessionOptions.hooks` registers host hooks (`HookMatcher{event, matcher, timeout_ms, block_on_failure}`);
  they arrive as `native_request` with method `hook_callback`.
- Crons and wakeups are tasks of native kind `cron` and `wakeup`. The CLI cannot stop them, so `stopTask` refuses
  them; they end with the process.
- `fork` writes the fork's transcript right away, as the Agent SDK's `forkSession` does, so a fork closed before its
  first turn can still be read and resumed.
- `Provider.call`, `rateLimits`, `check`, and `listModels` start a short-lived CLI process, so each takes a few
  seconds.
- Sign-in runs `claude auth login` and reads only its sign-in link, which must point at claude.ai, claude.com, or
  anthropic.com. With `LoginOptions.paste_code`, `finishLogin` sends the code the page shows. Claude has no goal
  setter: `/goal` is a prompt.

**Codex**

- Commands that keep running after their turn (background terminals) are tasks of native kind `background_terminal`;
  `stopTask` terminates one, and an interrupt terminates the turn's terminals.
- Sign-in uses `account/login/start` with method `chatgpt`, `chatgptDeviceCode`, or `apiKey`. There is no code to
  paste back, so `finishLogin` is unsupported.
- Rewinding a legacy thread (one without paginated history) forks it before the turn; the session continues on the
  fork under its new ID.
- `setGoal` needs Codex 0.128 or later. The `flex` service tier works on every model from 0.156 on.
- `close` on a shared server sends the running turn a best-effort interrupt and unsubscribes; pending requests are
  withdrawn without an answer. Turns ask for `summary: "detailed"` reasoning unless `reasoning_summary` is set.

**Pi**

- Pi needs 0.99.0 or newer, the first version with `pi.registerMcpServer`; `check` reports an older Pi as
  unsupported and `start` refuses it.
- The service tier is applied by the bridge to each model request: as `service_tier` when the model lists the tier,
  and `fast` as Anthropic's `speed` field.
- `Provider.call` and `listModels` run a short-lived `pi --mode rpc --offline --no-session` without the bridge.
- `stopTask` stops a pi-subagents agent when pi-subagents answered at session start (`Capabilities.stop_task`).

**ACP**

- One generic harness for any ACP agent. Name an instance per agent and give its command line, run without a shell:

  ```ts
  await using client = await Client.open({ providers: {
    "acp:gemini": { command: ["gemini", "--acp"], env: { NO_BROWSER: "true" } },
    "acp:claude": { command: ["npx", "-y", "@agentclientprotocol/claude-agent-acp@<version>"] },
  }});
  ```

  | Agent | Command |
  | --- | --- |
  | Gemini CLI | `["gemini", "--acp"]` (`NO_BROWSER=true` keeps it from opening a sign-in page) |
  | GitHub Copilot | `["copilot", "--acp"]` |
  | Cursor | `["cursor-agent", "acp"]` |
  | Goose | `["goose", "acp"]` |
  | Claude Code | `["npx", "-y", "@agentclientprotocol/claude-agent-acp@<version>"]` |
  | Codex | `["npx", "-y", "@agentclientprotocol/codex-acp@<version>"]` |

  These are examples, not presets: check each agent's documentation for its current flags, and pin `npx` versions.
- `max_protocol_version` is 2 by default: version 2 where the agent has it, version 1 otherwise. Version 2 is an ACP
  Preview and may still change; set 1 to keep an agent on version 1. Turning on `client_fs` or `client_terminal`
  requests version 1. `provider.call("initialize")` returns the agent's handshake (capabilities, sign-in methods,
  agent info) without a session.
- Permission modes are the agent's own mode IDs, such as `acceptEdits`; the session's `capabilities.permission_modes`
  lists them. `setModel`, `setEffort`, and `setPermissionMode` set the agent's config options of category `model`,
  `thought_level`, and `mode`; any other option goes through `session.call("session/set_config_option", ...)`.
- Interrupt sends `session/cancel`, and sends it once more if the turn still shows activity afterwards (some agents
  drop an early one); it never kills the agent. There is no steer: steered input waits for the running turn.
- Host tools reach the agent as an MCP server named `host` that calls back into the session over loopback with a
  per-session token. With the default `tool_transport: stdio`, the agent runs a tool relay, which is your program's own
  executable. Call the relay entry first in `main`; when an agent started the program as a relay, it relays and exits:

  ```go
  func main() {
      agent.EnableToolRelay() // Rust: enable_tool_relay(); C: agent_tool_relay_main(1)
      // ...
  }
  ```

  `AcpOptions.tool_relay` names another relay command instead, such as `agentd`, which a TypeScript host uses
  (TypeScript's `runToolRelayIfAsked()` relays only when its entry point is a single executable). With
  `tool_transport: http`, the agent gets an HTTP MCP address with the token as a bearer header and no relay runs; it is
  sent only to agents that advertise HTTP MCP servers. Without a transport the agent can use, tools are ignored with a
  `config_ignored` notice (`unsupported` under `strict`) and `capabilities.host_tools` is false. The agent decides
  itself whether to ask before a call, so `ToolDef.needs_approval` is ignored the same way.
- `PermissionRequest.host_tool` names the host tool a permission request is for. It is set only when the request's tool
  call names one of the session's tools exactly, in a form agents were seen to use, with ACP kind `read`, `search`,
  `other`, or none (`execute` only through Codex's structured MCP form), and with input valid against the tool's
  `input_schema`. A host can auto-approve its own tools by it; anything unsure leaves it empty. `src/providers/acp/root.zig` lists the forms.
- On protocol version 1, output the agent sends after its prompt finished opens a turn of its own (`turn_started` with
  origin `acp`), which ends after `agent_turn_quiet_ms` without output, or at once when the host sends or interrupts.
  After an interrupt, the agent's further output opens no turn until it has been quiet that long or the host sends, and
  its first chunk resends `session/cancel` once. `disable_agent_turns` turns this off. A message without an ID that is
  still open when a turn starts completes first, outside any turn, so it is not part of that turn's text; output that
  arrives after the host's next turn started counts as that turn's.
- `turn_idle_timeout_ms` (off by default) interrupts a turn in which the agent sent nothing for that long while nothing
  waited for the host; if the agent ignores the cancel, the turn fails with code `turn_idle_timeout`.
- `client_fs` and `client_terminal` (protocol version 1 only, off by default) let the library answer the agent's file
  and terminal requests inside the session's `cwd` and `additional_directories`; off, they arrive as `native_request`.
  With a `command_prefix`, a terminal's wrapper is found on the library's own `PATH`, and a request that sets `LD_*`
  or `DYLD_*` variables is refused, so the agent cannot run around the wrapper.
- Provider calls start a short-lived agent process each; an agent started through `npx` takes a few seconds.
- `src/providers/acp/root.zig` lists how each `Config` field maps and where versions 1 and 2 differ.

## Escape hatches

Everything a harness can do is reachable, including features newer than this library:

| Hatch | Where | Use it for |
| --- | --- | --- |
| `raw` | `Config.include_raw` keeps the native message in every event's and nested value's `raw`; `Config.wire_tap` emits every protocol line as a `wire` event | Reading fields the uniform types do not carry. |
| `native` event | Messages without a uniform meaning, named `<harness>/<name>`, such as `codex/diff_updated` or `pi/queue_updated` | Harness-only notifications. |
| `native_request` | Requests without a uniform form; answer with `reply` or `fail` | Claude dialogs and hooks, Codex server requests. |
| `session.call(method, params)` | Any native request on a live session: a Claude control request subtype, a Codex app-server method, a Pi RPC command, an ACP method | Harness features without a typed method. |
| `provider.call(method, params, cwd)` | The same without a session | Account and configuration reads, such as Codex `account/read`. |
| `extra_*` options | Claude `extra_initialize`, `TurnOptions.extra_message`; Codex `extra_initialize_capabilities`, `extra_thread_params`, `extra_turn_params` (session and turn); ACP `extra_client_capabilities`, `extra_session_params`, `extra_prompt_params` | Adding raw fields to the native requests the library builds. |

Provider options: `Config.provider_options` and `Input.provider_options` take each provider's `SessionOptions` and
`TurnOptions` (see `src/providers/<harness>/options.zig`), and the provider-level `Options` are given to
`registry.create` or the protocol's `initialize`. The bindings have them as types: `ClaudeOptions`,
`ClaudeSessionOptions`, `ClaudeTurnOptions`, `CodexOptions`, `CodexSessionOptions`, `CodexTurnOptions`, `PiOptions`,
`PiSessionOptions`, `AcpOptions`, `AcpSessionOptions`, `AcpTurnOptions`. Effort and permission mode are strings, so
harness-native values pass through (on ACP, only the agent's own mode IDs work); the bindings type them (`Effort`,
`PermissionMode`) with constants for the named values: Go `agent.EffortHigh`, Rust `Effort::HIGH`, TypeScript
`Effort.high`.

### Native features through `session.call`

These features exist in one harness only or have unstable shapes, so they have no typed method. Examples in
TypeScript; Codex methods need the thread ID, which is `session.id`.

```ts
// Codex: add items to the thread's history without starting a turn.
await session.call("thread/inject_items", { threadId: session.id, items: [/* Codex ResponseItem JSON */] });

// Codex: a one-off side completion on the thread, such as a title or suggestion.
// Streamed text arrives as native events named "codex/thread/sample/textDelta".
await session.call("thread/sample", { threadId: session.id, expectedTurnId: lastNativeTurnId, prompt: "Suggest a title" });

// Codex: MCP Apps: list servers, call a tool, read a resource.
await session.call("mcpServerStatus/list", {});
await session.call("mcpServer/tool/call", { threadId: session.id, server: "docs", tool: "search", arguments: { q: "x" } });
await session.call("mcpServer/resource/read", { threadId: session.id, server: "docs", uri: "docs://index" });

// Codex: MCP sign-in; completion arrives as a native "codex/mcpServer/oauthLogin/completed" event.
await session.call("mcpServer/oauth/login", { name: "docs", threadId: session.id });
await session.call("config/mcpServer/reload", {});

// Codex: change the service tier now, without a turn (Input.service_tier changes it from the next turn on).
await session.call("thread/settings/update", { threadId: session.id, serviceTier: "priority" });

// Claude: fast mode and other flag settings, live.
await session.call("apply_flag_settings", { settings: { fastMode: true } });

// Claude: move a running foreground subagent to the background, such as before a steer.
await session.call("background_tasks", { tool_use_id: toolUseId });
```

Codex's MCP Apps extension in `initialize` goes through `codex.Options.extra_initialize_capabilities`; `useSearchMcp` and
`attachToSource` through `extra_thread_params`.

## The protocol

The C ABI (`include/agent.h`: `agent_open`, `agent_send`, `agent_recv`, `agent_recv_batch`, `agent_free`,
`agent_close`, `agent_destroy`, and `agent_tool_relay_main` for the ACP tool relay) and `agentd` carry JSON-RPC 2.0 messages, protocol version 2 (`initialize` checks
`protocol_version`). `schema/protocol.schema.json` describes every message; the bindings' `protocol` and `methods`
files are generated from the Zig types (`zig build bindgen`). Clients name new sessions (`session` in `session/start`,
`new_session` in `session/fork`) and turns (`turn_id` in `session/send`) themselves, so they can route events that
arrive before the reply; the bindings do this.

- Requests: `initialize`; `provider/*` with the Provider methods (`provider/check`, `provider/listModels`, ...,
  `provider/login`, `provider/logout`); `session/*` with the Session methods (`session/start`, `session/fork`,
  `session/send`, `session/wait`, `session/state`, `session/interrupt`, the setters, `session/rewind`,
  `session/respond`, `session/close`, ...). `src/rpc_methods.zig` lists them all.
- Notifications: `session/event` (`{session, event}`), `session/closed` (`{session, error}`), `provider/event`
  (`{provider, event}`), `tool/cancel` (`{session, call_id}`: the turn running that tool call was interrupted or the
  session closed; the library no longer waits for its result).
- Requests from the library: `tool/call` (`{session, call}`, answered with a `ToolResult`).
- Wire format: snake_case fields; empty strings, empty lists, `false`, and null are left out; unions carry `"type"`;
  times are Unix milliseconds; binary data is base64. Failures are JSON-RPC errors whose `data` is an `ErrorInfo`.
- Requests that change a session run in the order they arrived; `session/wait`, `session/state`,
  `session/interrupt`, `session/call`, `session/respond`, and `session/close` run at once, so a native call never
  waits behind a compaction.
- A harness output line over 256 MiB is dropped with a warning, so one runaway message cannot exhaust memory.

### Breaking changes in protocol 2

- One `interrupt(turn_id)`; `interruptTurn` and `session/interruptTurn` are gone. `interrupt` can fail with
  `timeout`. On Codex, interrupting a named turn fails with `protocol` when Codex runs another turn;
  `interrupt("")` stops whatever runs.
- `session/wait` `timeout_ms` is optional: absent waits forever, `0` does not wait.
- One wait contract: `wait` never interrupts, `run` interrupts on timeout, and a turn that ran is not an error (Go
  `TurnResult.Err()`; Rust `Turn::wait(Option<Duration>)` replaces `wait_timeout`, and `run` takes a timeout).
- `session/respond {session, request_id, response}` with the tagged `Response` replaces `request/respond`; generated
  `allow`/`deny`/`answer`/`accept`/`decline` session methods are gone in favor of the request helpers.
- `dialog_request` is folded into `native_request` with method `request_user_dialog`.
- `session/info`, `session/pendingRequests`, and TypeScript `fetchInfo` are gone; `state()` is the live read.
- Bindings: `Provider` objects from `client.provider(key)`; provider keys `<harness>:<name>`; `ProviderInfo.harness`.
- Renames: `SessionInfo.provider` and `SessionSummary.provider` → `harness`; Zig `Session.provider()` → `harness()`;
  `Model.provider` → `vendor`; `Config.session_id` → `new_session_id`; `Config.fork` is a `Fork{id, at_turn}`
  (`fork_at_turn` is gone); `Input.client_id` and `sendAs` → `Input.turn_id`; `Item.client_id` → `input_turn_id`;
  `Task.parent_id` → `parent_task_id`; `Item.time_ms` → `started_at_ms` + `completed_at_ms`; `TurnResult.ttft_ms` →
  `first_token_ms`; `ToolResult.structured` → `structured_content`; `McpServer.enabled` → `disabled`;
  `UserInputRequest.is_async` → `non_blocking`; params `handle` → `session`; Claude `initialize_extra` →
  `extra_initialize` and `TurnOptions.extra` → `extra_message`; Codex `initialize_capabilities` →
  `extra_initialize_capabilities` and `TurnOptions.extra` → `extra_turn_params`.
- Removed: `Event.provider`, `turn_started.client_id`, `conversation_reset.new_session_id`, `hook_run.output` (use
  `entries`), `SessionInfo.context_window` (use `Usage.context_window`), `WorkflowAgent` (members are child tasks),
  `codex.SessionOptions.service_tier` and `TurnOptions.sticky_service_tier` (use `Config.service_tier` and
  `Input.service_tier`), capability `steer_interrupts_tools`.
- Capability renames: `hooks` → `hook_events`, `output_schema` → `turn_output_schema`, the rate-limit event flag →
  `rate_limit_events`.
- Native event names carry the harness prefix on every harness.
- Zig signatures: `Provider.call`, `Provider.listModels`, `Session.rewind`, and the stored-session methods take an
  options struct.
- Behavior: dropped steers end with `prompt_dropped`; Codex legacy threads rewind by forking; Claude accepts
  `read_only`; Claude start fails when the CLI does not apply a delivered setting; Claude sessions archived elsewhere
  drop out of the default `listSessions`.
- `SessionInfo.tools` lists every tool the model can call, and is null when the harness does not report its tools:
  always on Codex, and on Pi without the bridge extension. Codex and Pi no longer copy `Config.tools` into it (Go
  `nil` vs empty, Rust `Option<Vec<String>>`, TypeScript `undefined`).

## Examples

| Example | Language | Shows |
| --- | --- | --- |
| `examples/oneshot` | Zig | The smallest program: start, send, stream the turn's events, wait, close. |
| `examples/chat` | Go | An explorer for the whole API in a terminal REPL. |
| `examples/daemon` | Go | Sessions served over HTTP, with Server-Sent Events and requests answered over HTTP. |
| `examples/orchestrator` | TypeScript | A planner splits a task, workers on several harnesses run in parallel, the planner merges their reports. |
| `bindings/rust/examples/basic.rs` | Rust | oneshot in async Rust, on tokio. |

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/oneshot --provider codex "Summarize this repository"
git diff | ./zig-out/bin/oneshot "Review this diff:"

cd examples && go run ./chat -provider claude
cd examples && go run ./daemon -addr 127.0.0.1:8080
cd bindings/typescript && npm install && cd ../../examples/orchestrator && npm install && node main.ts --planner claude --workers claude,codex "Where is error handling inconsistent?"
cd bindings/rust && cargo run --example basic -- claude "Summarize this repository"
```

The daemon runs agents with your credentials. Loopback does not keep out other local users or web pages in your
browser, so every request needs the bearer token it prints at startup, and it refuses foreign `Host` and any `Origin`
header.

## Testing

The `fake` provider (`agent.fake`, or `{"providers": {"fake": {}}}` in `initialize`) is a scripted in-process harness
for testing code that uses this library, with no CLI or model. Each turn streams its prompt back. Words in the prompt
script the rest:

| Prompt contains | The fake |
| --- | --- |
| `permission` | asks for permission to run a tool first |
| `tool:<name>` | calls host tool `<name>` and replies with its result |
| `dialog` / `native` | sends a `native_request` (`request_user_dialog`, or `fake/ping`) and replies with the answer |
| `task` | runs a background task for the turn |
| `fail` | ends the turn failed |
| `notice` / `hook` / `image` | sends a notice with data, a hook run, or a tool call with an image file ID |
| `drop` (in steered input) | waits for the turn's end and is dropped when the turn is interrupted |

Its compaction waits for the session call `finish_compaction`, and the session call `echo` returns its params.
Rewinding continues under a new session ID, and `setGoal` sends `goal_updated`. The provider keeps the sessions it
started as stored sessions, which can be listed, archived, and deleted; its call `echo` returns the params and `cwd`
the call's directory. `login` always asks for a code: `finishLogin` with `ok` signs in, any other code fails, and each
step ends with `auth_updated` on the provider stream.

```sh
zig build test --summary all                    # library and providers, against scripted fake harnesses
zig build test -Dtarget=x86_64-windows -fwine   # the Windows build, under Wine
cd bindings/go && go test -race ./...           # bindings, against the fake provider; with cgo, the committed static library
cd bindings/go && CGO_ENABLED=0 go test ./...   # the purego path; loads zig-out/lib after `zig build`
cd bindings/rust && cargo test
cd bindings/typescript && node --test
```

Live tests run the real CLIs with your accounts and spend tokens. Each is skipped unless its variable is set; they run
small turns and print what they saw. `*_PATH` points a test at a specific executable, such as a newer release in a
scratch directory.

```sh
CLAUDE_LIVE=1 zig build test-claude -Dproviders=claude --summary all
CODEX_LIVE=1 CODEX_PATH=/path/to/codex zig build test-codex -Dproviders=codex --summary all
PI_LIVE=1 PI_PATH=/path/to/pi zig build test-pi -Dproviders=pi --summary all
ACP_LIVE=1 ACP_COMMAND='["gemini","--acp"]' zig build test-acp -Dproviders=acp --summary all
```

## License

MIT. See [LICENSE](LICENSE).
