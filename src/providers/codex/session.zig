//! One Codex thread as a `Session`: opening it, sending input (queue,
//! steer, interrupt), starting turns, and closing.
const std = @import("std");
const agent = @import("agent");
const decode = @import("decode.zig");
const output_schema = @import("output_schema.zig");
const control = @import("control.zig");
const translate = @import("translate.zig");
const requests = @import("requests.zig");
const interrupt_module = @import("interrupt.zig");
const terminals = @import("terminals.zig");
const options = @import("options.zig");
const wire = @import("wire.zig");
const Client = @import("client.zig").Client;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = agent.types;
const errors = agent.providerkit.errors;
const providerkit = agent.providerkit;
const Session = agent.Session;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const ObjectBuilder = agent.json.ObjectBuilder;
const Id = agent.Id;
const Diagnostics = agent.Diagnostics;
const Value = std.json.Value;
const Error = errors.Error;
const eql = providerkit.eql;
const name = @import("root.zig").name;
const log = std.log.scoped(.agent);

/// Bounds a turn/start call, which is not abandoned once sent.
const start_timeout_ms = 60_000;

pub const CodexSession = struct {
    session: Session,
    env: agent.Env,
    client: *Client = undefined,
    /// The session owns a dedicated app-server.
    owned: bool,
    experimental: bool,
    /// The start config and session options, copied.
    cfg_arena: std.heap.ArenaAllocator,
    cfg: types.Config,
    opts: options.SessionOptions = .{},
    /// `cfg.output_schema` as sent, for turns without their own.
    output_schema: ?RawJson = null,

    /// Guards the fields below and the translator.
    mutex: Io.Mutex = .init,
    thread: Id = .{},
    model: Id = .{},
    effort: Id = .{},
    plan: bool = false,
    /// The thread's native sandbox policy, and the latest workspace-write
    /// policy seen or read from config, so mode changes keep writable
    /// roots and network access. JSON owned by the session allocator.
    sandbox: ?[]u8 = null,
    workspace_write: ?[]u8 = null,
    read_workspace: bool = false,
    /// The last additional context sent, restored after compaction.
    context: ?[]u8 = null,
    /// Set while a compact call waits for its compaction.
    compacting: bool = false,
    compact_generation: u64 = 0,
    compact_condition: Io.Condition = .init,
    translator: translate.Translator = .{},
    terminals: terminals.State = .{},

    closed: std.atomic.Value(bool) = .init(false),

    pub const vtable: agent.providerkit.SessionVTable = .{
        .send = send,
        .interrupt = interrupt,
        .respond = requests.respond,
        .close = close,
        .destroy = destroy,
        .set_model = control.setModel,
        .set_effort = control.setEffort,
        .set_permission_mode = control.setPermissionMode,
        .set_title = control.setTitle,
        .set_goal = control.setGoal,
        .compact = control.compact,
        .rewind = control.rewind,
        .stop_task = control.stopTask,
        .fork = control.fork,
        .rate_limits = control.rateLimits,
        .call = control.call,
    };

    pub fn of(session: *Session) *CodexSession {
        return @fieldParentPtr("session", session);
    }

    pub fn rt(codex: *CodexSession) *agent.providerkit.runtime.Runtime {
        return &codex.session.rt;
    }

    /// Allocates a session that is not open yet; `config` is copied.
    pub fn create(env: agent.Env, start: agent.StartOptions, owned: bool, experimental: bool, capabilities: types.Capabilities, diag: ?*Diagnostics) Error!*CodexSession {
        const gpa = env.gpa;
        const codex = try gpa.create(CodexSession);
        codex.* = .{
            .session = agent.providerkit.initSession(env, name, &vtable, capabilities, start),
            .env = env,
            .owned = owned,
            .experimental = experimental,
            .cfg_arena = .init(gpa),
            .cfg = undefined,
        };
        errdefer codex.discard();
        const a = codex.cfg_arena.allocator();
        codex.cfg = try agent.providerkit.clone(types.Config, a, start.config);
        codex.opts = try providerkit.options(options.SessionOptions, a, name, codex.cfg.provider_options, diag);
        codex.plan = std.mem.eql(u8, codex.cfg.permission_mode, types.permission_mode.plan);
        codex.effort = .of(codex.cfg.effort);
        codex.translator.have_total = providerkit.storedSessionId(codex.cfg).len == 0;
        return codex;
    }

    /// Frees a session that never opened.
    pub fn discard(codex: *CodexSession) void {
        codex.session.rt.finish(null);
        codex.session.rt.deinit();
        codex.freeState();
    }

    fn freeState(codex: *CodexSession) void {
        const gpa = codex.env.gpa;
        codex.translator.deinit(gpa);
        codex.terminals.deinit(gpa);
        for ([_]?[]u8{ codex.sandbox, codex.workspace_write, codex.context }) |buffer| if (buffer) |bytes| gpa.free(bytes);
        codex.cfg_arena.deinit();
        gpa.destroy(codex);
    }

    pub fn threadId(codex: *CodexSession) Id {
        codex.mutex.lockUncancelable(codex.env.io);
        defer codex.mutex.unlock(codex.env.io);
        return codex.thread;
    }

    /// Starts, resumes, or forks the thread on `client`, which the session
    /// keeps a reference to, and delivers `session_started`.
    pub fn open(codex: *CodexSession, client: *Client, diag: ?*Diagnostics) Error!void {
        codex.client = client;
        var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const cfg = codex.cfg;
        if (try wire.checkConfig(a, cfg, codex.owned, codex.experimental, diag)) |notice| codex.rt().emitPayload(notice, null);
        codex.output_schema = try codex.strictSchema(codex.cfg_arena.allocator(), cfg.output_schema, diag);
        codex.rt().setStarter(.{ .context = codex, .start = startQueued });
        if (codex.effort.isEmpty()) {
            // A resumed or forked thread keeps the model it ran with, which
            // only `cfg.model` names before the thread opens.
            const effort = control.defaultEffort(codex, a, cfg.model, providerkit.storedSessionId(cfg).len == 0);
            codex.mutex.lockUncancelable(codex.env.io);
            codex.effort = .of(effort);
            codex.mutex.unlock(codex.env.io);
        }

        var params = try codex.threadParams(a, cfg, codex.opts);
        var method: []const u8 = "thread/start";
        if (providerkit.storedSessionId(cfg).len > 0) {
            method = if (cfg.fork != null) "thread/fork" else "thread/resume";
            try params.str("threadId", providerkit.storedSessionId(cfg));
        }
        var call_diag: Diagnostics = .{};
        const result = client.call(a, method, params.value(), .{ .owner = codex }, &call_diag) catch |e| retry: {
            const info = Diagnostics.of(&call_diag, e);
            if (std.mem.eql(u8, method, "thread/resume") and isArchived(info)) {
                if (control.unarchive(codex, a, cfg.resume_id, null)) {
                    break :retry client.call(a, method, params.value(), .{ .owner = codex }, &call_diag) catch |retry_error|
                        return openFailed(a, method, providerkit.storedSessionId(cfg), Diagnostics.of(&call_diag, retry_error), diag);
                } else |_| {}
            }
            return openFailed(a, method, providerkit.storedSessionId(cfg), info, diag);
        };
        const response = JsonView.parseBytes(a, result.bytes);
        const thread = response.get("thread");
        const id = thread.str("id");
        if (id.len == 0) return errors.fail(diag, .protocol, "codex: {s} returned no thread ID", .{method});
        codex.mutex.lockUncancelable(codex.env.io);
        codex.thread = .of(id);
        codex.model = .of(response.str("model"));
        if (codex.effort.isEmpty()) codex.effort = .of(response.str("reasoningEffort"));
        const effort = codex.effort;
        codex.mutex.unlock(codex.env.io);
        codex.rememberSandbox(a, response.get("sandbox"));
        codex.rt().setSessionId(id);
        const cwd = providerkit.firstOf(&.{ response.str("cwd"), thread.str("cwd"), cfg.cwd });
        // Usage events report this window until Codex reports one.
        const context_window = control.configuredContextWindow(codex, a, cwd);

        var tools: std.ArrayList([]const u8) = .empty;
        for (cfg.tools) |tool| try tools.append(a, tool.name);
        const info: types.SessionInfo = .{
            .id = id,
            .harness = name,
            .cwd = cwd,
            .model = response.str("model"),
            .effort = effort.slice(),
            .permission_mode = providerkit.firstOf(&.{ cfg.permission_mode, wire.modeOf(response.get("approvalPolicy"), response.get("sandbox")) }),
            .title = providerkit.firstOf(&.{ cfg.title, thread.str("name") }),
            .version = providerkit.firstOf(&.{ thread.str("cliVersion"), client.version() }),
            .tools = tools.items,
            .raw = result,
        };
        codex.rt().setContextWindow(context_window);
        codex.rt().setInfo(info, false);
        // Nothing below fails: a registered session is not discarded.
        client.register(codex, id);

        codex.rt().spawn(control.loadSkills, .{codex}) catch
            log.warn("codex: cannot start a task to list skills; the session has no skill commands", .{});
        if (cfg.title.len > 0 and std.mem.eql(u8, method, "thread/start")) {
            var title_diag: Diagnostics = .{};
            control.setTitle(&codex.session, cfg.title, &title_diag) catch |e|
                log.warn("codex: setting the thread name failed: {s}", .{Diagnostics.of(&title_diag, e).message});
        }
        codex.rt().markStarted(codex.rt().sessionInfo(a) catch info, providerkit.storedSessionId(cfg).len > 0);
    }

    fn openFailed(a: Allocator, method: []const u8, resume_id: []const u8, info: types.ErrorInfo, diag: ?*Diagnostics) Error {
        var wrapped = info;
        if (std.mem.eql(u8, method, "thread/resume") and isThreadInUse(info)) wrapped.code = types.error_code.thread_in_use;
        if (!std.mem.eql(u8, method, "thread/start") and isNoRollout(info)) {
            wrapped.kind = .session_not_found;
            wrapped.message = std.fmt.allocPrint(a, "codex: {s} {s}: session not found: {s}", .{ method, resume_id, info.message }) catch info.message;
        } else {
            wrapped.message = std.fmt.allocPrint(a, "codex: {s}: {s}", .{ method, info.message }) catch info.message;
        }
        return errors.failWith(diag, wrapped);
    }

    /// The schema as sent on turn/start: normalized to strict form unless
    /// `disable_strict_output_schema` is set.
    pub fn strictSchema(codex: *CodexSession, a: Allocator, schema: ?RawJson, diag: ?*Diagnostics) Error!?RawJson {
        const raw = schema orelse return null;
        if (raw.bytes.len == 0) return null;
        if (codex.opts.disable_strict_output_schema) return raw;
        return try output_schema.strictOutputSchema(a, raw, diag);
    }

    /// Sends a request about this session's thread, refusing once the
    /// session ended: a shared app-server would otherwise still act on it.
    pub fn threadCall(codex: *CodexSession, a: Allocator, method: []const u8, params: ?Value, timeout_ms: i64, diag: ?*Diagnostics) Error!JsonView {
        try codex.rt().ensureOpen(diag);
        return codex.client.callJson(a, method, params, .{ .owner = codex, .timeout_ms = timeout_ms }, diag);
    }

    /// A params object holding this session's thread ID.
    pub fn threadIdParams(codex: *CodexSession, a: Allocator) Allocator.Error!ObjectBuilder {
        var params: ObjectBuilder = .init(a);
        try params.str("threadId", try a.dupe(u8, codex.threadId().slice()));
        return params;
    }

    /// Fields of the session info to change; null leaves a field as it is.
    pub const InfoChange = struct {
        model: ?[]const u8 = null,
        effort: ?[]const u8 = null,
        permission_mode: ?[]const u8 = null,
        title: ?[]const u8 = null,
        commands: ?[]const types.SlashCommand = null,
        /// Added, or replaces the status of the server with the same name.
        mcp_server: ?types.McpServerStatus = null,
    };

    /// Applies `change` to the session info and reports it with
    /// `session_updated`. Safe with the session lock held.
    pub fn updateInfo(codex: *CodexSession, change: InfoChange) void {
        codex.rt().updateInfo(change, true, applyInfoChange) catch
            log.err("codex: updating the session info failed: out of memory", .{});
    }

    fn applyInfoChange(change: InfoChange, info: *types.SessionInfo, a: Allocator) Allocator.Error!void {
        if (change.model) |model| info.model = try a.dupe(u8, model);
        if (change.effort) |effort| info.effort = try a.dupe(u8, effort);
        if (change.permission_mode) |mode| info.permission_mode = try a.dupe(u8, mode);
        if (change.title) |title| info.title = try a.dupe(u8, title);
        if (change.commands) |commands| info.commands = try agent.providerkit.clone([]const types.SlashCommand, a, commands);
        if (change.mcp_server) |status| info.mcp_servers = try wire.withServerStatus(a, info.mcp_servers, try agent.providerkit.clone(types.McpServerStatus, a, status));
    }

    /// Whether `turn` is a turn of this thread.
    pub fn ownsTurn(codex: *CodexSession, turn: []const u8) bool {
        return turn.len > 0 and codex.rt().hasTurn(turn);
    }

    /// Ends the session because the app-server exited or was closed.
    pub fn endFromClient(codex: *CodexSession, err: ?types.ErrorInfo) void {
        codex.rt().finish(err);
        codex.mutex.lockUncancelable(codex.env.io);
        codex.compact_condition.broadcast(codex.env.io);
        codex.mutex.unlock(codex.env.io);
    }

    // ------------------------------------------------------------ settings

    /// thread/start, thread/resume, or thread/fork parameters.
    pub fn threadParams(codex: *CodexSession, a: Allocator, cfg: types.Config, session_options: options.SessionOptions) Allocator.Error!ObjectBuilder {
        const env = codex.env;
        var params: ObjectBuilder = .init(a);
        try params.strIf("model", cfg.model);
        if (cfg.cwd.len > 0) try params.str("cwd", providerkit.absDir(env, a, cfg.cwd));
        var permission = wire.permissionSettings(cfg.permission_mode);
        var approval: ?Value = if (permission.approval.len > 0) .{ .string = permission.approval } else null;
        if (agent.json.valueOf(a, session_options.approval_policy)) |policy| approval = policy;
        if (session_options.sandbox.len > 0) permission.sandbox = session_options.sandbox;
        if (session_options.approvals_reviewer.len > 0) permission.reviewer = session_options.approvals_reviewer;
        if (approval) |policy| try params.put("approvalPolicy", policy);
        if (session_options.permissions.len > 0) try params.str("permissions", session_options.permissions) else try params.strIf("sandbox", permission.sandbox);
        if (permission.reviewer.len == 0 and cfg.permission_mode.len > 0 and !std.mem.eql(u8, cfg.permission_mode, types.permission_mode.auto)) {
            // The reviewer is sticky: a resumed thread keeps auto review
            // unless an explicit mode pins the user.
            permission.reviewer = "user";
        }
        try params.strIf("approvalsReviewer", permission.reviewer);
        try params.strIf("baseInstructions", cfg.system_prompt);
        try params.strIf("developerInstructions", cfg.append_system_prompt);
        try params.strIf("modelProvider", session_options.model_provider);
        try params.strIf("serviceTier", cfg.service_tier);
        // thread/fork takes no personality.
        if (cfg.fork == null) try params.strIf("personality", session_options.personality);
        if (cfg.additional_directories.len > 0 and cfg.cwd.len > 0) {
            var roots: std.ArrayList([]const u8) = .empty;
            try roots.append(a, providerkit.absDir(env, a, cfg.cwd));
            for (cfg.additional_directories) |directory| try roots.append(a, providerkit.absDir(env, a, directory));
            try params.put("runtimeWorkspaceRoots", try agent.json.stringArray(a, roots.items));
        }
        var config: ObjectBuilder = .init(a);
        try config.merge(session_options.config);
        if (cfg.mcp_servers) |servers| for (servers.map.keys(), servers.map.values()) |server_name, server| {
            try config.put(try std.fmt.allocPrint(a, "mcp_servers.{s}", .{server_name}), try wire.mcpServerConfig(a, server));
        };
        codex.mutex.lockUncancelable(env.io);
        const effort = try a.dupe(u8, codex.effort.slice());
        codex.mutex.unlock(env.io);
        try config.strIf("model_reasoning_effort", effort);
        try config.strIf("model_reasoning_summary", session_options.reasoning_summary);
        if (config.map.count() > 0) try params.put("config", config.value());
        if (cfg.resume_id.len == 0 and cfg.ephemeral) try params.put("ephemeral", .{ .bool = true });
        if (providerkit.storedSessionId(cfg).len > 0) {
            // The session never reads the history the response would carry.
            try params.put("excludeTurns", .{ .bool = true });
            try params.strIf("lastTurnId", providerkit.forkAtTurn(cfg));
        } else {
            try params.strIf("historyMode", session_options.history_mode);
            try params.strIf("serviceName", session_options.service_name);
            if (cfg.tools.len > 0 and codex.experimental) {
                var specs: std.json.Array = .init(a);
                // Codex takes output schemas from 0.177.
                const output_schemas = codex.client.atLeast("0.177.0");
                for (cfg.tools) |tool| {
                    var spec: ObjectBuilder = .init(a);
                    try spec.str("type", "function");
                    try spec.str("name", tool.name);
                    try spec.str("description", tool.description);
                    try spec.put("inputSchema", agent.json.valueOf(a, tool.input_schema) orelse (agent.json.parseValue(a, "{\"type\":\"object\"}").?));
                    if (output_schemas) if (agent.json.valueOf(a, tool.output_schema)) |schema| try spec.put("outputSchema", schema);
                    try specs.append(spec.value());
                }
                try params.put("dynamicTools", .{ .array = specs });
            }
        }
        try params.merge(session_options.extra_thread_params);
        return params;
    }

    /// Records the native sandbox policy the thread runs with.
    pub fn rememberSandbox(codex: *CodexSession, a: Allocator, policy: JsonView) void {
        if (policy.object() == null) return;
        const bytes = agent.json.encodeValue(a, policy.v.?) catch return;
        codex.mutex.lockUncancelable(codex.env.io);
        defer codex.mutex.unlock(codex.env.io);
        codex.setSandboxLocked(bytes);
    }

    pub fn setSandboxLocked(codex: *CodexSession, policy: []const u8) void {
        const gpa = codex.env.gpa;
        const copy = gpa.dupe(u8, policy) catch return;
        if (codex.sandbox) |old| gpa.free(old);
        codex.sandbox = copy;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        if (std.mem.eql(u8, JsonView.parseBytes(scratch.allocator(), policy).str("type"), "workspaceWrite")) {
            const workspace_write = gpa.dupe(u8, policy) catch return;
            if (codex.workspace_write) |old| gpa.free(old);
            codex.workspace_write = workspace_write;
        }
    }

    /// The native policy for a sandbox mode. A policy of the type the
    /// thread already runs with is reused, and workspace-write keeps the
    /// writable roots, network access, and tmp exclusions last seen on the
    /// thread or configured as sandbox_workspace_write.
    pub fn resolveSandbox(codex: *CodexSession, a: Allocator, mode: []const u8) ?Value {
        const default_policy = wire.sandboxPolicy(a, mode) orelse return null;
        const want = JsonView.of(default_policy).str("type");
        codex.mutex.lockUncancelable(codex.env.io);
        const current = if (codex.sandbox) |bytes| a.dupe(u8, bytes) catch null else null;
        var workspace_write: ?[]const u8 = if (codex.workspace_write) |bytes| a.dupe(u8, bytes) catch null else null;
        const read = codex.read_workspace;
        codex.mutex.unlock(codex.env.io);
        if (current) |bytes| if (std.mem.eql(u8, JsonView.parseBytes(a, bytes).str("type"), want)) return agent.json.parseValue(a, bytes);
        if (!std.mem.eql(u8, want, "workspaceWrite")) return default_policy;
        if (workspace_write == null and !read) {
            workspace_write = control.configuredWorkspaceWrite(codex, a);
            codex.mutex.lockUncancelable(codex.env.io);
            defer codex.mutex.unlock(codex.env.io);
            codex.read_workspace = true;
            if (codex.workspace_write == null) if (workspace_write) |bytes| {
                codex.workspace_write = codex.env.gpa.dupe(u8, bytes) catch null;
            };
        }
        if (workspace_write) |bytes| return agent.json.parseValue(a, bytes);
        return default_policy;
    }

    // ------------------------------------------------------------ turns

    /// Submits input as turn `turn_id`: starts it when idle, else queues,
    /// steers, or interrupts according to `in.delivery`.
    pub fn submit(codex: *CodexSession, in: types.Input, turn_id: []const u8, diag: ?*Diagnostics) Error!void {
        return codex.rt().submit(turn_id, in, diag, Delivery{ .codex = codex });
    }

    /// How `Runtime.submit` delivers input to Codex.
    const Delivery = struct {
        codex: *CodexSession,

        pub fn start(delivery: Delivery, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
            return delivery.codex.startTurn(id, in, diag);
        }

        pub fn steer(delivery: Delivery, id: []const u8, in: types.Input, running: []const u8, diag: ?*Diagnostics) Error!void {
            return delivery.codex.steer(in, id, running, diag);
        }

        pub fn interrupt(delivery: Delivery, running: []const u8, diag: ?*Diagnostics) Error!void {
            return interrupt_module.interruptForInput(delivery.codex, running, diag);
        }
    };

    /// Injects input into the running turn `active` with turn/steer. When
    /// the turn ended before the steer arrived, the input runs as the next
    /// turn instead. The steered input's turn ends with the turn it joined.
    /// Input with a host-chosen turn ID, which Codex echoes on the user
    /// message it records, gets its own `turn_started` once recorded, and
    /// ends cancelled with "prompt_dropped" when the turn ends without it.
    fn steer(codex: *CodexSession, in: types.Input, turn_id: []const u8, active: []const u8, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var params = try codex.threadIdParams(a);
        try params.put("input", try wire.userInput(codex.env, a, try in.allParts(a), diag));
        try params.str("expectedTurnId", active);
        try params.strIf("clientUserMessageId", in.turn_id);
        // Recorded before the steer is sent: Codex may record the message
        // before its reply arrives.
        const tracked = in.turn_id.len > 0 and translate.steerSent(codex, turn_id, active);
        var call_diag: Diagnostics = .{};
        const response = codex.client.callJson(a, "turn/steer", params.value(), .{ .owner = codex }, &call_diag) catch |e| {
            if (tracked) translate.steerEnded(codex, turn_id);
            const info = Diagnostics.of(&call_diag, e);
            if (isInvalidRequest(info, "no active turn to steer")) return codex.rt().enqueue(turn_id, in, .{}, diag);
            if (!isSteerRejected(info)) return forward(diag, info, e);
            var refused = info;
            refused.kind = .steer_rejected;
            return errors.failWith(diag, refused);
        };
        const joined = providerkit.firstOf(&.{ response.str("turnId"), active });
        codex.rt().joinTurn(turn_id, joined, diag) catch |e| {
            if (tracked) translate.steerEnded(codex, turn_id);
            return e;
        };
        if (tracked) translate.steerJoined(codex, turn_id, joined);
    }

    /// Calls turn/start for turn `id`, which holds the running slot.
    pub fn startTurn(codex: *CodexSession, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
        var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const params = try codex.turnParams(a, in, diag);
        // Encoded before the start, so nothing fails between endStart and
        // accepted, which clears the start in flight.
        const sandbox: ?[]const u8 = if (params.map.get("sandboxPolicy")) |policy| (if (policy == .object) try agent.json.encodeValue(a, policy) else null) else null;
        translate.beginStart(codex, params.has("outputSchema"), in.continuation);
        // Once sent, the start is not abandoned: Codex may already run the
        // turn, and a later start could be mistaken for it.
        const response = codex.client.callJson(a, "turn/start", params.value(), .{ .owner = codex, .timeout_ms = start_timeout_ms }, diag) catch |e| {
            translate.endStart(codex, "");
            return e;
        };
        const native = response.get("turn").str("id");
        translate.endStart(codex, native);
        codex.accepted(id, native, sandbox);
    }

    /// Completes the start of turn `id`, which Codex started as `native`
    /// with the sandbox policy `sandbox`, when set.
    pub fn accepted(codex: *CodexSession, id: []const u8, native: []const u8, sandbox: ?[]const u8) void {
        codex.mutex.lockUncancelable(codex.env.io);
        // While a start is in flight the translator leaves turn tracking
        // to it, so the turn is registered exactly once. A turn that failed
        // instantly may have completed before it was registered; the
        // runtime held its result back for this moment.
        const stop = codex.rt().accepted(id, native);
        codex.translator.start_pending = false;
        if (sandbox) |policy| codex.setSandboxLocked(policy);
        codex.mutex.unlock(codex.env.io);
        if (stop) {
            // This is not the reader task, so the interrupt can run here
            // when no task can start.
            codex.rt().spawn(interrupt_module.interruptStarted, .{ codex, Id.of(native) }) catch interrupt_module.interruptStarted(codex, .of(native));
        }
    }

    fn turnParams(codex: *CodexSession, a: Allocator, in: types.Input, diag: ?*Diagnostics) Error!ObjectBuilder {
        const io = codex.env.io;
        var params = try codex.threadIdParams(a);
        try params.put("input", try wire.userInput(codex.env, a, try in.allParts(a), diag));
        const turn_schema = if (in.output_schema != null) try codex.strictSchema(a, in.output_schema, diag) else codex.output_schema;
        if (turn_schema) |schema| try params.put("outputSchema", agent.json.parseValue(a, schema.bytes) orelse return errors.fail(diag, .invalid_params, "codex: invalid output schema", .{}));
        try params.strIf("clientUserMessageId", in.turn_id);
        codex.mutex.lockUncancelable(io);
        // Codex keeps a turn's model and effort for later turns.
        if (in.model.len > 0) codex.model = .of(in.model);
        if (in.effort.len > 0) codex.effort = .of(in.effort);
        const plan = codex.plan;
        const model = try a.dupe(u8, codex.model.slice());
        const effort = try a.dupe(u8, codex.effort.slice());
        codex.mutex.unlock(io);
        if (in.model.len > 0 or in.effort.len > 0) codex.updateInfo(.{
            .model = if (in.model.len > 0) in.model else null,
            .effort = if (in.effort.len > 0) in.effort else null,
        });
        if (in.model.len > 0) try params.str("model", in.model);
        try params.strIf("effort", effort);
        try params.str("summary", providerkit.firstOf(&.{ codex.opts.reasoning_summary, "detailed" }));
        if (plan) try params.put("collaborationMode", try wire.collaborationMode(a, "plan", model, effort));
        try params.merge(codex.opts.extra_turn_params);
        const turn_options = try providerkit.options(options.TurnOptions, a, name, in.provider_options, diag);
        if (agent.json.valueOf(a, turn_options.collaboration_mode)) |mode| try params.put("collaborationMode", mode);
        try params.strIf("summary", turn_options.reasoning_summary);
        // Codex keeps a turn's serviceTier for later turns, as `Input`
        // promises; serviceTierForTurn applies to this turn only.
        try params.strIf("serviceTier", in.service_tier);
        try params.strIf("serviceTierForTurn", turn_options.service_tier);
        if (agent.json.valueOf(a, turn_options.approval_policy)) |policy| try params.put("approvalPolicy", policy);
        if (agent.json.valueOf(a, turn_options.sandbox_policy)) |policy| {
            if (policy == .string) {
                if (codex.resolveSandbox(a, policy.string)) |resolved| try params.put("sandboxPolicy", resolved);
            } else if (policy != .null) try params.put("sandboxPolicy", policy);
        }
        try params.strIf("approvalsReviewer", turn_options.approvals_reviewer);
        if (turn_options.cwd.len > 0) try params.str("cwd", providerkit.absDir(codex.env, a, turn_options.cwd));
        if (agent.json.valueOf(a, turn_options.additional_context)) |context| if (context == .object and context.object.count() > 0) {
            try params.put("additionalContext", context);
            const bytes = try codex.env.gpa.dupe(u8, try agent.json.encodeValue(a, context));
            codex.mutex.lockUncancelable(io);
            if (codex.context) |old| codex.env.gpa.free(old);
            codex.context = bytes;
            codex.mutex.unlock(io);
        };
        try params.merge(turn_options.extra_turn_params);
        return params;
    }

    // ------------------------------------------------------------ close

    /// Ends the session. A dedicated app-server is stopped; on a shared one
    /// the session's turn gets an interrupt it does not wait for, and the
    /// thread is unsubscribed. Pending requests are withdrawn without an
    /// answer to Codex.
    fn shutdown(codex: *CodexSession) void {
        if (codex.closed.swap(true, .acq_rel)) return;
        const client = codex.client;
        const id = codex.threadId();
        client.unregister(id.slice());
        // No request arrives once no delivery to the session is in flight.
        client.quiesce();
        codex.rt().withdrawAll();
        if (codex.owned) {
            client.close();
        } else {
            var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            interrupt_module.interruptOnClose(codex, a);
            if (codex.threadIdParams(a)) |params| {
                _ = client.call(a, "thread/unsubscribe", params.value(), .{ .owner = codex, .timeout_ms = client.shutdownGraceMs() }, null) catch {};
            } else |_| {}
            client.forget(id.slice());
        }
        // Session tasks end before the session's memory goes. Their
        // app-server calls fail from now on, so none waits for an answer
        // that never comes. The session ends first: a request handler that
        // waits on a person returns once it sees the session closed.
        client.cancelOwner(codex);
        codex.rt().finish(null);
        codex.rt().closeTasks();
        client.unregisterSession(codex);
        client.quiesce();
        codex.mutex.lockUncancelable(codex.env.io);
        codex.compact_condition.broadcast(codex.env.io);
        codex.mutex.unlock(codex.env.io);
    }
};

