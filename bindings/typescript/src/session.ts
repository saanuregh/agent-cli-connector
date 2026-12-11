import { randomUUID } from "node:crypto";
import type {
  Capabilities,
  ClosedNotification,
  Config,
  ErrorInfo,
  Event,
  EventNotification,
  Input,
  Methods,
  Response,
  SessionInfo,
  StartResult,
  ToolCallParams,
  ToolCancelParams,
  ToolResult,
  TurnResult,
} from "./protocol.ts";
import type { Client } from "./client.ts";
import { Channel, EventFeed } from "./channel.ts";
import { AgentError } from "./errors.ts";
import { closeLocal, deliver, openSession, started, write, type Message } from "./internal.ts";
import { SessionMethods } from "./methods.ts";
import { autoAnswer, bindRequest, handlerNames, type RequestHandlers, type SessionEvent } from "./requests.ts";
import type { Tool } from "./tool.ts";

export interface SessionOptions extends Omit<Config, "tools">, RequestHandlers {
  tools?: Tool[];
}

export interface WaitOptions {
  /**
   * Gives up after this many milliseconds with an AgentError of kind
   * "timeout". Unset waits until the turn ends; 0 does not wait.
   */
  timeoutMs?: number;
}

/** A running conversation with one harness. */
export class Session extends SessionMethods {
  /** The library's handle for the session, used on the wire. */
  readonly handle: string;
  /** The key of the provider that started the session, such as "claude" or "codex:work". */
  readonly provider: string;
  /** Resolves when the session closes, with the error that closed it, if any. */
  readonly closed: Promise<ErrorInfo | undefined>;

  readonly #client: Client;
  readonly #options: SessionOptions;
  readonly #tools: Map<string, Tool>;
  /** Running tool calls by ID, aborted by `tool/cancel`. */
  readonly #toolCalls = new Map<string, AbortController>();
  #capabilities: Capabilities = {};
  #info: SessionInfo = { pid: 0 };
  /** Set once an event reported info, which is then newer than the start result. */
  #infoReported = false;
  readonly #feed = new EventFeed<SessionEvent>();
  /** Kept for the first `events()` call, which yields it first. */
  #startedEvent: SessionEvent | undefined;
  /** The events of the turns `send` started, by ID, from before the request until the turn ends. */
  readonly #turns = new Map<string, Channel<SessionEvent>>();
  #resolveClosed!: (info: ErrorInfo | undefined) => void;
  #isClosed = false;

