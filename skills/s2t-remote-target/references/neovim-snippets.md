# Neovim Lua snippets for live verification and headless lifecycle

All `exec_lua` snippets below avoid `require` and `vim.cmd` so they pass `generate-safe-nvim-lua`'s `lint_rules.py` preflight. Run preflight before every `exec_lua`:

```bash
printf '%s' "$CODE" | python3 ~/.agents/skills/generate-safe-nvim-lua/lint_rules.py
# Require JSON {"ok": true}. If lint_rules.py is not at that path, locate the generate-safe-nvim-lua skill dir first.
```

Placeholders such as `<SSH别名>` (set to `entry.ssh`, e.g. `"Nuc"` or `"user@<host>"`) and `<...>` must be replaced with concrete values before running. Never concatenate untrusted strings into `vim.cmd`.

## 1. Read runtime S2T state (`exec_lua`, read-only, strictly no side effects)

Pass `format="json"`, `timeout_ms=10000`, `interaction="observe"`. Uses only `package.loaded` (never triggers module load), `vim.env` and read-only `target.get`/`providers`.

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
  if type(target_mod.providers) == "function" then
    local ok_p, p = pcall(target_mod.providers)
    out.providers = ok_p and p or nil
  end
  if type(target_mod.get) == "function" then
    local ok_b, b = pcall(target_mod.get, vim.api.nvim_get_current_tabpage())
    if ok_b and type(b) == "table" then
      local loc = type(b.location) == "table" and b.location or {}
      out.binding = {
        label = b.label,
        source = b.source,
        host = b.host,
        agent = b.agent,
        session_id = b.session_id,
        generation = b.generation,
        version = b.version,
        location_type = loc.type,
        tty = loc.tty or loc.pane_tty,
        pane_id = loc.pane_id,
        location_id = loc.location_id,
        metadata_only = b.metadata_only == true,
      }
    end
  end
end
return out
```

## 2. Hot-apply merged `hosts` list (authorized `setup` only)

Merge in Python or Lua beforehand and substitute the **full** merged list literal (never only new entries — `deep_merge` replaces lists wholesale, P4). Check `connection_status` generation and `connection_id` pin first.

- `enabled = true` and non-empty `hosts` are required even for plain-SSH `ssh_tty` targets (P1/P14).
- `local_enabled` can be `false` if user only wants remote targets; keep existing `local_enabled` unless user asked to change it.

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
      local_enabled = true,
      socket = "default",
      hosts = {
        { ssh = "<SSH别名>", alias = "Nuc" },
      },
    },
  },
})
local providers = target_mod.providers()
local ok_cfg, cfg = pcall(cfg_mod.get)
return {
  ok = providers.tmux_remote == true and type(providers.hosts) == "table" and #providers.hosts > 0,
  hosts = providers.hosts,
  runtime_hosts = (ok_cfg and cfg and cfg.output and cfg.output.tmux) and cfg.output.tmux.hosts or nil,
  tmux_local = providers.tmux_local,
  tmux_remote = providers.tmux_remote,
  runtime = providers.runtime,
}
```

## 3. List candidates and return location-safe summaries (`exec_lua`, `format="json"`, `interaction="observe"`)

Handles BOTH `location.type == "ssh_tty"` and `location.type == "tmux"` under `source == "ssh"` (P13). Never assumes `pane_id` or `terminal.session`. Note `list_candidates` (helper `op="list"`) may start a stopped managed Hub — for strictly read-only status checks use snippet 5 instead.

```lua
local TARGET_HOST = "<SSH别名>"
local target = package.loaded["s2t.core.target"]
if not target then
  return { ok = false, stage = "precheck", reason = "target_not_loaded" }
end
local tabpage = vim.api.nvim_get_current_tabpage()
local ldone, lres = false, nil
target.list_candidates({ tabpage = tabpage, target_scope = "all" }, function(res)
  lres = res
  ldone = true
end)
local lok = vim.wait(15000, function() return ldone end, 50)
local out = {}
if lok and lres and type(lres.candidates) == "table" then
  for _, c in ipairs(lres.candidates) do
    if c.source == "ssh" then
      local loc = type(c.location) == "table" and c.location or {}
      out[#out + 1] = {
        label = c.label,
        source = c.source,
        host = c.host,
        host_label = c.host_label,
        agent = c.agent,
        location_type = loc.type,
        tty = loc.tty or loc.pane_tty or c.tty,
        pane_id = loc.pane_id,
        location_id = loc.location_id,
        session_id = c.session_id,
        session_short = type(c.session_id) == "string" and string.sub(c.session_id, 1, 8) or nil,
        generation = c.generation,
        receiver_status = c.receiver_status,
        actions = c.actions,
        metadata_only = c.metadata_only == true or loc.type == "ssh_tty",
      }
    end
  end
end
return {
  ok = lok and lres and lres.ok ~= false,
  list_completed = lok,
  target_host_match = TARGET_HOST,
  candidates = out,
  remote_errors = lres and lres.remote_errors,
}
```

