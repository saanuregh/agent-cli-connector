//! Ends turns from the CLI's result messages: status, error class, usage,
//! cost, and timing. It runs on the reader task.
const std = @import("std");
const Allocator = std.mem.Allocator;
const agent = @import("agent");
const types = agent.types;
const JsonView = agent.json.JsonView;
const RawJson = agent.json.RawJson;
const kit = agent.providerkit;
const eql = kit.eql;
const firstOf = kit.firstOf;

const decode = @import("decode.zig");
const launch_mod = @import("launch.zig");
const translate = @import("translate.zig");
const Translator = translate.Translator;
const Meta = translate.Meta;

/// Error texts of an exhausted usage allowance and of a service the
/// organization disabled, from the Agent SDK.
const usage_limit_prefixes = [_][]const u8{
    "You've hit your",                              "You've reached your",                  "You're out of usage credits",
    "Your org is out of usage · add funds to continue",
    "Your org is out of usage · contact your admin",
    "Your seat type doesn't include usage credits", "Your seat type doesn't include usage", "Your usage allocation has been disabled by your admin",
    "Your group's usage limit is set to $0",        "Fable 5 requires usage credits",       "You're out of extra usage",
    "Your seat type doesn't include extra usage",
};
const org_policy_prefixes = [_][]const u8{"This service is disabled for your org"};

fn hasAnyPrefix(texts: []const []const u8, prefixes: []const []const u8) bool {
    for (texts) |text_in| {
        const text = std.mem.trim(u8, text_in, " \t\r\n");
        for (prefixes) |prefix| if (std.mem.startsWith(u8, text, prefix)) return true;
    }
    return false;
}

