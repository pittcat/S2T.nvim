// Offline behavioral tests for the Pi/OMP receiver extension (shared transport +
// action guards + submit correlation) and rendered template loading.
// Run: bun tests/integration/agent_extensions.ts
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { createAgentReceiverExtension } from "../../receiver/extensions/shared.ts";

const ROOT = process.cwd();

function assert(cond, msg) {
  if (!cond) {
    throw new Error(msg || "assertion failed");
  }
}

function eq(actual, expected, msg) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`${msg || "values differ"}\nactual: ${JSON.stringify(actual)}\nexpected: ${JSON.stringify(expected)}`);
  }
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitFor(cond, timeoutMs = 2000, label = "condition") {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (await cond()) {
      return;
    }
    if (Date.now() > deadline) {
      throw new Error(`timed out waiting for ${label}`);
    }
    await sleep(5);
  }
}

const SAMPLE = "中文 \"引号\" \\n literal backslash\n\n/leading-slash \\\\ end\n```lua\nprint('x')\n```";

function makeFakeHub() {
  const hub = {
    seq: 0,
    registrations: [],
    polls: [],
    results: [],
    pending: [],
    waiters: [],
    activePolls: 0,
    maxActivePolls: 0,
    registerStatus: 200,
    registerError: null,
    pollStatus: 200,
    pollError: null,
    registerOverride: null,
  };
  function response(status, data) {
    return {
      status,
      ok: status >= 200 && status < 300,
      text: async () => JSON.stringify(data),
    };
  }
  hub.deliver = (item) => {
    hub.pending.push(item);
    const wake = hub.waiters.shift();
    if (wake) {
      wake();
    }
  };
  hub.abortAll = () => {
    const list = hub.waiters.splice(0);
    for (const w of list) w("abort");
  };
  hub.fetch = async (url, opts) => {
    const pathname = new URL(url).pathname;
    const raw = typeof opts?.body === "string" ? opts.body : "";
    const body = raw ? JSON.parse(raw) : {};
    const headers = opts?.headers || {};
    if (pathname === "/agents/register") {
      hub.seq += 1;
      const rec = { headers, body, keyId: `key-${hub.seq}`, secret: `secret-${hub.seq}`, generation: hub.seq };
      hub.registrations.push(rec);
      if (hub.registerOverride) {
        const custom = hub.registerOverride(rec);
        if (custom) return response(custom.status, custom.data);
      }
      if (hub.registerStatus !== 200) {
        return response(hub.registerStatus, { ok: false, error: hub.registerError || "register_failed" });
      }
      return response(200, {
        ok: true,
        protocol: 2,
        agent: headers["X-S2T-Agent"],
        generation: rec.generation,
        instance_id: body.instance_id,
        actions: ["fill", "submit"],
        capability_reason: null,
        key_id: rec.keyId,
        session_secret: rec.secret,
        credential_expires_at_ms: Date.now() + 300000,
        server_wait_max_ms: 1000,
        session_expires_ms: 30000,
      });
    }
    if (pathname === "/poll") {
      hub.polls.push({ headers, body });
      hub.activePolls += 1;
      hub.maxActivePolls = Math.max(hub.maxActivePolls, hub.activePolls);
      try {
        if (hub.pollStatus !== 200) {
          return response(hub.pollStatus, { ok: false, error: hub.pollError || "poll_failed" });
        }
        if (hub.pending.length > 0) {
          return response(200, { ok: true, next: hub.pending.shift() });
        }
        const signal = opts?.signal;
        const item = await new Promise((resolve, reject) => {
          let settled = false;
          const wake = (reason) => {
            if (settled) return;
            settled = true;
            hub.waiters = hub.waiters.filter((w) => w !== wake);
            if (reason === "abort") {
              reject(new Error("aborted"));
            } else {
              resolve(hub.pending.length > 0 ? hub.pending.shift() : null);
            }
          };
          hub.waiters.push(wake);
          if (signal) {
            if (signal.aborted) {
              wake("abort");
              return;
            }
            signal.addEventListener("abort", () => wake("abort"), { once: true });
          }
        });
        return response(200, { ok: true, next: item });
      } finally {
        hub.activePolls -= 1;
      }
    }
    if (pathname === "/result") {
      hub.results.push({ headers, body });
      return response(200, { ok: true });
    }
    return response(404, { ok: false, error: "not_found" });
  };
  return hub;
}

