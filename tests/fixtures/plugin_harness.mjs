// Node harness that loads a rendered receiver.js (function hook module) with a mock
// Claude plugin host ($.http.fetch / $.prompt.*) and a stdin line protocol for tests.
// It is a protocol load generator, not a substitute for real Claude Code verification.
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { pathToFileURL } from 'node:url';

const args = {};
for (let i = 2; i < process.argv.length; i += 2) {
  const key = process.argv[i].replace(/^--/, '');
  args[key] = process.argv[i + 1];
}
const receiverPath = args['receiver'];
const sessionsDir = args['sessions-dir'];
const sessionId = args['session-id'] || `node-session-${process.pid}`;
const surfaceId = args['surface-id'] || 'node-surface';
const workspaceId = args['workspace-id'] || 'node-workspace';
const eventsPath = args['events'];
const readyFile = args['ready-file'];
const initialDraft = args['initial-draft'] || '';
const hostEnvFile = args['host-env-file'];
const hostEnvOverrides = hostEnvFile
  ? JSON.parse(fs.readFileSync(hostEnvFile, 'utf8'))
  : null;

fs.mkdirSync(sessionsDir, { recursive: true });
const registryPath = path.join(sessionsDir, `${process.pid}.json`);
fs.writeFileSync(registryPath, JSON.stringify({
  pid: process.pid,
  sessionId,
  name: 'node-plugin-harness',
  kind: 'interactive',
  status: 'idle',
  cwd: process.cwd(),
  version: '2.1.352',
}));

function log(event, fields = {}) {
  if (!eventsPath) return;
  const record = { at_ms: Date.now(), pid: process.pid, event, ...fields };
  fs.appendFileSync(eventsPath, JSON.stringify(record) + '\n');
}

const state = { draft: initialDraft, fills: [], submits: [], busy: false };
const hooks = {};
// PromptSubmitResult shape controls: "plugin" (origin kind plugin), "no_origin"
// (success result without origin), "drop" (hook veto with drop reason), "unverified".
let submitMode = 'plugin';
let submitDropReason = 'prompt dropped by hook';

const host = {
  env: {
    get: async (name) => {
      if (hostEnvOverrides && Object.prototype.hasOwnProperty.call(hostEnvOverrides, name)) {
        const value = hostEnvOverrides[name];
        if (value && typeof value === 'object' && value.__throw) {
          throw new Error(String(value.message || 'host env unavailable'));
        }
        return value;
      }
      return process.env[name];
    },
  },
  http: {
    fetch: async (url, opts = {}) => {
      log('fetch', {
        url,
        method: opts.method || 'GET',
        headers: opts.headers || {},
        body: typeof opts.body === 'string' ? opts.body : undefined,
      });
      const res = await fetch(url, opts);
      const text = await res.text();
      log('fetch_done', { url, status: res.status });
      return { status: res.status, ok: res.ok, text };
    },
  },
  prompt: {
    read: async () => {
      log('prompt_read', { draft: state.draft });
      return { text: state.draft };
    },
    fill: async ({ text, mode }) => {
      log('fill', { text, mode });
      state.draft = text;
      state.fills.push(text);
      return { isFilled: true };
    },
    submit: async ({ text, asUser, wait }) => {
      log('submit', { text, asUser, wait });
      state.submits.push(text);
      state.draft = '';
      if (submitMode === 'no_origin') {
        return { text };
      }
      if (submitMode === 'drop') {
        return { drop: submitDropReason };
      }
      if (submitMode === 'unverified') {
        return {};
      }
      return { text, origin: { kind: 'plugin', name: 's2t-claude-receiver', asUser: true } };
    },
  },
};

const mod = await import(pathToFileURL(path.resolve(receiverPath)).href + `?pid=${process.pid}`);
mod.register((name, fn) => {
  hooks[name] = fn;
  log('hook_registered', { name });
});

const identity = async e => e;
const rl = readline.createInterface({ input: process.stdin });
rl.on('line', async line => {
  if (!line.trim()) return;
  let cmd;
  try {
    cmd = JSON.parse(line);
  } catch (err) {
    log('bad_command', { line });
    return;
  }
  try {
    if (cmd.cmd === 'set_draft') {
      state.draft = String(cmd.text ?? '');
      log('draft_set', { text: state.draft });
    } else if (cmd.cmd === 'set_submit_result') {
      submitMode = String(cmd.mode ?? 'plugin');
      if (typeof cmd.reason === 'string') submitDropReason = cmd.reason;
      log('submit_result_set', { mode: submitMode, reason: submitDropReason });
    } else if (cmd.cmd === 'turn_start' && hooks['turn.start']) {
      await hooks['turn.start'](host, {}, identity);
      log('turn_started');
    } else if (cmd.cmd === 'turn_complete' && hooks['turn.complete']) {
      await hooks['turn.complete'](host, {}, identity);
      log('turn_completed');
    } else if (cmd.cmd === 'session_end' && hooks['session.end']) {
      await hooks['session.end'](host, {}, identity);
      log('session_ended');
    } else if (cmd.cmd === 'exit') {
      process.exit(0);
    } else {
      log('unknown_command', { cmd: cmd.cmd });
    }
  } catch (err) {
    log('command_error', { cmd: cmd.cmd, error: String(err) });
  }
});

if (hooks['session.start']) {
  await hooks['session.start'](host, {}, identity);
}
log('harness_ready', { hooks: Object.keys(hooks) });
if (readyFile) {
  fs.writeFileSync(readyFile, JSON.stringify({ pid: process.pid, ready: true }));
}
setInterval(() => {}, 1000);
