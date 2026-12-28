---
name: s2t-remote-target
description: Diagnose, configure and verify S2T.nvim speech-to-text delivery to remote Linux/Unix Agents (Claude Code, Pi, OMP) reachable over SSH — both plain interactive SSH terminals (location.type "ssh_tty") and remote tmux panes (location.type "tmux", also source "ssh"). Given an SSH IP or alias (and optional user) plus local Neovim context, runs read-only doctor checks separating 配置问题 (hosts/tmux.enabled/alias/socket), 接收器未加载 (missing marker or running process not registered in Hub), 版本不匹配 (missing ssh_tty_v1/tmux_v1/multi_agent_v1 or protocol_version_unverified/capability_reason) and 实际断线 (SSH unreachable vs remote Hub offline vs identity_stale), reuses already-running Agents in setup without creating sessions/windows/panes or attaching/restarting/sending keys/auto-confirming trust, and verifies fill/submit receipts separately from independent evidence (verified local pane or human observation). Use for Chinese or English requests such as "S2T 连不到 remote", "语音转写发不到远端", "普通 SSH 里的 Claude/Pi/OMP 找不到", "配置 S2T 远端机器 / SSH IP user", "S2TRemoteInstall / S2TRemoteDoctor", "左 tmux local 右 ssh 发文字", "验收 S2T 远端投递", or "S2T remote target doctor/setup/verify".
---

# s2t-remote-target

One skill, three modes over one shared evidence chain, covering **both** remote location types (`pitfalls.md` P13):

- Plain interactive SSH Agent (Claude / Pi / OMP launched directly in an SSH PTY): `source == "ssh"`, `location.type == "ssh_tty"`, `location = { type = "ssh_tty", tty = "/dev/pts/N", location_id = "<24hex>" }`, `terminal = { kind = "ssh_tty", tty = ... }`, `metadata_only = true`. No `pane_id`, no tmux session/window, no `visible` screen preview (normal — P15). Requires `ssh_tty_v1` in live Hub capabilities and remote tmux is **not** needed.
- Remote tmux pane: `source == "ssh"` (when bound over SSH), `location.type == "tmux"`, `location.pane_id` (+ `socket`/`server_pid`/`server_start`), `terminal.session` = tmux session name. Requires `tmux_v1` and a running tmux server on the remote configured/default socket.

Branch on `target.location.type` (and `terminal.kind` for display), **never** on `source == "tmux"` for remote tmux and never assume `source == "ssh"` means tmux.

| Mode | Trigger intent | Side effects allowed | Result |
| --- | --- | --- | --- |
| `doctor` (排查) | "为什么连不到 remote / 找不到目标 / 定位一下", or only an IP without "配好" | **Strictly read-only**: local files, `ssh -G`, `probe_remote.py local`/`remote` (BatchMode), Neovim `package.loaded` read probes and helper read-only `op="status"` (`ssh.inspect_target` / `target.refresh`). Never writes config, never installs, never starts Hub, never attaches, never sends keys, never answers trust prompts | Layered evidence labeled `observed`/`inferred`/`unknown`, categorized root cause(s) (`配置问题` / `接收器未加载` / `版本不匹配` / `实际断线`), exact user remediation steps |
| `verify` (校验) | "验收 / 测一下远端能不能收到 / 校验投递" | Only delivery tests on a user-confirmed target (`fill` default; `submit` only with explicit `allow_submit`); may bind target if requested. Never creates terminals, never clears drafts, never retries unknown outcomes | Separate layers: remote read-only status + binding snapshot, correlated dispatch receipt (`request_id`), independent verification (`verified` or `未验证（缺少独立证据）`) |
| `setup` (配置与绑定) | User explicitly asks to "配置好 / 帮我装好 / 配好验收" and supplies SSH target | Edit user S2T Lua config + hot-apply full `output.tmux.hosts` (`tmux.enabled=true`), optional explicit `ssh.remote_install(entry.ssh, ...)` when needed/requested, discover & reuse already-running Agents, bind a user-confirmed target | Persistent + runtime config applied, existing Agent reused (never spawned/attached/restarted by Skill), verified binding and honest verify report |

Resolve `SKILL_DIR` from the directory containing this `SKILL.md` and always invoke helper scripts by absolute path (`python3 "$SKILL_DIR/scripts/probe_remote.py" ...`). Neovim's cwd is usually a user project, never the skill dir. Read `references/pitfalls.md` (P1–P20) and `references/neovim-snippets.md` before acting.

## 1. Input contract

Required:
- `ssh`: an IP (`192.168.31.67`) or an SSH alias (`Nuc`), or explicit `user@ip`. Never substitute a different host if this fails without proving and reporting host identity.

