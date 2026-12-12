// Bridge extension loaded by the pi provider. It serves host-defined
// tools, gates tool calls through the host's permission flow, registers
// MCP servers, and applies the service tier. It talks to the host through
// the RPC extension UI channel: an input dialog whose title is a
// per-session token carries one JSON request, and the host answers with
// one JSON value.
//
// Configuration comes from the AGENT_CLI_BRIDGE environment variable:
// {"token": string, "tools": [{name, description, parameters, readOnly,
// outputSchema}], "mcpServers": {name: config}, "serviceTier": string}
//
// Messages that need no answer travel as status updates whose key starts
// with the token: "<token>:event" forwards subagent and workflow events,
// "<token>:subagents" reports that pi-subagents answers its RPC channels,
// "<token>:tools" reports the active tools, and "<token>:control" answers
// the control command. Each user message's session entry is a request,
// {kind: "user", entryId, timestamp}: the host answers {turnId} with the
// turn ID its input carried, and a non-empty one is stored in an
// "agent-cli-turn" entry {entryId, turnId}, which session history reads.
// The host runs the control command by sending the prompt "/agent-cli-control <JSON>"; Pi
// runs extension commands at once, even during a run, and records no turn
// for them. Its actions are "rewind", "service_tier", and "stop_subagent".
//
// A prompt that needs an answer matching a JSON Schema ends with the line
// "<token>:output:<base64url JSON {schema}>". The input handler strips it
// before Pi records the prompt, and the run gets the structured_output
// tool, whose parameters are the schema, so Pi validates the answer and
// returns validation errors to the model.

