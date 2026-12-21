//! The scripted fake ACP agent and the fixture that runs it. One `/bin/sh`
//! script plays any generation, so each test case runs on version 1 and 2.
const std = @import("std");
const agent = @import("agent");
const types = agent.types;
const acp_options = @import("options.zig");

/// The fake agent. Its first argument is the agent it plays: `v1`, `v2`,
/// `dual` (answers the version asked for), or `odd` (version 2 in the v1
/// shape). It logs every line it reads to wire.log and its arguments to
/// argv.log, and answers unknown methods with -32601.
///
/// The helpers hide the generation: `up` sends a session/update, `begin`
/// sends the v2 prompt result and `running` (nothing in v1), `finish`
/// ends the turn the generation's way, `chunk` adds the v2 message ID,
/// and `tool` creates a tool call. A prompt's first word picks the turn:
/// say, think, tool, plan, usage (with the turn's tokens), mode, ext (with
/// both elicitation/complete names), fail, auth, or anything else
/// for an empty turn. Version 1 offers session/load and no session/resume,
/// so resuming replays the history: an old question, then the updates of
/// a say turn and a tool turn. A version 2 session/resume replays the same
/// history when asked to, ending it with replay_complete.
///
/// Files in its directory change what it offers: no_delete drops
/// session/delete, no_http drops HTTP MCP servers, options adds session/options, auth adds the sign-in
/// methods oauth (type agent) and term (type terminal) and auth/status
/// (answering the state in auth_state, default authenticated), loop_cursor
/// makes session/list repeat its second page cursor, busy_on_set makes
/// session/set_config_option report running and idle before its answer, and
/// login_hold leaves authenticate and auth/login unanswered, and
/// early_request makes its first line the request _x/early (ID "early"),
/// sent before it reads initialize.
/// session/list has three sessions on two pages.
///
/// Turns that wait for the client send their request with ID `r<turn>`:
/// ask (permission for command c1 with every option kind), askallow (only
/// allow options), askedit (permission for an edit with a diff), askhost
/// (permission for the host tool `echo` with arguments {"text":"hi"}: v1
/// names it by its title, v2 by `_meta.claudeCode.toolName`, the input
/// and kind coming from the earlier update), stuck
/// (like ask, but ignores answers and session/cancel), withdraw (like ask,
/// then withdraws it with $/cancel_request), elicit and elicurl (a form
/// and a URL elicitation), elicitold and elicitnext (elicit under the older
/// names session/elicitation and _session/elicitation), and xping (the extension request _x/ping). An
/// answer ends the turn, except a `cancelled` outcome, after which the
/// turn waits for session/cancel. session/cancel ends a waiting turn
/// `cancelled`, leaving its tool call open; version 2 first withdraws
/// the request with $/cancel_request. silent waits for session/cancel
/// without a request; deaf too, but answers the first session/cancel with
/// the chunk "still" and ends only on the second; mute ignores every
/// session/cancel.
///
/// Turns that go on after their end: after sends the chunks "late" and
/// " news", aftermode a mode and a usage update, and afterstray a
/// tool_call_update of the unknown call zz. afterdeaf sends "late", then
/// answers the next session/cancel with the chunk "still".
///
/// The turn `client` sends the lines of client.jsonl as they are, such as
/// fs/* and terminal/* requests, and ends when request `r<turn>` in it or
/// in a then_f<n>.jsonl is answered (at once when there is none). An answer to a request `f<n>` sends
/// the lines of then_f<n>.jsonl, so a request can wait for an earlier one.
///
/// Host tools: session/new, session/load, and session/resume append their
/// `mcpServers` param (the rest of the line from it) to servers.log. When
/// it holds a stdio server named `host` with AGENT_CLI_TOOLS and
/// AGENT_CLI_TOOLS_TOKEN in its env, the fake runs that server's command
/// (without its args) as the relay, its standard input and output on the
/// named pipes relay.in and relay.out and its standard error in relay.err,
/// and writes its pid to relay.pid. The turn `hosttool` sends the relay
/// MCP initialize, notifications/initialized, tools/list, and tools/call
/// (tool `echo`, arguments {"text":"hi"}), one at a time, appends each
/// answer line to mcp.log, and ends the turn.
const script =
    \\#!/bin/sh
    \\dir=$(dirname "$0")
    \\printf '%s\n' "$*" >> "$dir/argv.log"
    \\kind=$1
    \\g=1
    \\sid=s1
    \\turn=0
    \\model=fast; effort=low; mode=ask
    \\[ -e "$dir/early_request" ] && printf '%s\n' '{"jsonrpc":"2.0","id":"early","method":"_x/early","params":{}}'
    \\say() { printf '%s\n' "$1"; }
    \\reply() { say '{"jsonrpc":"2.0","id":'"$id"',"result":'"$1"'}'; }
    \\fail() { say '{"jsonrpc":"2.0","id":'"$id"',"error":{"code":'"$1"',"message":"'"$2"'"}}'; }
    \\up() { say '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"'"$sid"'","update":'"$1"'}}'; }
    \\begin() { if [ $g = 2 ]; then reply '{"messageId":"u'"$turn"'"}'; up '{"sessionUpdate":"state_update","state":"running"}'; fi; }
    \\finish() { if [ $g = 1 ]; then reply '{"stopReason":"'"$1"'"'"$2"'}'; else up '{"sessionUpdate":"state_update","state":"idle","stopReason":"'"$1"'"'"$2"'}'; fi; }
    \\chunk() { if [ $g = 1 ]; then up '{"sessionUpdate":"'"$1"'","content":{"type":"text","text":"'"$2"'"}}'; else up '{"sessionUpdate":"'"$1"'","messageId":"'"$3"'","content":{"type":"text","text":"'"$2"'"}}'; fi; }
    \\tool() { if [ $g = 1 ]; then up '{"sessionUpdate":"tool_call",'"$1"'}'; else up '{"sessionUpdate":"tool_call_update",'"$1"'}'; fi; }
    \\opts() {
    \\  o='{"id":"model","configId":"model","name":"Model","category":"model","type":"select","currentValue":"'"$model"'","options":[{"value":"fast","name":"Fast"},{"value":"smart","name":"Smart"}]}'
    \\  o="$o"',{"id":"effort","configId":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":"'"$effort"'","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}'
    \\  [ $g = 2 ] && o="$o"',{"configId":"mode","name":"Mode","category":"mode","type":"select","currentValue":"'"$mode"'","options":[{"value":"ask","name":"Ask"},{"value":"code","name":"Code"}]}'
    \\  printf '[%s]' "$o"
    \\}
    \\setup() {
    \\  r='"configOptions":'"$(opts)"
    \\  [ $g = 1 ] && r="$r"',"modes":{"currentModeId":"'"$mode"'","availableModes":[{"id":"ask","name":"Ask"},{"id":"code","name":"Code"}]}'
    \\  [ -n "$1" ] && r='"sessionId":"'"$1"'",'"$r"
    \\  reply "{$r}"
    \\}
    \\field() { printf '%s' "$l" | sed -n 's/.*"'"$1"'":"\([^"]*\)".*/\1/p'; }
    \\all='[{"optionId":"o1","name":"Allow","kind":"allow_once"},{"optionId":"o2","name":"Always","kind":"allow_always"},{"optionId":"o3","name":"Reject","kind":"reject_once"},{"optionId":"o4","name":"Never","kind":"reject_always"}]'
    \\allow='[{"optionId":"o1","name":"Allow","kind":"allow_once"},{"optionId":"o2","name":"Always","kind":"allow_always"}]'
    \\pid=; pend=; tc=
    \\ask() {
    \\  pid=$id; pend=$2; tc=c1
    \\  begin
    \\  tool '"toolCallId":"c1","title":"Run ls","kind":"execute","status":"pending","rawInput":{"command":"ls -la","cwd":"/w"}'
    \\  if [ $g = 1 ]; then p='"toolCall":{"toolCallId":"c1","title":"Run ls","kind":"execute","rawInput":{"command":"ls -la","cwd":"/w"}}'
    \\  else p='"title":"Run ls","subject":{"type":"command","command":"ls -la","cwd":"/w","toolCallId":"c1"}'; fi
    \\  say '{"jsonrpc":"2.0","id":"r'"$turn"'","method":"session/request_permission","params":{"sessionId":"'"$sid"'",'"$p"',"options":'"$1"'}}'
    \\}
    \\askhost() {
    \\  pid=$id; pend=ask; tc=c3
    \\  begin
    \\  tool '"toolCallId":"c3","title":"Echo text","kind":"other","status":"pending","rawInput":{"text":"hi"}'
    \\  if [ $g = 1 ]; then p='"toolCall":{"toolCallId":"c3","title":"echo","kind":"other","rawInput":{"text":"hi"}}'
    \\  else p='"title":"Allow echo?","subject":{"type":"tool_call","toolCall":{"toolCallId":"c3","_meta":{"claudeCode":{"toolName":"mcp__host__echo"}}}}'; fi
    \\  say '{"jsonrpc":"2.0","id":"r'"$turn"'","method":"session/request_permission","params":{"sessionId":"'"$sid"'",'"$p"',"options":'"$all"'}}'
    \\}
    \\askedit() {
    \\  pid=$id; pend=ask; tc=
    \\  begin
    \\  if [ $g = 1 ]; then p='"toolCall":{"toolCallId":"c2","title":"Edit a.txt","kind":"edit","locations":[{"path":"/w/a.txt"}],"content":[{"type":"diff","path":"/w/a.txt","oldText":"a\n","newText":"b\n"}]}'
    \\  else p='"title":"Edit a.txt","subject":{"type":"tool_call","toolCall":{"toolCallId":"c2","kind":"edit","locations":[{"path":"/w/a.txt"}],"content":[{"type":"diff","changes":[{"operation":"modify","path":"/w/a.txt"}],"patch":{"format":"git_patch","text":"--- a/w/a.txt"}}]}}'; fi
    \\  say '{"jsonrpc":"2.0","id":"r'"$turn"'","method":"session/request_permission","params":{"sessionId":"'"$sid"'",'"$p"',"options":'"$all"'}}'
    \\}
    \\edits() {
    \\  tool '"toolCallId":"c1","title":"Edit a.txt","kind":"edit","status":"in_progress","locations":[{"path":"/w/a.txt"}],"rawInput":{"path":"/w/a.txt"}'
    \\  if [ $g = 1 ]; then d='{"type":"diff","path":"/w/a.txt","oldText":"a\n","newText":"b\n"}'
    \\  else d='{"type":"diff","changes":[{"operation":"modify","path":"/w/a.txt"}],"patch":{"format":"git_patch","text":"--- a/w/a.txt"}}'; fi
    \\  up '{"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed","content":['"$d"'],"rawOutput":{"ok":true}}'
    \\}
    \\history() {
    \\  chunk user_message_chunk "old question" u0
    \\  chunk agent_message_chunk "hi" m1; chunk agent_message_chunk " there" m1
    \\  edits
    \\}
    \\relay=
    \\relay_start() {
    \\  s=$(printf '%s' "$l" | sed -n 's/.*"mcpServers":\(.*\)/\1/p')
    \\  printf '%s\n' "$s" >> "$dir/servers.log"
    \\  cmd=$(printf '%s' "$s" | sed -n 's/.*"name":"host","command":"\([^"]*\)".*/\1/p')
    \\  addr=$(printf '%s' "$s" | sed -n 's/.*{"name":"AGENT_CLI_TOOLS","value":"\([^"]*\)"}.*/\1/p')
    \\  tok=$(printf '%s' "$s" | sed -n 's/.*{"name":"AGENT_CLI_TOOLS_TOKEN","value":"\([^"]*\)"}.*/\1/p')
    \\  [ -n "$cmd" ] && [ -n "$addr" ] && [ -n "$tok" ] || return 0
    \\  rm -f "$dir/relay.in" "$dir/relay.out"
    \\  mkfifo "$dir/relay.in" "$dir/relay.out"
    \\  AGENT_CLI_TOOLS=$addr AGENT_CLI_TOOLS_TOKEN=$tok "$cmd" < "$dir/relay.in" > "$dir/relay.out" 2>> "$dir/relay.err" &
    \\  printf '%s\n' $! > "$dir/relay.pid"
    \\  exec 3> "$dir/relay.in" 4< "$dir/relay.out"
    \\  relay=1
    \\}
    \\hosttool() {
    \\  [ -n "$relay" ] || return 0
    \\  for m in '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"fake","version":"1"}}}' \
    \\    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    \\    '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
    \\    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}'; do
    \\    printf '%s\n' "$m" >&3
    \\    case "$m" in *'"id":'*) IFS= read -r ans <&4 && printf '%s\n' "$ans" >> "$dir/mcp.log";; esac
    \\  done
    \\}
    \\withdraw() { say '{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":"r'"$turn"'"}}'; }
    \\answered() {
    \\  [ -z "$pid" ] && return
    \\  case "$pend" in
    \\    stuck) return;;
    \\    withdraw) ;;
    \\    *) case "$l" in *'"outcome":"cancelled"'*) return;; esac;;
    \\  esac
    \\  [ -n "$tc" ] && up '{"sessionUpdate":"tool_call_update","toolCallId":"'"$tc"'","status":"completed"}'
    \\  id=$pid; finish end_turn; pid=; pend=
    \\}
    \\cancelled() {
    \\  if [ "$pend" = afterdeaf ]; then pend=; chunk agent_message_chunk "still" "x$turn"; return; fi
    \\  [ -z "$pid" ] && return
    \\  [ "$pend" = stuck ] && return
    \\  if [ "$pend" = deaf ] && [ -z "$heard" ]; then heard=1; chunk agent_message_chunk "still" "m$turn"; return; fi
    \\  [ $g = 2 ] && withdraw
    \\  id=$pid; finish cancelled; pid=; pend=
    \\}
    \\while IFS= read -r l; do
    \\  printf '%s\n' "$l" >> "$dir/wire.log"
    \\  id=$(printf '%s' "$l" | sed -n 's/^{"jsonrpc":"2.0","id":\([0-9]*\),"method".*/\1/p')
    \\  method=$(printf '%s' "$l" | sed -n 's/^{"jsonrpc":"2.0","id":[0-9]*,"method":"\([^"]*\)".*/\1/p')
    \\  case "$l" in
    \\    *'"method":"session/cancel"'*) cancelled; continue;;
    \\    '{"jsonrpc":"2.0","id":"r'*) answered; continue;;
    \\    '{"jsonrpc":"2.0","id":"f'*)
    \\      n=$(printf '%s' "$l" | sed -n 's/^{"jsonrpc":"2.0","id":"\(f[0-9]*\)".*/\1/p')
    \\      [ -f "$dir/then_$n.jsonl" ] && while IFS= read -r c; do say "$c"; done < "$dir/then_$n.jsonl"
    \\      continue;;
    \\  esac
    \\  [ -z "$id" ] && continue
    \\  case "$method" in
    \\    initialize)
    \\      want=$(printf '%s' "$l" | sed -n 's/.*"params":{"protocolVersion":\([0-9]*\).*/\1/p')
    \\      case "$kind" in v2) g=2;; dual) g=$want;; *) g=1;; esac
    \\      if [ $g = 2 ] && [ "$want" -lt 2 ]; then fail -32022 "Unsupported protocol version"; continue; fi
    \\      del='"delete":{},'; [ -e "$dir/no_delete" ] && del=
    \\      [ -e "$dir/options" ] && del="$del"'"options":{},'
    \\      http1='"http":true'; http2=',"http":{}'; [ -e "$dir/no_http" ] && http1= && http2=
    \\      methods='[]'; auth=
    \\      if [ -e "$dir/auth" ]; then
    \\        methods='[{"id":"oauth","name":"Sign in"},{"id":"term","name":"Terminal","type":"terminal","args":["login"]}]'
    \\        auth='"auth":{"status":{},"logout":{}},'
    \\        [ $g = 2 ] && methods=$(printf '%s' "$methods" | sed 's/"id":/"methodId":/g')
    \\      fi
    \\      if [ $g = 1 ]; then
    \\        v=1; [ "$kind" = odd ] && v=2
    \\        reply '{"protocolVersion":'"$v"',"agentInfo":{"name":"fake","version":"1.0"},"agentCapabilities":{'"$auth"'"loadSession":true,"promptCapabilities":{"image":true},"mcpCapabilities":{'"$http1"'},"sessionCapabilities":{'"$del"'"list":{},"close":{},"title":{}}},"authMethods":'"$methods"'}'
    \\      else
    \\        reply '{"protocolVersion":2,"info":{"name":"fake","version":"2.0"},"capabilities":{'"$auth"'"session":{'"$del"'"prompt":{"image":{}},"mcp":{"stdio":{}'"$http2"'},"title":{}}},"authMethods":'"$methods"'}'
    \\      fi;;
    \\    session/new) sid=s1; relay_start; setup s1;;
    \\    session/load) sid=$(field sessionId); relay_start; history; setup;;
    \\    session/resume)
    \\      sid=$(field sessionId); relay_start
    \\      case "$l" in *'"replayFrom"'*) history; up '{"sessionUpdate":"replay_complete"}';; esac
    \\      setup;;
    \\    session/options) reply '{"configOptions":'"$(opts)"'}';;
    \\    session/list)
    \\      case "$(field cursor)" in
    \\        p2) next=; [ -e "$dir/loop_cursor" ] && next=',"nextCursor":"p2"'
    \\          reply '{"sessions":[{"sessionId":"h3","cwd":"'"$dir"'","title":"Parser tests","updatedAt":"2026-01-01T00:00:00Z"}]'"$next"'}';;
    \\        *) reply '{"sessions":[{"sessionId":"h1","cwd":"'"$dir"'","title":"Fix the parser","updatedAt":"2026-01-03T00:00:00Z"},{"sessionId":"h2","cwd":"/elsewhere","title":"Write docs"}],"nextCursor":"p2"}';;
    \\      esac;;
    \\    authenticate|auth/login) [ -e "$dir/login_hold" ] && continue; reply '{}';;
    \\    logout|auth/logout) reply '{}';;
    \\    auth/status) reply '{"state":"'"$(cat "$dir/auth_state" 2>/dev/null || echo authenticated)"'"}';;
    \\    session/set_config_option)
    \\      v=$(field value)
    \\      case "$(field configId)" in model) model=$v;; effort) effort=$v;; mode) mode=$v;; esac
    \\      [ -e "$dir/busy_on_set" ] && { up '{"sessionUpdate":"state_update","state":"running"}'; up '{"sessionUpdate":"state_update","state":"idle","stopReason":"end_turn"}'; }
    \\      reply '{"configOptions":'"$(opts)"'}';;
    \\    session/set_mode) mode=$(field modeId); reply '{}';;
    \\    session/set_title|session/delete|session/close) reply '{}';;
    \\    _vendor/echo) reply '{"echo":true}';;
    \\    session/prompt)
    \\      turn=$((turn+1))
    \\      w=$(printf '%s' "$l" | sed -n 's/.*"prompt":\[{"type":"text","text":"\([a-z]*\).*/\1/p')
    \\      case "$w" in
    \\        say) begin; chunk agent_message_chunk "hi" "m$turn"; chunk agent_message_chunk " there" "m$turn"; finish end_turn;;
    \\        think) begin; chunk agent_thought_chunk "hmm" "t$turn"; chunk agent_message_chunk "done" "m$turn"; finish end_turn;;
    \\        tool)
    \\          begin; edits; finish end_turn;;
    \\        plan)
    \\          begin
    \\          e='"entries":[{"content":"read","priority":"high","status":"completed"},{"content":"write","priority":"low","status":"in_progress"}]'
    \\          if [ $g = 1 ]; then up '{"sessionUpdate":"plan",'"$e"'}'; else up '{"sessionUpdate":"plan_update","plan":{"type":"items","planId":"p1",'"$e"'}}'; fi
    \\          finish end_turn;;
    \\        usage) begin; up '{"sessionUpdate":"usage_update","used":1200,"size":200000,"cost":{"amount":0.5,"currency":"USD"}}'; finish end_turn ',"usage":{"inputTokens":10,"outputTokens":20,"thoughtTokens":5,"cachedReadTokens":3,"cachedWriteTokens":2,"totalTokens":40}';;
    \\        mode)
    \\          begin; mode=code; model=smart
    \\          [ $g = 1 ] && up '{"sessionUpdate":"current_mode_update","currentModeId":"code"}'
    \\          up '{"sessionUpdate":"config_option_update","configOptions":'"$(opts)"'}'
    \\          finish end_turn;;
    \\        ext)
    \\          begin
    \\          up '{"sessionUpdate":"_vendor_thing","x":1}'
    \\          say '{"jsonrpc":"2.0","method":"_vendor/ping","params":{"n":1}}'
    \\          say '{"jsonrpc":"2.0","id":"q1","method":"_vendor/ask","params":{}}'
    \\          say '{"jsonrpc":"2.0","method":"elicitation/complete","params":{"elicitationId":"e1"}}'
    \\          say '{"jsonrpc":"2.0","method":"session/elicitation/complete","params":{"elicitationId":"e2"}}'
    \\          finish end_turn;;
    \\        fail)
    \\          if [ $g = 1 ]; then fail -32603 "model crashed"
    \\          else begin; up '{"sessionUpdate":"state_update","state":"idle","stopReason":"error","error":{"code":-32603,"message":"model crashed"}}'; fi;;
    \\        auth) fail -32000 "sign in first";;
    \\        ask) ask "$all" ask;;
    \\        askallow) ask "$allow" ask;;
    \\        askedit) askedit;;
    \\        askhost) askhost;;
    \\        stuck) ask "$all" stuck;;
    \\        withdraw) ask "$all" withdraw; withdraw;;
    \\        elicit|elicitold|elicitnext)
    \\          pid=$id; pend=elicit; tc=; begin; m=elicitation/create
    \\          [ "$w" = elicitold ] && m=session/elicitation; [ "$w" = elicitnext ] && m=_session/elicitation
    \\          say '{"jsonrpc":"2.0","id":"r'"$turn"'","method":"'"$m"'","params":{"sessionId":"'"$sid"'","mode":"form","message":"Your name?","requestedSchema":{"type":"object","title":"Profile","properties":{"name":{"type":"string"}},"required":["name"]}}}';;
    \\        elicurl)
    \\          pid=$id; pend=elicit; tc=; begin
    \\          say '{"jsonrpc":"2.0","id":"r'"$turn"'","method":"elicitation/create","params":{"sessionId":"'"$sid"'","mode":"url","message":"Sign in","elicitationId":"e1","url":"https://example.com/auth"}}';;
    \\        client)
    \\          pid=$id; pend=client; tc=; begin
    \\          while IFS= read -r c; do say "$c"; done < "$dir/client.jsonl"
    \\          cat "$dir/client.jsonl" "$dir"/then_f*.jsonl 2>/dev/null | grep -q '"id":"r'"$turn"'"' || { finish end_turn; pid=; pend=; };;
    \\        hosttool) begin; hosttool; finish end_turn;;
    \\        silent) pid=$id; pend=silent; tc=; begin;;
    \\        deaf) pid=$id; pend=deaf; tc=; heard=; begin;;
    \\        mute) pid=$id; pend=stuck; tc=; begin;;
    \\        after) finish end_turn; chunk agent_message_chunk "late" "x$turn"; chunk agent_message_chunk " news" "x$turn";;
    \\        aftermode) finish end_turn; up '{"sessionUpdate":"current_mode_update","currentModeId":"code"}'; up '{"sessionUpdate":"usage_update","used":5,"size":100}';;
    \\        afterdeaf) finish end_turn; pend=afterdeaf; chunk agent_message_chunk "late" "x$turn";;
    \\        afterstray) finish end_turn; up '{"sessionUpdate":"tool_call_update","toolCallId":"zz","status":"completed"}';;
    \\        xping) pid=$id; pend=x; tc=; begin; say '{"jsonrpc":"2.0","id":"r'"$turn"'","method":"_x/ping","params":{"n":1}}';;
    \\        *) begin; finish end_turn;;
    \\      esac;;
    \\    *) fail -32601 "Method not found";;
    \\  esac
    \\done