Optional:
- `user`: SSH login user. Default: `~/.ssh/config` `User` for `ssh`, else local username.
  - Critical (P2): S2T passes `output.tmux.hosts[].ssh` **positionally** to `ssh` (`ssh ... entry.ssh`, no `-l`). If login needs a non-default user, set `hosts[].ssh` to `"user@ip"` (passes `is_valid_ssh_alias`) or use a `~/.ssh/config` `Host` alias with `User`. Never put `-l user` or spaces inside `hosts[].ssh`.
- `nvim`: a pasted `@nvim-pilot {...}` identifier, pid, or socket. If omitted and exactly one local Neovim is in the relevant local tmux pane, that one may be selected; if several plausible Neovim instances exist, stop and report candidates rather than picking the first.
- `prefer_wired`: default `true` for `setup` — prefer a verified wired IP on the same host over a Wi-Fi IP (requires same `hostname`, matching SSH host key fingerprint, and `StrictHostKeyChecking=yes`).
- `allow_submit`: default `false`. `"submit"` action in `verify` is allowed **only** with explicit user authorization (`allow_submit=true`). Never clear drafts (`C-u` or any clear keys are forbidden on every session).
- `bind_current_tab`: default `true` in `setup` full flow when target is unambiguous/confirmed, `false` in `verify` unless requested. Binding is per-tabpage.
- `target_choice` / `location_id` / `session_id` / `pane_id`: explicit user selection among candidates when more than one candidate exists. Never guess by adjacent pane, tty name, cwd or display title alone.
- `tmux_socket`: local tmux socket name (`-L`) or path (`-S`) for local pane evidence. Always explicit; never rely on inherited `TMUX`.

## 2. Hard rules

1. SSH security flags are non-negotiable: never remove `BatchMode=yes` or `StrictHostKeyChecking=yes`, never auto-add unknown host keys. If host key fails or changes, stop and report `ssh-keygen -F <host>` evidence.
2. Never print or quote secrets: never output `bootstrap_token`, `control_token`, `agent_secrets`, `session_secret`, `key_id`, `api_key`, private keys, `SSH_TTY`/process environ values, `settings.json` `env`/`hooks`, Pi/OMP `index.ts` contents, raw process `args`/`cmdline`, or terminal text. `probe_remote.py` returns sanitized booleans, versions, paths, counts and short IDs — keep its output as-is without re-running raw dumps.
3. Never create, attach to, or take over terminals (R6/KTD5, P15/P19):
   - Never run `tmux new-session`, `tmux new-window`, `tmux split-window`, `tmux attach`/`attach-session`, `ssh ... tmux attach`, local `tmux new-window ... "ssh ..."` view panes, `tmux send-keys`, or launch `claude`/`pi`/`omp` via shell/tmux commands.
   - Never restart, kill or signal the user's Agents (`claude`, `pi`, `omp`) or SSH processes.
   - Never read or write remote `/dev/pts/*` directly (`cat`, `dd`, `>` etc. steal terminal input/output).
   - Trust prompts such as `Trust this folder?` are only ever answered by the user in their own interactive terminal (P8).
4. Every tmux command and every child process must isolate tmux env and socket (P9):
   - Explicit `-L <name>` or `-S <path>` on **every** `tmux` invocation (default explicit `-L default` when user has no custom socket).
   - Strip inherited `TMUX` and `TMUX_PANE` in child env: `env -u TMUX -u TMUX_PANE <cmd>` in shell and for headless `nvim`, and clean `env` dict in Python `jobstart`/`subprocess`. `probe_remote.py` already strips `TMUX`/`TMUX_PANE` from every `subprocess.run` env and passes explicit socket flags to tmux.
5. Never overwrite user drafts: before `fill` (or `submit`), confirm the target composer/input box is empty via independent observation. If draft is non-empty or its state is **unknown/unconfirmed** (common on `ssh_tty` without user observation), **skip the write** and report `skipped` (`输入框状态未确认，已跳过写入`). Never send `C-u` or clear keys.
6. Never replay an unknown-outcome delivery (P11): on timeout, `unknown`, or `accepted` receipt, treat outcome as unknown, set `retry = false`, check `dispatch.has_unknown_lock(snap)` / `unknown_locks`, and stop. Do not auto-retry or call `acknowledge_unknown` without explicit user instruction after user inspection.
7. Live Neovim `exec_lua` rules (P11):
   - Pin via `nvim-pilot` handoff rules (`resolve_instance` with `pid` and `target`, `inspect_instance`, `connection_status`, `connect` with `expected={pid, servername}`, pin `connection_id` and verify `generation` before writes).
   - Run every `exec_lua` snippet through `generate-safe-nvim-lua`'s `lint_rules.py` preflight before sending. No `require` and no `vim.cmd` in `exec_lua` — use `package.loaded[...]` and report `*_not_loaded` cleanly. Use `format="json"`, finite `timeout_ms`, and `interaction="observe"` with bounded inner `vim.wait` for async callbacks.
   - Separate Lua return, plugin dispatch receipt and independent verification evidence. A callback receipt (`status="filled"`/`"submitted"`) alone is **not** verified screen proof (P12).
