//! Input delivery for a Pi session: rendering input as a prompt, starting
//! turns, steering and interrupting the running run, and built-in
//! commands.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const agent = @import("agent");
const types = agent.types;
const errors = agent.providerkit.errors;
const kit = agent.providerkit;
const JsonView = agent.json.JsonView;
const Session = agent.Session;
const Id = agent.Id;
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const eql = kit.eql;
const log = std.log.scoped(.agent);

const decode = @import("decode.zig");
const control = @import("control.zig");
const PiSession = @import("session.zig").PiSession;

const name = @import("root.zig").name;

/// Starts input as turn `id`, which holds the running slot: a built-in
/// command runs in the background as a local turn, other input is sent
/// as a prompt.
fn startTurn(pi: *PiSession, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
    var arena: std.heap.ArenaAllocator = .init(pi.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try control.applyInputSettings(pi, in, diag);
    const builtin = try builtinCommand(pi, a, in);
    // The commands may have changed since the input was sent.
    pi.rt().setLocal(id, builtin != null);
    if (builtin) |slash| {
        const args = try pi.gpa.dupe(u8, slash.args);
        if (!pi.spawn(control.runBuiltin, .{ Id.of(id), slash.kind, args })) {
            pi.gpa.free(args);
            return errors.fail(diag, .closed, "pi: session closing", .{});
        }
        return;
    }
    var input = in;
    if (input.output_schema == null and !try extensionCommand(pi, a, in)) input.output_schema = pi.cfg.output_schema;
    const rendered = try promptFor(pi, a, id, input, diag);
    return prompt(pi, a, id, in.turn_id, rendered, diag);
}

pub fn startQueued(context: *anyopaque, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
    const pi: *PiSession = @ptrCast(@alignCast(context));
    return startTurn(pi, id, in, diag);
}

/// Renders input for the prompt of turn `id`. With an output schema it
/// appends the line the bridge turns into the structured_output tool
/// and remembers that the turn wants structured output.
fn promptFor(pi: *PiSession, a: Allocator, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!Prompt {
    var rendered = try promptPayload(pi, a, in, diag);
    const schema = in.output_schema orelse return rendered;
    const out = try decode.outputSchema(a, schema, diag);
    const payload = try std.fmt.allocPrint(a, "{{\"schema\":{s}}}", .{out.params.bytes});
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(payload.len));
    _ = encoder.encode(encoded, payload);
    {
        pi.lock();
        defer pi.unlock();
        try pi.outputs.append(pi.gpa, .{ .id = .of(id), .wrapped = out.wrapped });
    }
    rendered.message = try std.fmt.allocPrint(a, "{s}\n{s}:output:{s}", .{ rendered.message, pi.token, encoded });
    return rendered;
}

/// Sends the prompt of turn `id`. A prompt an extension command
/// consumed ends the turn at once, as no run starts.
fn prompt(pi: *PiSession, a: Allocator, id: []const u8, client_id: []const u8, rendered: Prompt, diag: ?*Diagnostics) Error!void {
    const result = sendPrompt(pi, a, id, client_id, rendered, diag);
    if (result) |disposition| {
        if ((eql(disposition, "started") or eql(disposition, "queued")) and pi.rt().accepted(id, "")) {
            // Interrupted while the prompt started.
            _ = pi.command(a, "abort", .{}, null) catch pi.rt().clearInterrupt(id);
        }
        if (eql(disposition, "handled")) {
            // No run starts, so no run result takes the output request.
            _ = pi.takeOutput(id);
            pi.rt().finishTurn(id, .{ .stop_reason = "handled" });
        }
    } else |e| {
        _ = pi.takeOutput(id);
        return e;
    }
}

/// Sends a prompt that steers a run Pi already started, so it never
/// fails because Pi is busy, and returns Pi's disposition: started,
/// queued, or handled.
fn sendPrompt(pi: *PiSession, a: Allocator, id: []const u8, client_id: []const u8, rendered: Prompt, diag: ?*Diagnostics) Error![]const u8 {
    try pi.expectEcho(id, client_id, rendered.message);
    // Once written, Pi runs the prompt, so the reply is awaited
    // regardless. It can wait for a compaction Pi runs before the
    // prompt; the wait ends if Pi exits.
    const data = pi.command(a, "prompt", .{
        .message = rendered.message,
        .streamingBehavior = "steer",
        .images = if (rendered.images.len > 0) rendered.images else null,
    }, diag) catch |e| {
        pi.dropEcho(id);
        return e;
    };
    return data.str("disposition");
}

/// Injects input into the running turn. Pi may have gone idle before
/// it reads the command, in which case it starts a new run that becomes
/// turn `id`. Input Pi queues into the running run joins it: turn `id`
/// then ends with the running turn's result, gets its own
/// `turn_started` when Pi echoes its text (translate.zig userEnd), and
/// ends with code "prompt_dropped" when an interrupt clears it from
/// Pi's queue.
fn steerTurn(pi: *PiSession, a: Allocator, in: types.Input, id: []const u8, current: Id, rendered: Prompt, diag: ?*Diagnostics) Error!void {
    pi.steer_mutex.lockUncancelable(pi.io);
    defer pi.steer_mutex.unlock(pi.io);
    const runtime = pi.rt();
    // Queued input waits while the steer may still start a run. Input
    // for a turn that is still starting, or that ended, is queued.
    if (!runtime.beginSteer(id, current.slice())) return runtime.enqueue(id, in, .{}, diag);
    {
        errdefer runtime.endSteer(id);
        // A steer's model and effort apply to the run it joins; images
        // are checked against that model.
        try control.applyInputSettings(pi, in, diag);
        if (in.model.len > 0) _ = try promptPayload(pi, a, in, diag);
        try runtime.newTurn(id, diag);
    }
    var prompt_diag: Diagnostics = .{};
    var result = sendPrompt(pi, a, id, in.turn_id, rendered, &prompt_diag);
    if (result) |_| {} else |e| {
        if (std.mem.indexOf(u8, Diagnostics.of(&prompt_diag, e).message, "compaction is in progress") != null) {
            // Pi refuses prompts during a manual compaction started
            // outside a built-in turn; its steering queue still takes
            // the message.
            if (pi.command(a, "steer", .{ .message = rendered.message, .images = if (rendered.images.len > 0) rendered.images else null }, null)) |_| {
                result = "queued";
                // Pi already took the input: finish the steer either way.
                pi.expectEcho(id, in.turn_id, rendered.message) catch
                    log.err("out of memory: the echo of a steer is not expected", .{});
            } else |_| {}
        }
    }
    // Pi started a run for the steer and it took the slot; the run is
    // live whatever the reply said.
    if (runtime.runningTurn()[0].eql(id)) return;
    const disposition = result catch |e| {
        const info = Diagnostics.of(&prompt_diag, e);
        runtime.endSteer(id);
        runtime.abandonTurn(id, info);
        return errors.failWith(diag, info);
    };
    if (!eql(disposition, "started")) runtime.endSteer(id);
    if (eql(disposition, "started")) return;
    if (eql(disposition, "handled")) return runtime.finishTurn(id, .{ .stop_reason = "handled" });
    var join_diag: Diagnostics = .{};
    runtime.joinTurn(id, current.slice(), &join_diag) catch |e| runtime.abandonTurn(id, Diagnostics.of(&join_diag, e));
}

/// Renders input for the prompt command. Images are refused when the
/// current model does not accept them.
fn promptPayload(pi: *PiSession, a: Allocator, in: types.Input, diag: ?*Diagnostics) Error!Prompt {
    const rendered = try renderPrompt(pi.env(), a, in, diag);
    if (rendered.images.len == 0) return rendered;
    pi.lock();
    const images = pi.model_images;
    pi.unlock();
    if (images == false) {
        var arena: std.heap.ArenaAllocator = .init(pi.gpa);
        defer arena.deinit();
        const info = try pi.rt().sessionInfo(arena.allocator());
        return errors.fail(diag, .unsupported, "pi: image input for model {s} is not supported", .{info.model});
    }
    return rendered;
}

pub const BuiltinKind = enum { compact, autocompact };

/// Input "/compact" or "/autocompact", which Pi runs only in its
/// terminal UI, unless an extension defines the name.
pub fn builtinCommand(pi: *PiSession, a: Allocator, in: types.Input) Error!?struct { kind: BuiltinKind, args: []const u8 } {
    for (try in.allParts(a)) |part| if (part.type != .text) return null;
    const slash = try slashCommand(a, in) orelse return null;
    const kind = std.meta.stringToEnum(BuiltinKind, slash.name) orelse return null;
    const info = try pi.rt().sessionInfo(a);
    for (info.commands) |c| if (eql(c.name, slash.name) and !eql(c.scope, "builtin")) return null;
    return .{ .kind = kind, .args = std.mem.trim(u8, slash.args, " \t\r\n") };
}

/// Whether input runs an extension command, which Pi runs with the rest
/// of the prompt as its arguments.
pub fn extensionCommand(pi: *PiSession, a: Allocator, in: types.Input) Error!bool {
    const slash = try slashCommand(a, in) orelse return false;
    const info = try pi.rt().sessionInfo(a);
    for (info.commands) |c| if (eql(c.name, slash.name) and c.kind == .extension) return true;
    return false;
}

pub const Image = struct { type: []const u8 = "image", data: []const u8, mimeType: []const u8 };

pub const Prompt = struct { message: []const u8, images: []const Image = &.{} };

/// Splits input "/name args" into its name and arguments.
pub fn slashCommand(a: Allocator, in: types.Input) Allocator.Error!?struct { name: []const u8, args: []const u8 } {
    const text = std.mem.trim(u8, try in.plainText(a), " \t\r\n");
    if (!std.mem.startsWith(u8, text, "/")) return null;
    const rest = text[1..];
    const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return .{ .name = rest, .args = "" };
    return .{ .name = rest[0..space], .args = rest[space + 1 ..] };
}

/// Renders input as the prompt text and images. Pi expands a skill only
/// when the prompt starts with "/skill:name", so the first skill part leads
/// and the rest of the input becomes its arguments, in which further skill
/// parts are mentioned by their "/skill:name" for the model to read.
pub fn renderPrompt(env: agent.Env, a: Allocator, in: types.Input, diag: ?*Diagnostics) Error!Prompt {
    const parts = try in.allParts(a);
    var images: std.ArrayList(Image) = .empty;
    for (parts) |part| {
        if (part.type != .image) continue;
        if (part.url.len > 0) return errors.unsupported(diag, name, "image URLs");
        var read_diag: Diagnostics = .{};
        const image = kit.readPart(env, a, part, &read_diag) catch |e|
            return errors.fail(diag, .invalid_params, "pi: image {s}: {s}", .{ part.path, Diagnostics.of(&read_diag, e).message });
        try images.append(a, .{ .data = image.data, .mimeType = image.media_type });
    }
    var message: []const u8 = undefined;
    const skill = for (parts, 0..) |part, i| {
        if (part.type == .skill) break i;
    } else null;
    if (skill) |i| {
        var rest: std.ArrayList(types.Part) = .empty;
        for (parts, 0..) |part, j| {
            if (j == i) continue;
            // plainText would render a skill as "/name".
            try rest.append(a, if (part.type == .skill) .{ .text = try skillCommand(a, part.name) } else part);
        }
        const lead = try skillCommand(a, parts[i].name);
        const args = try (types.Input{ .parts = rest.items }).plainText(a);
        message = if (args.len > 0) try std.fmt.allocPrint(a, "{s} {s}", .{ lead, args }) else lead;
    } else message = try in.plainText(a);
    if (message.len == 0 and images.items.len == 0) return errors.fail(diag, .invalid_params, "pi: input has no content", .{});
    return .{ .message = message, .images = try images.toOwnedSlice(a) };
}

/// Aborts the running turn if it is `want`, or any running turn when
/// `want` is empty. It first clears Pi's queued steering and follow-up
/// messages, which Pi would otherwise run after the abort.
pub fn interruptTurn(pi: *PiSession, want: []const u8, diag: ?*Diagnostics) Error!void {
    var arena: std.heap.ArenaAllocator = .init(pi.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const runtime = pi.rt();
    // The record marks the turn interrupted when it settles.
    const current, const starting = runtime.requestInterrupt(want);
    if (current.isEmpty()) return;
    if (starting and !runtime.isLocal(current.slice())) {
        // Before the "started" reply Pi may compact, and an abort stops
        // that compaction; otherwise Pi ignores it. Either way the
        // record stays pending, and prompt sends the abort again once Pi
        // reports the run started.
        if (pi.compacting.load(.acquire)) _ = try pi.commandTimeout(a, "abort", .{}, kit.interrupt_ack_timeout_ms, diag);
        return;
    }
    // Pi's abort waits for the run to stop, and a tool call waiting on a
    // bridge answer cannot stop until it gets one.
    for (try runtime.pendingRequests(a)) |event| switch (event.payload) {
        .permission_request => |request| answerInterrupted(pi, request.id, .{ .permission = .{ .decision = .deny, .message = "The turn was interrupted." } }),
        .user_input_request => |request| answerInterrupted(pi, request.id, .{ .user_input = .{ .cancelled = true } }),
        else => {},
    };
    // The queue clear and the abort share one bound.
    const deadline = Io.Clock.awake.now(pi.io).toMilliseconds() + kit.interrupt_ack_timeout_ms;
    var clear_diag: Diagnostics = .{};
    var clear_error: ?types.ErrorInfo = null;
    if (pi.commandTimeout(a, "clear_queue", .{}, kit.interrupt_ack_timeout_ms, &clear_diag)) |cleared| {
        // Steers Pi had queued are gone; their echoes never arrive.
        for (try cleared.get("steering").strings(a)) |text| {
            const echo = try pi.takeEcho(a, text);
            if (!echo.turn_id.isEmpty()) runtime.steerDropped(echo.turn_id.slice());
        }
        pi.clearEchoes();
    } else |e| {
        // Pi does not answer; the interrupt stays requested, as after an
        // abort that timed out.
        if (e == error.Timeout) return errors.failWith(diag, Diagnostics.of(&clear_diag, e));
        const info = Diagnostics.of(&clear_diag, e);
        // Older Pi versions lack the command.
        if (std.mem.indexOf(u8, info.message, "Unknown command") == null) clear_error = try agent.providerkit.clone(types.ErrorInfo, a, info);
    }
    if (!pi.interrupting()[0].eql(current.slice())) {
        // The turn ended while the queue was cleared; an abort now would
        // stop the input that replaced it.
        if (clear_error) |info| return errors.failWith(diag, info);
        return;
    }
    // A refused abort is cleared as its response is read, so a turn end
    // that follows it is not taken as aborted.
    const AbortReply = struct {
        pi: *PiSession,
        id: Id,
        fn onReply(context: *anyopaque, success: bool, _: JsonView) void {
            const reply: *@This() = @ptrCast(@alignCast(context));
            if (!success) reply.pi.rt().clearInterrupt(reply.id.slice());
        }
    };
    var abort_reply: AbortReply = .{ .pi = pi, .id = current };
    const remaining = @max(1, deadline - Io.Clock.awake.now(pi.io).toMilliseconds());
    _ = pi.callOrdered(a, pi.newRequestId(), "abort", .{}, .{ .context = &abort_reply, .function = AbortReply.onReply }, remaining, diag) catch |e| {
        // Past the timeout Pi may still act on the abort.
        if (e != error.Timeout) runtime.clearInterrupt(current.slice());
        return e;
    };
    if (clear_error) |info| return errors.failWith(diag, info);
}

/// Answers a request of a turn being interrupted, so the tool call
/// waiting on it can stop.
fn answerInterrupted(pi: *PiSession, request_id: []const u8, response: types.Response) void {
    var answer_diag: Diagnostics = .{};
    pi.session.respond(request_id, response, &answer_diag) catch |e| switch (e) {
        // Answered or withdrawn meanwhile.
        error.RequestDone => {},
        else => log.err("pi: answering request {s} of an interrupted turn failed: {s}", .{ request_id, Diagnostics.of(&answer_diag, e).message }),
    };
}

pub fn interrupt(session: *Session, turn_id: []const u8, diag: ?*Diagnostics) Error!void {
    return interruptTurn(PiSession.of(session), turn_id, diag);
}

/// "/skill:name" for skill `skill_name`, which may carry the prefix.
fn skillCommand(a: Allocator, skill_name: []const u8) Allocator.Error![]const u8 {
    const prefix: []const u8 = if (std.mem.startsWith(u8, skill_name, "skill:")) "" else "skill:";
    return std.fmt.allocPrint(a, "/{s}{s}", .{ prefix, skill_name });
}

/// How `Runtime.submit` delivers input to Pi.
const Delivery = struct {
    pi: *PiSession,
    a: Allocator,
    /// The input rendered for a steer.
    rendered: Prompt,
    /// The input is a built-in command, which runs as a local turn.
    local: bool,

    pub fn start(delivery: Delivery, id: []const u8, in: types.Input, diag: ?*Diagnostics) Error!void {
        return startTurn(delivery.pi, id, in, diag);
    }

    pub fn steer(delivery: Delivery, id: []const u8, in: types.Input, running: []const u8, diag: ?*Diagnostics) Error!void {
        return steerTurn(delivery.pi, delivery.a, in, id, .of(running), delivery.rendered, diag);
    }

    pub fn interrupt(delivery: Delivery, running: []const u8, diag: ?*Diagnostics) Error!void {
        return interruptTurn(delivery.pi, running, diag);
    }

    /// A built-in command runs without a Pi run to steer, and input with an
    /// output schema needs a run of its own: such input is queued.
    pub fn canSteer(delivery: Delivery, running: []const u8, in: types.Input) bool {
        return !delivery.local and in.output_schema == null and !delivery.pi.rt().isLocal(running);
    }
};

/// Submits input. While Pi works, steer uses Pi's steering queue
/// (delivered before the next model call), interrupt aborts and then runs
/// the input, and queue runs the input as the next turn.
pub fn send(session: *Session, in: types.Input, turn_id: []const u8, diag: ?*Diagnostics) Error!void {
    const pi = PiSession.of(session);
    if (in.provider_options) |options_json| if (options_json.bytes.len > 0 and !eql(options_json.bytes, "null"))
        return errors.fail(diag, .invalid_params, "pi: Input.provider_options is set; pi has no turn options", .{});
    var arena: std.heap.ArenaAllocator = .init(pi.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const is_builtin = try builtinCommand(pi, a, in) != null;
    // A switched-to session may have lost the bridge. Built-in commands run
    // no tools, so only turns that could run tools ungated are refused.
    if (!is_builtin) try pi.checkGate(pi.permissionMode(), diag);
    if (in.service_tier.len > 0) {
        // The bridge applies the tier; see control.applyInputSettings.
        if (pi.token.len == 0) return errors.unsupported(diag, name, "service tiers without the bridge extension");
        if (in.service_tier.len > Id.capacity) return errors.fail(diag, .invalid_params, "pi: service tier is longer than {d} bytes", .{Id.capacity});
    }
    if (in.output_schema) |schema| {
        if (pi.token.len == 0 or pi.opts.no_tools) return errors.unsupported(diag, name, "output schema without the bridge extension or with no_tools");
        if (is_builtin or try extensionCommand(pi, a, in)) return errors.unsupported(diag, name, "output schema for a command");
        _ = try decode.outputSchema(a, schema, diag);
    }
    // Rendered now to refuse bad input at once; start renders it again, and
    // checks images against the input's model once it switched. Built-in
    // commands are never steered, so they need no rendering.
    const rendered: Prompt = if (is_builtin)
        .{ .message = "" }
    else if (in.model.len > 0)
        try renderPrompt(pi.env(), a, in, diag)
    else
        try promptPayload(pi, a, in, diag);
    return pi.rt().submit(turn_id, in, diag, Delivery{ .pi = pi, .a = a, .rendered = rendered, .local = is_builtin });
}

test "the first skill part leads as /skill:name and later ones are mentioned in the text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const env: agent.Env = .{ .io = threaded.io(), .gpa = std.testing.allocator, .environ = .empty };
    const parts = [_]types.Part{ .{ .type = .skill, .name = "review" }, .{ .text = "check the diff" }, .{ .type = .skill, .name = "tests" } };
    const rendered = try renderPrompt(env, arena.allocator(), .{ .parts = &parts }, null);
    try std.testing.expectEqualStrings("/skill:review check the diff\n\n/skill:tests", rendered.message);
}