### 3b. Select user-confirmed candidate by exact identity, bind, snapshot and deliver (`exec_lua`)

Substitute ONLY the target the user explicitly confirmed:
- `TARGET_SESSION_ID` = exact `session_id` from snippet 3.
- `TARGET_LOC_TYPE` = `"ssh_tty"` or `"tmux"`.
- `TARGET_LOCATION_ID` = exact `location.location_id` for `ssh_tty` (leave `""` for tmux); `TARGET_PANE_ID` = exact `location.pane_id` for tmux (leave `""` for `ssh_tty`). Never select by `tty` alone.
- `ACTION` = `"fill"` by default; `"submit"` ONLY with explicit user authorization (`allow_submit`). Before running, confirm input box is empty via user observation (or verified pane screen); if draft state is not confirmed empty, do NOT run — report skipped.

```lua
local TARGET_HOST = "<SSH别名>"
local TARGET_SESSION_ID = "<exact session_id>"
local TARGET_LOC_TYPE = "ssh_tty"
local TARGET_LOCATION_ID = "<location.location_id or empty>"
local TARGET_PANE_ID = ""
local ACTION = "fill"
local TEXT = "S2T 远端验收 <unique_marker>"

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
local matches = 0
if lok and lres and type(lres.candidates) == "table" then
  for _, c in ipairs(lres.candidates) do
    local loc = type(c.location) == "table" and c.location or {}
    local id_ok = false
    if TARGET_LOC_TYPE == "ssh_tty" then
      id_ok = loc.type == "ssh_tty" and type(TARGET_LOCATION_ID) == "string" and TARGET_LOCATION_ID ~= ""
        and loc.location_id == TARGET_LOCATION_ID
    elseif TARGET_LOC_TYPE == "tmux" then
      id_ok = loc.type == "tmux" and type(TARGET_PANE_ID) == "string" and TARGET_PANE_ID ~= ""
        and tostring(loc.pane_id) == TARGET_PANE_ID
    end
    if c.source == "ssh" and c.host == TARGET_HOST and c.session_id == TARGET_SESSION_ID and id_ok then
      chosen = c
      matches = matches + 1
    end
  end
end
if not chosen or matches ~= 1 or chosen.receiver_status ~= "connected" then
  return {
    ok = false, stage = "select",
    reason = matches ~= 1 and "candidate_not_unique_or_missing" or "not_connected",
    matches = matches, list_completed = lok, remote_errors = lres and lres.remote_errors,
  }
end

local bound, berr = target.bind(tabpage, chosen)
if not bound then
  return { ok = false, stage = "bind", err = berr }
end
local snap = target.snapshot(tabpage)
if not snap or not snap.version or not snap.auth_id then
  return { ok = false, stage = "snapshot", reason = "snapshot_missing_auth" }
end
local dispatch = package.loaded["s2t.output.dispatch"]
if not dispatch then
  return { ok = false, stage = "precheck", reason = "dispatch_not_loaded", bound = true }
end
if type(dispatch.has_unknown_lock) == "function" and dispatch.has_unknown_lock(snap) then
  return { ok = false, stage = "precheck", reason = "unknown_lock_present", request_id = nil, retry = false }
end

local ddone, dres = false, nil
local handle = dispatch.request({
  target = snap,
  action = ACTION,
  text = TEXT,
  tabpage = tabpage,
  timeout_ms = 20000,
}, function(res)
  dres = res
  ddone = true
end)
local dok = vim.wait(25000, function() return ddone end, 50)
local loc = chosen.location or {}
local result_rid = (type(dres) == "table") and (dres.request_id or (type(dres.result) == "table" and dres.result.request_id or nil)) or nil
return {
  ok = dok and type(dres) == "table" and dres.ok == true and result_rid == (handle and handle.request_id),
  stage = "dispatch",
  candidate_summary = {
    source = chosen.source,
    location_type = loc.type,
    tty = loc.tty or loc.pane_tty,
    pane_id = loc.pane_id,
    location_id = loc.location_id,
  },
  receipt_status = type(dres) == "table" and dres.status or (dok and nil or "timeout"),
  request_id = handle and handle.request_id,
  result_request_id = result_rid,
  result = dres,
  unknown_lock = type(dispatch.has_unknown_lock) == "function" and dispatch.has_unknown_lock(snap) or nil,
}
```

