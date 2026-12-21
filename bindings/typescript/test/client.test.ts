import assert from "node:assert/strict";
import { describe, test } from "node:test";
import {
  AgentdTransport,
  AgentError,
  Client,
  NativeTransport,
  Transcript,
  resolveAgentdPath,
  resolveLibraryPath,
  runToolRelayIfAsked,
  tool,
  type Transport,
} from "../src/index.ts";

async function openTransport(kind: "native" | "agentd"): Promise<Transport> {
  return kind === "native" ? new NativeTransport(await resolveLibraryPath()) : new AgentdTransport({ path: await resolveAgentdPath() });
}

/** A transport that also delivers, before each permission request, a user input and an elicitation request with the same ID. */
function withExtraRequests(inner: Transport): Transport {
  return {
    start(onMessage, onClose) {
      inner.start((text) => {
        const msg = JSON.parse(text);
        const ev = msg.method === "session/event" ? msg.params.event : undefined;
        if (ev?.type === "permission_request") {
          for (const type of ["user_input_request", "elicitation_request"]) {
            const event = { type, id: ev.id, turn_id: ev.turn_id, time_ms: 0, seq: 0 };
            onMessage(JSON.stringify({ jsonrpc: "2.0", method: "session/event", params: { session: msg.params.session, event } }));
          }
        }
        onMessage(text);
      }, onClose);
    },
    send: (text) => inner.send(text),
    close: () => inner.close(),
  };
}

/**
 * A transport that sends `session/fork` as a `session/start` on the fake
 * provider, which cannot fork, keeping the config and the new handle: what
 * the binding does for the fork is unchanged.
 */
function forkAsStart(inner: Transport, forks: unknown[]): Transport {
  return {
    start: (onMessage, onClose) => inner.start(onMessage, onClose),
    send(text) {
      const msg = JSON.parse(text);
      if (msg.method === "session/fork") {
        forks.push(msg.params);
        const { config, new_session } = msg.params;
        text = JSON.stringify({ ...msg, method: "session/start", params: { provider: "fake", config, session: new_session } });
      }
      inner.send(text);
    },
    close: () => inner.close(),
  };
}