function makeHarness(agent, options = {}) {
  const hub = makeFakeHub();
  const state = {
    sessionId: options.sessionId || "session-1",
    draft: "",
    idle: true,
    queued: false,
    approvals: [],
    plan: undefined,
    pendingRequests: undefined,
    attachments: [],
    throwRead: false,
    throwSet: false,
    throwIdle: false,
    throwQueued: false,
    throwApprovals: false,
    throwAttachments: false,
    throwPendingRequests: false,
    transform: null,
    hasUI: true,
    isSubagent: false,
  };
  const calls = { setEditorText: [], sendUserMessage: [], emit: [], setStatus: [] };
  const ctx = {
    hasUI: true,
    isSubagent: false,
    sessionManager: { getSessionId: () => state.sessionId },
    ui: {
      getEditorText: () => {
        if (state.throwRead) throw new Error("read failed");
        return state.draft;
      },
      setEditorText: (text) => {
        calls.setEditorText.push(text);
        if (state.throwSet) throw new Error("set failed");
        state.draft = state.transform ? state.transform(text) : text;
      },
      setStatus: (key, value) => {
        calls.setStatus.push([key, value]);
      },
      getAttachments: () => {
        if (state.throwAttachments) throw new Error("attachments unavailable");
        return state.attachments;
      },
      get pendingRequests() {
        if (state.throwPendingRequests) throw new Error("dialog state unavailable");
        return state.pendingRequests;
      },
      get askDialogActive() {
        return state.askDialogActive;
      },
    },
    isIdle: () => {
      if (state.throwIdle) throw new Error("idle unavailable");
      return state.idle;
    },
    hasPendingMessages: () => {
      if (state.throwQueued) throw new Error("queued unavailable");
      return state.queued;
    },
    getPendingToolApprovals: () => {
      if (state.throwApprovals) throw new Error("approvals unavailable");
      return state.approvals;
    },
    getPendingPlanReview: () => state.plan,
  };
  Object.defineProperty(ctx, "hasUI", {
    get: () => state.hasUI,
    enumerable: true,
  });
  Object.defineProperty(ctx, "isSubagent", {
    get: () => state.isSubagent,
    enumerable: true,
  });
  const handlers = new Map();
  let sendBehavior = options.onSend || null;
  const pi = {
    on(name, fn) {
      if (!handlers.has(name)) handlers.set(name, []);
      handlers.get(name).push(fn);
    },
    registerCommand() {},
    registerTool() {},
    registerShortcut() {},
    appendEntry() {},
    sendUserMessage(text, optsSend) {
      calls.sendUserMessage.push({ text, opts: optsSend });
      if (sendBehavior) {
        return sendBehavior(text, { emit, state, calls, agent });
      }
      return undefined;
    },
    exec() {
      throw new Error("extension must never call pi.exec");
    },
  };
  async function emit(name, event, useCtx = ctx) {
    calls.emit.push({ name, event });
    for (const fn of handlers.get(name) || []) {
      await fn(event, useCtx);
    }
  }
  async function start(useCtx = ctx) {
    await emit("session_start", { type: "session_start", reason: "startup" }, useCtx);
  }
  async function shutdown() {
    await emit("session_shutdown", { type: "session_shutdown", reason: "quit" }, ctx);
  }
  let counter = 0;
  const config = {
    agent,
    hubUrl: "http://127.0.0.1:1",
    agentSecret: `install-secret-${agent}`,
    clientVersion: agent === "pi" ? "0.73.1" : "19.7.0",
    extensionVersion: "1.2.0",
    fetchImpl: hub.fetch,
    randomHex: (bytes) => {
      counter += 1;
      return `${agent}-${counter}`.padEnd(bytes * 2, "0").slice(0, bytes * 2);
    },
    submitTimeoutMs: options.submitTimeoutMs || 140,
    retryBaseMs: 5,
  };
  const factory = createAgentReceiverExtension(config);
  factory(pi);
  return {
    hub, state, calls, ctx, pi, config, start, shutdown, emit,
    setSendBehavior(fn) {
      sendBehavior = fn;
    },
    registration() {
      assert(hub.registrations.length > 0, "no registration yet");
      return hub.registrations[hub.registrations.length - 1];
    },
  };
}