8. `setup` write authorization and backups: before writing, record target `connection_id`, `generation`, `pid`, `cwd`, config file sha256 and pre-change effective `output.tmux.hosts`. Do not restart user's Neovim (`hosts` changes hot-apply via `config.setup`); do not create git branches. If editing a config repo with its own `AGENTS.md` (e.g. space-vim `update_log.md` entries), follow it.

## 3. Common probes (all three modes)

Let `PROBE="$SKILL_DIR/scripts/probe_remote.py"` (Python 3 stdlib, read-only):

```sh
# Local only — NEVER opens an SSH connection (uses `ssh -G` offline config resolution only).
# Reports ssh alias resolution/user/port, route interface + medium (ethernet/wireless),
# and local tmux panes on explicit socket (default -L default) with sanitized `ssh` client summaries.
python3 "$PROBE" local --ssh <ssh_target> [--user <user>] [--tmux-socket <name_or_path>] [--pretty]

# Remote over BatchMode + StrictHostKeyChecking (read-only; NEVER starts Hub, tmux or Agents):
python3 "$PROBE" remote --ssh <ssh_target> [--user <user>] [--connect-timeout 4] [--pretty]
```

### What `probe_remote.py remote` reports (`facts`)

- `facts.tmux`: `binary`, `available` (tmux executable found), `configured_socket` (remote `config.json` `output.tmux.socket` or `S2T_REMOTE_TMUX_SOCKET`), `socket_args` (always explicit `-L`/`-S`, default `-L default`), `version`, `server_running`, `panes` (only when `list-panes` succeeds; each pane has `pane_id`, `pane_tty`, etc.), `error`. Missing binary or server is a fact, never auto-started.
- `facts.hub`: from signed-challenge `/health` and (only when `healthy` and `capabilities` non-empty) signed read-only `POST /status` (HMAC control role computed in memory):
  - `healthy`, `error` (e.g. `state_missing`, `state_insecure`, `identity_mismatch`, `URLError`/`timeout` — never token text), `backend`, `version`, `template_version`, `agent_extension_version`, `instance_id`, `capabilities` (e.g. `tmux_v1`, `multi_agent_v1`, `ssh_tty_v1`).
  - `status_ok` and `sessions[]`: each item contains ONLY `agent`, `session_short` (first 8 alnum chars of `session_id`), `location_type` (`"ssh_tty"`/`"tmux"`), `location_id`, `tty`, `pane_id` (tmux), `generation`, `live`, `foreground` (bool or null), `actions`, `capability_reason`. No `session_secret`/`key_id`/`pid`/`args`/`name`/text.
- `facts.agents` = `{ "claude": [...], "pi": [...], "omp": [...] }` and `facts.claude.processes` (same list as `agents.claude`, plus `facts.claude.version`/`binary_path`/`symlink_target`):
  - Process entries: `agent`, `pid`, `ppid`, `tty` (normalized `/dev/pts/N` or `/dev/ttys...`), `in_tmux` (tty matches a pane tty from explicit-socket `list-panes`), `tmux_pane_ids`, `ssh_context` (`sshd` ancestor or `SSH_TTY` present), `cwd` (if readable), `name` (executable basename), `exe` (if readable). Never raw command lines; `pi` matches exact basename `pi`/`pi-coding-agent`, never `pipewire`.
- `facts.s2t`: `helper_present`, `hub_binary_present`/`hub_binary_executable`, `state_file_present`, `claude_plugin_installed` (version entries only), `claude_plugin_enabled` (boolean), and `receivers` markers `{claude, pi, omp}` each `{present, owned, owned_by, version, template_version, agent}` from `.s2t-install.json` / plugin manifests (`~/.pi/agent/extensions/s2t-receiver/.s2t-install.json`, `~/.omp/agent/extensions/s2t-receiver/.s2t-install.json`; `owned` means `owned_by == "s2t-nvim"`). Never reads `index.ts` or secret values.

### `hints` returned by `probe_remote.py remote` (pure `remote_hints(facts)`)