for (const transport of ["native", "agentd"] as const) {
  describe(`${transport} transport`, () => {
    test("runs a turn and streams its deltas", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      assert.deepEqual(client.providers.map((p) => p.name), ["fake"]);
      await using session = await client.start("fake");

      const turn = await session.send("hello there world");
      let text = "";
      let completed = false;
      for await (const ev of turn.events()) {
        if (ev.type === "text_delta") text += ev.delta ?? "";
        if (ev.type === "turn_completed") completed = ev.result.status === "completed";
      }
      const result = await turn.wait();
      assert.equal(result.text, "hello there world");
      assert.equal(text, "hello there world");
      assert.ok(completed);

      const first = await session.events().next();
      assert.ok(!first.done && first.value.type === "session_started");
      assert.equal(session.info.id, session.id);
      assert.equal((await session.state()).info.id, session.id);
    });

    test("answers a permission request from the event and from the handler", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      await using session = await client.start("fake");
      const turn = await session.send("this needs permission");
      for await (const ev of turn.events()) if (ev.type === "permission_request") await ev.deny("no");
      assert.equal((await turn.wait()).text, "permission denied");

      await using auto = await client.start("fake", { onPermission: async () => "allow" });
      assert.equal((await auto.run("this needs permission")).text, "this needs permission");
    });

    test("delivers auto-answered requests marked handled", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      await using session = await client.start("fake", { onPermission: async () => "allow" });
      const events = session.events();
      const turn = await session.send("this needs permission");
      const fromTurn = [];
      for await (const ev of turn.events()) if (ev.type === "permission_request") fromTurn.push(ev);
      assert.equal(fromTurn.length, 1);
      assert.equal(fromTurn[0].handled, true);
      for await (const ev of events) {
        if (ev.type === "permission_request") assert.equal(ev.handled, true);
        if (ev.type === "turn_completed") break;
      }

      await using manual = await client.start("fake");
      const t2 = await manual.send("this needs permission");
      for await (const ev of t2.events()) if (ev.type === "permission_request") {
        assert.equal(ev.handled, undefined);
        await ev.allow();
      }
    });

    test("subscribers get every event; events() buffers from its first call", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      await using session = await client.start("fake");
      const seen: string[] = [];
      const unsubscribe = session.subscribe((ev) => {
        seen.push(ev.type);
        throw new Error("ignored");
      });
      const other: string[] = [];
      session.subscribe((ev) => void other.push(ev.type));
      await session.run("first");
      assert.ok(seen.includes("turn_started") && seen.includes("turn_completed"));
      assert.deepEqual(other, seen);
      unsubscribe();
      const count = seen.length;

      const events = session.events();
      const turn = await session.send("second");
      await turn.wait();
      assert.equal(seen.length, count);
      const started = await events.next();
      assert.ok(!started.done && started.value.type === "session_started");
      const next = await events.next();
      assert.ok(!next.done && next.value.turn_id === turn.id, "other events before the first events() call are not kept");
    });

    test("answers native requests, dialogs included, with helpers and handlers", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      await using session = await client.start("fake");
      let turn = await session.send("dialog");
      for await (const ev of turn.events()) {
        if (ev.type === "native_request") {
          assert.equal(ev.method, "request_user_dialog");
          await ev.reply({ ok: 1 });
        }
      }
      assert.equal((await turn.wait()).text, 'native result {"ok":1}');
      turn = await session.send("native");
      for await (const ev of turn.events()) if (ev.type === "native_request") await ev.reply("pong");
      assert.equal((await turn.wait()).text, 'native result "pong"');
      turn = await session.send("native");
      for await (const ev of turn.events()) if (ev.type === "native_request") await ev.fail(7, "nope");
      assert.equal((await turn.wait()).text, "native error 7 nope");

      await using auto = await client.start("fake", { onNativeRequest: async (req) => ({ result: req.method }) });
      assert.equal((await auto.run("dialog")).text, 'native result "request_user_dialog"');
      assert.equal((await auto.run("native")).text, 'native result "fake/ping"');

      await using failing = await client.start("fake", {
        onNativeRequest: async () => {
          throw new Error("broken");
        },
      });
      assert.equal((await failing.run("native")).text, "native error -32603 broken");
    });

    test("cancel() on every request kind", async () => {
      await using client = await Client.open({ transport: withExtraRequests(await openTransport(transport)), providers: { fake: {} } });
      await using session = await client.start("fake");
      const turn = await session.send("permission");
      const kinds: string[] = [];
      for await (const ev of turn.events()) {
        if (ev.type === "user_input_request" || ev.type === "elicitation_request") {
          // The library reads the tagged answer and finds a permission request under the ID.
          await assert.rejects(ev.cancel(), (err: unknown) => err instanceof AgentError && err.kind === "invalid_answer" && /is a permission request/.test(err.message));
          kinds.push(ev.type);
        }
        if (ev.type === "permission_request") {
          await ev.cancel();
          kinds.push(ev.type);
        }
      }
      assert.deepEqual(kinds, ["user_input_request", "elicitation_request", "permission_request"]);
      assert.equal((await turn.wait()).text, "permission denied");

      for (const prompt of ["native", "dialog"]) {
        const t = await session.send(prompt);
        for await (const ev of t.events()) if (ev.type === "native_request") await ev.cancel();
        assert.equal((await t.wait()).text, "native error -32603 cancelled");
      }
    });

    test("wait does not interrupt; run does", async () => {
      await using client = await Client.open({ transport, providers: { fake: { delay_ms: 40 } } });
      await using session = await client.start("fake");
      const words = "one two three four five six seven eight";
      const turn = await session.send(words);
      await assert.rejects(turn.wait({ timeoutMs: 30 }), (err: unknown) => err instanceof AgentError && err.kind === "timeout");
      await assert.rejects(session.wait(turn.id, { timeoutMs: 30 }), (err: unknown) => err instanceof AgentError && err.kind === "timeout");
      // Zero does not wait.
      const began = Date.now();
      await assert.rejects(turn.wait({ timeoutMs: 0 }), (err: unknown) => err instanceof AgentError && err.kind === "timeout");
      assert.ok(Date.now() - began < 200);
      const done = await turn.wait();
      assert.equal(done.status, "completed");
      assert.equal(done.text, words);
      assert.equal((await turn.wait({ timeoutMs: 0 })).status, "completed");

      const startedTurns: string[] = [];
      const unsubscribe = session.subscribe((ev) => void (ev.type === "turn_started" && startedTurns.push(ev.turn_id ?? "")));
      await assert.rejects(session.run(words, { timeoutMs: 30 }), (err: unknown) => err instanceof AgentError && err.kind === "timeout");
      unsubscribe();
      assert.equal(startedTurns.length, 1);
      assert.equal((await session.wait(startedTurns[0])).status, "interrupted");
    });

    test("a failed turn resolves with its error and an error item", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      await using session = await client.start("fake");
      const transcript = new Transcript();
      const turn = await session.send({ text: "please fail", turn_id: "my-turn" });
      assert.equal(turn.id, "my-turn");
      for await (const ev of turn.events()) transcript.apply(ev);
      const result = await turn.wait();
      assert.equal(result.status, "failed");
      assert.equal(result.error?.code, "fake_failure");
      const errors = transcript.items().filter((i) => i.kind === "error");
      assert.equal(errors.length, 1);
      assert.equal(errors[0].turn_id, "my-turn");
    });

    test("fork inherits tools", async () => {
      const forks: any[] = [];
      await using client = await Client.open({ transport: forkAsStart(await openTransport(transport), forks), providers: { fake: {} } });
      const lookup = tool({ name: "lookup", run: async () => "ticket 42" });
      await using session = await client.start("fake", { tools: [lookup], onPermission: async () => "allow" });
      const first = await session.run("hello");
      await using fork = await session.fork();
      assert.equal(fork.provider, "fake");
      assert.match((await fork.run("tool:lookup")).text ?? "", /ticket 42/);
      assert.equal((await fork.run("this needs permission")).text, "this needs permission");
      await using cut = await session.fork({ tools: [] }, first.turn_id);
      assert.match((await cut.run("tool:lookup")).text ?? "", /unknown tool lookup/);
      assert.deepEqual(
        forks.map((f) => [f.session, f.at_turn, f.config.tools?.map((t: { name: string }) => t.name)]),
        [
          [session.handle, undefined, ["lookup"]],
          [session.handle, first.turn_id, undefined],
        ],
      );
    });

    test("provider(key).call", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      assert.deepEqual(client.providers.map((p) => [p.name, p.harness]), [["fake", "fake"]]);
      const fake = client.provider("fake");
      assert.equal(client.provider("fake"), fake);
      assert.equal(fake.info?.harness, "fake");
      assert.deepEqual(await fake.call("echo", { a: 1 }), { a: 1 });
      assert.equal(await fake.call("cwd", undefined, "/tmp"), "/tmp");
      assert.equal((await fake.check()).installed, true);
      assert.equal((await fake.listModels())[0].id, "echo");
      assert.equal((await fake.rateLimits())[0].name, "five_hour");

      const events = fake.events();
      const login = await fake.login();
      assert.ok(login.needs_code);
      await fake.finishLogin(login.login_id ?? "", "ok");
      const next = await events.next();
      assert.ok(!next.done && next.value.type === "auth_updated" && next.value.ok && next.value.login_id === login.login_id);

      await using session = await fake.start({ title: "stored" });
      const [stored] = await fake.listSessions();
      assert.equal(stored.id, session.id);
      await fake.archiveSession(session.id);
      assert.deepEqual(await fake.listSessions(), []);
      await fake.unarchiveSession(session.id);
      await fake.deleteSession(session.id);
      assert.deepEqual(await fake.listSessions(), []);
      await assert.rejects(client.provider("missing").check(), (err: unknown) => err instanceof AgentError && err.kind === "not_found");
    });

    test("runs a host tool", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      const lookup = tool<{ id?: string }>({
        name: "lookup",
        description: "Looks up a ticket",
        inputSchema: { type: "object", properties: { id: { type: "string" } } },
        run: async () => "ticket 42",
      });
      await using session = await client.start("fake", { tools: [lookup] });
      const result = await session.run("tool:lookup");
      assert.match(result.text ?? "", /ticket 42/);
    });

    test("interrupting aborts a running tool call", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      let started!: () => void;
      const running = new Promise<void>((resolve) => (started = resolve));
      let aborted = false;
      const slow = tool({
        name: "slow",
        run: (_args, _call, signal) =>
          new Promise<string>((resolve) => {
            started();
            signal.addEventListener("abort", () => {
              aborted = true;
              resolve("stopped");
            });
          }),
      });
      await using session = await client.start("fake", { tools: [slow] });
      const turn = await session.send("tool:slow");
      await running;
      await turn.interrupt();
      const result = await turn.wait();
      assert.equal(result.status, "interrupted");
      assert.ok(aborted);
    });

    test("reports errors with their kind", async () => {
      await using client = await Client.open({ transport, providers: { fake: {} } });
      await assert.rejects(client.start("missing"), (err: unknown) => err instanceof AgentError && err.kind === "not_found");
    });
  });
}