function makeItem(h, action, text, overrides = {}) {
  const reg = h.registration();
  return {
    request_id: `${action}-${Math.random().toString(16).slice(2)}`,
    target_version: 7,
    action,
    text,
    session_id: h.state.sessionId,
    generation: reg.generation,
    ...overrides,
  };
}

async function waitResult(h, expectedIndex = h.hub.results.length) {
  await waitFor(() => h.hub.results.length > expectedIndex, 2500, "result receipt");
  return h.hub.results[h.hub.results.length - 1];
}

function submitSuccessBehavior(agent, options = {}) {
  return (text, { emit }) => {
    if (options.manualInput) {
      emit("input", { text: options.manualInput, source: "interactive" }).catch(() => {});
    }
    if (agent === "pi") {
      if (!options.skipInput) {
        emit("input", { text, source: options.inputSource || "extension" }).catch(() => {});
      }
    }
    if (!options.skipPrompt) {
      emit("before_agent_start", { type: "before_agent_start", prompt: options.promptOverride ?? text }).catch(() => {});
    }
    if (!options.skipMessage) {
      const content = options.imageContent
        ? [{ type: "text", text }, { type: "image", data: "abc" }]
        : [{ type: "text", text: options.messageTextOverride ?? text }];
      emit("message_start", { type: "message_start", message: { role: "user", content } }).catch(() => {});
    }
  };
}

