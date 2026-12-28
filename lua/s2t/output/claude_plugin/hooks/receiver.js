// S2T.nvim Claude Code in-session receiver (protocol v2).
// Rendered by claude_receiver_hub.py with a loopback URL and per-install bootstrap credential.
// The session credential is obtained by registering this live process with the local hub and is
// kept only in memory. Every request is HMAC-SHA256 signed; long-term secrets never cross the wire.
// Prompt text is only carried in request/reply JSON over loopback and is cleared by the hub on delivery.

const HUB_BASE = '__S2T_HUB_URL__'
const BOOTSTRAP_TOKEN = '__S2T_BOOTSTRAP_TOKEN__'
const TEMPLATE_VERSION = '__S2T_TEMPLATE_VERSION__'
const PROTOCOL_VERSION = '2'

// Report the terminal location over the signed registration channel. For tmux
// sessions the hub re-verifies the pane TTY, foreground process group and
// process ancestry itself; these env values are only locators. Real Claude
// Code function-hook workers run without Node globals, so TMUX/TMUX_PANE are
// read through $.env.get (literal names) at the session.start call site; the
// Node test harness path falls back to process.env. Plain SSH sessions report a
// bare ssh_tty locator hint only when neither tmux nor cmux identity is present.
let tmuxEnvRaw = null
let tmuxPaneRaw = null
let sshTtyRaw = null
let sshConnectionRaw = null
let cmuxTerminalRaw = null
let cmuxSurfaceRaw = null

function parseTmuxLocation(tmuxValue, paneValue) {
  if (typeof tmuxValue !== 'string' || typeof paneValue !== 'string') return null
  const parts = tmuxValue.split(',')
  const serverPid = parts.length >= 2 ? Number(parts[1]) : 0
  if (!parts[0] || !(serverPid > 0) || !/^%\d+$/.test(paneValue)) return null
  return { type: 'tmux', pane_id: paneValue, socket: parts[0], server_pid: serverPid }
}

function processEnvSnapshot() {
  try {
    return (typeof process !== 'undefined' && process && process.env) ? process.env : {}
  } catch (err) {
    return {}
  }
}

function nonEmptyEnvString(value) {
  return typeof value === 'string' && value.length > 0 ? value : null
}

function detectTmuxLocation() {
  try {
    const fromHost = parseTmuxLocation(tmuxEnvRaw, tmuxPaneRaw)
    if (fromHost) return fromHost
    const env = processEnvSnapshot()
    return parseTmuxLocation(env.TMUX, env.TMUX_PANE)
  } catch (err) {
    return null
  }
}

function detectSshTTYLocation() {
  try {
    const env = processEnvSnapshot()
    const cmuxSurface = nonEmptyEnvString(cmuxTerminalRaw) || nonEmptyEnvString(cmuxSurfaceRaw)
      || nonEmptyEnvString(env.CMUX_TUI_TERMINAL_ID) || nonEmptyEnvString(env.CMUX_SURFACE_ID)
    if (cmuxSurface) return null
    const tty = nonEmptyEnvString(sshTtyRaw) || nonEmptyEnvString(env.SSH_TTY)
    const conn = nonEmptyEnvString(sshConnectionRaw) || nonEmptyEnvString(env.SSH_CONNECTION)
    if (!tty && !conn) return null
    return tty ? { type: 'ssh_tty', tty: tty } : { type: 'ssh_tty' }
  } catch (err) {
    return null
  }
}

function resolveLocationHint() {
  const tmuxLocation = detectTmuxLocation()
  if (tmuxLocation) return tmuxLocation
  return detectSshTTYLocation()
}

// ---------- self-contained SHA-256 / HMAC-SHA256 (no Node imports required) ----------
const SHA256_K = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]

