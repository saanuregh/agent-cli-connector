/** The read items a channel drops at once, so a long backlog does not copy on every read. */
const channelCompactAfter = 1024;

/** An unbounded queue read with `for await`. */
export class Channel<T> {
  #items: T[] = [];
  #head = 0;
  #wake: (() => void)[] = [];
  #done = false;

  push(item: T): void {
    if (this.#done) return;
    this.#items.push(item);
    this.#wakeReaders();
  }

  end(): void {
    this.#done = true;
    this.#wakeReaders();
  }

  async *read(): AsyncGenerator<T, void, undefined> {
    while (true) {
      if (this.#head < this.#items.length) yield this.#take();
      else if (this.#done) return;
      else await new Promise<void>((resolve) => this.#wake.push(resolve));
    }
  }

  #wakeReaders(): void {
    if (this.#wake.length > 0) this.#wake.splice(0).forEach((w) => w());
  }

  #take(): T {
    const item = this.#items[this.#head++];
    if (this.#head === this.#items.length) {
      this.#items = [];
      this.#head = 0;
    } else if (this.#head >= channelCompactAfter && this.#head * 2 >= this.#items.length) {
      this.#items = this.#items.slice(this.#head);
      this.#head = 0;
    }
    return item;
  }
}

/**
 * An event source with the binding's two ways to read: `events()`, one
 * stream buffered from its first call, and `subscribe`, synchronous
 * listeners called in order.
 */
export class EventFeed<T> {
  #stream: Channel<T> | undefined;
  #ended = false;
  readonly #listeners = new Set<(event: T) => void>();

  /** The stream, created by the first call; `first` is yielded before later events. */
  events(first?: T): AsyncGenerator<T, void, undefined> {
    if (!this.#stream) {
      this.#stream = new Channel<T>();
      if (first !== undefined) this.#stream.push(first);
      if (this.#ended) this.#stream.end();
    }
    return this.#stream.read();
  }

  get streaming(): boolean {
    return this.#stream !== undefined;
  }

  subscribe(listener: (event: T) => void): () => void {
    const entry = (event: T) => listener(event);
    this.#listeners.add(entry);
    return () => void this.#listeners.delete(entry);
  }

  push(event: T): void {
    this.#stream?.push(event);
    for (const listener of this.#listeners) {
      try {
        listener(event);
      } catch {
        // A failing subscriber must not stop delivery to the others.
      }
    }
  }

  end(): void {
    this.#ended = true;
    this.#stream?.end();
  }
}
