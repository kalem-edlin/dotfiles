// Run with: node --test pi/tests/agent-state-threads.test.mjs
// The thread-mirroring tap of the agent-state extension
// (docs/tasks/remote-thread-mirroring.md, I6). tmux and the runtime spawn are
// shimmed before the import, so nothing real ever starts.
import assert from "node:assert/strict";
import childProcess from "node:child_process";
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import os from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";

const chainKey = Symbol.for("pif.agent-state.chain");
const ownerKey = Symbol.for("pif.agent-state.paneOwner");
const marker = "Awaiting your input.";
const tmuxCalls = [];
const spawns = [];
let unrefs = 0;
let extension;
const originalExecFile = childProcess.execFile;
const originalSpawn = childProcess.spawn;
const envKeys = [
  "TMUX",
  "TMUX_PANE",
  "AGENT_STATE_PANE",
  "RW_THREADS_PLUGIN_DIR",
  "THREAD_MIRROR_STATE_DIR",
  "TMUX_REMOTE_WORKSPACES_CONFIG",
  "XDG_STATE_HOME",
];
const originalEnvironment = Object.fromEntries(envKeys.map((key) => [key, process.env[key]]));
const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "agent-state-threads-"));
const plugin = path.join(scratch, "plugin");
const state = path.join(scratch, "state");
const spool = path.join(state, "spool");
const runtime = path.join(plugin, "libexec/threads/rwthreads.py");

before(async () => {
  for (const key of envKeys) delete process.env[key];
  childProcess.execFile = (file, args, options, callback) => {
    assert.equal(file, "tmux");
    tmuxCalls.push([...args]);
    setImmediate(() => callback(null, "", ""));
  };
  childProcess.spawn = (file, args, options) => {
    spawns.push({ file, args: [...args], options: { ...options } });
    return { on() {}, unref: () => void unrefs++ };
  };
  syncBuiltinESMExports();
  extension = (await import("../.config/pif/extensions/agent-state.ts")).default;
  process.env.TMUX = `/agent-state-test-only,${process.pid},0`;
  process.env.TMUX_PANE = "%agent-state-test-only";
  process.env.RW_THREADS_PLUGIN_DIR = plugin;
  process.env.THREAD_MIRROR_STATE_DIR = state;
});