// ---------------------------------------------------------------- vtable

fn send(session: *Session, in: types.Input, turn_id: []const u8, diag: ?*Diagnostics) Error!void {
    const codex = CodexSession.of(session);
    var arena: std.heap.ArenaAllocator = .init(codex.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // A continuation, checked by Session.send, is a turn without input.
    if (!in.continuation and (try in.allParts(a)).len == 0) return errors.fail(diag, .invalid_params, "codex: input has no content", .{});
    _ = try providerkit.options(options.TurnOptions, a, name, in.provider_options, diag);
    return codex.submit(in, turn_id, diag);
}

/// Starts queued input as turn `id`.
fn startQueued(context: *anyopaque, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
    const codex: *CodexSession = @ptrCast(@alignCast(context));
    var start_diag: Diagnostics = .{};
    codex.startTurn(id, in, &start_diag) catch |e| {
        const info = Diagnostics.of(&start_diag, e);
        codex.rt().emitPayload(.{ .notice = .{ .level = .@"error", .code = "queued_turn_failed", .message = info.message } }, null);
        return errors.failWith(diag, info);
    };
}

fn interrupt(session: *Session, turn_id: []const u8, diag: ?*Diagnostics) Error!void {
    return interrupt_module.interruptTurn(CodexSession.of(session), turn_id, diag);
}

fn close(session: *Session) void {
    CodexSession.of(session).shutdown();
}

fn destroy(session: *Session) void {
    const codex = CodexSession.of(session);
    codex.client.release();
    codex.freeState();
}

// ---------------------------------------------------------------- helpers

// ---------------------------------------------------------------- errors

/// Returns `err` with the details `info`, read from another
/// `Diagnostics`, recorded in `diag`.
pub fn forward(diag: ?*Diagnostics, info: types.ErrorInfo, err: Error) Error {
    if (diag) |target| target.record(info);
    return err;
}

/// The app-server's error message, or "" for other errors, so matching
/// never sees text the library wrapped around it.
pub fn protocolMessage(info: types.ErrorInfo) []const u8 {
    return if (info.kind == .protocol) info.message else "";
}

/// An app-server "invalid request" error with exactly this message.
pub fn isInvalidRequest(info: types.ErrorInfo, message: []const u8) bool {
    return info.kind == .protocol and info.rpc_code == -32600 and eql(info.message, message);
}

/// An answer for a thread that has no stored rollout.
pub fn isNoRollout(info: types.ErrorInfo) bool {
    return std.mem.indexOf(u8, protocolMessage(info), "no rollout found") != null;
}

/// A resume refused because the thread is archived.
fn isArchived(info: types.ErrorInfo) bool {
    const message = protocolMessage(info);
    return decode.containsIgnoreCase(message, "is archived") or decode.containsIgnoreCase(message, "codex unarchive");
}

/// An unarchive refused because the thread is not archived.
pub fn isNotArchived(info: types.ErrorInfo) bool {
    return decode.containsIgnoreCase(protocolMessage(info), "no archived rollout found");
}

/// A resume refused because the thread runs elsewhere, such as in another
/// app-server.
fn isThreadInUse(info: types.ErrorInfo) bool {
    const message = protocolMessage(info);
    for ([_][]const u8{ "cannot resume running thread", "while it is already running", "is already running with a different rollout path" }) |text| {
        if (std.mem.indexOf(u8, message, text) != null) return true;
    }
    return false;
}

/// A steer the app-server definitely refused, so the input was not
/// delivered. Other errors, such as timeouts, are ambiguous.
fn isSteerRejected(info: types.ErrorInfo) bool {
    if (info.kind != .protocol) return false;
    if (info.rpc_code == -32601) return true;
    if (info.rpc_code != -32600) return false;
    if (eql(info.code, "activeTurnNotSteerable")) return true;
    return eql(info.message, "active turn uses a different output schema") or mismatchedTurn(info.message) != null;
}

/// The turn Codex runs according to "expected active turn id `X` but
/// found `Y`", or null for other messages.
pub fn mismatchedTurn(message: []const u8) ?[]const u8 {
    const prefix = "expected active turn id ";
    const middle = " but found ";
    if (!std.mem.startsWith(u8, message, prefix)) return null;
    const rest = message[prefix.len..];
    const split = std.mem.indexOf(u8, rest, middle) orelse return null;
    const expected = unquote(rest[0..split]);
    const found = unquote(rest[split + middle.len ..]);
    if (expected.len == 0 or found.len == 0) return null;
    if (std.mem.indexOfScalar(u8, expected, '`') != null or std.mem.indexOfScalar(u8, found, '`') != null) return null;
    return found;
}

/// `text` without surrounding spaces and backticks.
fn unquote(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " ");
    if (trimmed.len >= 2 and trimmed[0] == '`' and trimmed[trimmed.len - 1] == '`') return trimmed[1 .. trimmed.len - 1];
    return trimmed;
}

test "turn ID mismatch" {
    try std.testing.expectEqualStrings("b", mismatchedTurn("expected active turn id `a` but found `b`").?);
    try std.testing.expectEqualStrings("b", mismatchedTurn("expected active turn id a but found b").?);
    try std.testing.expect(mismatchedTurn("expected active turn id `a` but found ``") == null);
    try std.testing.expect(mismatchedTurn("no active turn to interrupt") == null);
}
