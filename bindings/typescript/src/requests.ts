import type {
  ElicitationResponse,
  ElicitationResponseAction,
  Event,
  EventOf,
  NativeResponse,
  PermissionDecision,
  PermissionResponse,
  Response,
  UserInputResponse,
} from "./protocol.ts";

const requestTypes = ["permission_request", "user_input_request", "elicitation_request", "native_request"] as const;
export type RequestType = (typeof requestTypes)[number];

export function isRequest(ev: Event): ev is EventOf<RequestType> {
  return (requestTypes as readonly string[]).includes(ev.type);
}

/** Set on a request event a session option's handler answers; the event is still delivered. */
export interface RequestHandledMarker {
  readonly handled?: true;
}

export interface PermissionRequestHelpers {
  respond(response: PermissionResponse): Promise<void>;
  /** Allows the call; `decision` defaults to "allow". */
  allow(response?: PermissionResponse): Promise<void>;
  /** Refuses the call; `message` tells the model why. */
  deny(message?: string): Promise<void>;
  /** Refuses the call and stops the turn. */
  cancel(): Promise<void>;
}

export interface UserInputRequestHelpers {
  respond(response: UserInputResponse): Promise<void>;
  /** Answers by question ID. */
  answer(answers: Record<string, string | string[]>): Promise<void>;
  cancel(): Promise<void>;
}

export interface ElicitationRequestHelpers {
  respond(response: ElicitationResponse): Promise<void>;
  accept(content?: unknown): Promise<void>;
  decline(): Promise<void>;
  cancel(): Promise<void>;
}

export interface NativeRequestHelpers {
  respond(response: NativeResponse): Promise<void>;
  /** Answers with a JSON-RPC result. */
  reply(result?: unknown): Promise<void>;
  /** Answers with a JSON-RPC error. */
  fail(code: number, message: string): Promise<void>;
  /** Answers with error -32603 "cancelled"; Claude dialogs read it as cancelled. */
  cancel(): Promise<void>;
}

export type PermissionRequestEvent = EventOf<"permission_request"> & PermissionRequestHelpers & RequestHandledMarker;
export type UserInputRequestEvent = EventOf<"user_input_request"> & UserInputRequestHelpers & RequestHandledMarker;
export type ElicitationRequestEvent = EventOf<"elicitation_request"> & ElicitationRequestHelpers & RequestHandledMarker;
export type NativeRequestEvent = EventOf<"native_request"> & NativeRequestHelpers & RequestHandledMarker;

/** An event of a session. Narrow on `type`; request events carry answering helpers. */
export type SessionEvent =
  | Exclude<Event, { type: RequestType }>
  | PermissionRequestEvent
  | UserInputRequestEvent
  | ElicitationRequestEvent
  | NativeRequestEvent;

// Handlers return only promises: with TypeScript 7, a `T | Promise<T>` return
// type does not contextually type the literals an async function returns.
/** Callbacks that answer requests; each is also a `SessionOptions` field. */
export interface RequestHandlers {
  /** Answers permission requests. Without it they wait for `respond` or the event's helpers. A thrown error denies. */
  onPermission?: (request: PermissionRequestEvent) => Promise<PermissionDecision | PermissionResponse>;
  /** A thrown error cancels the request. */
  onUserInput?: (request: UserInputRequestEvent) => Promise<UserInputResponse>;
  /** A thrown error cancels the elicitation. */
  onElicitation?: (request: ElicitationRequestEvent) => Promise<ElicitationResponseAction | ElicitationResponse>;
  /**
   * Answers provider-native requests, including Claude dialogs (method `request_user_dialog`).
   * A thrown error answers with JSON-RPC error -32603 and its message.
   */
  onNativeRequest?: (request: NativeRequestEvent) => Promise<NativeResponse>;
}

export const handlerNames = ["onPermission", "onUserInput", "onElicitation", "onNativeRequest"] as const;

/** The JSON-RPC error a native request's `cancel` answers with. */
const nativeCancel = { code: -32603, message: "cancelled" };

/**
 * Adds the answering helpers to a request event, which `respond` sends.
 * They are not enumerable, so the event still serializes as wire JSON.
 */
export function bindRequest(ev: Event, respond: (requestId: string, response: Response) => Promise<void>): SessionEvent {
  if (!isRequest(ev)) return ev;
  const id = ev.id ?? "";
  let helpers: PermissionRequestHelpers | UserInputRequestHelpers | ElicitationRequestHelpers | NativeRequestHelpers;
  if (ev.type === "permission_request") {
    const send = (r: PermissionResponse) => respond(id, { type: "permission", ...r });
    helpers = {
      respond: send,
      allow: (r = {}) => send({ ...r, decision: r.decision ?? "allow" }),
      deny: (message) => send({ decision: "deny", message }),
      cancel: () => send({ decision: "cancel" }),
    };
  } else if (ev.type === "user_input_request") {
    const send = (r: UserInputResponse) => respond(id, { type: "user_input", ...r });
    helpers = {
      respond: send,
      answer: (answers) => send({ answers: Object.fromEntries(Object.entries(answers).map(([k, v]) => [k, Array.isArray(v) ? v : [v]])) }),
      cancel: () => send({ cancelled: true }),
    };
  } else if (ev.type === "elicitation_request") {
    const send = (r: ElicitationResponse) => respond(id, { type: "elicitation", ...r });
    helpers = {
      respond: send,
      accept: (content) => send({ action: "accept", content }),
      decline: () => send({ action: "decline" }),
      cancel: () => send({ action: "cancel" }),
    };
  } else {
    const send = (r: NativeResponse) => respond(id, { type: "native", ...r });
    helpers = {
      respond: send,
      reply: (result) => send({ result }),
      fail: (code, message) => send({ error: { code, message } }),
      cancel: () => send({ error: nativeCancel }),
    };
  }
  for (const [name, fn] of Object.entries(helpers)) Object.defineProperty(ev, name, { value: fn, enumerable: false });
  return ev as SessionEvent;
}

/** Runs a request handler off the reader and sends its answer, or `fallback` if it throws. */
function answerInBackground<T>(handler: () => Promise<T>, respond: (v: T) => Promise<void>, fallback: (err: unknown) => Promise<void>): void {
  Promise.resolve()
    .then(handler)
    .then(respond, fallback)
    // The request may have been withdrawn or answered elsewhere meanwhile.
    .catch(() => {});
}

function message(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

/** Starts answering `ev` with the matching handler; returns whether one exists. */
export function autoAnswer(ev: SessionEvent, h: RequestHandlers): boolean {
  if (ev.type === "permission_request" && h.onPermission) {
    const run = h.onPermission;
    answerInBackground(
      () => run(ev),
      (v) => ev.respond(typeof v === "string" ? { decision: v } : v),
      (err) => ev.deny(message(err)),
    );
  } else if (ev.type === "user_input_request" && h.onUserInput) {
    const run = h.onUserInput;
    answerInBackground(() => run(ev), (v) => ev.respond(v), () => ev.cancel());
  } else if (ev.type === "elicitation_request" && h.onElicitation) {
    const run = h.onElicitation;
    answerInBackground(
      () => run(ev),
      (v) => ev.respond(typeof v === "string" ? { action: v } : v),
      () => ev.cancel(),
    );
  } else if (ev.type === "native_request" && h.onNativeRequest) {
    const run = h.onNativeRequest;
    answerInBackground(
      () => run(ev),
      (v) => ev.respond(v),
      (err) => ev.fail(-32603, message(err)),
    );
  } else {
    return false;
  }
  return true;
}