| Hint prefix | Meaning and scope |
| --- | --- |
| `tmux_missing` / `remote_tmux_missing` | **Informational for tmux path only**: tmux binary missing or no server on configured/default socket. Does **not** affect plain-SSH `ssh_tty` targets and is not a global failure when they exist (P14). |
| `ssh_tty_registered` | One or more live `location_type == "ssh_tty"` Hub sessions; lists per-agent count, ttys and every distinct `location_id`/`session_short` (never merged by tty). Ready for `:S2TTarget` once host is configured in `output.tmux.hosts` with `tmux.enabled = true`. |
| `hub_offline` | Plain-SSH Agent process running outside tmux, but remote Hub is not running/unreachable (`healthy=false`). Not an SSH network configuration problem when SSH itself succeeded; probe does not auto-start Hub. |
| `hub_ssh_tty_unsupported` | Hub healthy but lacks `ssh_tty_v1` → Hub too old for plain SSH TTY. Remote tmux path may still work if `tmux_v1` present; needs Hub + receiver upgrade (P17). |
| `receiver_not_installed:<agent>` | Plain-SSH Agent running on SSH pts, Hub healthy with `ssh_tty_v1`, but receiver install marker missing/unowned (or Claude plugin disabled) for `claude`/`pi`/`omp`. |
| `receiver_not_loaded:<agent>` | Marker present and Hub healthy with `ssh_tty_v1`, but no matching live `ssh_tty` Hub session for that process's tty: plugin/extension not loaded in this running session, version too old, or Claude needs a **user-driven** reload/restart. Never restart it yourself. |
| `receiver_capability_blocked` | Hub session advertises `capability_reason` such as `agent_disabled` or `protocol_version_unverified` → version/protocol/capability mismatch or disabled agent (P16/P17). |
| `hub_capability_gap` | Hub healthy but missing `tmux_v1` while tmux server runs — tmux-scoped gap only. |
| `helper_missing`, `claude_receiver_plugin_disabled`, `target_ip_is_wifi`, `asymmetric_link_medium` | Helper package missing; Claude receiver plugin explicitly disabled in `settings.json` (`enabledPlugins` boolean only); Wi-Fi destination / medium asymmetry (P10). |

Never use probe hints as authorization to create sessions, attach, restart Agents or inject keys.

### Additional read-only checks when needed

- Local pane ↔ ssh identity (P19): match local pane `pane_pid` (from `probe_remote.py local` with explicit `--tmux-socket`) → child `ssh` pid (`ps -o pid,ppid,tty,comm=`) → `lsof -nP -p <ssh_pid>` TCP ports → remote `ss -tn`/`who` and `sshd` ancestry. `probe_remote.py local` already includes sanitized `panes[].ssh` (`pid`, `ppid`, `tty`, `ssh_argv` with only safe flags + destination). Alias names alone do not prove host identity.
- Host key identity across two IPs (Wi-Fi vs wired): compare `ssh-keygen -F <ip> -l -f ~/.ssh/known_hosts` fingerprints AND `facts.hostname`. Never assume two IPs are the same machine because they share a subnet.
- Live Neovim runtime state via `references/neovim-snippets.md` snippet 1 (strictly read-only `package.loaded` access) and read-only remote status via snippet 4 (`ssh.inspect_target` / `target.refresh`). Distinguish default (`tmux.enabled=false`, `hosts={}`), persistent user config and runtime `package.loaded["s2t.config"].get()`.

## 4. Mode A: `doctor` (排查, strictly read-only)

1. Pin target Neovim per `nvim-pilot` rules if runtime inspection is needed. Run `probe_remote.py local --ssh <ssh_target> [--user <user>] [--tmux-socket <sock>]` and `probe_remote.py remote --ssh <ssh_target> [--user <user>]`. If SSH fails with `host_key_failed`/`ssh_auth_failed`/`ssh_unreachable`/`ssh_timeout` or `ok:false`, that is transport/auth layer evidence — record it and do not proceed to blame Hub.
2. Read runtime `output.tmux` (`enabled`, `local_enabled`, `socket`, `hosts`), `target.providers()` (`tmux_remote`, `tmux_local`, `hosts`, `runtime`), current tab binding summary (snippet 1). For an already bound or user-specified target, run read-only remote status (`ssh.inspect_target` via snippet 4 or `target.refresh(tabpage, {}, cb)` — uses helper `op="status"`, which never starts Hub and queries the **remote** Hub, never local `receiver_manager` — P16).
   - Note helper `list` (`ssh.list_candidates`) may start a stopped managed Hub (P5): avoid it in `doctor` unless user agrees to starting Hub; prefer `probe_remote.py remote` + `op="status"`.
   - Cached `receiver_status == "connected"` from a previous candidate list is never proof of current live delivery (P16).