async function testAgent(agent) {
  // 1. Registration + fill semantics.
  {
    const h = makeHarness(agent);
    await h.start();
    await waitFor(() => h.hub.registrations.length === 1, 1000, "registration");
    const reg = h.registration();
    eq(reg.headers["X-S2T-Role"], "agent", "register role");
    eq(reg.headers["X-S2T-Agent"], agent, "register agent header");
    eq(reg.headers["X-S2T-Protocol"], "2", "register protocol");
    eq(reg.body.session_id, "session-1", "register session id");
    eq(reg.body.client_version, agent === "pi" ? "0.73.1" : "19.7.0", "register client version");
    eq(reg.body.protocol_version, "2", "register protocol version");
    eq(reg.body.extension_version, "1.2.0", "register extension version");
    eq(reg.body.capabilities, { fill: true, submit: true }, "register declared capabilities");
    assert(!JSON.stringify(reg.body).includes("install-secret"), "install secret must not be in body");
    await waitFor(() => h.hub.activePolls >= 1 || h.hub.polls.length >= 1, 1000, "poll started");

    const fillItem = makeItem(h, "fill", SAMPLE);
    h.hub.deliver(fillItem);
    const fillRes = await waitResult(h);
    eq(fillRes.body.ok, true, "fill ok");
    eq(fillRes.body.status, "filled", "fill status");
    eq(fillRes.body.definite, true, "fill definite");
    eq(h.state.draft, SAMPLE, "fill writes exact multiline/slash/backslash text");
    eq(h.calls.setStatus, [["s2t-receiver", ""], ["s2t-receiver", undefined]],
      "fill triggers a no-op TUI status repaint without leaving footer state");
    assert(!JSON.stringify(fillRes.body).includes("leading-slash"), "result never echoes prompt text");
    assert(!JSON.stringify(fillRes.headers).includes("install-secret"), "result never echoes install secret");

    // Existing draft is refused without overwriting.
    let beforeCount = h.calls.setEditorText.length;
    h.state.draft = "keep me";
    h.hub.deliver(makeItem(h, "fill", "new text"));
    let r = await waitResult(h);
    eq(r.body.code, "draft_present", "fill draft_present");
    eq(r.body.definite, true, "draft rejection definite");
    eq(h.state.draft, "keep me", "draft preserved");
    eq(h.calls.setEditorText.length, beforeCount, "draft_present did not write");

    // Attachment-only draft is refused too.
    h.state.draft = "";
    h.state.attachments = [{ kind: "image" }];
    h.hub.deliver(makeItem(h, "fill", "attachment text"));
    r = await waitResult(h);
    eq(r.body.code, "draft_present", "attachment rejected");
    eq(h.state.draft, "", "attachment draft not overwritten");
    h.state.attachments = [];

    // Busy/queued/dialog guards refuse without writing.
    for (const [label, mutate, reset] of [
      ["busy", () => { h.state.idle = false; }, () => { h.state.idle = true; }],
      ["busy-throw", () => { h.state.throwIdle = true; }, () => { h.state.throwIdle = false; }],
      ["queued", () => { h.state.queued = true; }, () => { h.state.queued = false; }],
      ["queued-throw", () => { h.state.throwQueued = true; }, () => { h.state.throwQueued = false; }],
      ["approval", () => { h.state.approvals = [{}]; }, () => { h.state.approvals = []; }],
      ["approval-throw", () => { h.state.throwApprovals = true; }, () => { h.state.throwApprovals = false; }],
      ["plan", () => { h.state.plan = { id: "plan" }; }, () => { h.state.plan = undefined; }],
      ["dialog", () => { h.state.pendingRequests = new Map([["x", {}]]); }, () => { h.state.pendingRequests = undefined; }],
      ["dialog-throw", () => { h.state.throwPendingRequests = true; }, () => { h.state.throwPendingRequests = false; }],
    ]) {
      mutate();
      h.hub.deliver(makeItem(h, "fill", `blocked ${label}`));
      r = await waitResult(h);
      eq(r.body.ok, false, `${label} rejected`);
      eq(r.body.code, "busy", `${label} busy code`);
      eq(r.body.definite, true, `${label} definite`);
      eq(h.state.draft, "", `${label} did not write`);
      reset();
    }

    // Unknown attachment state and missing core guard APIs fail closed.
    h.state.draft = "";
    h.state.throwAttachments = true;
    h.hub.deliver(makeItem(h, "fill", "attachment unknown"));
    r = await waitResult(h);
    eq(r.body.ok, false, "attachment throw rejected");
    eq(r.body.code, "draft_present", "attachment throw code");
    eq(h.state.draft, "", "attachment throw did not write");
    h.state.throwAttachments = false;
    const origIdle = h.ctx.isIdle;
    delete (h.ctx as any).isIdle;
    h.hub.deliver(makeItem(h, "fill", "missing idle"));
    r = await waitResult(h);
    eq(r.body.ok, false, "missing isIdle rejected");
    eq(r.body.code, "busy", "missing isIdle code");
    eq(h.state.draft, "", "missing isIdle did not write");
    (h.ctx as any).isIdle = origIdle;
    const origQueued = h.ctx.hasPendingMessages;
    delete (h.ctx as any).hasPendingMessages;
    h.hub.deliver(makeItem(h, "fill", "missing queue"));
    r = await waitResult(h);
    eq(r.body.ok, false, "missing hasPendingMessages rejected");
    eq(r.body.code, "busy", "missing hasPendingMessages code");
    eq(h.state.draft, "", "missing hasPendingMessages did not write");
    (h.ctx as any).hasPendingMessages = origQueued;

    // Read-back mismatch becomes unknown fill_unverified; set throw becomes fill_failed.
    h.state.transform = (t) => `${t}!`;
    h.hub.deliver(makeItem(h, "fill", "unverified"));
    r = await waitResult(h);
    eq(r.body.status, "unknown", "fill readback mismatch unknown");
    eq(r.body.definite, false, "fill readback mismatch indefinite");
    eq(r.body.code, "fill_unverified", "fill readback mismatch code");
    h.state.transform = null;
    h.state.draft = "";
    h.state.throwSet = true;
    h.hub.deliver(makeItem(h, "fill", "fail"));
    r = await waitResult(h);
    eq(r.body.code, "fill_failed", "fill throw failed");
    eq(r.body.definite, true, "fill throw definite");
    h.state.throwSet = false;
    h.state.draft = "";

    // Session switch/generation mismatch never writes.
    h.hub.deliver(makeItem(h, "fill", "stale generation", { generation: reg.generation + 99 }));
    r = await waitResult(h);
    eq(r.body.code, "identity_invalid", "generation mismatch rejected");
    eq(h.state.draft, "", "generation mismatch did not write");
    h.hub.deliver(makeItem(h, "fill", "wrong session", { session_id: "other-session" }));
    r = await waitResult(h);
    eq(r.body.code, "identity_invalid", "session mismatch rejected");
    eq(h.state.draft, "", "session mismatch did not write");

    await h.shutdown();
  }

  // 2. Submit correlation and guards.
  {
    const h = makeHarness(agent);
    await h.start();
    await waitFor(() => h.hub.registrations.length === 1, 1000, "registration");
    await waitFor(() => h.hub.polls.length >= 1, 1000, "poll");
    h.setSendBehavior(submitSuccessBehavior(agent));
    const submitText = "/slash not command \\ 中文\n\nline2";
    h.hub.deliver(makeItem(h, "submit", submitText));
    let r = await waitResult(h);
    eq(r.body.ok, true, "submit ok");
    eq(r.body.status, "submitted", "submit status");
    eq(r.body.definite, true, "submit definite");
    eq(h.calls.sendUserMessage.length, 1, "sendUserMessage called once");
    eq(h.calls.sendUserMessage[0].text, submitText, "submit text exact including leading slash");
    assert(!JSON.stringify(r.body).includes("slash not command"), "submit result no text");

    // Draft/attachments/busy/queued/dialog block submit before sendUserMessage.
    for (const [label, mutate, reset, code] of [
      ["draft", () => { h.state.draft = "existing"; }, () => { h.state.draft = ""; }, "draft_present"],
      ["attachments", () => { h.state.attachments = [{}]; }, () => { h.state.attachments = []; }, "draft_present"],
      ["busy", () => { h.state.idle = false; }, () => { h.state.idle = true; }, "busy"],
      ["busy-throw", () => { h.state.throwIdle = true; }, () => { h.state.throwIdle = false; }, "busy"],
      ["queued", () => { h.state.queued = true; }, () => { h.state.queued = false; }, "busy"],
      ["queued-throw", () => { h.state.throwQueued = true; }, () => { h.state.throwQueued = false; }, "busy"],
      ["approval", () => { h.state.approvals = [{}]; }, () => { h.state.approvals = []; }, "busy"],
      ["approval-throw", () => { h.state.throwApprovals = true; }, () => { h.state.throwApprovals = false; }, "busy"],
      ["dialog", () => { h.state.pendingRequests = new Map([["x", {}]]); }, () => { h.state.pendingRequests = undefined; }, "busy"],
      ["dialog-throw", () => { h.state.throwPendingRequests = true; }, () => { h.state.throwPendingRequests = false; }, "busy"],
    ]) {
      mutate();
      const before = h.calls.sendUserMessage.length;
      h.hub.deliver(makeItem(h, "submit", `blocked ${label}`));
      r = await waitResult(h);
      eq(r.body.ok, false, `${label} submit rejected`);
      eq(r.body.code, code, `${label} submit code`);
      eq(h.calls.sendUserMessage.length, before, `${label} submit not sent`);
      reset();
    }

    // Manual input interleaved -> unknown, never success.
    h.state.draft = "";
    h.setSendBehavior(submitSuccessBehavior(agent, { manualInput: "manual text" }));
    h.hub.deliver(makeItem(h, "submit", "interleaved"));
    r = await waitResult(h);
    eq(r.body.ok, false, "mixed input not success");
    eq(r.body.status, "unknown", "mixed input unknown");
    eq(r.body.definite, false, "mixed input indefinite");

    // Missing message event -> timeout unknown.
    h.setSendBehavior(() => {});
    h.hub.deliver(makeItem(h, "submit", "no events"));
    r = await waitResult(h);
    eq(r.body.status, "unknown", "missing event unknown");
    eq(r.body.code, "submit_unverified", "missing event code");
    eq(r.body.definite, false, "missing event indefinite");

    // Mismatched prompt/content or image content -> unknown.
    for (const behavior of [
      submitSuccessBehavior(agent, { promptOverride: "someone else" }),
      submitSuccessBehavior(agent, { messageTextOverride: "someone else" }),
      submitSuccessBehavior(agent, { imageContent: true }),
    ]) {
      h.setSendBehavior(behavior);
      h.hub.deliver(makeItem(h, "submit", "mismatch"));
      r = await waitResult(h);
      eq(r.body.status, "unknown", "mismatch submit unknown");
      eq(r.body.definite, false, "mismatch submit indefinite");
    }
    if (agent === "pi") {
      h.setSendBehavior(submitSuccessBehavior("pi", { skipInput: true }));
      h.hub.deliver(makeItem(h, "submit", "no input event"));
      r = await waitResult(h);
      eq(r.body.status, "unknown", "pi requires extension input event");
    }

    // sendUserMessage throw -> unknown, no success.
    h.setSendBehavior(() => { throw new Error("boom"); });
    h.hub.deliver(makeItem(h, "submit", "throw"));
    r = await waitResult(h);
    eq(r.body.ok, false, "throwing send is not success");
    eq(r.body.status, "unknown", "throwing send unknown");

    await h.shutdown();
  }

  // 2b. A context change during the long poll is re-read before action; the
  // stale target item must be rejected rather than written into the new context.
  {
    const h = makeHarness(agent);
    await h.start();
    await waitFor(() => h.hub.registrations.length === 1, 1000, "stale-ctx registration");
    await waitFor(() => h.hub.activePolls >= 1 || h.hub.polls.length >= 1, 1000, "stale-ctx poll");
    const ctx2 = {
      ...h.ctx,
      hasUI: true,
      sessionManager: { getSessionId: () => "session-switched-without-start" },
      ui: h.ctx.ui,
      isIdle: () => true,
      hasPendingMessages: () => false,
      getPendingToolApprovals: () => [],
      getPendingPlanReview: () => undefined,
    };
    await h.emit("input", { type: "input", text: "", source: "user" }, ctx2);
    h.hub.deliver(makeItem(h, "fill", "stale ctx must not write"));
    const r = await waitResult(h);
    eq(r.body.ok, false, "stale poll ctx rejected");
    eq(r.body.code, "identity_invalid", "stale poll ctx code");
    eq(h.state.draft, "", "stale poll ctx did not write");
    await h.shutdown();
  }

  // 3. Subagent/non-UI context never registers; reload/switch replaces session with a new instance id.
  {
    const sub = makeHarness(agent);
    sub.state.hasUI = false;
    await sub.start();
    await sleep(40);
    eq(sub.hub.registrations.length, 0, "non-UI/subagent context must not register");
    await sub.shutdown();

    const h = makeHarness(agent);
    await h.start();
    await waitFor(() => h.hub.registrations.length === 1, 1000, "first registration");
    await waitFor(() => h.hub.activePolls >= 1, 1000, "long poll active");
    const firstInstance = h.registration().body.instance_id;
    h.state.sessionId = "session-2";
    await h.start();
    await waitFor(() => h.hub.registrations.length === 2, 1500, "reload registration");
    await waitFor(() => h.hub.polls.filter((p) => p.headers["X-S2T-Key"] === h.hub.registrations[1].keyId).length >= 1,
      1500, "new poll started");
    const second = h.registration();
    eq(second.body.session_id, "session-2", "reload registers new session");
    assert(second.body.instance_id !== firstInstance, "reload uses a new extension instance id");
    assert(second.secret !== h.hub.registrations[0].secret, "reload uses new session credential");
    const pollsAfterReload = h.hub.polls.length;
    await sleep(80);
    const pollsNow = h.hub.polls.length;
    assert(pollsNow - pollsAfterReload <= 1, "only one active poll loop after reload (no duplicate loops)");
    await h.shutdown();
    const regs = h.hub.registrations.length;
    await sleep(40);
    eq(h.hub.registrations.length, regs, "shutdown stops re-registration");
  }

  // 4. Capability declaration reflects missing sendUserMessage / editor APIs.
  {
    const hub = makeFakeHub();
    const ctx = {
      hasUI: true,
      sessionManager: { getSessionId: () => "cap-session" },
      ui: { getEditorText: () => "", setEditorText: () => {} },
      isIdle: () => true,
      hasPendingMessages: () => false,
    };
    const handlers = new Map();
    const pi = {
      on(name, fn) { if (!handlers.has(name)) handlers.set(name, []); handlers.get(name).push(fn); },
      sendUserMessage() {},
    };
    const factory = createAgentReceiverExtension({
      agent, hubUrl: "http://127.0.0.1:1", agentSecret: "secret",
      clientVersion: agent === "pi" ? "0.73.1" : "19.7.0", extensionVersion: "1.2.0",
      fetchImpl: hub.fetch, retryBaseMs: 5,
    });
    factory(pi);
    for (const fn of handlers.get("session_start") || []) await fn({}, ctx);
    await waitFor(() => hub.registrations.length === 1, 1000, "cap registration");
    eq(hub.registrations[0].body.capabilities, { fill: true, submit: true }, "both capabilities declared");
    await waitFor(() => hub.polls.length >= 1, 1000, "cap poll");
    hub.abortAll();
  }
}