  /** Use `Provider.start`, `Client.start`, or `Session.fork`. */
  constructor(client: Client, handle: string, provider: string, options: SessionOptions) {
    super();
    this.#client = client;
    this.handle = handle;
    this.provider = provider;
    this.#options = options;
    this.#tools = new Map((options.tools ?? []).map((t) => [t.definition.name, t]));
    this.closed = new Promise((resolve) => (this.#resolveClosed = resolve));
  }

  get capabilities(): Capabilities {
    return this.#capabilities;
  }

  [started](res: StartResult): void {
    this.#capabilities = res.capabilities;
    if (!this.#infoReported) this.#info = res.info;
  }

  /** The harness's own session ID; it can change, as after a reset. */
  get id(): string {
    return this.#info.id ?? "";
  }

  /** The latest session info, from the start result or the `session_started` and `session_updated` events. `state()` reads it live. */
  get info(): SessionInfo {
    return this.#info;
  }

  /**
   * Every event of the session in arrival order: `session_started` first,
   * then every event from the first call on, buffered until read; other
   * earlier events are not kept. One stream: concurrent
   * readers share it. Ends when the session closes.
   */
  events(): AsyncGenerator<SessionEvent, void, undefined> {
    const first = this.#feed.streaming ? undefined : this.#startedEvent;
    this.#startedEvent = undefined;
    return this.#feed.events(first);
  }

  /**
   * Calls `listener` with every later event synchronously, in order. Errors it
   * throws are ignored. Returns a function that unsubscribes it.
   */
  subscribe(listener: (event: SessionEvent) => void): () => void {
    return this.#feed.subscribe(listener);
  }

  /**
   * Sends input; the turn runs now or after the queued ones. `input.turn_id`
   * names the turn; without it the binding picks a UUID.
   */
  async send(input: string | Input): Promise<Turn> {
    const full: Input = typeof input === "string" ? { text: input } : input;
    const turnId = full.turn_id || randomUUID();
    const channel = new Channel<SessionEvent>();
    if (this.#isClosed) channel.end();
    else this.#turns.set(turnId, channel);
    try {
      await this.#request("session/send", { input: full, turn_id: turnId });
    } catch (err) {
      this.#turns.delete(turnId);
      throw err;
    }
    return new Turn(this, turnId, channel);
  }

  /**
   * Sends input and waits for its turn to end. A failed or interrupted turn
   * resolves; check `status`. On timeout the turn is interrupted and an
   * AgentError of kind "timeout" thrown.
   */
  async run(input: string | Input, options: WaitOptions = {}): Promise<TurnResult> {
    const turn = await this.send(input);
    try {
      return await turn.wait(options);
    } catch (err) {
      if (err instanceof AgentError && err.kind === "timeout") await turn.interrupt().catch(() => {});
      throw err;
    }
  }

  /**
   * Waits for a turn to end; it never interrupts the turn. A failed or
   * interrupted turn resolves; check `status`.
   */
  async wait(turnId: string, options: WaitOptions = {}): Promise<TurnResult> {
    return await this.#request("session/wait", { turn_id: turnId, timeout_ms: options.timeoutMs });
  }

  /**
   * Forks the conversation into a new session, cut after turn `atTurn` (a
   * library or native turn ID) when given. Tools and request handlers the
   * options leave unset are this session's; `tools: []` forks without tools.
   */
  fork(options: SessionOptions = {}, atTurn?: string): Promise<Session> {
    const inherited: SessionOptions = { ...options };
    if (inherited.tools === undefined) inherited.tools = this.#options.tools;
    for (const name of handlerNames) {
      if (inherited[name] === undefined) Object.assign(inherited, { [name]: this.#options[name] });
    }
    return this.#client[openSession]({ session: this.handle, atTurn }, this.provider, inherited);
  }

  /** Answers a request; the response's `type` names the request's kind. The request events' helpers call this. */
  async respond(requestId: string, response: Response): Promise<void> {
    await this.#request("session/respond", { request_id: requestId, response });
  }

  /** Closes the session and waits for it to end. Closing twice is fine. */
  async close(): Promise<void> {
    if (!this.#isClosed) {
      try {
        await this.#request("session/close", {});
      } catch (err) {
        if (!(err instanceof AgentError && (err.kind === "session_not_found" || err.kind === "closed"))) throw err;
        this[closeLocal](undefined);
      }
    }
    await this.closed;
  }

  async [Symbol.asyncDispose](): Promise<void> {
    await this.close();
  }

  #request<M extends keyof Methods>(method: M, params: Omit<Methods[M]["params"], "session">): Promise<Methods[M]["result"]> {
    return this.#client.request(method, { ...params, session: this.handle } as Methods[M]["params"]);
  }

  protected sessionRequest<M extends keyof Methods>(
    method: M,
    params: Omit<Methods[M]["params"], "session">,
  ): Promise<Methods[M]["result"]> {
    return this.#request(method, params);
  }

  [deliver](msg: Message): void {
    switch (msg.method) {
      case "session/event":
        return this.#onEvent((msg.params as EventNotification).event);
      case "session/closed":
        return this[closeLocal]((msg.params as ClosedNotification).error);
      case "tool/call":
        return void this.#onToolCall(msg.id!, msg.params as ToolCallParams);
      case "tool/cancel":
        return this.#toolCalls.get((msg.params as ToolCancelParams).call_id)?.abort();
    }
  }

  [closeLocal](error: ErrorInfo | undefined): void {
    if (this.#isClosed) return;
    this.#isClosed = true;
    this.#feed.end();
    for (const c of this.#turns.values()) c.end();
    this.#turns.clear();
    this.#resolveClosed(error);
  }

  #onEvent(raw: Event): void {
    const ev = bindRequest(raw, (id, response) => this.respond(id, response));
    if (ev.type === "session_started" || ev.type === "session_updated") {
      this.#info = ev.info;
      this.#infoReported = true;
    }
    if (ev.type === "session_started" && !this.#feed.streaming) this.#startedEvent = ev;
    if (autoAnswer(ev, this.#options)) Object.defineProperty(ev, "handled", { value: true, enumerable: false });
    this.#feed.push(ev);
    const channel = ev.turn_id ? this.#turns.get(ev.turn_id) : undefined;
    if (channel) {
      channel.push(ev);
      if (ev.type === "turn_completed") {
        channel.end();
        this.#turns.delete(ev.turn_id!);
      }
    }
  }

  async #onToolCall(id: number | string, params: ToolCallParams): Promise<void> {
    const t = this.#tools.get(params.call.name ?? "");
    const controller = new AbortController();
    const callId = params.call.id ?? "";
    this.#toolCalls.set(callId, controller);
    let result: ToolResult;
    try {
      result = t
        ? await t.call(params.call, controller.signal)
        : { content: [{ type: "text", text: `unknown tool ${params.call.name}` }], is_error: true };
    } finally {
      this.#toolCalls.delete(callId);
    }
    try {
      this.#client[write]({ jsonrpc: "2.0", id, result });
    } catch {
      // The connection closed; the library already gave up on the call.
    }
  }
}

/** One input's turn. */
export class Turn {
  readonly id: string;
  readonly session: Session;
  readonly #channel: Channel<SessionEvent>;

  /** Use `Session.send`. */
  constructor(session: Session, id: string, channel: Channel<SessionEvent>) {
    this.session = session;
    this.id = id;
    this.#channel = channel;
  }

  /** The turn's events, from its first, ending after `turn_completed`. Read it once. */
  events(): AsyncGenerator<SessionEvent, void, undefined> {
    return this.#channel.read();
  }

  /**
   * Waits for the turn to end; it never interrupts the turn. A failed or
   * interrupted turn resolves; check `status`. On timeout an AgentError of
   * kind "timeout" is thrown and the turn keeps running.
   */
  async wait(options: WaitOptions = {}): Promise<TurnResult> {
    try {
      return await this.session.wait(this.id, options);
    } catch (err) {
      // Input that never ran has no turn_completed to end its events.
      if (!(err instanceof AgentError && err.kind === "timeout")) this.#channel.end();
      throw err;
    }
  }

  /** Drops the turn when it is queued, and interrupts it when it runs. */
  async interrupt(): Promise<void> {
    await this.session.interrupt(this.id);
  }
}