;

/// Logs its arguments without the first, which it drops, then runs the
/// rest.
const wrapper =
    \\#!/bin/sh
    \\printf 'wrapped %s\n' "$*" >> "$(dirname "$0")/argv.log"
    \\shift
    \\exec "$@"
;

pub const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

/// The generations every session test runs under.
pub const generations = [_]Generation{ .v1, .v2 };
pub const Generation = enum { v1, v2 };

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: agent.Env,
    path: []const u8,
    wrapper_path: []const u8,
    dir: []const u8,

    pub fn init() !Fixture {
        const io = std.testing.io;
        var fixture: Fixture = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(std.testing.allocator),
            .env = .{ .io = io, .gpa = std.testing.allocator, .environ = std.testing.environ },
            .path = "",
            .wrapper_path = "",
            .dir = "",
        };
        errdefer fixture.deinit();
        const a = fixture.arena.allocator();
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "agent.sh", .data = script, .flags = .{ .permissions = .executable_file } });
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "wrap.sh", .data = wrapper, .flags = .{ .permissions = .executable_file } });
        fixture.path = try fixture.tmp.dir.realPathFileAlloc(io, "agent.sh", a);
        fixture.wrapper_path = try fixture.tmp.dir.realPathFileAlloc(io, "wrap.sh", a);
        fixture.dir = std.fs.path.dirname(fixture.path).?;
        return fixture;
    }

    pub fn deinit(fixture: *Fixture) void {
        fixture.arena.deinit();
        fixture.tmp.cleanup();
    }

    /// Provider options that run the fake as agent `kind` (v1, v2, dual,
    /// or odd), asking for `max_version`.
    pub fn optionsFor(fixture: *Fixture, kind: []const u8, max_version: u16) acp_options.Options {
        const command = fixture.arena.allocator().dupe([]const u8, &.{ fixture.path, kind }) catch @panic("out of memory");
        return .{ .command = command, .max_protocol_version = max_version };
    }

    /// Provider options for generation `gen`.
    pub fn options(fixture: *Fixture, gen: Generation) acp_options.Options {
        return switch (gen) {
            .v1 => fixture.optionsFor("v1", 1),
            .v2 => fixture.optionsFor("v2", 2),
        };
    }

    /// Creates an empty file in the script's directory.
    pub fn touch(fixture: *Fixture, name: []const u8) !void {
        try fixture.write(name, "");
    }

    /// Writes `data` to the file `name` in the script's directory.
    pub fn write(fixture: *Fixture, name: []const u8, data: []const u8) !void {
        try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
    }

    /// The lines the script logged to `name`.
    pub fn log(fixture: *Fixture, name: []const u8) ![]const u8 {
        return fixture.tmp.dir.readFileAlloc(std.testing.io, name, fixture.arena.allocator(), .limited(1 << 20));
    }

    /// The logged lines holding `needle`.
    pub fn linesWith(fixture: *Fixture, name: []const u8, needle: []const u8) ![]const []const u8 {
        const a = fixture.arena.allocator();
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, fixture.log(name) catch "", '\n');
        while (lines.next()) |line| if (std.mem.indexOf(u8, line, needle) != null) try out.append(a, line);
        return out.items;
    }

    /// Waits up to the test timeout until a logged line holds `needle`.
    pub fn waitForLine(fixture: *Fixture, name: []const u8, needle: []const u8) ![]const u8 {
        return fixture.waitForLineCount(name, needle, 1);
    }

    /// Waits until `times` logged lines hold `needle`; returns the last of them.
    pub fn waitForLineCount(fixture: *Fixture, name: []const u8, needle: []const u8, times: usize) ![]const u8 {
        for (0..200) |_| {
            const lines = try fixture.linesWith(name, needle);
            if (lines.len >= times) return lines[times - 1];
            std.testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return error.TestExpectedLine;
    }

    /// Reads the session's events until a `turn_completed`, copied into the
    /// fixture's arena.
    pub fn turnEvents(fixture: *Fixture, session: *agent.Session) ![]const types.Event {
        const a = fixture.arena.allocator();
        var out: std.ArrayList(types.Event) = .empty;
        while (true) {
            const owned = try session.nextEvent(timeout);
            defer owned.destroy();
            try out.append(a, try agent.providerkit.clone(types.Event, a, owned.event));
            if (owned.event.kind() == .turn_completed) return out.items;
        }
    }

    /// Reads the session's events that are already queued.
    pub fn queuedEvents(fixture: *Fixture, session: *agent.Session) ![]const types.Event {
        const a = fixture.arena.allocator();
        var out: std.ArrayList(types.Event) = .empty;
        const short: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } };
        while (session.nextEvent(short)) |owned| {
            defer owned.destroy();
            try out.append(a, try agent.providerkit.clone(types.Event, a, owned.event));
        } else |_| {}
        return out.items;
    }
};