const LOCATION_ENV_KEYS = [
  "TMUX", "TMUX_PANE",
  "CMUX_TUI_TERMINAL_ID", "CMUX_SURFACE_ID", "CMUX_WORKSPACE_ID",
  "SSH_TTY", "SSH_CONNECTION",
];

function snapshotEnv(keys: string[]): Record<string, string | undefined> {
  const out: Record<string, string | undefined> = {};
  for (const k of keys) out[k] = process.env[k];
  return out;
}

function restoreEnv(saved: Record<string, string | undefined>): void {
  for (const k of Object.keys(saved)) {
    if (saved[k] === undefined) delete process.env[k];
    else process.env[k] = saved[k];
  }
}

function clearLocationEnv(): void {
  for (const k of LOCATION_ENV_KEYS) delete process.env[k];
}

async function testTmuxLocationReporting() {
  const saved = snapshotEnv(LOCATION_ENV_KEYS);
  try {
    for (const agent of ["pi", "omp"]) {
      clearLocationEnv();
      const h = makeHarness(agent);
      await h.start();
      await waitFor(() => h.hub.registrations.length === 1, 1000, "non-tmux registration");
      assert(h.registration().body.location === undefined, "no location outside tmux");
      await h.shutdown();
      process.env.TMUX = "/tmp/tmux-1000/default,4321,0";
      process.env.TMUX_PANE = "%7";
      const h2 = makeHarness(agent);
      await h2.start();
      await waitFor(() => h2.hub.registrations.length === 1, 1000, "tmux registration");
      eq(h2.registration().body.location, {
        type: "tmux",
        pane_id: "%7",
        socket: "/tmp/tmux-1000/default",
        server_pid: 4321,
      }, "extension reports tmux location object");
      await h2.shutdown();
      delete process.env.TMUX;
      delete process.env.TMUX_PANE;
    }
  } finally {
    restoreEnv(saved);
  }
}

