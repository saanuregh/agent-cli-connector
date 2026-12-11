import type { ErrorInfo } from "./protocol.ts";

/** Module-private hooks between Client, Provider, and Session. */
export const deliver = Symbol("deliver");
export const closeLocal = Symbol("closeLocal");
export const write = Symbol("write");
export const openSession = Symbol("openSession");
export const started = Symbol("started");

export interface Message {
  jsonrpc?: string;
  id?: number | string | null;
  method?: string;
  params?: any;
  result?: unknown;
  error?: { code: number; message: string; data?: ErrorInfo };
}

/** What `session/start` or `session/fork` starts from: a provider, or a session to copy. */
export type SessionSource = { provider: string } | { session: string; atTurn?: string };