/// Finishes the turns a result message ends.
pub fn handle(translator: *Translator, a: Allocator, message: JsonView, line: []const u8) !void {
    const meta: Meta = .{ .raw = RawJson.of(line) };
    const subtype = message.str("subtype");
    const result_text = message.str("result");
    if (!eql(subtype, "success")) {
        var rejected = std.mem.indexOf(u8, result_text, launch_mod.drops_turn_rejected_text) != null;
        for (message.get("errors").items()) |e| if (e == .string and std.mem.indexOf(u8, e.string, launch_mod.drops_turn_rejected_text) != null) {
            rejected = true;
        };
        if (rejected) {
            // A startup refusal of the resume a rewind asked for; the
            // rewind recovers, and no turn ran.
            translator.drops_turn_rejected.store(true, .release);
            return;
        }
    }
    const total_cost = message.float("total_cost_usd");
    const cost = blk: {
        const lock = translator.lockLookups();
        defer lock.unlock();
        var cost_delta = total_cost - translator.last_cost;
        if (cost_delta < 0) cost_delta = total_cost;
        translator.last_cost = total_cost;
        break :blk cost_delta;
    };
    var usage = decode.usageOf(message.get("usage"));
    usage.cost_usd = cost;
    // modelUsage accumulates every model the session used, subagents
    // included; the active model's entry describes the context.
    const model_usage = message.get("modelUsage");
    const info = try translator.claude.rt().sessionInfo(a);
    const active = firstOf(&.{ translator.main_model, info.model });
    const active_window = model_usage.get(active).int("contextWindow");
    var window = active_window;
    if (window <= 0) if (model_usage.object()) |models| {
        for (models.values()) |v| window = @max(window, JsonView.of(v).int("contextWindow"));
    };
    if (window > 0) translator.claude.rt().setContextWindow(window);
    usage.context_window = if (window > 0) window else translator.claude.rt().contextWindow();
    usage.context_tokens = translator.context_tokens;
    usage.cache_expires_at_ms = translator.cacheExpiresAtMs();
    translator.turn_usage = .{};

    var turn_result: types.TurnResult = .{
        .status = .completed,
        .text = result_text,
        .usage = usage,
        .duration_ms = message.int("duration_ms"),
        .first_token_ms = message.int("ttft_ms"),
        .api_duration_ms = message.int("duration_api_ms"),
        .steps = message.uint32("num_turns"),
        .stop_reason = firstOf(&.{ message.str("stop_reason"), message.str("terminal_reason") }),
        .origin = message.get("origin").str("kind"),
        .raw = RawJson.of(line),
        .structured_output = try message.get("structured_output").raw(a),
    };
    const deferred = message.get("deferred_tool_use");
    if (!deferred.isNull()) {
        try translator.native(a, meta, "deferred_tool_use", .{
            .tool_use_id = deferred.str("id"),
            .tool_name = deferred.str("name"),
            .input = try deferred.get("input").raw(a),
        });
    }
    var ids: std.ArrayList([]const u8) = .empty;
    for (message.get("user_message_uuids").items()) |v| if (v == .string) try ids.append(a, v.string);
    if (ids.items.len == 0 and message.str("user_message_uuid").len > 0) try ids.append(a, message.str("user_message_uuid"));
    var finish: std.ArrayList([]const u8) = .empty;
    for (ids.items) |id| if (translator.claude.rt().hasTurn(id)) try finish.append(a, id);
    if (finish.items.len == 0) {
        if (ids.items.len > 0) {
            // A turn the host did not start, such as an automatic
            // follow-up.
            try finish.append(a, ids.items[ids.items.len - 1]);
        } else {
            try finish.append(a, try translator.currentTurn(a));
        }
    }

    const http_status: i64 = message.int("api_error_status");
    const terminal = message.str("terminal_reason");
    const is_error = message.flag("is_error");
    // The terminal reason is authoritative; an interrupt asked for one
    // of the finished turns covers CLIs that predate it, and only for a
    // turn that did not succeed.
    const interrupting, _ = translator.claude.rt().interrupting();
    const requested = !interrupting.isEmpty() and for (finish.items) |id| {
        if (interrupting.eql(id)) break true;
    } else false;
    const interrupted = std.mem.startsWith(u8, terminal, "aborted") or
        (requested and terminal.len == 0 and (is_error or !eql(subtype, "success")));
    if (interrupted) {
        turn_result.status = .interrupted;
        turn_result.@"error" = .{ .kind = .interrupted, .code = firstOf(&.{ terminal, "interrupted" }), .message = "turn interrupted" };
    } else if (is_error or !eql(subtype, "success") or http_status == 429 or http_status == 529) {
        turn_result.status = .failed;
        var errs: std.ArrayList([]const u8) = .empty;
        for (message.get("errors").items()) |e| if (e == .string and !std.mem.startsWith(u8, e.string, "[ede_diagnostic]")) try errs.append(a, e.string);
        var error_message = result_text;
        if (!eql(subtype, "success") or error_message.len == 0) error_message = try std.mem.join(a, "; ", errs.items);
        const startup_failure = message.str("startup_failure_reason");
        var code = firstOf(&.{ startup_failure, subtype });
        if (eql(subtype, "success")) code = firstOf(&.{ startup_failure, terminal, translator.turn_error, "error" });
        var usage_limit = http_status == 429 or eql(terminal, "blocking_limit") or eql(translator.turn_error, "rate_limit");
        const lower = try std.ascii.allocLowerString(a, try std.fmt.allocPrint(a, "{s} {s}", .{ error_message, translator.turn_error }));
        var retryable = usage_limit or http_status == 529 or http_status == 503 or
            std.mem.indexOf(u8, lower, "overloaded") != null or std.mem.indexOf(u8, lower, "rate limit") != null or
            std.mem.indexOf(u8, lower, "rate_limit") != null;
        const texts = [_][]const u8{ error_message, translator.turn_error_text };
        if (hasAnyPrefix(&texts, &org_policy_prefixes)) {
            // The organization turned the service off; waiting does not
            // help.
            code = "org_policy_limit";
            retryable = false;
            usage_limit = false;
        } else if (hasAnyPrefix(&texts, &usage_limit_prefixes)) {
            code = "usage_limit";
            retryable = true;
            usage_limit = true;
        }
        var data: ?RawJson = null;
        if (try uncheckedTools(a, message.get("permission_denials"))) |tools| {
            // Auto mode refused calls it could not check, rather than judged
            // unsafe; asking the user can let them run.
            code = types.error_code.auto_mode_unchecked;
            error_message = try std.fmt.allocPrint(a, "claude: auto mode could not check {s}", .{tools});
            retryable = false;
            usage_limit = false;
            data = try message.get("permission_denials").raw(a);
        } else if (eql(startup_failure, "config_file_invalid")) {
            data = try message.get("invalid_config_file").raw(a);
        }
        var err: types.ErrorInfo = .{
            .kind = .turn_failed,
            .code = try a.dupe(u8, code),
            .message = error_message,
            .http_status = message.uint32("api_error_status"),
            .retryable = retryable,
            .resets_at_ms = if (usage_limit) translator.limit_resets_at_ms else 0,
            .data = data,
        };
        if (eql(startup_failure, "resume_target_not_found") or std.mem.indexOf(u8, error_message, launch_mod.no_conversation_text) != null) {
            translator.session_missing.store(true, .release);
            err.kind = .session_not_found;
        }
        turn_result.@"error" = err;
    }
    try translate.setString(translator.gpa, &translator.turn_error, "");
    try translate.setString(translator.gpa, &translator.turn_error_text, "");

    try translator.endOpenItems(a, if (turn_result.status == .completed) .completed else .cancelled, true, deferred.str("id"));

    // The turn that started leads; host messages the CLI folded into it
    // join it and end with its outcome.
    const lead_index = for (finish.items, 0..) |id, i| {
        if (translator.started_turns.contains(id)) break i;
    } else 0;
    std.mem.swap([]const u8, &finish.items[0], &finish.items[lead_index]);
    for (finish.items[1..]) |id| {
        if (!translator.started_turns.contains(id)) _ = translator.joinInto(id, finish.items[0]);
    }
    for (finish.items) |id| {
        var finished = turn_result;
        finished.turn_id = id;
        translator.started_turns.remove(translator.gpa, id);
        translator.claude.rt().finishTurn(id, finished);
    }
    if (!translator.claude.rt().busy()) translator.emit(meta, .{ .status_changed = .{ .status = .idle } });
}

/// The tools of the denials auto mode made without a safety check, joined
/// with commas; null when there are none.
fn uncheckedTools(a: Allocator, denials: JsonView) Allocator.Error!?[]const u8 {
    var tools: std.ArrayList([]const u8) = .empty;
    for (denials.items()) |value| {
        const denial = JsonView.of(value);
        if (denial.str("auto_mode_unchecked").len > 0) try tools.append(a, firstOf(&.{ denial.str("tool_name"), "a tool call" }));
    }
    if (tools.items.len == 0) return null;
    return try std.mem.join(a, ", ", tools.items);
}