async function testSshTtyLocationReporting() {
  const saved = snapshotEnv(LOCATION_ENV_KEYS);
  try {
    for (const agent of ["pi", "omp"]) {
      clearLocationEnv();
      process.env.SSH_TTY = "/dev/pts/2";
      process.env.SSH_CONNECTION = "192.0.2.1 40000 192.0.2.2 22";
      const h = makeHarness(agent);
      await h.start();
      await waitFor(() => h.hub.registrations.length === 1, 1000, `${agent} ssh registration`);
      eq(h.registration().body.location, { type: "ssh_tty", tty: "/dev/pts/2" },
        `${agent} reports bare ssh_tty location`);
      eq(h.registration().body.surface_id, "", `${agent} no cmux surface in ssh_tty`);
      eq(h.registration().body.workspace_id, "", `${agent} no cmux workspace in ssh_tty`);
      await h.shutdown();

      clearLocationEnv();
      process.env.SSH_CONNECTION = "192.0.2.1 40000 192.0.2.2 22";
      const hConn = makeHarness(agent);
      await hConn.start();
      await waitFor(() => hConn.hub.registrations.length === 1, 1000, `${agent} ssh_connection-only`);
      eq(hConn.registration().body.location, { type: "ssh_tty" },
        `${agent} ssh_connection without SSH_TTY omits tty key`);
      await hConn.shutdown();

      clearLocationEnv();
      process.env.TMUX = "/tmp/tmux-1000/default,4321,0";
      process.env.TMUX_PANE = "%7";
      process.env.SSH_TTY = "/dev/pts/2";
      process.env.SSH_CONNECTION = "192.0.2.1 40000 192.0.2.2 22";
      const hTmux = makeHarness(agent);
      await hTmux.start();
      await waitFor(() => hTmux.hub.registrations.length === 1, 1000, `${agent} tmux+ssh`);
      eq(hTmux.registration().body.location, {
        type: "tmux", pane_id: "%7", socket: "/tmp/tmux-1000/default", server_pid: 4321,
      }, `${agent} tmux location wins over ssh_tty`);
      await hTmux.shutdown();

      for (const cmuxKey of ["CMUX_SURFACE_ID", "CMUX_TUI_TERMINAL_ID", "CMUX_WORKSPACE_ID"]) {
        clearLocationEnv();
        process.env[cmuxKey] = "cmux-value-1";
        process.env.SSH_TTY = "/dev/pts/2";
        process.env.SSH_CONNECTION = "192.0.2.1 40000 192.0.2.2 22";
        const hCmux = makeHarness(agent);
        await hCmux.start();
        await waitFor(() => hCmux.hub.registrations.length === 1, 1000, `${agent} cmux+ssh ${cmuxKey}`);
        assert(hCmux.registration().body.location === undefined,
          `${agent} cmux ${cmuxKey} must not downgrade to ssh_tty`);
        await hCmux.shutdown();
      }

      clearLocationEnv();
      const hLocal = makeHarness(agent);
      await hLocal.start();
      await waitFor(() => hLocal.hub.registrations.length === 1, 1000, `${agent} non-ssh`);
      assert(hLocal.registration().body.location === undefined,
        `${agent} no ssh env must omit location`);
      await hLocal.shutdown();

      // Unsupported ssh_tty (403 ssh_tty_unsupported) stops permanently.
      clearLocationEnv();
      process.env.SSH_TTY = "/dev/pts/2";
      const hUnsup = makeHarness(agent);
      hUnsup.hub.registerStatus = 403;
      hUnsup.hub.registerError = "ssh_tty_unsupported";
      await hUnsup.start();
      await waitFor(() => hUnsup.hub.registrations.length === 1, 1000, `${agent} unsupported reg`);
      await sleep(80);
      eq(hUnsup.hub.registrations.length, 1, `${agent} ssh_tty_unsupported stops retrying`);
      await hUnsup.shutdown();

      // Transient identity errors (not_foreground) back off and retry with same hint.
      clearLocationEnv();
      process.env.SSH_TTY = "/dev/pts/2";
      const hFg = makeHarness(agent);
      hFg.hub.registerStatus = 403;
      hFg.hub.registerError = "not_foreground";
      await hFg.start();
      await waitFor(() => hFg.hub.registrations.length >= 2, 1500, `${agent} not_foreground retry`);
      hFg.hub.registerStatus = 200;
      hFg.hub.registerError = null;
      await waitFor(() => hFg.hub.polls.length >= 1, 1500, `${agent} recovers after foreground`);
      eq(hFg.registration().body.location, { type: "ssh_tty", tty: "/dev/pts/2" },
        `${agent} retry keeps ssh_tty hint`);
      await hFg.shutdown();
    }
  } finally {
    restoreEnv(saved);
  }
}