function utf8Bytes(str) {
  if (typeof TextEncoder !== 'undefined') {
    return new TextEncoder().encode(str)
  }
  const out = []
  for (let i = 0; i < str.length; i++) {
    let c = str.charCodeAt(i)
    if (c < 0x80) {
      out.push(c)
    } else if (c < 0x800) {
      out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f))
    } else if (c >= 0xd800 && c <= 0xdbff && i + 1 < str.length) {
      const c2 = str.charCodeAt(++i)
      const cp = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00)
      out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f))
    } else {
      out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f))
    }
  }
  return new Uint8Array(out)
}

function bytesToHex(bytes) {
  let out = ''
  for (let i = 0; i < bytes.length; i++) {
    out += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16)
  }
  return out
}

function sha256Bytes(bytes) {
  const msg = Array.from(bytes)
  const bitLen = msg.length * 8
  msg.push(0x80)
  while (msg.length % 64 !== 56) msg.push(0)
  const hi = Math.floor(bitLen / 0x100000000)
  const lo = bitLen >>> 0
  msg.push((hi >>> 24) & 0xff, (hi >>> 16) & 0xff, (hi >>> 8) & 0xff, hi & 0xff)
  msg.push((lo >>> 24) & 0xff, (lo >>> 16) & 0xff, (lo >>> 8) & 0xff, lo & 0xff)
  const h = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
  const w = new Array(64)
  const rotr = (x, n) => ((x >>> n) | (x << (32 - n))) >>> 0
  for (let off = 0; off < msg.length; off += 64) {
    for (let i = 0; i < 16; i++) {
      w[i] = ((msg[off + i * 4] << 24) | (msg[off + i * 4 + 1] << 16) |
        (msg[off + i * 4 + 2] << 8) | msg[off + i * 4 + 3]) >>> 0
    }
    for (let i = 16; i < 64; i++) {
      const s0 = (rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3)) >>> 0
      const s1 = (rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10)) >>> 0
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0
    }
    let [a, b, c, d, e, f, g, hh] = h
    for (let i = 0; i < 64; i++) {
      const s1 = (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) >>> 0
      const ch = ((e & f) ^ (~e & g)) >>> 0
      const t1 = (hh + s1 + ch + SHA256_K[i] + w[i]) >>> 0
      const s0 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) >>> 0
      const maj = ((a & b) ^ (a & c) ^ (b & c)) >>> 0
      const t2 = (s0 + maj) >>> 0
      hh = g; g = f; f = e; e = (d + t1) >>> 0
      d = c; c = b; b = a; a = (t1 + t2) >>> 0
    }
    h[0] = (h[0] + a) >>> 0; h[1] = (h[1] + b) >>> 0
    h[2] = (h[2] + c) >>> 0; h[3] = (h[3] + d) >>> 0
    h[4] = (h[4] + e) >>> 0; h[5] = (h[5] + f) >>> 0
    h[6] = (h[6] + g) >>> 0; h[7] = (h[7] + hh) >>> 0
  }
  const out = new Uint8Array(32)
  for (let i = 0; i < 8; i++) {
    out[i * 4] = (h[i] >>> 24) & 0xff
    out[i * 4 + 1] = (h[i] >>> 16) & 0xff
    out[i * 4 + 2] = (h[i] >>> 8) & 0xff
    out[i * 4 + 3] = h[i] & 0xff
  }
  return out
}

function hmacSha256Hex(secret, message) {
  let key = utf8Bytes(secret)
  if (key.length > 64) key = sha256Bytes(key)
  const ipad = new Uint8Array(64)
  const opad = new Uint8Array(64)
  for (let i = 0; i < 64; i++) {
    const k = i < key.length ? key[i] : 0
    ipad[i] = k ^ 0x36
    opad[i] = k ^ 0x5c
  }
  const inner = sha256Bytes(new Uint8Array([...ipad, ...utf8Bytes(message)]))
  const outer = sha256Bytes(new Uint8Array([...opad, ...inner]))
  return bytesToHex(outer)
}