3. Check both location types using `location.type`, not `source` (P13). Map hints and runtime fields into **four user-facing cause categories** (a problem may have more than one cause — report all with evidence):

   ### ① 配置问题 (local config / host mapping)
   - `output.tmux.enabled == false` or `output.tmux.hosts` missing this host → `providers.tmux_remote == false` and no `ssh` candidates (P1). Remember plain-SSH `ssh_tty` still requires `tmux.enabled = true` and host in `hosts` (P14).
   - Host present in `hosts` but `cand.host`/`entry.ssh` mismatch: `entry.ssh` vs friendly `alias` confusion (`host_config` matches `host.ssh`, P3); wrong user because `hosts[].ssh` lacked `user@` or `~/.ssh/config` `User` (P2).
   - `hosts` list unexpectedly truncated after an edit → `deep_merge` wholesale list replacement (P4).
   - `local_enabled == false` only disables local tmux; it is fine for remote-only users and does not cause missing remote targets.
   - Remote tmux target configured on wrong remote socket (`configured_socket` vs where server runs; local `hosts[].socket` does not select remote socket) or local tmux probes queried wrong socket because of inherited `TMUX` (P9).
   - `ssh` alias itself invalid or host key/auth failure in probe (`host_key_failed`, `ssh_auth_failed`) — also a connection/config precondition issue to report explicitly.

   ### ② 接收器未加载 (receiver not installed / not loaded in running Agent)
   - `helper_missing` or `hub_binary_present == false` → remote package/helper not installed (needs user-authorized install, never run in `doctor`).
   - `receiver_not_installed:<agent>` → Agent running on SSH pts outside tmux, but Claude plugin manifest or Pi/OMP `.s2t-install.json` marker missing/unowned, or Claude `claude_plugin_enabled == false` (also see `claude_receiver_plugin_disabled`). Check custom Pi/OMP dir caveat (P20).
   - `receiver_not_loaded:<agent>` → marker present + Hub healthy with `ssh_tty_v1`, but Hub has no matching live `ssh_tty` session for that Agent's tty: extension/plugin not loaded in this running session, receiver too old, or new plugin files on disk not yet loaded by the running Agent (P17/P20). Remediation: user loads/enables the extension/plugin in that running session or restarts their own Claude/Pi/OMP themselves (Skill never restarts it).
   - `status == "unregistered"` from read-only `op="status"` with `hub_online == true` → Hub reachable but this session not registered.

   ### ③ 版本不匹配 (version / capability mismatch)
   - `hub_ssh_tty_unsupported` → Hub lacks `ssh_tty_v1` (plain SSH unsupported, remote tmux may still work — clearly separate the two paths).
   - `hub_capability_gap` → Hub lacks `tmux_v1` (affects remote tmux path); Pi/OMP sessions on Hub without `multi_agent_v1` → multi-agent unsupported.
   - `receiver_capability_blocked` with `reason=protocol_version_unverified`, `agent_disabled` or other `capability_reason`, or read-only `status == "capability_blocked"` → receiver protocol/template/extension version unverified or agent disabled. Compare `facts.hub.version`/`template_version`/`agent_extension_version` with `facts.s2t.receivers.*.template_version` / plugin versions (P17; `0.5.0`/`1.3.0` or newer matching set).
   - Disk binary newer than live running Hub (`hub.version`/`capabilities` old while install marker new, P17): report that running Hub has not picked up new binary — do not restart Hub during `doctor`.
   - Old helper lacking `op="status"` (`unsupported_op` in `inspect_target`) → helper too old to verify status read-only; report upgrade needed rather than guessing.

   ### ④ 实际断线 / 身份失效 (actual disconnection / offline / stale identity)
   - SSH transport unreachable: `probe_remote.py remote` `error` in `ssh_timeout`, `ssh_unreachable`, or route offline (`local.route.inactive`) → host/network layer failure (not Hub). `hub_online` cannot even be queried by Hub without SSH transport, though `inspect_target` may report `status="offline"` with `transport_error` (P16).
   - SSH host reachable (`probe_remote.py remote` `ok == true`) but `facts.hub.healthy == false` (`hub_offline` hint, or helper `op="status"` returns `status == "offline"` with `hub_online == false`) → **remote Hub offline** on that host (not SSH network misconfiguration). Probe never starts Hub; tell user Hub is stopped/unreachable and only use `list` (starts Hub) in an authorized setup step or ask user to start/check Hub.
   - Read-only status `identity_stale` (`session_replaced`, `session_not_live`, `generation_changed`): Agent exited, was replaced, or tty/session reused (P18). Remediation: user reselects target in `:S2TTarget`; never rebind by tty.
   - Read-only status `backgrounded`: Agent temporarily not foreground (`foreground=false`) — pause and inform user, not a dead session.
   - Metadata-only (`metadata_only=true`, `visible` omitted, no screen preview) on `ssh_tty` is normal and belongs to neither failure bucket (P15).