Note: the Lua return above proves **dispatch receipt** only. Report `verified: false` / `未验证（缺少独立证据）` until independent evidence (Section 6 or user visual confirmation) confirms the marker, and honor `unknown_lock` without retrying.

## 4. Read-only remote target status / info refresh (`exec_lua`, `interaction="observe"`)

Uses helper `op="status"` via `ssh.inspect_target` (or `target.refresh` for bound tab): never starts Hub and never uses local Hub inspection for `source == "ssh"`.

```lua
local tabpage = vim.api.nvim_get_current_tabpage()
local target = package.loaded["s2t.core.target"]
local ssh = package.loaded["s2t.output.ssh"]
if not target or not ssh or type(ssh.inspect_target) ~= "function" then
  return { ok = false, reason = "module_not_loaded" }
end
local bound = target.get(tabpage)
local ref = bound or { host = "<SSH别名>", session_id = "<session_id>", location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "<24hex>" } }
local idone, ires = false, nil
ssh.inspect_target(ref, { timeout_ms = 8000 }, function(res)
  ires = res
  idone = true
end)
vim.wait(10000, function() return idone end, 50)
local out = { inspect_completed = idone }
if type(ires) == "table" then
  out.status = ires.status
  out.ok = ires.ok
  out.ready = ires.ready
  out.reason = ires.reason
  out.next_step = ires.next_step
  out.hub_online = ires.hub_online
  out.metadata_only = ires.metadata_only == true or (type(ref.location) == "table" and ref.location.type == "ssh_tty")
  out.screen_preview = ires.screen_preview
  out.actions = ires.actions
  out.transport_error = ires.transport_error
end
return out
```

Interpret `status` (`pitfalls.md` P16):
- `offline`: `transport_error`/`reason` SSH error → SSH unreachable; otherwise remote Hub offline on a reachable host (`hub_online == false`).
- `unregistered`: Hub reachable, session not registered.
- `identity_stale`: session replaced / not live / generation changed — ask user to reselect, never auto-rebind by tty.
- `backgrounded`: still running but temporarily not foreground.
- `capability_blocked`: version/capability unsupported (`reason` / `capability_reason`).
- Metadata-only `ssh_tty` (`metadata_only == true`, `visible` omitted): normal, never treat missing screen preview as disconnection.

## 5. Headless remote install + doctor (Bash, outside user Neovim UI, only on authorized setup)

Run from S2T.nvim repo root. Pass full merged `hosts` and `tmux.enabled=true`. Pass `entry.ssh` (not `alias`) to `remote_install` and `remote_doctor`. Always strip `TMUX`/`TMUX_PANE` via `env -u TMUX -u TMUX_PANE`.

Remember:
- Skip install when `probe_remote.py remote` already shows healthy Hub with required capabilities (`ssh_tty_v1` for plain SSH, `tmux_v1` for remote tmux, `multi_agent_v1` for Pi/OMP) and matching template/extension versions.
- `remote_install` stops the managed Hub briefly (`_stop_managed_hub`) and preserves secrets. Running Agents keep running but may need user-driven plugin/extension reload or restart to load a new receiver version — never restart them from the script.
- `remote_install` uses `entry.ssh` (`host.ssh`), not `alias` (P3).