async function testRenderedTemplates() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "s2t-ext-render-"));
  try {
    for (const agent of ["pi", "omp"]) {
      const dir = path.join(tmp, agent);
      fs.mkdirSync(dir, { recursive: true });
      const shared = fs.readFileSync(path.join(ROOT, "receiver", "extensions", "shared.ts"), "utf8");
      let entry = fs.readFileSync(path.join(ROOT, "receiver", "extensions", `${agent}.ts`), "utf8");
      entry = entry.replace("__S2T_HUB_URL__", "http://127.0.0.1:9")
        .replace("__S2T_AGENT_SECRET__", `render-secret-${agent}`)
        .replace("__S2T_CLIENT_VERSION__", agent === "pi" ? "0.73.1" : "19.7.0")
        .replace("__S2T_EXTENSION_VERSION__", "1.2.0");
      assert(!entry.includes("__S2T_"), "all placeholders replaced");
      assert(!entry.includes("control_token"), "rendered entry has no control token concept");
      fs.writeFileSync(path.join(dir, "shared.ts"), shared);
      fs.writeFileSync(path.join(dir, "index.ts"), entry);
      const mod = await import(`${pathToFileURL(path.join(dir, "index.ts")).href}?v=${Date.now()}`);
      assert(typeof mod.default === "function", `rendered ${agent} entry exports a factory`);
      const pi = { on() {}, sendUserMessage() {} };
      mod.default(pi);
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

async function main() {
  await testAgent("pi");
  console.log("PASS agent extension: pi");
  await testAgent("omp");
  console.log("PASS agent extension: omp");
  await testTmuxLocationReporting();
  console.log("PASS agent extension: tmux location");
  await testSshTtyLocationReporting();
  console.log("PASS agent extension: ssh_tty location");
  await testRenderedTemplates();
  console.log("PASS agent extension: rendered templates");
  console.log("PASS agent extensions integration suite");
}

main().then(() => process.exit(0)).catch((err) => {
  console.error(err && err.stack ? err.stack : err);
  process.exit(1);
});