/// The first event of kind `tag` whose item has ID `item_id` (any when
/// empty), or null.
pub fn find(events: []const types.Event, tag: std.meta.Tag(types.Event.Payload), item_id: []const u8) ?types.Event {
    for (events) |ev| {
        if (ev.kind() != tag) continue;
        if (item_id.len == 0) return ev;
        const item = switch (ev.payload) {
            .item_started => |c| c.item,
            .item_updated => |c| c.item,
            .item_completed => |c| c.item,
            else => return ev,
        };
        if (std.mem.eql(u8, item.id, item_id)) return ev;
    }
    return null;
}

/// How many events are of kind `tag`.
pub fn count(events: []const types.Event, tag: std.meta.Tag(types.Event.Payload)) usize {
    var n: usize = 0;
    for (events) |ev| {
        if (ev.kind() == tag) n += 1;
    }
    return n;
}

pub fn skipOnWindows() !void {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
}

/// The test relay's absolute path. The build gives it relative to the
/// build root when the Zig cache is inside it, as in CI, and version 2
/// refuses a relative command with a directory part.
pub fn relayPath(io: std.Io, a: std.mem.Allocator) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, @import("build_options").tool_relay_path, a);
}

/// A session of the fake agent for `gen`, started with `opts`.
pub fn startSession(f: *Fixture, gen: Generation, opts: agent.StartOptions) !struct { agent.Provider, *agent.Session } {
    const provider = try @import("root.zig").create(f.env, f.options(gen));
    errdefer provider.deinit();
    const session = try provider.start(opts, null);
    return .{ provider, session };
}

/// Fails, printing both, when `haystack` lacks `needle`.
pub fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\"{s}\" not in \"{s}\"\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}
