import type { ErrorInfo, ErrorKind } from "./protocol.ts";

/** A failure reported by the library, a closed connection, or a closed session. Match on `kind`. */
export class AgentError extends Error {
  readonly info: ErrorInfo;
  /** The JSON-RPC error code, when the error came from a request. */
  readonly code: number | undefined;

  /** `info` may be partial; missing fields take their defaults. */
  constructor(info: Partial<ErrorInfo>, code?: number) {
    super(info.message || info.kind || "internal");
    this.name = "AgentError";
    this.info = { kind: "internal", rpc_code: 0, http_status: 0, resets_at_ms: 0, ...info };
    this.code = code;
  }

  get kind(): ErrorKind {
    return this.info.kind;
  }
}

export function closedError(message: string, cause?: ErrorInfo): AgentError {
  return new AgentError({ ...cause, kind: "closed", message: cause?.message || message });
}
