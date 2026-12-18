// S2T.nvim Claude Code in-session receiver.
// Rendered by claude_receiver_hub.py with a loopback URL and per-install bootstrap token.
// The session token is obtained by registering this live process with the local hub and
// is kept only in memory. Prompt text is only carried in request/reply JSON over loopback.

const HUB_BASE = '__S2T_HUB_URL__'
const BOOTSTRAP_TOKEN = '__S2T_BOOTSTRAP_TOKEN__'

export const register = on => {
  let busy = false
  let turnActive = false
  let sessionToken = null
  let inFlight = false
  let stopped = false
  let timer = null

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
    if (timer) clearInterval(timer)
    return next(e)
  })

  on('session.start', async ($, e, next) => {
    const post = async (path, payload) => {
      const r = await Promise.race([
        $.http.fetch(HUB_BASE + path, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(payload),
        }),
        new Promise(resolve => setTimeout(() => resolve({
          status: 0, ok: false, text: '{"ok":false,"error":"timeout"}',
        }), 2000)),
      ])
      let data = null
      try {
        const raw = r && r.text
        data = JSON.parse(typeof raw === 'string' ? raw : String(raw))
      } catch (err) {
        data = null
      }
      return { status: r && r.status, ok: r && r.ok, data }
    }

    const sendResult = async (token, reqItem, reply) => {
      try {
        await post('/result', {
          token: token,
          request_id: reqItem.request_id,
          target_version: reqItem.target_version,
          action: reqItem.action,
          ok: !!reply.ok,
          status: reply.status,
          definite: reply.definite,
          code: reply.code || undefined,
          message: reply.message || undefined,
        })
      } catch (err) {
        // Transport failure leaves the result unknown at the hub.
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
          if (submitted && submitted.origin && submitted.origin.kind === 'plugin') {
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

    const tick = async () => {
      if (inFlight || stopped) return
      inFlight = true
      try {
        if (!sessionToken) {
          const reg = await post('/register', { bootstrap_token: BOOTSTRAP_TOKEN })
          if (reg.status === 200 && reg.data && reg.data.ok && typeof reg.data.token === 'string') {
            sessionToken = reg.data.token
          }
          return
        }
        const poll = await post('/poll', { token: sessionToken })
        if (poll.status === 401 || poll.status === 404 || poll.status === 0) {
          sessionToken = null
          return
        }
        if (!poll.data || !poll.data.ok) return
        const reqItem = poll.data.next
        if (!reqItem) return
        const reply = await handleRequest(reqItem)
        await sendResult(sessionToken, reqItem, reply)
      } catch (err) {
        // Hub unavailable or transient loopback error; retry on the next tick.
      } finally {
        inFlight = false
      }
    }

    if (!timer) {
      timer = setInterval(tick, 150)
      void tick()
    }
    return next(e)
  })
}
