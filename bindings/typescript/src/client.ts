import { randomUUID } from "node:crypto";
import type { Config, Methods, ProviderEventNotification, ProviderInfo, StartResult, ToolResult } from "./protocol.ts";
import { AgentError, closedError } from "./errors.ts";
import { closeLocal, deliver, openSession, started, write, type Message, type SessionSource } from "./internal.ts";
import { Provider } from "./provider.ts";
import { Session, type SessionOptions } from "./session.ts";
import { AgentdTransport, NativeTransport, resolveAgentdPath, resolveLibraryPath, type AgentdOptions, type Transport } from "./transport.ts";

export const PROTOCOL_VERSION = 2;

export interface ClientOptions {
  /** "native" (default) loads the library in process; "agentd" runs the agentd executable. */
  transport?: "native" | "agentd" | Transport;
  /** Providers to offer, by key (`<harness>` or `<harness>:<name>`), with their options. Omitted offers every real harness. */
  providers?: Record<string, unknown>;
  /** The shared library for the native transport; defaults to `AGENT_CLI_CONNECTOR_LIB`, this repository's build, or the downloaded release. */
  libraryPath?: string;
  /** Options for the agentd transport; the path defaults to `AGENTD_PATH`, this repository's build, `PATH`, or the downloaded release. */
  agentd?: AgentdOptions;
}

/** One connection to the library: its providers and sessions. */
export class Client {
  /** The offered providers: key (`name`), harness, and capabilities. */
  providers: ProviderInfo[] = [];
  libraryVersion = "";

  readonly #transport: Transport;
  #nextId = 1;
  readonly #pending = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  readonly #sessions = new Map<string, Session>();
  readonly #providerObjects = new Map<string, Provider>();
  #closed: AgentError | undefined;

  private constructor(transport: Transport) {
    this.#transport = transport;
  }

  /** Connects and initializes. */
  static async open(options: ClientOptions = {}): Promise<Client> {
    const t = options.transport ?? "native";
    const transport =
      t === "native"
        ? new NativeTransport(options.libraryPath ?? (await resolveLibraryPath()))
        : t === "agentd"
          ? new AgentdTransport({ ...options.agentd, path: options.agentd?.path ?? (await resolveAgentdPath()) })
          : t;
    const client = new Client(transport);
    transport.start(
      (text) => client.#receive(text),
      (err) => client.#onClose(err),
    );
    try {
      const res = await client.request("initialize", { protocol_version: PROTOCOL_VERSION, providers: options.providers });
      client.providers = res.providers;
      client.libraryVersion = res.library_version;
    } catch (err) {
      await client.close();
      throw err;
    }
    return client;
  }

  /** Sends any protocol request. */
  request<M extends keyof Methods>(method: M, params: Methods[M]["params"]): Promise<Methods[M]["result"]> {
    if (this.#closed) return Promise.reject(this.#closed);
    const id = this.#nextId++;
    return new Promise((resolve, reject) => {
      this.#pending.set(id, { resolve, reject });
      try {
        this[write]({ jsonrpc: "2.0", id, method, params });
      } catch (err) {
        this.#pending.delete(id);
        reject(err);
      }
    });
  }

  /**
   * The provider offered under `key`, such as "claude" or "codex:work". The
   * same key returns the same object. A key the library does not offer
   * fails on first use with kind "not_found".
   */
  provider(key: string): Provider {
    let p = this.#providerObjects.get(key);
    if (!p) {
      p = new Provider(this, key);
      if (this.#closed) p[closeLocal]();
      this.#providerObjects.set(key, p);
    }
    return p;
  }

  /** Starts a session on provider `key`: `client.provider(key).start(options)`. */
  start(key: string, options: SessionOptions = {}): Promise<Session> {
    return this.provider(key).start(options);
  }

  /** Closes every session and the connection. */
  async close(): Promise<void> {
    await this.#transport.close();
  }

  async [Symbol.asyncDispose](): Promise<void> {
    await this.close();
  }

  [write](msg: Message): void {
    this.#transport.send(JSON.stringify(msg));
  }

  async [openSession](source: SessionSource, provider: string, options: SessionOptions): Promise<Session> {
    const { tools = [], onPermission, onUserInput, onElicitation, onNativeRequest, ...config } = options;
    const fullConfig: Config = { ...config, tools: tools.length > 0 ? tools.map((t) => t.definition) : undefined };
    // The session exists before the request names its handle, so every message finds it.
    const session = new Session(this, randomUUID(), provider, options);
    this.#sessions.set(session.handle, session);
    const method = "provider" in source ? "session/start" : "session/fork";
    let res: StartResult;
    try {
      res =
        "provider" in source
          ? await this.request("session/start", { provider: source.provider, config: fullConfig, session: session.handle })
          : await this.request("session/fork", { session: source.session, config: fullConfig, at_turn: source.atTurn, new_session: session.handle });
      if (res.session !== session.handle) throw new AgentError({ kind: "protocol", message: `invalid ${method} result` });
    } catch (err) {
      this.#sessions.delete(session.handle);
      // The library may have started the session before the failure; nobody owns it now.
      // Closing an unknown handle fails harmlessly.
      this.request("session/close", { session: session.handle }).catch(() => {});
      throw err;
    }
    session[started](res);
    return session;
  }

  #receive(text: string): void {
    let msg: Message;
    try {
      msg = JSON.parse(text);
    } catch {
      return;
    }
    if (msg.method === undefined) {
      if (typeof msg.id !== "number") return;
      const pending = this.#pending.get(msg.id);
      if (!pending) return;
      this.#pending.delete(msg.id);
      if (msg.error) pending.reject(new AgentError(msg.error.data ?? { message: msg.error.message }, msg.error.code));
      else pending.resolve(msg.result ?? null);
      return;
    }
    if (msg.method === "provider/event") {
      const n = msg.params as ProviderEventNotification;
      this.#providerObjects.get(n.provider)?.[deliver](n.event);
      return;
    }
    const handle: unknown = msg.params?.session;
    if (typeof handle === "string" && (msg.method.startsWith("session/") || msg.method.startsWith("tool/"))) {
      this.#route(handle, msg);
    } else if (msg.id !== undefined && msg.id !== null) {
      this[write]({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: `unknown method ${msg.method}` } });
    }
  }

  #route(handle: string, msg: Message): void {
    const session = this.#sessions.get(handle);
    if (session) {
      if (msg.method === "session/closed") this.#sessions.delete(handle);
      session[deliver](msg);
    } else if (msg.id !== undefined && msg.id !== null) {
      const result: ToolResult = { content: [{ type: "text", text: "unknown session" }], is_error: true };
      this[write]({ jsonrpc: "2.0", id: msg.id, result });
    }
  }

  #onClose(err?: Error): void {
    this.#closed = closedError(err ? err.message : "connection closed");
    for (const p of this.#pending.values()) p.reject(this.#closed);
    this.#pending.clear();
    for (const s of this.#sessions.values()) s[closeLocal](this.#closed.info);
    this.#sessions.clear();
    for (const p of this.#providerObjects.values()) p[closeLocal]();
  }
}