after(async () => {
  await globalThis[chainKey];
  childProcess.execFile = originalExecFile;
  childProcess.spawn = originalSpawn;
  syncBuiltinESMExports();
  for (const [key, value] of Object.entries(originalEnvironment)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  delete globalThis[chainKey];
  delete globalThis[ownerKey];
  fs.rmSync(scratch, { recursive: true, force: true });
});

const message = (role, content) => ({ type: "message", message: { role, content } });
const user = (text = "A sufficiently long user prompt") => message("user", text);
const assistant = (text) => message("assistant", [{ type: "text", text }]);

function harness(initialBranch = [], { idle = true } = {}) {
  let branch = initialBranch;
  const handlers = new Map();
  const bus = new Map();
  const api = {
    on(event, handler) {
      const list = handlers.get(event) ?? [];
      list.push(handler);
      handlers.set(event, list);
    },
    events: { on: (event, handler) => bus.set(event, handler) },
    registerCommand() {},
    getSessionName: () => "Existing title",
    setSessionName: () => assert.fail("must not rename"),
    appendEntry: () => assert.fail("must not append"),
  };
  const ctx = {
    cwd: "/test/project",
    isIdle: () => idle,
    sessionManager: {
      getBranch: () => branch,
      getEntries: () => branch,
      getSessionId: () => "test-session",
      getSessionFile: () => "/test/sessions/test-session.jsonl",
    },
    modelRegistry: {
      getAvailable: () => [],
      complete: () => assert.fail("Tests must never call a model"),
    },
  };
  extension(api);
  return {
    branch: (value) => { branch = value; },
    idle: (value) => { idle = value; },
    async emit(type, event = {}) {
      for (const handler of handlers.get(type) ?? []) await handler({ type, ...event }, ctx);
    },
    subagents: (running) => bus.get("pif:subagents")({ running }),
  };
}

function configure(content) {
  const file = path.join(scratch, "config.json");
  process.env.TMUX_REMOTE_WORKSPACES_CONFIG = file;
  fs.rmSync(file, { force: true });
  if (content !== undefined) fs.writeFileSync(file, content);
}
const shadow = () => configure(JSON.stringify({ thread_mirroring: { mode: "shadow", authority: "mini" } }));

// tmux argv carries the epoch second; mask it so a tick cannot fail a compare.
const calls = () => JSON.stringify(tmuxCalls).replace(/\b\d{10}\b/g, "T");

function reset() {
  fs.rmSync(state, { recursive: true, force: true });
  tmuxCalls.length = 0;
  spawns.length = 0;
  unrefs = 0;
  delete globalThis[ownerKey];
  delete process.env.AGENT_STATE_PANE;
}

// Raw records in write order (mtime, then name).
function records() {
  if (!fs.existsSync(spool)) return [];
  return fs
    .readdirSync(spool)
    .filter((name) => name.endsWith(".raw"))
    .map((name) => ({ name, mtime: fs.statSync(path.join(spool, name), { bigint: true }).mtimeNs }))
    .sort((a, b) => (a.mtime < b.mtime ? -1 : a.mtime > b.mtime ? 1 : a.name < b.name ? -1 : 1))
    .map(({ name }) => JSON.parse(fs.readFileSync(path.join(spool, name), "utf8")));
}

// One full lifecycle that touches every tapped event.
async function lifecycle(h) {
  await h.emit("session_start", { reason: "startup" });
  await h.emit("agent_start");
  await h.emit("ui_prompt_start");
  h.idle(false);
  await h.emit("ui_prompt_end");
  h.idle(true);
  h.branch([user(), assistant("All done.")]);
  await h.emit("agent_settled");
  await globalThis[chainKey];
}

test("off-like configs do nothing and leave the tmux calls identical", async () => {
  const cases = {
    off: JSON.stringify({ thread_mirroring: { mode: "off" } }),
    control: JSON.stringify({ thread_mirroring: { mode: "control" } }),
    unknown: JSON.stringify({ thread_mirroring: { mode: "Shadow " } }),
    noblock: JSON.stringify({ workers: [] }),
    nomode: JSON.stringify({ thread_mirroring: {} }),
    otherBlock: JSON.stringify({ other: { mode: "shadow" }, thread_mirroring: { mode: "off" } }),
    notAnObject: JSON.stringify({ thread_mirroring: "shadow" }),
    empty: "",
    garbage: "not json",
    missing: undefined,
  };
  let baseline;
  for (const [name, content] of Object.entries(cases)) {
    reset();
    configure(content);
    await lifecycle(harness());
    assert.equal(fs.existsSync(state), false, `${name}: created a state dir`);
    assert.equal(spawns.length, 0, `${name}: started the runtime`);
    baseline ??= calls();
    assert.equal(calls(), baseline, `${name}: tmux calls differ`);
  }
  assert.ok(JSON.parse(baseline).length >= 5, "the lifecycle published to tmux");

  // Unset config path falls back to <plugin>/config.json, absent here.
  reset();
  delete process.env.TMUX_REMOTE_WORKSPACES_CONFIG;
  await lifecycle(harness());
  assert.equal(fs.existsSync(state), false);
  assert.equal(spawns.length, 0);
});

test("shadow writes one raw record per event, in order, and tmux is unchanged", async () => {
  reset();
  configure(JSON.stringify({ thread_mirroring: { mode: "off" } }));
  await lifecycle(harness());
  const offCalls = calls();

  reset();
  shadow();
  await lifecycle(harness());
  assert.equal(calls(), offCalls, "tmux calls must match the off baseline");

  const list = records();
  assert.deepEqual(
    list.map((r) => [r.status, r.message]),
    [
      ["bind", null],
      ["working", null],
      ["awaiting", null], // the branch is still empty at the prompt
      ["working", null],
      ["done", "All done."],
    ],
  );
  for (const record of list) {
    assert.deepEqual(Object.keys(record).sort(), ["at", "cwd", "kind", "message", "session_file", "session_id", "status"]);
    assert.equal(record.kind, "pi-status");
    assert.match(record.at, /^\d{13}$/);
    assert.equal(record.session_id, "test-session");
    assert.equal(record.session_file, "/test/sessions/test-session.jsonl");
    assert.equal(record.cwd, "/test/project");
  }
  assert.equal(spawns.length, list.length);
  for (const call of spawns) {
    assert.equal(call.file, runtime);
    assert.deepEqual(call.args, ["process-spool"]);
    assert.equal(call.options.detached, true);
    assert.equal(call.options.stdio, "ignore");
  }
  assert.equal(unrefs, spawns.length);
  // Private modes, no temp leftovers.
  assert.equal(fs.statSync(state).mode & 0o777, 0o700);
  assert.equal(fs.statSync(spool).mode & 0o777, 0o700);
  for (const name of fs.readdirSync(spool)) {
    assert.match(name, /^\d{13}-\d+-[a-z0-9]+\.raw$/);
    assert.equal(fs.statSync(path.join(spool, name)).mode & 0o777, 0o600);
  }
});

test("a valid rw threads mode override wins over config.json (I32)", async () => {
  const override = (word) => {
    fs.mkdirSync(state, { recursive: true, mode: 0o700 });
    fs.writeFileSync(path.join(state, "mode"), `${word}\n`);
  };
  // override shadow, config off: records are written
  reset();
  configure(JSON.stringify({ thread_mirroring: { mode: "off" } }));
  override("shadow");
  await lifecycle(harness());
  assert.equal(records().length, 5);
  // override off, config shadow: nothing
  reset();
  shadow();
  override("off");
  await lifecycle(harness());
  assert.equal(records().length, 0);
  assert.equal(spawns.length, 0);
  // an invalid override falls back to config.json, as rwthreads.py does
  reset();
  shadow();
  override("bogus");
  await lifecycle(harness());
  assert.equal(records().length, 5);
  reset();
});

test("awaiting and done carry only the text parts of the last assistant message", async () => {
  reset();
  shadow();
  const reply = {
    type: "message",
    message: {
      role: "assistant",
      content: [
        { type: "thinking", thinking: "secret reasoning" },
        { type: "text", text: "Visible one. " },
        { type: "toolCall", id: "c1", name: "bash", arguments: { command: "secret command" } },
        { type: "text", text: "Visible two." },
      ],
    },
  };
  const h = harness([user(), assistant("older reply"), reply]);
  await h.emit("agent_start");
  await h.emit("agent_settled");
  await h.emit("session_start", { reason: "startup" });
  h.branch([user(), assistant(`Question?\n${marker}`)]);
  await h.emit("agent_settled");
  await h.emit("ui_prompt_start");
  await globalThis[chainKey];

  const list = records();
  assert.deepEqual(
    list.map((r) => [r.status, r.message]),
    [
      ["working", null],
      ["done", "Visible one. Visible two."],
      ["bind", null],
      ["awaiting", `Question?\n${marker}`],
      ["awaiting", `Question?\n${marker}`],
    ],
  );
  const text = JSON.stringify(list);
  assert.doesNotMatch(text, /secret/);
  assert.doesNotMatch(text, /older reply/);
});

test("an empty branch gives a null message; ui_prompt_end only counts while a turn runs", async () => {
  reset();
  shadow();
  const h = harness([]);
  await h.emit("agent_settled");
  await h.emit("ui_prompt_end"); // idle: no state, no record
  h.idle(false);
  await h.emit("ui_prompt_end");
  await globalThis[chainKey];
  assert.deepEqual(
    records().map((r) => [r.status, r.message]),
    [["done", null], ["working", null]],
  );
});

test("a settle held by subagents is working, and its release is done", async (t) => {
  reset();
  shadow();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const h = harness([user(), assistant("Started helpers.")]);
  await h.emit("session_start", { reason: "startup" });
  await h.emit("agent_start");
  h.subagents(1);
  await h.emit("agent_settled");
  h.subagents(0);
  t.mock.timers.tick(2000);
  await globalThis[chainKey];
  assert.deepEqual(
    records().map((r) => [r.status, r.message]),
    [["bind", null], ["working", null], ["working", null], ["done", "Started helpers."]],
  );
});

test("nested agents and runs outside tmux publish nothing", async () => {
  reset();
  shadow();
  const tmux = process.env.TMUX;
  try {
    delete process.env.TMUX;
    await lifecycle(harness());
  } finally {
    process.env.TMUX = tmux;
  }
  reset();
  process.env.AGENT_STATE_PANE = process.env.TMUX_PANE;
  await lifecycle(harness());
  assert.equal(fs.existsSync(state), false);
  assert.equal(spawns.length, 0);
  assert.deepEqual(tmuxCalls, []);
});

test("mirror failures never reach the agent loop", async () => {
  reset();
  shadow();
  // The spool path is a file, so every write fails.
  fs.mkdirSync(path.dirname(state), { recursive: true });
  fs.writeFileSync(state, "not a directory");
  try {
    await lifecycle(harness());
    assert.equal(spawns.length, 0);
    assert.ok(tmuxCalls.length >= 5, "pane state still published");
  } finally {
    fs.rmSync(state, { force: true });
  }

  // A spawn that throws is swallowed too.
  reset();
  const spawn = childProcess.spawn;
  childProcess.spawn = () => {
    throw new Error("boom");
  };
  syncBuiltinESMExports();
  try {
    await lifecycle(harness());
    assert.equal(records().length, 5);
  } finally {
    childProcess.spawn = spawn;
    syncBuiltinESMExports();
  }
});