```bash
env -u TMUX -u TMUX_PANE nvim --headless -u tests/minimal_init.lua -l /dev/stdin <<'LUA'
require("s2t.config").setup({
  output = {
    tmux = {
      enabled = true,
      socket = "default",
      hosts = { { ssh = "<SSH别名>", alias = "Nuc" } },
    },
  },
})
local ssh = require("s2t.output.ssh")
local entry_host = "<SSH别名>"
local done, result = false, nil
ssh.remote_install(entry_host, { timeout_ms = 180000 }, function(res)
  result = res
  done = true
end)
local completed = vim.wait(200000, function() return done end, 100)
local safe = type(result) == "table" and {
  ok = result.ok, reason = result.reason, code = result.code,
  secrets_preserved = result.secrets_preserved,
  template_version = result.template_version,
  agent_extension_version = result.agent_extension_version,
  restart_required = result.restart_required,
} or nil
print("INSTALL_RESULT " .. vim.json.encode({ completed = completed, result = safe }))

local ddone, dres = false, nil
ssh.remote_doctor(entry_host, { timeout_ms = 15000 }, function(res)
  dres = res
  ddone = true
end)
local dcompleted = vim.wait(20000, function() return ddone end, 100)
print("DOCTOR_RESULT " .. vim.json.encode({ completed = dcompleted, result = dres }))
vim.cmd((completed and result and result.ok == true) and "qa!" or "cquit 1")
LUA
```

## 6. Independent screen evidence — explicit socket and clean env (Bash, read-only)

### 6a. Local tmux panes with explicit socket (identify a candidate local `ssh` window)

```bash
# Choose ONE explicit local tmux socket: -L <name> or -S <socket_path>.
LOCAL_TMUX_SOCK="-L default"
env -u TMUX -u TMUX_PANE tmux $LOCAL_TMUX_SOCK list-panes -a -F '#{pane_id}	#{pane_tty}	#{pane_pid}	#{pane_current_command}'
# Verify child ssh process for pane_pid (sanitized: avoid dumping env or secrets):
ps -eo pid=,ppid=,tty=,comm=
```

Only when you have proven that:
1. this local pane's `ssh` connects to the **same remote host**, AND
2. for `location.type == "tmux"` the target remote pane (`location.pane_id` + `location.socket` + `location.server_pid` + `location.server_start`) is rendered inside this exact local window (or you run read-only `tmux capture-pane` on the **remote** pane via `ssh` with explicit remote socket and clean remote env),

may you search for the unique marker (`grep -n -F -C 3`, never only `tail -n 20`):

```bash
# Remote tmux pane capture over SSH (read-only; explicit remote socket and clean env):
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes "<SSH别名>" \
  'env -u TMUX -u TMUX_PANE tmux -L default capture-pane -t <remote_pane_id> -p' | grep -n -F -C 3 -- "$MARKER"
```

- For plain-SSH `location.type == "ssh_tty"` targets **outside** remote tmux, `tmux capture-pane` cannot capture that remote pts, and you must **never** read `/dev/pts/X` directly (`cat`/`dd`/redirect steals terminal input/output). Independent evidence for `ssh_tty` comes from **human observation** (option b below), or from a verified local pane's own rendered screen only when you can read that local window pane without confusing it with control connections.
- Report `independent_evidence` as `{ kind = "verified_local_ssh_pane" | "human_observation", confirmed = true, matched_host = true, matched_location = true }` and still keep receipt status separate (`verify_verdict` in `probe_remote.py`).

### 6b. Human observation record

Ask the user to look at the target window/terminal and confirm whether the exact marker appears in the composer (`fill`) or as one message (`submit`). Record their confirmation explicitly; if user has not confirmed, mark `verified: false` / `未验证（缺少独立证据）`.

## 7. Optional real ASR check without microphone or speaker playback (Bash, headless)

Generates an audio file on disk with `say -o` (macOS; on Linux skip or use an owned WAV fixture), converts to 16 kHz mono 16-bit WAV with SoX, runs `doubao.transcribe_wav`, then deletes temp files. Never pass credentials on the command line.

```bash
TMP_AIFF="$(mktemp /tmp/s2t-asr-XXXXXX).aiff"
TMP_WAV="$(mktemp /tmp/s2t-asr-XXXXXX).wav"
rm -f "$TMP_WAV"
say -o "$TMP_AIFF" "hello" && sox "$TMP_AIFF" -r 16000 -c 1 -b 16 "$TMP_WAV" || exit 1
ASR_WAV="$TMP_WAV" env -u TMUX -u TMUX_PANE nvim --headless -u tests/minimal_init.lua -l /dev/stdin <<'LUA'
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