export default function (pi: any) {
	// Pi loads extensions again whenever it replaces the session (new,
	// switch, fork, clone), so the configuration is kept for the process:
	// without it a reloaded bridge would drop the gate and host tools.
	const key = Symbol.for("agent-cli-connector.bridge");
	const store: any = globalThis;
	store[key] ??= JSON.parse(process.env.AGENT_CLI_BRIDGE ?? "{}");
	const config = store[key];
	// The configuration carries a token and MCP credentials; keep them out
	// of the environment that tools and MCP servers inherit.
	delete process.env.AGENT_CLI_BRIDGE;
	const token: string = config.token ?? "";
	if (!token) return;

	async function ask(ctx: any, request: unknown): Promise<any> {
		const raw = await ctx.ui.input(token, JSON.stringify(request));
		if (raw === undefined || raw === null || raw === "") {
			throw new Error("the host did not answer");
		}
		return JSON.parse(raw);
	}

	for (const tool of config.tools ?? []) {
		pi.registerTool({
			name: tool.name,
			label: tool.name,
			description: tool.description ?? "",
			parameters: tool.parameters ?? { type: "object", properties: {} },
			// Pi versions without output schemas ignore the field.
			outputSchema: tool.outputSchema ?? undefined,
			annotations: tool.readOnly ? { readOnlyHint: true } : undefined,
			async execute(toolCallId: string, params: unknown, _signal: unknown, _onUpdate: unknown, ctx: any) {
				const answer = await ask(ctx, { kind: "tool", name: tool.name, id: toolCallId, arguments: params });
				const result: any = { content: answer.content ?? [], details: answer.structured ?? undefined };
				// Pi passes structuredContent to scripts, such as codemode's,
				// only for tools that declare an output schema.
				if (tool.outputSchema && answer.structured != null) result.structuredContent = answer.structured;
				if (answer.isError) result.isError = true;
				return result;
			},
		});
	}

	pi.on("tool_call", async (event: any, ctx: any) => {
		uiCtx = ctx;
		// The answer the host asked for needs no permission.
		if (event.toolName === outputTool && output) return undefined;
		const tool = pi.getAllTools?.().find((t: any) => t.name === event.toolName);
		const answer = await ask(ctx, {
			kind: "permission",
			toolName: event.toolName,
			toolCallId: event.toolCallId,
			input: event.input,
			// tool_search and codemode only reach other tools, whose calls
			// pass this gate themselves.
			readOnly:
				tool?.annotations?.readOnlyHint === true ||
				tool?.sourceInfo?.path === "builtin:tool-search" ||
				tool?.sourceInfo?.path === "builtin:codemode",
			source: tool?.sourceInfo?.path,
		});
		if (!answer.allow) {
			return { block: true, reason: answer.reason || `${event.toolName} was not allowed` };
		}
		if (answer.input && typeof event.input === "object" && event.input !== null) {
			for (const key of Object.keys(event.input)) delete event.input[key];
			Object.assign(event.input, answer.input);
		}
		return undefined;
	});

	const mcpErrors: string[] = [];
	for (const [name, server] of Object.entries(config.mcpServers ?? {})) {
		try {
			if (typeof pi.registerMcpServer !== "function") throw new Error("this Pi version cannot register MCP servers");
			pi.registerMcpServer(name, server);
		} catch (err) {
			mcpErrors.push(`MCP server ${name}: ${err instanceof Error ? err.message : String(err)}`);
		}
	}

	// Pi assigns a message's entry ID after the message_end handlers run,
	// and persists the same message object, so the entry is found by
	// identity at the next event. Extension handlers run before Pi prints
	// an event, so the report reaches the host before that event.
	const submitted: any[] = [];
	async function reportUserEntries(ctx: any) {
		if (submitted.length === 0) return;
		const entries: any[] = ctx.sessionManager?.getEntries?.() ?? [];
		for (let i = 0; i < submitted.length; i++) {
			const message = submitted[i];
			let entry: any;
			for (let j = entries.length - 1; j >= 0 && !entry; j--) {
				if (entries[j]?.type === "message" && entries[j].message === message) entry = entries[j];
			}
			if (!entry) continue;
			submitted.splice(i--, 1);
			try {
				const answer = await ask(ctx, { kind: "user", entryId: entry.id, timestamp: message.timestamp });
				if (typeof answer?.turnId === "string" && answer.turnId) {
					pi.appendEntry("agent-cli-turn", { entryId: entry.id, turnId: answer.turnId });
				}
			} catch (err) {
				ctx.ui?.notify?.(`agent-cli-connector: turn ID not stored: ${err instanceof Error ? err.message : String(err)}`, "error");
			}
		}
	}
	pi.on("message_end", async (event: any, _ctx: any) => {
		if (event?.message?.role === "user") submitted.push(event.message);
		return undefined;
	});
	pi.on("message_start", async (_event: unknown, ctx: any) => reportUserEntries(ctx));
	pi.on("turn_end", async (_event: unknown, ctx: any) => reportUserEntries(ctx));
	pi.on("agent_end", async (_event: unknown, ctx: any) => {
		await reportUserEntries(ctx);
		submitted.length = 0;
	});

	// Requests on the extension event bus, such as pi-subagents' RPC
	// channels, answer on "<channel>:reply:<requestId>".
	function busRequest(channel: string, params: object, timeoutMs: number): Promise<any> {
		const requestId = globalThis.crypto.randomUUID();
		return new Promise((resolve) => {
			let unsubscribe: (() => void) | undefined;
			const timer = setTimeout(() => {
				unsubscribe?.();
				resolve({ success: false, error: `no answer on ${channel} within ${timeoutMs} ms` });
			}, timeoutMs);
			unsubscribe = pi.events?.on?.(`${channel}:reply:${requestId}`, (reply: any) => {
				clearTimeout(timer);
				unsubscribe?.();
				resolve(reply ?? { success: false, error: "empty reply" });
			});
			pi.events?.emit?.(channel, { requestId, ...params });
		});
	}

	// The host's control command. Rewind moves the session leaf to before
	// the target user message, then appends an entry so that reopening the
	// session keeps the new branch, since Pi reopens a session at its last
	// entry.
	pi.registerCommand?.("agent-cli-control", {
		description: "Internal command of the agent-cli-connector host",
		handler: async (args: string, ctx: any) => {
			let request: any;
			try {
				request = JSON.parse(args.trim());
			} catch {
				return;
			}
			if (request?.token !== token) return;
			const report = (result: unknown) =>
				ctx.ui?.setStatus?.(`${token}:control`, JSON.stringify({ nonce: request.nonce, ...(result as object) }));
			try {
				switch (request.action) {
					case "rewind": {
						const result = await ctx.navigateTree(request.targetId, { summarize: false });
						if (result?.cancelled) {
							report({ ok: false, cancelled: true });
							return;
						}
						pi.appendEntry("agent-cli-rewind", { targetId: request.targetId });
						report({ ok: true });
						return;
					}
					case "service_tier":
						config.serviceTier = request.tier || undefined;
						report({ ok: true });
						return;
					case "stop_subagent": {
						// pi-subagents waits up to 5 s for the agent to settle.
						const reply = await busRequest("subagents:rpc:stop", { agentId: request.agentId }, 10_000);
						report(reply.success ? { ok: true } : { ok: false, error: String(reply.error ?? "stop failed") });
						return;
					}
					default:
						report({ ok: false, error: `unknown action ${request.action}` });
				}
			} catch (err) {
				report({ ok: false, error: err instanceof Error ? err.message : String(err) });
			}
		},
	});

	// Pi has no service tier setting; the tier goes into each provider
	// request when the model offers it. Anthropic's fast mode is the
	// "speed" field there, since its "service_tier" means Priority Tier.
	pi.on("before_provider_request", (event: any, ctx: any) => {
		const tier: string | undefined = config.serviceTier;
		const payload = event?.payload;
		if (!tier || typeof payload !== "object" || payload === null || Array.isArray(payload)) return undefined;
		const tiers = ctx?.model?.serviceTiers;
		const offered = Array.isArray(tiers) && tiers.some((t: any) => (typeof t === "string" ? t : t?.id) === tier);
		if (tier === "fast" && ctx?.model?.api === "anthropic-messages") {
			if (offered || tiers == null) return { ...payload, speed: "fast" };
			return undefined;
		}
		if (offered) return { ...payload, service_tier: tier };
		return undefined;
	});

	const outputTool = "structured_output";
	const outputMarker = `\n${token}:output:`;
	let pendingOutput: any;
	let output: { schema: any; done: boolean; nudges: number } | undefined;
	function registerOutputTool(schema?: any) {
		pi.registerTool({
			name: outputTool,
			label: "Structured output",
			description:
				"Returns your final answer as structured data. Call it exactly once, as your last action, with the complete answer as its arguments.",
			parameters: schema ?? { type: "object", properties: {} },
			// Tools cannot be unregistered; a hidden tool is unreachable.
			exposure: schema ? "direct" : "hidden",
			async execute(_toolCallId: string, params: unknown) {
				if (output) output.done = true;
				return { content: [{ type: "text", text: "Structured output recorded." }], details: params, terminate: true };
			},
		});
	}
	// Registered hidden so that resumed sessions know the tool.
	registerOutputTool();
	pi.on("input", async (event: any) => {
		const text: string = event?.text ?? "";
		const i = text.lastIndexOf(outputMarker);
		if (i < 0) {
			// A new prompt without a schema; steering joins the current run.
			if (!event?.streamingBehavior) pendingOutput = undefined;
			return undefined;
		}
		try {
			pendingOutput = JSON.parse(Buffer.from(text.slice(i + outputMarker.length).trim(), "base64url").toString("utf8"));
		} catch {
			return undefined;
		}
		return { action: "transform", text: text.slice(0, i) };
	});
	// The settle hook is subscribed only during runs that want structured
	// output, because Pi rebuilds the session context for every settle
	// handler.
	let unsubscribeSettle: (() => void) | undefined;
	pi.on("before_agent_start", async (event: any) => {
		if (event?.messageType !== "user" || !pendingOutput) return undefined;
		output = { schema: pendingOutput.schema, done: false, nudges: 0 };
		pendingOutput = undefined;
		registerOutputTool(output.schema);
		unsubscribeSettle?.();
		unsubscribeSettle = pi.on("agent_before_settle", remind);
		event.systemPromptOptions?.promptGuidelines?.push(
			`Finish by calling the ${outputTool} tool exactly once with your final answer as its arguments.`,
		);
		return undefined;
	});
	// A run that ends without the answer gets up to two reminders.
	async function remind(event: any) {
		if (!output || output.done || event?.outcome !== "completed" || output.nudges >= 2) return undefined;
		output.nudges++;
		const reminder = {
			type: "custom_message",
			customType: "agent-cli-output",
			content: `Call the ${outputTool} tool now with your final answer as its arguments.`,
			display: false,
		};
		return { entries: [...(event.entries ?? []), reminder], continue: true };
	}
	// agent_end ends each agent loop, including the one before a reminder;
	// agent_settled ends the run.
	pi.on("agent_settled", async () => {
		if (!output) return undefined;
		unsubscribeSettle?.();
		unsubscribeSettle = undefined;
		output = undefined;
		registerOutputTool();
		return undefined;
	});

	// Forward subagent lifecycle and workflow events that subagent
	// extensions publish on the extension event bus. They travel as status
	// updates keyed by the token, which need no answer.
	let uiCtx: any;
	// Reports that wait for a UI context: pi-subagents announces itself in
	// its session_start handler, which may run before this one.
	const pendingReports: [string, string][] = [];
	function reportStatus(key: string, text: string) {
		if (uiCtx?.ui?.setStatus) uiCtx.ui.setStatus(`${token}:${key}`, text);
		else pendingReports.push([key, text]);
	}
	// The tools the model can call, sent when they change. The output tool
	// is this bridge's way to return structured output, not a tool of the
	// session.
	let reportedTools: string | undefined;
	function reportTools() {
		const active: string[] | undefined = pi.getActiveTools?.();
		if (!Array.isArray(active)) return;
		const text = JSON.stringify(active.filter((name) => name !== outputTool));
		if (text === reportedTools) return;
		reportedTools = text;
		reportStatus("tools", text);
	}
	pi.on("session_start", async (_event: unknown, ctx: any) => {
		uiCtx = ctx;
		for (const message of mcpErrors.splice(0)) ctx.ui?.notify?.(message, "error");
		for (const [key, text] of pendingReports.splice(0)) reportStatus(key, text);
		reportedTools = undefined;
		reportTools();
	});
	pi.on("agent_start", async (_event: unknown, ctx: any) => {
		uiCtx = ctx;
		reportTools();
	});
	for (const name of ["created", "started", "completed", "failed", "steered", "compacted", "workflow_started", "workflow_settled"]) {
		pi.events?.on?.(`subagents:${name}`, (payload: unknown) => reportStatus("event", JSON.stringify({ event: name, payload })));
	}
	// pi-subagents announces its RPC channels once they answer; the stop
	// channel is part of its protocol version 2.
	pi.events?.on?.("subagents:ready", async () => {
		const reply = await busRequest("subagents:rpc:ping", {}, 2_000);
		if (!reply.success || !(reply.data?.version >= 2)) return;
		reportStatus("subagents", JSON.stringify({ version: reply.data.version, features: reply.data.features ?? [] }));
	});
}