4. Report with explicit labels `observed` / `inferred` / `unknown`, state which Neovim pid/tab, local tmux socket/panes and remote host/Hub `instance_id` were verified, and give concrete user-executed remediation steps. Do not apply fixes in `doctor`.

## 5. Mode B: `verify` (校验)

Goal: prove delivery on a **user-confirmed** target while keeping **receipt** and **independent verification** strictly separate. Never create a session for testing.

1. **Select confirmed target & prechecks**
   - Obtain candidates via snippet 3 (`target.list_candidates`) or use an already bound target from snippet 1. Filter `source == "ssh"` and match `c.host == entry.ssh`. Branch on `location.type`: `ssh_tty` (match exact `location.location_id` + `session_id` + `agent` + `generation`) vs `tmux` (match `location.pane_id` + socket/server fields + `session_id`).
   - If zero candidates or multiple candidates remain (including same tty string with different `location_id`, or tmux + tty on same host) → stop and ask user to choose explicitly; never guess by tty or cwd (P13/P18).
   - Before any write:
     - Run read-only remote status (`ssh.inspect_target` / `target.refresh` snippet 4). Require fresh remote status not `offline`/`unregistered`/`identity_stale`/`backgrounded`/`capability_blocked` (normally `ok`/`connected`/`ready` and `receiver_status == "connected"` on a fresh list). Do not trust only a cached `connected` flag (P16).
     - Confirm `actions`: `fill` requires `actions.fill == true` (or declared fill); `submit` requires `action == "submit"` AND `allow_submit == true` AND `actions.submit == true`.
     - Confirm input box/composer is **empty**: via user visual confirmation or verified local pane screen evidence. If non-empty OR unknown/unconfirmed → **skip write**, report `verification_status = "skipped"` (`输入框非空或状态未知，未覆盖草稿`), do not send `C-u` or anything.
     - Check `dispatch.has_unknown_lock(snap)` after snapshot; if locked, stop immediately (`unknown_lock_present`, no send).

2. **Bind, snapshot and dispatch (`references/neovim-snippets.md` snippet 3b)**
   - If binding requested/needed: `target.bind(tabpage, chosen)` → `target.get(tabpage)` → `target.snapshot(tabpage)` (produces `version` and `auth_id` required by `dispatch.request`, P11). If already bound to this exact target and user asked not to rebind, use existing `target.snapshot(tabpage)` after verifying identity fields match.
   - Use `package.loaded["s2t.output.dispatch"]` and `dispatch.request` with:
     - `target = snap` (snapshot carrying `version` and `auth_id`), `tabpage = tabpage`, `timeout_ms = 20000`, `request_id` correlated via `handle.request_id` (returned handle / `result.request_id`), and `action = "fill"` by default with unique marker text (Chinese + unique digits, e.g. `"S2T 远端验收 7f3a9b"`). Use `action = "submit"` with harmless text (`"hello"`) **only** when `allow_submit` was explicitly granted.
   - Record receipt result (`receipt_status`, `ok`, `status` e.g. `filled`/`submitted`, `request_id` match, `unknown_lock`).

3. **Independent evidence (pick only genuinely independent sources)**
   - **(a) Verified local SSH pane on user's machine**: ONLY when independently proven to belong to the same remote host AND same remote TTY/session location (`references/neovim-snippets.md` snippet 6a):
     - Local tmux inspection must use explicit `-L`/`-S` socket and `env -u TMUX -u TMUX_PANE` (or `probe_remote.py local --tmux-socket ...`).
     - Prove local pane's `ssh` goes to that exact host (P19) and for remote tmux target that target's `pane_id`/server identity is rendered inside that exact local pane (or read the remote tmux pane read-only via `ssh ... 'env -u TMUX -u TMUX_PANE tmux -L <sock> capture-pane -t <pane_id> -p' | grep -n -F -C 3 -- "<marker>"`).
     - For plain `ssh_tty` outside remote tmux, you generally CANNOT `tmux capture-pane` a non-tmux remote pts from outside, and you must **never** read `/dev/pts/X` raw. Use human observation (b) instead; do not equate control SSH connection, remote tmux pane and local pane identity.
   - **(b) Human observation confirmation**: user visually checks the target terminal/composer (`fill`) or transcript (`submit` shows one message, not two) and explicitly confirms the marker/text. Record `kind="human_observation"`.
   - If independent evidence is unavailable or user has not confirmed → report `verified: false` / `verification_status: "unverified"` / **"未验证（缺少独立证据）"**, even when Hub receipt says `filled` or `submitted`. You can use `probe_remote.verify_verdict(receipt, independent, composer_empty)` logic as the reference rule.

