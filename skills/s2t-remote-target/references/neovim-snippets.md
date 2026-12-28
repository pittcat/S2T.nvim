# Neovim Lua snippets for live verification and headless lifecycle

All `exec_lua` snippets below avoid `require` and `vim.cmd` so they pass `generate-safe-nvim-lua`'s `lint_rules.py` preflight. Run preflight before every `exec_lua`:

```bash
printf '%s' "$CODE" | python3 ~/.agents/skills/generate-safe-nvim-lua/lint_rules.py
# Require JSON {"ok": true}. If lint_rules.py is not at that path, locate the generate-safe-nvim-lua skill dir first.
```

## 1. Read runtime S2T state (`exec_lua`, read-only)

Pass `format="json"`, `timeout_ms=10000`.

```lua
local cfg_mod = package.loaded["s2t.config"]
local target_mod = package.loaded["s2t.core.target"]
local out = {
  config_loaded = cfg_mod ~= nil,
  target_loaded = target_mod ~= nil,
  tmux_in_env = type(vim.env.TMUX) == "string" and vim.env.TMUX ~= "",
  tmux_pane = vim.env.TMUX_PANE,
}
if cfg_mod and type(cfg_mod.get) == "function" then
  local ok, cfg = pcall(cfg_mod.get)
  out.cfg_ok = ok
  if ok and type(cfg) == "table" and type(cfg.output) == "table" then
    local t = cfg.output.tmux
    if type(t) == "table" then
      out.tmux = {
        enabled = t.enabled,
        local_enabled = t.local_enabled,
        socket = t.socket,
        dispatch_timeout_ms = t.dispatch_timeout_ms,
        hosts = t.hosts,
      }
    end
  end
end
if target_mod then
  local ok_p, p = pcall(target_mod.providers)
  out.providers = ok_p and p or nil
  out.binding = target_mod.get(vim.api.nvim_get_current_tabpage())
end
return out
```

## 2. Hot-apply merged `hosts` list (authorized `setup` only)

Merge in Python or Lua beforehand and substitute the **full** merged list literal (never only new entries). Check `connection_status` generation first.

```lua
local cfg_mod = package.loaded["s2t.config"]
local target_mod = package.loaded["s2t.core.target"]
if not cfg_mod or not target_mod then
  return { ok = false, reason = "module_not_loaded" }
end
cfg_mod.setup({
  output = {
    tmux = {
      enabled = true,
      hosts = {
        { ssh = "192.168.31.67", alias = "Nuc" },
      },
    },
  },
})
local providers = target_mod.providers()
return {
  ok = providers.tmux_remote == true,
  hosts = providers.hosts,
  tmux_local = providers.tmux_local,
  tmux_remote = providers.tmux_remote,
  runtime = providers.runtime,
}
```

## 3. List, bind, snapshot and deliver (`exec_lua`, `format="json"`, monitored `observe`)

Adjust `TARGET_HOST` to `entry.ssh`, `ACTION` (`"fill"` or `"submit"`) and `TEXT` (escape as a Lua string literal). Use `interaction="observe"` and `timeout_ms` larger than inner waits.

