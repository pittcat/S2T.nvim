// S2T.nvim Pi / OMP in-session receiver extension (protocol v2, agent role).
//
// The rendered entry files (pi.ts / omp.ts) inject the hub URL, that agent's own
// install secret, diagnostic client version, and extension version. Control tokens and Claude
// bootstrap credentials are never present here. Every request is HMAC-SHA256
// signed; prompt text only travels in loopback JSON and is cleared by the hub on
// delivery. Actions execute in the client process after checking the current
// session context, editor draft, queue/approval/dialog state and idle status,
// then report a receipt correlated to this request.

import { createHash, createHmac, randomBytes } from "node:crypto";

export interface AgentExtensionConfig {
  agent: "pi" | "omp";
  hubUrl: string;
  agentSecret: string;
  clientVersion: string;
  extensionVersion: string;
  // Test-only overrides (never rendered by the installer):
  fetchImpl?: typeof fetch;
  randomHex?: (bytes: number) => string;
  now?: () => number;
  submitTimeoutMs?: number;
  retryBaseMs?: number;
}

interface Reply {
  ok: boolean;
  status: string;
  definite: boolean;
  code?: string;
  message?: string;
}

interface SessionCreds {
  keyId: string;
  secret: string;
  generation: number;
  expiresAt: number;
  actions: string[];
}

interface PendingSubmit {
  requestId: string;
  text: string;
  inputSeen: boolean;
  promptSeen: boolean;
  resolve: (reply: Reply) => void;
  timer: any;
  settled: boolean;
}

const PROTOCOL_VERSION = "2";

function defaultRandomHex(bytes: number): string {
  return randomBytes(bytes).toString("hex");
}

function sha256Hex(raw: string): string {
  return createHash("sha256").update(raw, "utf8").digest("hex");
}

function hmacHex(secret: string, message: string): string {
  return createHmac("sha256", secret).update(message, "utf8").digest("hex");
}

function isThenable(value: any): boolean {
  return !!value && (typeof value === "object" || typeof value === "function")
    && typeof value.then === "function";
}

function messageText(content: any): string | null {
  if (typeof content === "string") {
    return content;
  }
  if (!Array.isArray(content)) {
    return null;
  }
  const parts: string[] = [];
  for (const item of content) {
    if (typeof item === "string") {
      parts.push(item);
    } else if (item && item.type === "text" && typeof item.text === "string") {
      parts.push(item.text);
    } else {
      // Images/tool/other content mean this is not the plain single-text user
      // message we submitted; refuse to correlate a success receipt.
      return null;
    }
  }
  return parts.join("");
}

function nonEmptyCollection(value: any): boolean {
  if (value === undefined || value === null) {
    return false;
  }
  if (Array.isArray(value)) {
    return value.length > 0;
  }
  if (typeof value === "number") {
    return value > 0;
  }
  if (typeof value.size === "number") {
    return value.size > 0;
  }
  if (typeof value.length === "number") {
    return value.length > 0;
  }
  return !!value;
}

