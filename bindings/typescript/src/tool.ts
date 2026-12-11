import type { ToolCallRequest, ToolDef, ToolResult } from "./protocol.ts";

export interface ToolOptions<Args> extends Omit<ToolDef, "input_schema"> {
  /** JSON Schema of the arguments. */
  inputSchema?: unknown;
  /**
   * Runs the tool. A string becomes a text result; a thrown error becomes an error result.
   * `signal` aborts when the turn is interrupted or the session closes.
   */
  run(args: Args, call: ToolCallRequest, signal: AbortSignal): Promise<string | ToolResult>;
}

/** A host tool the agent can call; create with `tool()`. */
export interface Tool {
  readonly definition: ToolDef;
  call(call: ToolCallRequest, signal: AbortSignal): Promise<ToolResult>;
}

/** Defines a host tool. `Args` types the decoded arguments; they are not validated. */
export function tool<Args = any>(options: ToolOptions<Args>): Tool {
  const { inputSchema, run, ...rest } = options;
  const definition: ToolDef = { ...rest, input_schema: inputSchema };
  return {
    definition,
    async call(call, signal) {
      try {
        const out = await run((call.arguments ?? {}) as Args, call, signal);
        return typeof out === "string" ? { content: [{ type: "text", text: out }] } : out;
      } catch (err) {
        return { content: [{ type: "text", text: err instanceof Error ? err.message : String(err) }], is_error: true };
      }
    },
  };
}