```lua
local tabpage = vim.api.nvim_get_current_tabpage()
local target = package.loaded["s2t.core.target"]
if not target then
  return { ok = false, stage = "precheck", reason = "target_not_loaded" }
end

local ldone, lres = false, nil
target.list_candidates({ tabpage = tabpage, target_scope = "all" }, function(res)
  lres = res
  ldone = true
end)
local lok = vim.wait(15000, function() return ldone end, 50)
local chosen = nil
if lok and lres and type(lres.candidates) == "table" then
  for _, c in ipairs(lres.candidates) do
    if c.source == "ssh" and c.host == "192.168.31.67" and c.receiver_status == "connected" then
      chosen = c
      break
    end
  end
end
if not chosen then
  return { ok = false, stage = "list", list_completed = lok, remote_errors = lres and lres.remote_errors }
end

local bound, berr = target.bind(tabpage, chosen)
if not bound then
  return { ok = false, stage = "bind", err = berr }
end
local snap = target.snapshot(tabpage)
local dispatch = package.loaded["s2t.output.dispatch"]
if not dispatch then
  return { ok = false, stage = "precheck", reason = "dispatch_not_loaded", bound = true }
end

local ddone, dres = false, nil
local handle = dispatch.request({
  target = snap,
  action = "fill",
  text = "S2T 远端验收 001",
  tabpage = tabpage,
  timeout_ms = 20000,
}, function(res)
  dres = res
  ddone = true
end)
local dok = vim.wait(25000, function() return ddone end, 50)
return {
  ok = dok and dres and dres.ok == true and dres.request_id == (handle and handle.request_id),
  stage = "dispatch",
  candidate_label = chosen.label,
  tmux_session = chosen.terminal and chosen.terminal.session,
  remote_errors = lres and lres.remote_errors,
  request_id = handle and handle.request_id,
  result = dres,
  unknown_lock = dispatch.has_unknown_lock(snap),
}
```

To revalidate/inspect Hub doctor on a live instance after `ssh` module is loaded (`package.loaded["s2t.output.ssh"]` non-nil), call `ssh.remote_doctor("<entry.ssh>", { timeout_ms = 15000 }, cb)` with bounded `vim.wait`.

## 4. Headless remote install + doctor (Bash, outside user Neovim UI)

Run from S2T.nvim repo root. Pass full merged `hosts` and set `tmux.enabled=true` explicitly. Pass `entry.ssh` (not `alias`) to `remote_install` and `remote_doctor`.

```bash
nvim --headless -u tests/minimal_init.lua -l /dev/stdin <<'LUA'
require("s2t.config").setup({
  output = {
    tmux = {
      enabled = true,
      hosts = { { ssh = "192.168.31.67", alias = "Nuc" } },
    },
  },
})
local ssh = require("s2t.output.ssh")
local done, result = false, nil
ssh.remote_install("192.168.31.67", { timeout_ms = 180000 }, function(res)
  result = res
  done = true
end)
local completed = vim.wait(200000, function() return done end, 100)
print("INSTALL_RESULT " .. vim.json.encode({ completed = completed, result = result }))
if not (completed and result and result.ok == true) then
  vim.cmd("cquit 1")
end
LUA
```

## 5. Optional real ASR check without microphone or speaker playback (Bash, headless)

Generates an audio file on disk with `say -o` (macOS; on Linux skip or use an owned WAV fixture), converts to 16 kHz mono 16-bit WAV with SoX, runs `doubao.transcribe_wav`, then deletes temp files. Never pass credentials on the command line — `doubao.lua` reads them from S2T config/credentials itself.

```bash
TMP_AIFF="$(mktemp /tmp/s2t-asr-XXXXXX).aiff"
TMP_WAV="$(mktemp /tmp/s2t-asr-XXXXXX).wav"
rm -f "$TMP_WAV"
say -o "$TMP_AIFF" "hello" && sox "$TMP_AIFF" -r 16000 -c 1 -b 16 "$TMP_WAV" || exit 1
ASR_WAV="$TMP_WAV" nvim --headless -u tests/minimal_init.lua -l /dev/stdin <<'LUA'
local wav = vim.env.ASR_WAV
local doubao = require("s2t.ai.doubao")
local done, text_out, err_out = false, nil, nil
doubao.transcribe_wav(wav, {
  on_final = function(text) text_out = text; done = true end,
  on_error = function(err) err_out = err; done = true end,
})
local ok = vim.wait(30000, function() return done end, 50)
print("ASR_RESULT " .. vim.json.encode({ completed = ok, done = done, text = text_out, error = err_out }))
vim.cmd("qa!")
LUA
STATUS=$?
rm -f "$TMP_AIFF" "$TMP_WAV"
exit $STATUS
```