export function createAgentReceiverExtension(config: AgentExtensionConfig) {
  const agent = config.agent;
  const extensionVersion = config.extensionVersion || "1.3.0";
  const fetchFn = config.fetchImpl || ((...args: any[]) => (globalThis as any).fetch(...args));
  const randomHexFn = config.randomHex || defaultRandomHex;
  const nowFn = config.now || (() => Date.now());
  const submitTimeoutMs = config.submitTimeoutMs || 1800;
  const retryBaseMs = config.retryBaseMs || 150;
  const hubBase = String(config.hubUrl || "").replace(/\/+$/, "");

  return function extensionFactory(pi: any) {
    let lifecycle = 0;
    let stopped = false;
    let activeCtx: any = null;
    let boundSessionId = "";
    let instanceId = "";
    let creds: SessionCreds | null = null;
    let serverWaitMaxMs = 15000;
    let sessionExpiresMs = 30000;
    let backoffAttempt = 0;
    let agentBusy = false;
    let pendingSubmit: PendingSubmit | null = null;
    const controllers = new Set<any>();

    function abortControllers(): void {
      for (const controller of Array.from(controllers)) {
        try {
          controller.abort();
        } catch (err) {
          // ignore
        }
      }
      controllers.clear();
    }

    function sessionIdOf(ctx: any): string {
      try {
        if (ctx && ctx.sessionManager && typeof ctx.sessionManager.getSessionId === "function") {
          const id = ctx.sessionManager.getSessionId();
          return typeof id === "string" ? id : "";
        }
      } catch (err) {
        // ignore
      }
      return "";
    }

    function isMainInteractiveContext(ctx: any): boolean {
      if (!ctx || ctx.hasUI !== true) {
        return false;
      }
      if (ctx.isSubagent === true || ctx.subagent === true) {
        return false;
      }
      if (ctx.toolContext !== undefined && ctx.toolContext !== null) {
        return false;
      }
      if (!ctx.sessionManager || typeof ctx.sessionManager.getSessionId !== "function") {
        return false;
      }
      return sessionIdOf(ctx) !== "";
    }

    function declaredCapabilities(ctx: any): { fill: boolean; submit: boolean } {
      // Capability gating is based on the live adapter surface, not on the
      // client version string. preActionCheck also depends on these state
      // probes, so declare an action only when its whole synchronous guard is
      // available in this client build.
      const interactive = isMainInteractiveContext(ctx);
      const editor = !!(ctx && ctx.ui
        && typeof ctx.ui.getEditorText === "function"
        && typeof ctx.ui.setEditorText === "function");
      const stateProbes = !!(ctx
        && typeof ctx.hasPendingMessages === "function"
        && typeof ctx.isIdle === "function");
      const canFill = interactive && editor && stateProbes;
      const canSubmit = canFill && typeof pi.sendUserMessage === "function";
      return { fill: canFill, submit: canSubmit };
    }

    interface StateProbe {
      known: boolean;
      value: boolean;
    }

    function probeBooleanMethod(obj: any, name: string): StateProbe {
      if (!obj || typeof obj[name] !== "function") {
        return { known: false, value: false };
      }
      try {
        const value = obj[name]();
        if (typeof value !== "boolean") {
          return { known: false, value: false };
        }
        return { known: true, value };
      } catch (err) {
        return { known: false, value: false };
      }
    }

    function dialogState(ctx: any): StateProbe {
      if (!ctx) {
        return { known: false, value: false };
      }
      if (typeof ctx.getPendingToolApprovals === "function") {
        try {
          const approvals = ctx.getPendingToolApprovals();
          if (nonEmptyCollection(approvals)) {
            return { known: true, value: true };
          }
        } catch (err) {
          return { known: false, value: false };
        }
      }
      if (typeof ctx.getPendingPlanReview === "function") {
        try {
          const plan = ctx.getPendingPlanReview();
          if (plan !== undefined && plan !== null) {
            return { known: true, value: true };
          }
        } catch (err) {
          return { known: false, value: false };
        }
      }
      let ui: any;
      try {
        ui = ctx.ui;
      } catch (err) {
        return { known: false, value: false };
      }
      if (!ui) {
        return { known: true, value: false };
      }
      for (const name of ["hasOpenDialog", "isDialogOpen"]) {
        if (typeof ui[name] === "function") {
          try {
            const value = ui[name]();
            if (typeof value !== "boolean") {
              return { known: false, value: false };
            }
            if (value) {
              return { known: true, value: true };
            }
          } catch (err) {
            return { known: false, value: false };
          }
        }
      }
      for (const name of ["askDialogActive", "formDialogActive"]) {
        try {
          const value = ui[name];
          if (value === true) {
            return { known: true, value: true };
          }
          if (value !== undefined && value !== false) {
            return { known: false, value: false };
          }
        } catch (err) {
          return { known: false, value: false };
        }
      }
      for (const name of ["pendingRequests", "openDialogs"]) {
        try {
          const value = ui[name];
          if (value !== undefined) {
            if (nonEmptyCollection(value)) {
              return { known: true, value: true };
            }
          }
        } catch (err) {
          return { known: false, value: false };
        }
      }
      return { known: true, value: false };
    }

    function queuedState(ctx: any): StateProbe {
      return probeBooleanMethod(ctx, "hasPendingMessages");
    }

    function idleState(ctx: any): StateProbe {
      if (agentBusy) {
        return { known: true, value: false };
      }
      return probeBooleanMethod(ctx, "isIdle");
    }

    function attachmentState(ctx: any): StateProbe {
      let sources: any[] = [];
      try {
        if (ctx && ctx.ui) {
          if (ctx.ui.composer) {
            sources.push(ctx.ui.composer);
          }
          sources.push(ctx.ui);
        }
        if (ctx) {
          sources.push(ctx);
        }
      } catch (err) {
        return { known: false, value: false };
      }
      for (const source of sources) {
        if (!source) {
          continue;
        }
        for (const name of [
          "getAttachedImages", "getPendingImages", "getAttachments", "getMedia",
          "getPendingMedia", "getComposerAttachments",
        ]) {
          let getter: any;
          try {
            getter = source[name];
          } catch (err) {
            return { known: false, value: false };
          }
          if (typeof getter === "function") {
            try {
              const value = getter.call(source);
              if (nonEmptyCollection(value)) {
                return { known: true, value: true };
              }
            } catch (err) {
              return { known: false, value: false };
            }
          }
        }
        for (const prop of ["pendingImages", "pendingMedia", "attachments"]) {
          let value: any;
          try {
            value = source[prop];
          } catch (err) {
            return { known: false, value: false };
          }
          if (value !== undefined && nonEmptyCollection(value)) {
            return { known: true, value: true };
          }
        }
      }
      return { known: true, value: false };
    }

    function fail(code: string, message: string, definite = true,
      status?: string): Reply {
      const resolvedStatus = status || (definite ? "failed" : "unknown");
      return {
        ok: false,
        status: resolvedStatus,
        definite,
        code,
        message,
      };
    }

    function preActionCheck(ctx: any, item: any): Reply | null {
      if (!isMainInteractiveContext(ctx)) {
        return fail("composer_unavailable", "当前不是可写入的交互主会话，已拒绝写入");
      }
      if (boundSessionId === "" || boundSessionId !== sessionIdOf(ctx)) {
        return fail("identity_invalid", "当前会话已切换，拒绝写入", true);
      }
      if (item && item.session_id !== undefined && item.session_id !== null
        && String(item.session_id) !== boundSessionId) {
        return fail("identity_invalid", "请求目标会话与当前会话不一致，拒绝写入", true);
      }
      if (item && item.generation !== undefined && item.generation !== null
        && creds && creds.generation !== undefined
        && String(item.generation) !== String(creds.generation)) {
        return fail("identity_invalid", "注册代次不一致，拒绝写入", true);
      }
      if (pendingSubmit) {
        return fail("busy", "目标正在处理上一次提交，已拒绝写入", true);
      }
      const dialog = dialogState(ctx);
      if (!dialog.known) {
        return fail("busy", "目标弹窗或授权状态未知，已拒绝写入", true);
      }
      if (dialog.value) {
        return fail("busy", "目标存在待处理弹窗或授权，已拒绝写入", true);
      }
      const queued = queuedState(ctx);
      if (!queued.known) {
        return fail("busy", "目标排队状态未知，已拒绝写入", true);
      }
      if (queued.value) {
        return fail("busy", "目标有排队待处理消息，已拒绝写入", true);
      }
      const idle = idleState(ctx);
      if (!idle.known) {
        return fail("busy", "目标忙碌状态未知，已拒绝写入", true);
      }
      if (!idle.value) {
        return fail("busy", "目标忙碌或对话进行中，已拒绝写入", true);
      }
      return null;
    }

    function settlePending(outcome: "submitted" | "unknown", code?: string): void {
      const pending = pendingSubmit;
      if (!pending || pending.settled) {
        return;
      }
      pending.settled = true;
      if (pending.timer) {
        clearTimeout(pending.timer);
        pending.timer = null;
      }
      pendingSubmit = null;
      if (outcome === "submitted") {
        pending.resolve({ ok: true, status: "submitted", definite: true });
      } else {
        pending.resolve(fail(
          code || "submit_unverified",
          code === "submit_mixed"
            ? "提交过程中混入其他输入或上下文变化，结果未知；请先核对接收端，禁止自动重试"
            : "提交调用已发起但未确认用户消息事件，结果未知；请先核对接收端，禁止自动重试",
          false,
          "unknown",
        ));
      }
    }

    function handleFill(item: any, ctx: any): Reply {
      const pre = preActionCheck(ctx, item);
      if (pre) {
        return pre;
      }
      if (!ctx.ui || typeof ctx.ui.getEditorText !== "function"
        || typeof ctx.ui.setEditorText !== "function") {
        return fail("composer_unavailable", "目标输入框接口不可用，已拒绝写入");
      }
      // The read/check/write/readback must stay in one synchronous operation.
      let before: string;
      try {
        before = ctx.ui.getEditorText();
      } catch (err) {
        return fail("composer_unavailable", "读取目标草稿失败，已拒绝写入");
      }
      if (typeof before !== "string") {
        return fail("composer_unavailable", "目标草稿状态未知，已拒绝写入");
      }
      if (before.length > 0) {
        return fail("draft_present", "目标输入框已有草稿，已拒绝覆盖");
      }
      const attachments = attachmentState(ctx);
      if (!attachments.known) {
        return fail("draft_present", "目标附件状态未知，已拒绝写入");
      }
      if (attachments.value) {
        return fail("draft_present", "目标输入框存在附件，已拒绝覆盖");
      }
      try {
        ctx.ui.setEditorText(item.text);
        const after = ctx.ui.getEditorText();
        if (after === item.text) {
          // Pi 0.73.1 updates editor text without requesting a TUI repaint when
          // the screen is idle. A no-op status toggle forces a repaint while
          // leaving no persistent footer entry.
          if (typeof ctx.ui.setStatus === "function") {
            try {
              ctx.ui.setStatus("s2t-receiver", "");
              ctx.ui.setStatus("s2t-receiver", undefined);
            } catch (err) {
              // Non-fatal on clients without status support.
            }
          }
          return { ok: true, status: "filled", definite: true };
        }
        return fail("fill_unverified", "填入后回读不一致，结果未知；请先核对接收端", false, "unknown");
      } catch (err) {
        let after: any = null;
        try {
          after = ctx.ui.getEditorText();
        } catch (err2) {
          after = null;
        }
        if (after === item.text) {
          return { ok: true, status: "filled", definite: true };
        }
        return fail("fill_failed", "填入失败，未确认写入");
      }
    }

    async function handleSubmit(item: any, ctx: any): Promise<Reply> {
      const pre = preActionCheck(ctx, item);
      if (pre) {
        return pre;
      }
      if (!ctx.ui || typeof ctx.ui.getEditorText !== "function") {
        return fail("composer_unavailable", "目标输入框接口不可用，已拒绝写入");
      }
      if (typeof pi.sendUserMessage !== "function") {
        return fail("unsupported_action", "当前客户端没有可验证的提交接口");
      }
      let draft: string;
      try {
        draft = ctx.ui.getEditorText();
      } catch (err) {
        return fail("composer_unavailable", "读取目标草稿失败，已拒绝写入");
      }
      if (typeof draft !== "string") {
        return fail("composer_unavailable", "目标草稿状态未知，已拒绝写入");
      }
      if (draft.length > 0) {
        return fail("draft_present", "目标输入框已有草稿，已拒绝覆盖");
      }
      const attachments = attachmentState(ctx);
      if (!attachments.known) {
        return fail("draft_present", "目标附件状态未知，已拒绝写入");
      }
      if (attachments.value) {
        return fail("draft_present", "目标输入框存在附件，已拒绝覆盖");
      }
      // Re-check all synchronous guards immediately before invoking submit.
      const dialogAgain = dialogState(ctx);
      const queuedAgain = queuedState(ctx);
      const idleAgain = idleState(ctx);
      if (pendingSubmit || !dialogAgain.known || dialogAgain.value
        || !queuedAgain.known || queuedAgain.value
        || !idleAgain.known || !idleAgain.value) {
        return fail("busy", "目标状态已变化（忙碌/排队/弹窗）或未知，已拒绝写入");
      }
      if (boundSessionId === "" || boundSessionId !== sessionIdOf(ctx)) {
        return fail("identity_invalid", "当前会话已切换，拒绝写入", true);
      }
      const expectedSession = boundSessionId;
      return await new Promise<Reply>((resolve) => {
        const pending: PendingSubmit = {
          requestId: String(item.request_id || ""),
          text: String(item.text),
          inputSeen: false,
          promptSeen: false,
          resolve,
          timer: null,
          settled: false,
        };
        pendingSubmit = pending;
        pending.timer = setTimeout(() => {
          if (pendingSubmit === pending) {
            settlePending("unknown", "submit_unverified");
          }
        }, submitTimeoutMs);
        try {
          // sendUserMessage returning only proves the call was initiated; the
          // receipt is produced by correlated input/prompt/message events below.
          pi.sendUserMessage(item.text);
        } catch (err) {
          if (pendingSubmit === pending) {
            settlePending("unknown", "submit_unverified");
          }
          return;
        }
        // If the caller made sendUserMessage synchronous (mock/test host), no
        // further action is needed here; events settle the promise.
        void expectedSession;
      });
    }

    async function handleItem(item: any, ctx: any, token: number): Promise<Reply> {
      if (!item || (item.action !== "fill" && item.action !== "submit")) {
        return fail("unsupported_action", "接收端不支持该动作");
      }
      if (token !== lifecycle || stopped) {
        return fail("identity_invalid", "扩展生命周期已变化，拒绝写入", true);
      }
      if (item.action === "fill") {
        return handleFill(item, ctx);
      }
      return await handleSubmit(item, ctx);
    }

    function signHeaders(path: string, raw: string, role: string, secret: string,
      keyId: string): Record<string, string> {
      const nonce = randomHexFn(16);
      const ts = String(nowFn());
      const canonical = [
        "s2t-receiver-v2", "POST", path, role, nonce, ts, sha256Hex(raw),
      ].join("\n");
      const headers: Record<string, string> = {
        "Content-Type": "application/json",
        "X-S2T-Protocol": PROTOCOL_VERSION,
        "X-S2T-Role": role,
        "X-S2T-Nonce": nonce,
        "X-S2T-Ts": ts,
        "X-S2T-Mac": hmacHex(secret, canonical),
      };
      if (keyId) {
        headers["X-S2T-Key"] = keyId;
      }
      if (role === "agent") {
        headers["X-S2T-Agent"] = agent;
      }
      return headers;
    }

    async function signedPost(path: string, body: any, role: string, secret: string,
      keyId: string, timeoutMs: number, token: number): Promise<any> {
      if (token !== lifecycle || stopped) {
        return { status: 0, ok: false, data: null, transportError: "stopped" };
      }
      const raw = JSON.stringify(body === undefined ? {} : body);
      const headers = signHeaders(path, raw, role, secret, keyId || "");
      const controller = new AbortController();
      controllers.add(controller);
      let timer: any = null;
      const timedOut = new Promise<any>((resolve) => {
        timer = setTimeout(() => {
          try {
            controller.abort();
          } catch (err) {
            // ignore
          }
          resolve({ timedOut: true });
        }, Math.max(100, timeoutMs));
      });
      const fetchPromise = Promise.resolve()
        .then(() => fetchFn(hubBase + path, {
          method: "POST",
          headers,
          body: raw,
          signal: controller.signal,
        } as any))
        .then(async (res: any) => {
          const text = await res.text();
          let data: any = null;
          if (text) {
            try {
              data = JSON.parse(text);
            } catch (err) {
              data = null;
            }
          }
          return { status: res.status || 0, ok: !!res.ok, data, timedOut: false };
        })
        .catch(() => ({ status: 0, ok: false, data: null, timedOut: false }));
      const result: any = await Promise.race([fetchPromise, timedOut]);
      if (timer) {
        clearTimeout(timer);
      }
      controllers.delete(controller);
      if (result && result.timedOut) {
        // Wait briefly for the underlying request to settle before the loop
        // starts another poll, avoiding accumulated hung requests.
        await Promise.race([
          fetchPromise,
          new Promise((resolve) => setTimeout(resolve, 50)),
        ]);
        return { status: 0, ok: false, data: null, transportError: "timeout" };
      }
      return result;
    }

    function nextBackoff(): number {
      const exp = Math.min(backoffAttempt, 6);
      backoffAttempt += 1;
      const raw = Math.min(5000, retryBaseMs * Math.pow(2, exp));
      const jitter = 0.8 + Math.random() * 0.4;
      return Math.round(raw * jitter);
    }

    async function sleepFor(ms: number, token: number): Promise<void> {
      const end = nowFn() + ms;
      // Use real timers even when nowFn is injected for deterministic tests.
      await new Promise((resolve) => setTimeout(resolve, Math.max(0, ms)));
      void end;
      void token;
    }

    async function registerOnce(token: number, ctx: any): Promise<boolean | "stop"> {
      const sessionId = sessionIdOf(ctx);
      if (!sessionId || sessionId !== boundSessionId) {
        return "stop";
      }
      const env = typeof process !== "undefined" && process && process.env ? process.env : {};
      let tmuxLocation: any = null;
      try {
        if (env.TMUX && env.TMUX_PANE) {
          const parts = String(env.TMUX).split(",");
          const serverPid = parts.length >= 2 ? Number(parts[1]) : 0;
          const paneId = String(env.TMUX_PANE);
          if (parts[0] && serverPid > 0 && /^%\d+$/.test(paneId)) {
            tmuxLocation = { type: "tmux", pane_id: paneId, socket: parts[0], server_pid: serverPid };
          }
        }
      } catch (err) {
        tmuxLocation = null;
      }
      const surfaceId = env.CMUX_TUI_TERMINAL_ID || env.CMUX_SURFACE_ID || "";
      const workspaceId = env.CMUX_WORKSPACE_ID || "";
      const body: any = {
        session_id: sessionId,
        instance_id: instanceId,
        client_version: config.clientVersion,
        extension_version: extensionVersion,
        protocol_version: PROTOCOL_VERSION,
        capabilities: declaredCapabilities(ctx),
        // Pi/OMP set a process title, which hides their original environment
        // from ps. They report their cmux env here over the signed loopback
        // channel; the hub still verifies PID/UID/start/process and uses its own
        // observed env when available, rejecting mismatches.
        surface_id: surfaceId,
        workspace_id: workspaceId,
      };
      if (tmuxLocation) {
        body.location = tmuxLocation;
      } else if (!surfaceId && !workspaceId && !env.CMUX_TUI_TERMINAL_ID && !env.CMUX_SURFACE_ID) {
        // Bare SSH terminal hint only when neither tmux nor cmux identity exists.
        const sshTty = typeof env.SSH_TTY === "string" && env.SSH_TTY ? env.SSH_TTY : "";
        const sshConnection = typeof env.SSH_CONNECTION === "string" && env.SSH_CONNECTION
          ? env.SSH_CONNECTION : "";
        if (sshTty || sshConnection) {
          body.location = sshTty ? { type: "ssh_tty", tty: sshTty } : { type: "ssh_tty" };
        }
      }
      const res = await signedPost("/agents/register", body, "agent",
        config.agentSecret, "", 4000, token);
      if (token !== lifecycle || stopped) {
        return "stop";
      }
      if (res.status === 200 && res.data && res.data.ok === true
        && typeof res.data.session_secret === "string") {
        if (res.data.agent && res.data.agent !== agent) {
          return "stop";
        }
        creds = {
          keyId: String(res.data.key_id || ""),
          secret: res.data.session_secret,
          generation: Number(res.data.generation || 0),
          expiresAt: Number(res.data.credential_expires_at_ms || 0) || (nowFn() + 300000),
          actions: Array.isArray(res.data.actions) ? res.data.actions.slice() : [],
        };
        serverWaitMaxMs = Number(res.data.server_wait_max_ms || 15000);
        sessionExpiresMs = Number(res.data.session_expires_ms || 30000);
        return true;
      }
      const error = res.data && res.data.error;
      if (res.status === 403 && (error === "not_in_cmux" || error === "agent_disabled"
        || error === "agent_not_configured" || error === "ssh_tty_unsupported")) {
        return "stop";
      }
      if (res.status === 400 && error === "invalid_agent") {
        return "stop";
      }
      return false;
    }

    async function sendResult(item: any, reply: Reply, token: number): Promise<void> {
      if (token !== lifecycle || stopped || !creds) {
        return;
      }
      const body: any = {
        request_id: item.request_id,
        target_version: item.target_version,
        action: item.action,
        ok: reply.ok === true,
        status: reply.status,
        definite: reply.definite !== false,
      };
      if (reply.code) {
        body.code = reply.code;
      }
      if (reply.message) {
        body.message = reply.message;
      }
      await signedPost("/result", body, "session", creds.secret, creds.keyId, 3000, token);
    }

    async function runLoop(token: number): Promise<void> {
      while (token === lifecycle && !stopped) {
        const ctx = activeCtx;
        if (!ctx || !boundSessionId) {
          break;
        }
        if (!creds || (nowFn() > creds.expiresAt - 2000)) {
          let reg: boolean | "stop";
          try {
            reg = await registerOnce(token, ctx);
          } catch (err) {
            reg = false;
          }
          if (token !== lifecycle || stopped) {
            break;
          }
          if (reg === "stop") {
            stopped = true;
            break;
          }
          if (!reg) {
            await sleepFor(nextBackoff(), token);
            continue;
          }
          backoffAttempt = 0;
        }
        if (token !== lifecycle || stopped) {
          break;
        }
        const waitMs = serverWaitMaxMs > 3000
          ? Math.max(0, serverWaitMaxMs - 3000)
          : Math.floor(Math.max(0, serverWaitMaxMs) * 0.75);
        const pollTimeoutMs = Math.max(serverWaitMaxMs + 3000, waitMs + 3000);
        const poll = await signedPost("/poll", waitMs > 0 ? { wait_ms: waitMs } : {},
          "session", creds.secret, creds.keyId, pollTimeoutMs, token);
        if (token !== lifecycle || stopped) {
          break;
        }
        if (poll.status === 401) {
          const error = poll.data && poll.data.error;
          if (error === "unknown_session" || error === "session_expired"
            || error === "session_closed") {
            creds = null;
          }
          await sleepFor(nextBackoff(), token);
          continue;
        }
        if (poll.status === 0 || !poll.data) {
          await sleepFor(nextBackoff(), token);
          continue;
        }
        if (poll.status === 409) {
          await sleepFor(200, token);
          continue;
        }
        if (!poll.data.ok) {
          await sleepFor(nextBackoff(), token);
          continue;
        }
        backoffAttempt = 0;
        const item = poll.data.next;
        if (!item) {
          continue;
        }
        const actionCtx = activeCtx;
        if (!actionCtx) {
          break;
        }
        const reply = await handleItem(item, actionCtx, token);
        await sendResult(item, reply, token);
      }
    }

    function startForSession(ctx: any): void {
      if (!isMainInteractiveContext(ctx)) {
        return;
      }
      settlePending("unknown", "submit_unverified");
      lifecycle += 1;
      abortControllers();
      const token = lifecycle;
      stopped = false;
      activeCtx = ctx;
      boundSessionId = sessionIdOf(ctx);
      instanceId = randomHexFn(12);
      creds = null;
      serverWaitMaxMs = 15000;
      sessionExpiresMs = 30000;
      backoffAttempt = 0;
      agentBusy = false;
      void runLoop(token);
    }

    function stopForLifecycle(): void {
      settlePending("unknown", "submit_unverified");
      lifecycle += 1;
      stopped = true;
      abortControllers();
      creds = null;
      activeCtx = null;
      boundSessionId = "";
      agentBusy = false;
    }

    pi.on("session_start", async (_event: any, ctx: any) => {
      startForSession(ctx);
    });

    pi.on("session_shutdown", async () => {
      stopForLifecycle();
    });

    pi.on("agent_start", async () => {
      agentBusy = true;
    });

    pi.on("agent_end", async () => {
      agentBusy = false;
    });

    pi.on("input", async (event: any, ctx: any) => {
      if (pendingSubmit) {
        const text = event && typeof event.text === "string" ? event.text : null;
        const source = event && event.source;
        if (source === "extension" && text === pendingSubmit.text && !pendingSubmit.inputSeen) {
          pendingSubmit.inputSeen = true;
        } else {
          settlePending("unknown", "submit_mixed");
        }
      }
      if (ctx && ctx.hasUI === true) {
        activeCtx = ctx;
      }
      return undefined;
    });

    pi.on("before_agent_start", async (event: any, ctx: any) => {
      if (pendingSubmit) {
        const prompt = event && typeof event.prompt === "string" ? event.prompt : null;
        if (prompt === pendingSubmit.text) {
          pendingSubmit.promptSeen = true;
        } else {
          settlePending("unknown", "submit_mixed");
        }
      }
      if (ctx && ctx.hasUI === true) {
        activeCtx = ctx;
      }
      return undefined;
    });

    pi.on("message_start", async (event: any, ctx: any) => {
      if (pendingSubmit && event && event.message && event.message.role === "user") {
        const text = messageText(event.message.content);
        const inputCorrelated = agent !== "pi" || pendingSubmit.inputSeen;
        if (text !== null && text === pendingSubmit.text && pendingSubmit.promptSeen
          && inputCorrelated) {
          settlePending("submitted");
        } else {
          settlePending("unknown", "submit_mixed");
        }
      }
      if (ctx && ctx.hasUI === true) {
        activeCtx = ctx;
      }
      return undefined;
    });

    // Avoid dead-code elimination complaints in stricter transpilers.
    void isThenable;
    void sessionExpiresMs;
  };
}