4. **Unknown / timeout handling**
   - Any `unknown`, `accepted`, or timeout outcome: do not resend, do not clear composer, set `retry = false`, report `unknown_locks` / `dispatch.has_unknown_lock(snap)` state, and ask user to inspect the target screen themselves.

5. **Hub capability sanity (read-only)** and report
   - Optionally re-run `probe_remote.py remote` to record `hub.healthy`, `backend`, `version` and capabilities (`ssh_tty_v1` for `ssh_tty`, `tmux_v1` for tmux, `multi_agent_v1` for Pi/OMP). Optionally run the offline-generated ASR check (`references/neovim-snippets.md` snippet 7, `env -u TMUX -u TMUX_PANE` already set, deletes temp files) to verify ASR bridge/credentials; explicitly state that live human-microphone capture remains for the user.
   - Report four clearly separated items: (1) target identity (`host`, `location.type`, `tty` or `pane_id`, `location_id`, `session_id` short, `generation`), (2) fresh remote status/binding + receipt (`receipt_status`, `request_id`, `actions`), (3) independent evidence result (`verified: true/false` and `verification_status`, plus evidence source), (4) `unknown_lock` state and skipped/reason notes.

## 6. Mode C: `setup` (全流程配置 — discover & reuse running Agents, never create sessions)

Precondition: user explicitly authorized configuration writes and (if needed) remote installation. State scope briefly (config file path, live instance pid/`connection_id`, remote install destination on target host) before writing. Default philosophy: **reuse already-running Agents** the user started themselves in their interactive SSH terminal or existing remote tmux (R6/KTD5).

### Step 1 — Baseline & host selection

- Record pre-change config file sha256, live runtime `package.loaded["s2t.config"].get().output.tmux.hosts`, and pinned Neovim `connection_id`/`generation`/`pid`/`cwd`.
- Run `probe_remote.py local` and `remote` on user-supplied `ssh` (+ `user`).
- If `prefer_wired` and `ssh` points to Wi-Fi: for each UP `ethernet` IPv4 on the same host, run `probe_remote.py remote --ssh <candidate_ip> [--user user]` and require `ok == true`, `facts.hostname == original hostname`, same login user, and matching SSH host key fingerprint in `known_hosts` (`StrictHostKeyChecking=yes` passes). Pick verified wired IP as `ssh_value`; otherwise keep original `ssh` (P10).
- Choose final `hosts` entry `{ ssh = <ip_or_user_at_ip_or_alias>, alias = <display_alias> }`. Validate with `target.is_valid_ssh_alias(ssh_value)` (`s2t_valid_ssh_alias` in probe) and avoid `alias` collision. Prefer friendly SSH alias like `Nuc` or `user@ip` when `ssh` works positionally (P2). Note `cand.host` will equal `entry.ssh` while label uses `alias` (P2).

### Step 2 — Persist + hot-apply full `hosts` list

- Locate the Lua file calling `require("s2t").setup` (inspect `debug.getinfo` on loaded config or search user config dir / space-vim for `s2t` `tmux` `hosts`). Preserve other fields.
- `config.deep_merge` **replaces lists wholesale** (`vim.islist` — P4). Merge by `ssh` against existing runtime/file hosts and write/pass the **entire merged list**, never only the new host.
- Set `output.tmux.enabled = true` (required even for plain-SSH `ssh_tty` — P14) and the full `hosts` list. Keep `local_enabled` as user had it (or set `local_enabled = false` only if user said they want remote-only; either works for `ssh_tty`).
- Hot-apply in pinned Neovim via snippet 2 (`package.loaded["s2t.config"].setup({ output = { tmux = { enabled = true, hosts = full_merged_list } } })`) and verify `package.loaded["s2t.core.target"].providers()` reports `tmux_remote == true` and `hosts` contains all entries. No Neovim restart needed for `hosts`.
- Follow target config repo conventions (e.g. space-vim `AGENTS.md` `update_log.md` line).

### Step 3 — Check read-only remote capabilities first; install/update ONLY when needed & authorized

- Run `probe_remote.py remote` and read `facts.hub.healthy`, `capabilities` and `facts.s2t.receivers` / `helper_present`:
  - If Hub is healthy and has required capabilities (`ssh_tty_v1` for plain SSH targets, plus `tmux_v1`/`multi_agent_v1` for tmux/Pi/OMP needs) and installed markers match Hub template/extension versions, **skip `remote_install`** — avoid interrupting a working Hub.