function randomHex(byteCount) {
  const bytes = new Uint8Array(byteCount)
  if (globalThis.crypto && typeof globalThis.crypto.getRandomValues === 'function') {
    globalThis.crypto.getRandomValues(bytes)
  } else {
    for (let i = 0; i < byteCount; i++) bytes[i] = Math.floor(Math.random() * 256)
  }
  return bytesToHex(bytes)
}

function sleep(ms) {
  return new Promise(resolve => setTimeout(resolve, ms))
}

function safeJsonParse(raw) {
  try {
    if (typeof raw !== 'string') raw = String(raw)
    return JSON.parse(raw)
  } catch (err) {
    return null
  }
}

export const register = on => {
  let busy = false
  let turnActive = false
  let sessionKeyId = null
  let sessionSecret = null
  let credentialExpiresAtMs = 0
  let serverWaitMaxMs = 15000
  let sessionExpiresMs = 30000
  let stopped = false
  let started = false
  let backoffAttempt = 0

  on('turn.start', ($, e, next) => {
    turnActive = true
    busy = true
    return next(e)
  })
  on('turn.complete', async ($, e, next) => {
    turnActive = false
    busy = false
    return next(e)
  })
  on('prompt.submit', async ($, e, next) => {
    busy = true
    return next(e)
  })
  on('session.end', ($, e, next) => {
    stopped = true
    return next(e)
  })

  on('session.start', async ($, e, next) => {
      tmuxEnvRaw = null
      tmuxPaneRaw = null
      sshTtyRaw = null
      sshConnectionRaw = null
      cmuxTerminalRaw = null
      cmuxSurfaceRaw = null
      try {
        const hostTmux = await $.env.get('TMUX')
        const hostPane = await $.env.get('TMUX_PANE')
        if (typeof hostTmux === 'string') tmuxEnvRaw = hostTmux
        if (typeof hostPane === 'string') tmuxPaneRaw = hostPane
      } catch (err) {
        // Test harness hosts without $.env fall back to process.env below.
      }
      try {
        const hostSshTty = await $.env.get('SSH_TTY')
        const hostSshConnection = await $.env.get('SSH_CONNECTION')
        const hostCmuxTerminal = await $.env.get('CMUX_TUI_TERMINAL_ID')
        const hostCmuxSurface = await $.env.get('CMUX_SURFACE_ID')
        if (typeof hostSshTty === 'string') sshTtyRaw = hostSshTty
        if (typeof hostSshConnection === 'string') sshConnectionRaw = hostSshConnection
        if (typeof hostCmuxTerminal === 'string') cmuxTerminalRaw = hostCmuxTerminal
        if (typeof hostCmuxSurface === 'string') cmuxSurfaceRaw = hostCmuxSurface
      } catch (err) {
        // Hosts without $.env fall back to process.env.
      }
      const fetchWithTimeout = async (path, payload, role, keyId, secret, timeoutMs) => {
        const rawBody = JSON.stringify(payload)
        const nonce = randomHex(16)
        const ts = String(Date.now())
        const bodyHash = bytesToHex(sha256Bytes(utf8Bytes(rawBody)))
        const canonical = ['s2t-receiver-v2', 'POST', path, role, nonce, ts, bodyHash].join('\n')
        const mac = hmacSha256Hex(secret, canonical)
        const headers = {
          'Content-Type': 'application/json',
          'X-S2T-Protocol': PROTOCOL_VERSION,
          'X-S2T-Role': role,
          'X-S2T-Nonce': nonce,
          'X-S2T-Ts': ts,
          'X-S2T-Mac': mac,
        }
        if (keyId) headers['X-S2T-Key'] = keyId
        const controller = typeof AbortController !== 'undefined' ? new AbortController() : null
        const opts = { method: 'POST', headers, body: rawBody }
        if (controller) opts.signal = controller.signal
        let timer = null
        const timedOut = new Promise(resolve => {
          timer = setTimeout(() => {
            try { if (controller) controller.abort() } catch (err) {}
            resolve({ timedOut: true })
          }, Math.max(100, timeoutMs))
        })
        const fetchPromise = Promise.resolve()
          .then(() => $.http.fetch(HUB_BASE + path, opts))
          .then(r => {
            const data = safeJsonParse(r && r.text)
            return { status: (r && r.status) || 0, ok: !!(r && r.ok), data, timedOut: false }
          })
          .catch(() => ({ status: 0, ok: false, data: null, timedOut: false }))
        const result = await Promise.race([fetchPromise, timedOut])
        if (timer) clearTimeout(timer)
        if (result && result.timedOut) {
          // Wait for the single underlying request to settle before the caller starts another.
          // This prevents accumulation of hanging requests if AbortController is unsupported.
          await fetchPromise
          return { status: 0, ok: false, data: null, timedOut: true }
        }
        return result
      }

      const sendResult = async (tokenState, reqItem, reply) => {
        try {
          await fetchWithTimeout('/result', {
            request_id: reqItem.request_id,
            target_version: reqItem.target_version,
            action: reqItem.action,
            ok: !!reply.ok,
            status: reply.status,
            definite: reply.definite,
            code: reply.code || undefined,
            message: reply.message || undefined,
          }, 'session', tokenState.keyId, tokenState.secret, 3000)
        } catch (err) {
          // Transport failure leaves the result unknown at the hub; never replay prompt text.
        }
      }

      const handleRequest = async (reqItem) => {
        const reply = { ok: false, status: 'failed', definite: true, code: 'unsupported_action' }
        if (busy || turnActive) {
          reply.code = 'busy'
          return reply
        }
        if (reqItem.action === 'fill') {
          let before = null
          try {
            before = await $.prompt.read()
          } catch (err) {
            reply.code = 'composer_unavailable'
            return reply
          }
          if (before && typeof before.text === 'string' && before.text.length > 0) {
            reply.code = 'draft_present'
            return reply
          }
          try {
            const fill = await $.prompt.fill({ text: reqItem.text, mode: 'replace' })
            if (!fill || !fill.isFilled) {
              reply.code = 'composer_unavailable'
              return reply
            }
            const after = await $.prompt.read()
            if (after && after.text === reqItem.text) {
              reply.ok = true
              reply.status = 'filled'
              reply.definite = true
              reply.code = undefined
            } else {
              reply.ok = false
              reply.status = 'unknown'
              reply.definite = false
              reply.code = 'fill_unverified'
            }
          } catch (err) {
            let after = null
            try { after = await $.prompt.read() } catch (e2) {}
            if (after && after.text === reqItem.text) {
              reply.ok = true
              reply.status = 'filled'
              reply.definite = true
            } else {
              reply.ok = false
              reply.status = 'failed'
              reply.definite = true
              reply.code = 'fill_failed'
            }
          }
          return reply
        }
        if (reqItem.action === 'submit') {
          let before = null
          try {
            before = await $.prompt.read()
          } catch (err) {
            reply.code = 'composer_unavailable'
            return reply
          }
          if (before && typeof before.text === 'string' && before.text.length > 0) {
            reply.code = 'draft_present'
            return reply
          }
          busy = true
          try {
            const submitted = await $.prompt.submit({ text: reqItem.text, asUser: true, wait: false })
            // PromptSubmitResult from the mod API: success resolves { text, context?, origin? }
            // (origin is optional), while a veto resolves { drop: reason }.
            if (submitted && typeof submitted.drop === 'string') {
              busy = false
              reply.ok = false
              reply.status = 'failed'
              reply.definite = true
              reply.code = 'submit_dropped'
              reply.message = submitted.drop
            } else if (submitted && typeof submitted.text === 'string') {
              reply.ok = true
              reply.status = 'submitted'
              reply.definite = true
              reply.code = undefined
            } else {
              busy = false
              reply.ok = false
              reply.status = 'unknown'
              reply.definite = false
              reply.code = 'submit_unverified'
            }
          } catch (err) {
            busy = false
            reply.ok = false
            reply.status = 'unknown'
            reply.definite = false
            reply.code = 'submit_error'
          }
          return reply
        }
        return reply
      }

      const nextBackoffMs = () => {
        const base = 150
        const exp = Math.min(backoffAttempt, 6)
        backoffAttempt += 1
        const raw = Math.min(5000, base * Math.pow(2, exp))
        const jitter = 0.8 + Math.random() * 0.4
        return Math.round(raw * jitter)
      }

      const probePromptCapability = async () => {
        // The plugin DSL only permits $.noun.method(...) at a call site, so
        // probe the composer with a read-only read() instead of inspecting
        // $.prompt as a value. A failed probe declares no actions.
        try {
          const draft = await $.prompt.read()
          const ok = !!(draft && typeof draft.text === 'string')
          return { fill: ok, submit: ok }
        } catch (err) {
          return { fill: false, submit: false }
        }
      }

      const loop = async () => {
        while (!stopped) {
          if (!sessionSecret || Date.now() > credentialExpiresAtMs - 2000) {
            const registerBody = {
              protocol_version: PROTOCOL_VERSION,
              template_version: TEMPLATE_VERSION,
              capabilities: await probePromptCapability(),
            }
            const locationHint = resolveLocationHint()
            if (locationHint) registerBody.location = locationHint
            const reg = await fetchWithTimeout('/register', registerBody, 'bootstrap', '', BOOTSTRAP_TOKEN, 4000)
            if (reg.status === 403 && reg.data
                && (reg.data.error === 'not_in_cmux' || reg.data.error === 'ssh_tty_unsupported')) {
              // Non-cmux session or hub without ssh_tty support: stop trying.
              stopped = true
              break
            }
            if (reg.status === 200 && reg.data && reg.data.ok && typeof reg.data.session_secret === 'string') {
              sessionKeyId = reg.data.key_id
              sessionSecret = reg.data.session_secret
              credentialExpiresAtMs = Number(reg.data.credential_expires_at_ms) || (Date.now() + 300000)
              serverWaitMaxMs = Number(reg.data.server_wait_max_ms) || 15000
              sessionExpiresMs = Number(reg.data.session_expires_ms) || 30000
              backoffAttempt = 0
            } else {
              if (reg.status === 401 && reg.data && reg.data.error === 'bootstrap_auth_failed') {
                // Credentials may have rotated; back off without hot-looping.
              }
              await sleep(nextBackoffMs())
            }
            continue
          }
          const waitMs = serverWaitMaxMs > 3000
            ? Math.max(0, serverWaitMaxMs - 3000)
            : Math.floor(Math.max(0, serverWaitMaxMs) * 0.75)
          const pollTimeoutMs = Math.max(serverWaitMaxMs + 3000, waitMs + 3000)
          const tokenState = { keyId: sessionKeyId, secret: sessionSecret }
          const poll = await fetchWithTimeout('/poll', { wait_ms: waitMs }, 'session',
            tokenState.keyId, tokenState.secret, pollTimeoutMs)
          if (poll.status === 401) {
            const code = poll.data && poll.data.error
            if (code === 'unknown_session' || code === 'session_expired' || code === 'session_closed') {
              sessionKeyId = null
              sessionSecret = null
            }
            await sleep(nextBackoffMs())
            continue
          }
          if (poll.status === 0 || !poll.data) {
            await sleep(nextBackoffMs())
            continue
          }
          if (poll.status === 409) {
            await sleep(200)
            continue
          }
          if (!poll.data.ok) {
            await sleep(nextBackoffMs())
            continue
          }
          backoffAttempt = 0
          const reqItem = poll.data.next
          if (!reqItem) continue
          const reply = await handleRequest(reqItem)
          await sendResult(tokenState, reqItem, reply)
        }
      }

    if (!started) {
      started = true
      void loop()
    }
    return next(e)
  })
}
