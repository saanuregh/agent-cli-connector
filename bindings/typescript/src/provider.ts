import type { Event, Methods, ProviderInfo } from "./protocol.ts";
import type { Client } from "./client.ts";
import { EventFeed } from "./channel.ts";
import { closeLocal, deliver, openSession } from "./internal.ts";
import { ProviderMethods } from "./methods.ts";
import type { Session, SessionOptions } from "./session.ts";

/**
 * One provider the library offers, by key: a harness ("claude") or a named
 * instance of one ("claude:work"). Get it with `Client.provider`.
 */
export class Provider extends ProviderMethods {
  /** The provider's key, as given to `Client.open`. */
  readonly key: string;
  readonly #client: Client;
  readonly #feed = new EventFeed<Event>();

  /** Use `Client.provider`. */
  constructor(client: Client, key: string) {
    super();
    this.#client = client;
    this.key = key;
  }

  /** The harness and capabilities `initialize` reported; undefined for a key the library does not offer. */
  get info(): ProviderInfo | undefined {
    return this.#client.providers.find((p) => p.name === this.key);
  }

  /** Starts a new or resumed session. */
  start(options: SessionOptions = {}): Promise<Session> {
    return this.#client[openSession]({ provider: this.key }, this.key, options);
  }

  /**
   * The provider's events that belong to no session, such as `auth_updated`
   * after a sign-in, from the first call on. One stream, shared by every
   * reader; it ends when the client closes.
   */
  events(): AsyncGenerator<Event, void, undefined> {
    return this.#feed.events();
  }

  /**
   * Calls `listener` with every later provider event synchronously, in
   * order. Errors it throws are ignored. Returns a function that
   * unsubscribes it.
   */
  subscribe(listener: (event: Event) => void): () => void {
    return this.#feed.subscribe(listener);
  }

  protected providerRequest<M extends keyof Methods>(
    method: M,
    params: Omit<Methods[M]["params"], "provider">,
  ): Promise<Methods[M]["result"]> {
    return this.#client.request(method, { ...params, provider: this.key } as Methods[M]["params"]);
  }

  [deliver](event: Event): void {
    this.#feed.push(event);
  }

  [closeLocal](): void {
    this.#feed.end();
  }
}