- Only when missing/outdated and covered by user's setup authorization, run `ssh.remote_install(entry.ssh, { timeout_ms = 180000 }, cb)` and `ssh.remote_doctor(entry.ssh, ...)` in a **separate headless Neovim** using `env -u TMUX -u TMUX_PANE` (snippet 5), after `config.setup` with `tmux.enabled=true` and full merged `hosts` (P3). Pass **`entry.ssh`** to `remote_install`/`remote_doctor` (matches `host.ssh`, not `alias`).
- Document to user what `remote_install` does (P17):
  - It briefly **stops the managed Hub** (`_stop_managed_hub`) during binary/plugin update and **preserves secrets** (`agent_secrets` and Pi/OMP agent secrets).
  - Existing running Agent processes **keep running**; they do not get restarted by `remote_install` or by this Skill. After a receiver template/extension update, a running Agent may re-register on its own or may keep old loaded code until the user reloads the plugin/extension or restarts their own Agent session. Report `restart_required` and let the user decide.
  - Immediately after install, `probe_remote.py remote` and `remote_doctor` may report `hub_healthy == false` because install stopped Hub and `doctor` is read-only (P5). `ssh.list_candidates` in Step 4 calls helper `op="list"` which may start the managed Hub; `status`/`preview`/`verify` do not.

### Step 4 — Discover and match already-running Agents (both `ssh_tty` and `tmux`)

- Determine remote tmux socket only if remote tmux targets are in scope: remote `config.json` `output.tmux.socket` (`facts.tmux.configured_socket`) or default `-L default` on remote — `hosts[].socket` is not sent to remote helper (P9). Missing remote tmux is fine when `ssh_tty` targets are used (P14).
- Call `ssh.list_candidates(entry, {}, cb)` (or `target.list_candidates({ target_scope = "all" }, cb)`) in pinned Neovim (snippet 3) with bounded polling (e.g. 1s interval up to 30s; initial `unregistered` during handshake can settle — P6). Never start Agents, never create tmux sessions/windows/panes, never attach, never `send-keys`.
- Filter `source == "ssh"`, `host == entry.ssh` (`entry.ssh`), and consider both:
  - `location.type == "ssh_tty"` (`receiver_status == "connected"`, `location.location_id`, `location.tty`, `agent`, `session_id` short, `generation`), and
  - `location.type == "tmux"` (`location.pane_id`, `location.socket`, tmux session/window, `agent`, `session_id` short, `generation`).
- Match to running processes from `probe_remote.py remote` (`facts.agents.claude/pi/omp`) only as corroborating evidence; candidate identity comes from Neovim/Hub `location_id`/`pane_id` + `session_id` + `generation` + `host`. **Never match by tty alone, cwd alone or adjacent pane** (P13/P18).
- Selection rule:
  - **Exactly one** unambiguous connected candidate AND user asked `setup` to bind → bind it via `target.bind` and verify `target.snapshot(tabpage)` non-nil. (If user asked only to configure/discover without binding, report candidates and let user pick in `:S2TTarget`.)
  - **Multiple candidates** (including same cwd/same name on different ttys, two different ttys, or `tmux` + `ssh_tty` both present) → present a numbered list with `host`, `agent`, `location.type`, tty or `pane_id`, `session_id` short, `generation`, `receiver_status` and ask user to explicitly choose. Never auto-pick the first.
  - **Zero candidates**: do NOT create a session. Give clear instructions for the user to either:
    1. In their **current existing interactive SSH terminal**, start `claude` (or `pi`/`omp`) themselves (in a directory they trust), or inside their existing remote tmux start the Agent themselves — Skill never runs these commands; or
    2. If Agent is already running on plain SSH pts: check `probe_remote.py remote` hints (`receiver_not_installed:<agent>` vs `receiver_not_loaded:<agent>`). Ask them to install receiver (`:S2TRemoteInstall` in an authorized maintenance window, noting Hub brief stop) or enable/load the installed plugin/extension in that running session, and answer any `Trust this folder?` dialog themselves. For Claude after a new plugin install, remind them a Claude restart is done by them manually, never by Skill.
    Then poll read-only/limited `list_candidates` only when user says they have done it, or re-check with `probe_remote.py remote` (read-only).

### Step 5 — Bind confirmed target and run `verify`

- Bind user-confirmed target (`target.bind` + verify `target.snapshot` non-nil with `version`/`auth_id`) if `bind_current_tab` or user confirmed selection.
- Execute Mode B `verify` on that exact target (`fill` marker only after confirming composer empty; `submit` only if `allow_submit`; never `C-u`; no retries on `unknown`/`timeout`). Leave binding in place and report `<leader>sx` to clear, `<leader>st` to rebind (required on other tabs or after the user restarts/replaces their remote Agent, P18). Clearly report receipt vs independent verification (`verified` vs `未验证（缺少独立证据）`).