test("the package version names the release it downloads", async () => {
  const { LIBRARY_VERSION } = await import("../src/index.ts");
  const pkg = JSON.parse(await (await import("node:fs/promises")).readFile(new URL("../package.json", import.meta.url), "utf8"));
  assert.equal(pkg.version, LIBRARY_VERSION);
});

test("runToolRelayIfAsked returns outside a relay, and relays and exits with the relay's code inside one", async () => {
  assert.equal(process.env.AGENT_CLI_TOOLS, undefined);
  runToolRelayIfAsked(await resolveLibraryPath());
  // Nothing listens on port 1, so the relay fails to connect and exits 1.
  const { spawnSync } = await import("node:child_process");
  const index = new URL("../src/index.ts", import.meta.url).href;
  const child = spawnSync(
    process.execPath,
    ["--input-type=module", "-e", `import { runToolRelayIfAsked } from ${JSON.stringify(index)}; runToolRelayIfAsked(); console.log("returned");`],
    { env: { ...process.env, AGENT_CLI_TOOLS: "127.0.0.1:1", AGENT_CLI_TOOLS_TOKEN: "0".repeat(64) }, input: "", encoding: "utf8" },
  );
  assert.equal(child.status, 1, child.stderr);
  assert.equal(child.stdout, "");
  assert.doesNotMatch(child.stderr, /cannot load the library/);
});
