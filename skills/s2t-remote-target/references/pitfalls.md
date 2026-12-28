# S2T SSH remote targets — architecture boundaries and pitfalls

All items below were observed or verified against S2T.nvim code (`lua/s2t/output/ssh.lua`, `lua/s2t/core/target.lua`, `lua/s2t/output/tmux.lua`, `lua/s2t/commands.lua`, `lua/s2t/output/dispatch.lua`, `scripts/s2t-remote.py`, `receiver/hub.go`).

## Architecture boundary (read first)

- S2T SSH delivery does **not** reuse the user's interactive `ssh` client process running in a local pane and does **not** inject text via local `tmux send-keys` into that pane.
- For remote delivery, local Neovim spawns its own management connection: `ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=... -o ControlMaster=auto -o ControlPersist=60 -o ControlPath=... <entry.ssh> ... s2t-remote.py serve` (`ssh.lua` `M.ssh_argv`). The control connection's client port/TTY differs from the user's interactive SSH terminal.
- Two remote location types exist for `source == "ssh"`:
  - `location.type == "tmux"`: remote tmux pane (`pane_id`, `socket`, `server_pid`, `server_start`), discovered via remote tmux topology cross-checked against remote Hub sessions.
  - `location.type == "ssh_tty"`: Agent (Claude, Pi or OMP) running directly in a plain interactive SSH PTY (no tmux needed), registered with the remote Go Hub and verified by the Hub. Uses `location.location_id` + `location.tty`, has **no** `pane_id` or tmux session/window.
- Skill and plugin never create terminals, sessions, windows or panes, never attach to or steal a terminal, never clear drafts, never send keystrokes, and never auto-confirm trust prompts (R6/KTD5).
- Identity never reduces to TTY, IP, cwd or display name: `ssh_tty` identity combines configured host key + `location.type` + `location.location_id` + `agent` + `session_id` + `generation` (plus binding `version` and `auth_id`); tmux identity includes socket/server identity + `pane_id` + session/generation.

## Pitfall catalog

### P1. `hosts = {}` or `output.tmux.enabled = false` → remote targets unavailable (`tmux_remote = false`)
- Default `output.tmux.enabled = false`, `hosts = {}`. Even for plain-SSH `ssh_tty` targets, `output.tmux.enabled` must be `true` and the host must be present in `output.tmux.hosts` (`target.lua`/`ssh.lua` reuse `output.tmux` host/provider gating for `source == "ssh"`).
- S2T explicitly does no SSH config auto-discovery into `hosts`: seeing `ssh pittcat@...` in a neighboring pane or a registered Agent on a host absent from `hosts` does not add a remote candidate.
- Lazy.nvim variant: a stray early `require("s2t")` or module reference before lazy `config` runs can leave `config.get()` at defaults (`tmux.enabled=false`). Always check **runtime** `package.loaded["s2t.config"].get()`, not just config file text.

### P2. `hosts[].ssh` is passed positionally (no `-l`)
- `ssh.lua` builds argv with `entry.ssh` as one positional arg. A user configured in `~/.ssh/config` works; there is no separate `user` field inside `hosts` entries.
- If remote user differs from local default user, use `{ ssh = "user@192.168.x.x", alias = "Friendly" }` (`@` passes `is_valid_ssh_alias`) or a `~/.ssh/config` `Host` block with `User`. Never put `-l user` or spaces inside `hosts[].ssh`.
- Candidate `cand.host` equals `host_cfg.ssh` (not `alias`); friendly display alias is in `cand.host_label` and `label`. Match `c.host == entry.ssh` when filtering candidates in Lua.

### P3. `host_config()` matches `host.ssh`, not `alias`; headless config defaults
- `ssh.host_config(alias)` compares `host.ssh == alias`. Calling `ssh.remote_install("Nuc", ...)` when `ssh = "192.168.31.67", alias = "Nuc"` returns `host_not_configured` locally without touching remote. Pass `entry.ssh` to Lua APIs (`remote_install`, `remote_doctor`, `list_candidates`). User command `:S2TRemoteDoctor Nuc` resolves `host.ssh` or `host.alias` first.
- A fresh headless `nvim -u tests/minimal_init.lua` does not load the user's `s2t_conf.lua`; `tmux.enabled` is `false` and `hosts` is `{}`. Call `require("s2t.config").setup({ output = { tmux = { enabled = true, hosts = <full_merged_list> } } })` before `remote_install`/`list_candidates` in headless scripts, and launch headless `nvim` with `env -u TMUX -u TMUX_PANE` so inherited tmux variables never confuse provider detection.

### P4. List merge wipes existing hosts
- `config.deep_merge` replaces lists wholesale (`vim.islist`). Overriding `hosts` with `{ new_host }` at runtime erases existing remote hosts from the in-memory table. Always read `cfg.get().output.tmux.hosts`, merge/dedupe by `ssh`, and pass the full list to both persistent config and `config.setup`.

### P5. Read-only status/doctor never starts Hub; `list` may start it
- `probe_remote.py` (local and remote) is strictly read-only and **never** starts Hub, tmux or any Agent. `remote doctor` and helper `op="status"` are read-only too: if Hub is stopped or was just stopped by `remote_install` (`_stop_managed_hub`), `hub_healthy=false` / `status="offline"` is an honest observation, not proof of bad install or broken SSH.
- Helper `op="list"` (used by `ssh.list_candidates`) may run `ensure_hub` and start a stopped managed Hub. Helper `op="status"`, `op="preview"` and `op="verify"` do **not** start Hub. Never treat a Hub started by `list` as evidence that it was healthy beforehand, and never use `list` as a "probe" when strictly read-only behavior is required (`doctor` uses `probe_remote.py remote` + `op="status"`/`inspect_target`).

### P6. Transient `unregistered` after Agent or Hub start; never auto-restart the Agent
- When Hub was down at Agent launch or Hub just (re)started, the receiver plugin/extension handshake may still be in progress or may need the Agent's own reconnect cycle. A first check can show `unregistered` (`session_not_registered`) before becoming `connected` with declared `actions`.
- In read-only `doctor`, use bounded polling only if Hub is healthy; never restart Claude/Pi/OMP, never send keys to its pane, and never kill processes. After a receiver version change, only the user reloads the extension/plugin in their session or restarts their own Agent. For `ssh_tty` read-only status, also check `backgrounded` (`foreground=false` — temporarily backgrounded, not lost) and `identity_stale` (`session_not_live`/`generation_changed`/`session_replaced`).

### P7. Non-interactive PATH, binary versions and extension versions
- `ssh host 'command -v claude'` often fails because non-interactive shell PATH skips `~/.local/bin`, even though interactive `.zshrc` exports it. `probe_remote.py` checks `~/.local/bin/claude` explicitly for Claude version info and uses `ps`/`/proc` for running processes, so PATH differences do not hide running Agents.
- Function hooks / native receiver actions require compatible Claude Code, Pi, OMP and receiver plugin/extension versions. Check live Hub `/health` `version`, `template_version`, `agent_extension_version` and `capabilities` from `probe_remote.py remote` (`facts.hub`) rather than only CLI `--version` or install directory on disk.
- If `~/.local/bin/claude` symlink points to an older binary than the one running, report the symlink target and process `exe` path to the user — do not silently rewrite user symlinks.

### P8. `Trust this folder?` modal blocks startup and hooks
- Claude in a directory may show `Trust this folder?` (default often `No, exit` or session-only trust). Until the user answers it, receiver hooks do not reach a ready composer.
- The Skill **never** auto-confirms trust prompts (no `tmux send-keys`, no synthetic keys). Report the situation and ask the user to answer the prompt themselves in their interactive terminal.

### P9. tmux socket confusion and inherited `TMUX`/`TMUX_PANE`
- Local `output.tmux.hosts[].socket` is local config; remote socket selection happens on the **remote host** via `configured_tmux_socket()` (remote `s2t/config.json` `output.tmux.socket`, or `S2T_REMOTE_TMUX_SOCKET` for probes). `ssh.list_candidates` does not forward local `hosts[].socket` to remote `list`.
- Always pass explicit socket flags (`-L <name>` or `-S <path>`) on every `tmux` CLI invocation — for `local_probe` default socket use `-L default` — and strip inherited `TMUX`/`TMUX_PANE` from child env (`env -u TMUX -u TMUX_PANE ...` in shell, `clean_env()` in Python). Without this, a shell inside a tmux pane silently queries the inherited server instead of the intended socket.
- Stale socket files under `/tmp/tmux-<uid>/` survive server death. `tmux list-panes` exit code with the explicit socket is the truth. Missing tmux binary or no tmux server affects **only** `location.type == "tmux"` targets; plain-SSH `ssh_tty` targets do not need tmux at all.

### P10. Wired vs wireless, and asymmetric routing
- On a Mac with several interfaces (built-in Wi-Fi `en0`, USB Ethernet `en9`, Thunderbolt etc.), `route get <ip>` chooses interface; map via `networksetup -listallhardwareports` (`Hardware Port: USB 10/100/1000 LAN` = ethernet, `Wi-Fi` = wireless) rather than assuming `en0` is always Wi-Fi.
- Target IP may belong to remote Wi-Fi NIC (`wlp0s20f3`) even when remote Ethernet `eno1` is also up and remote default route prefers `eno1`. Result: packets sent to Wi-Fi IP, replies leave Ethernet NIC (`ip route get <client_ip>` shows `dev eno1 src <ethernet_ip>`).
- S2T connections work in that asymmetric state, but for stable low-latency control prefer a verified wired IP in `output.tmux.hosts` after verifying it belongs to the same host (same `hostname`, same SSH host key fingerprint, `StrictHostKeyChecking=yes` passes) and login user matches.

### P11. `exec_lua` constraints and binding authorization
- `generate-safe-nvim-lua` `lint_rules.py` blocks `require` and `vim.cmd` inside code sent via `exec_lua` to a working Neovim. Use `package.loaded["s2t.core.target"]`, `package.loaded["s2t.output.dispatch"]`, `package.loaded["s2t.output.ssh"]`, `package.loaded["s2t.config"]` and return clean `module_not_loaded` reasons when nil.
- `dispatch.request` requires `target.version` and `target.auth_id` passing `target.is_authorized(tabpage, auth_id)` from `target.snapshot(tabpage)` after `target.bind`, never a hand-copied candidate table.
- `dispatch` blocks duplicate in-flight sends (`in_flight`) and locks `unknown`/`accepted` outcomes (`unknown_locks`, checked via `dispatch.has_unknown_lock(snap)`) against automatic retries. Do not bypass with direct `ssh.request` in production verification — use `dispatch.request` so revalidation and locking are exercised.

### P12. Verification pitfalls: receipts vs independent evidence, label strings and secrets
- Hub receipt `status="filled"` or `"submitted"` confirms the receiver's own report for `request_id`; it is **not** independent screen proof. Without verified local pane evidence or user visual confirmation, report `verified: false` / `"未验证（缺少独立证据）"` separately from `receipt_status`.
- TUI `capture-pane | tail -n 20` often shows only blank lines under the input box and misses the submitted `hello` above. Search with `grep -n -F -C 3` for the unique marker or `❯ <text>` on a verified tmux pane with explicit `-L`/`-S` socket. Never use `capture-pane` for `ssh_tty` (it has no tmux pane) and never `cat`/`dd`/open remote `/dev/pts/*` (steals terminal input/output).
- `session_name` in enriched tmux candidate can be Agent's session title while `terminal.session` is the actual tmux session; for `ssh_tty` neither `terminal.session` nor `pane_id` exists (`terminal = { kind = "ssh_tty", tty = ... }`). Branch on `location.type` and compare identity via `location_id`/`pane_id` + socket/server fields, `session_id`, `agent`, `generation` and `host` — never display label string or TTY alone.
- `claude-receiver.json` on remote contains `control_token` / `bootstrap_token` / `agent_secrets`. Never `cat` it. `/health` uses HMAC proof of `control_token` (`s2t-health-v2\n<challenge>`) and `/status` uses signed HMAC (`s2t-receiver-v2\nPOST\n/status\ncontrol\n...`); `probe_remote.py` computes these in memory and returns only sanitized fields.
- `~/.claude/settings.json` has an `env` section (often containing API base URLs and keys). `probe_remote.py` reads only `enabledPlugins` booleans. Pi/OMP `.s2t-install.json` markers and `index.ts`: read marker metadata only (`owned_by`, `version`, `template_version`), never `index.ts` contents or secret fields; never output raw process `args`/`cmdline` (CLI flags may carry `--token`/`--api-key`).

### P13. `source == "ssh"` covers BOTH remote tmux and plain SSH `ssh_tty` — branch on `location.type`
- Remote tmux candidates also have `source == "ssh"` when bound over SSH (`location.type == "tmux"`). Plain-SSH candidates have `source == "ssh"` and `location.type == "ssh_tty"`. Therefore `source == "tmux"` is never the test for remote tmux, and `source == "ssh"` never implies tmux.
- Branch explicitly on `target.location and target.location.type`:
  - `"ssh_tty"`: `location.tty`, `location.location_id`, `location_id` hex ID; `terminal = { kind = "ssh_tty", tty = ... }`; no `pane_id`, no `terminal.session`, no `window_name`, `metadata_only = true`.
  - `"tmux"`: `location.pane_id` (plus socket/server fields), `terminal.kind == "tmux"`, `terminal.session` = tmux session name.
- Never merge or dedupe candidates by `tty` (two sessions/generations or stale vs live registrations can mention the same pts). Preserve distinct `location_id`/`session_id`/`generation` entries and let user choose.

### P14. `local_enabled = false` and missing tmux do not disable `ssh_tty`; `tmux.enabled` and `hosts` still gate it
- Users who only want remote targets can set `output.tmux.local_enabled = false`; remote `hosts` still work (`tmux_remote == true` when `tmux.enabled = true` and `hosts` non-empty).
- Plain `ssh_tty` targets need **no remote tmux binary and no running tmux server** (`tmux.available=false` / `tmux.server_running=false` is informational only for them). However `output.tmux.enabled` must still be `true` and the SSH host must be in `output.tmux.hosts`, with `entry.ssh` matching `cand.host`. A `tmux_missing` or `remote_tmux_missing` probe hint alone must not be reported as the reason an `ssh_tty` target fails.

### P15. Metadata-only preview is normal for `ssh_tty`, not a lost session
- Plain SSH PTYs have no generic non-invasive screen read API. For `ssh_tty`, `metadata_only == true`, `screen_preview == false` (or omitted), `visible` is omitted/`nil` (not evidence of hidden window or dead session), and Neovim does not run `capture-pane` or tmux flash.
- Report `label`, `host`/`host_label`, `agent`, `tty`, `session_id` short, `generation`, declared `actions` and live Hub status (`status`/`reason`/`next_step`). Absence of `visible == true` for `ssh_tty` must never be interpreted as `identity_stale` or `unregistered`.

### P16. Target status must be queried from the REMOTE Hub by full binding, and cached `connected` is not live proof
- For `source == "ssh"` (both `ssh_tty` and remote tmux), status comes from the remote Hub via helper read-only `op="status"` (`ssh.inspect_target(target, opts, cb)` or `target.refresh(tabpage, opts, cb)` / `:S2TTarget` info refresh). It must never fall back to local `receiver_manager.inspect` (which caused false `session_not_registered` when local Hub differed from remote Hub).
- Status meanings to report faithfully:
  - `offline` / `hub_online == false` with `transport_error`/`reason` `ssh_*` or timeout → SSH host/transport unreachable; `offline` on a reachable SSH host → remote Hub offline (Hub not running or port not answering — not a Neovim config issue). Probe never auto-starts Hub.
  - `unregistered` (`session_not_registered`) → Hub reachable, this binding's session not registered (or receiver not loaded).
  - `identity_stale` (`session_replaced`, `session_not_live`, `generation_changed`) → session exited, replaced, generation changed, or PID/TTY reused. User must reselect.
  - `backgrounded` (`foreground == false`) → process still exists but temporarily not foreground on its TTY; pause and tell user, do not treat as gone or bypass foreground checks.
  - `capability_blocked` (with `capability_reason` such as `protocol_version_unverified`, `hub_tmux_unsupported`, `hub_multi_agent_unsupported`, `agent_disabled`) → version/capability unsupported or receiver disabled; upgrade/enable receiver and Hub.
- A candidate's earlier `receiver_status == "connected"` from `list_candidates` is a point-in-time snapshot. Before delivery and in `doctor`/`verify`, check fresh `op="status"` (`inspect_target`/`refresh`) and `has_unknown_lock`. Old helpers without `op="status"` return unsupported — report upgrade needed instead of guessing from local state.

### P17. Capability and version gaps: `ssh_tty_v1`, `tmux_v1`, `multi_agent_v1`, running Hub vs disk binary
- Live Hub capabilities (`facts.hub.capabilities` from signed `/health`) gate features:
  - `ssh_tty_v1` required for plain-SSH TTY registration/targets. Old Hub lacking `ssh_tty_v1` still lists remote tmux (`location.type == "tmux"`) if `tmux_v1` is present — label this clearly as `hub_ssh_tty_unsupported` (upgrade gap), not broken SSH or missing tmux.
  - `tmux_v1` required for remote tmux targets (`hub_capability_gap` when missing while tmux is running). `multi_agent_v1` required for Pi/OMP Hub-registered multi-agent sessions.
- New disk binary in `~/.local/share/nvim/s2t/bin/s2t-receiver-hub` does not mean the running Hub process has the new version/capabilities: `remote_install` updates disk files and stops the managed Hub briefly, and an old Hub started later from stale state or kept alive elsewhere can advertise old capabilities. Always compare `probe_remote.py remote` live `/health` `version`/`capabilities` with install markers (`s2t.receivers.*.template_version`, Claude plugin version, `hub.agent_extension_version`). Template/extension releases supporting this flow are `0.5.0` (Claude receiver template) / `1.3.0` (Pi/OMP extension) or newer matching releases — rely on capabilities and matching versions rather than hardcoded numbers alone.
- `remote_install` preserves `agent_secrets` and Pi/OMP secrets, but briefly stops the managed Hub and may update plugin/extension files on disk. Running Agent processes keep running; their loaded receiver code stays in memory until the user reloads/restarts it. Never auto-restart user Agents to force a version match.

### P18. SSH disconnect/relogin and `/dev/pts/N` reuse invalidate old bindings
- When an SSH connection drops, the remote pts (`/dev/pts/2`) can be reused by a brand-new login and a different Agent. `location_id` and/or `generation` change even though `tty` string looks identical.
- Old binding must fail closed (`identity_stale`, `generation_changed`, `session_replaced` or `identity_changed`) and `verify`/`setup` must never auto-rebind to another session on the same tty or same cwd. Re-run `list_candidates` and have the user explicitly choose again.

### P19. Local `ssh` pane vs remote tmux pane vs plain remote `ssh_tty` — never equate their identities
- A local tmux pane running `ssh Nuc` has a **local** `pane_id` and local tty (`/dev/ttys...`); inside it, an interactive remote shell or remote tmux client may have a **remote** pts (`/dev/pts/2`); an Agent inside remote tmux has a remote pane (`%3`) with its own remote tty. Neovim's own management SSH connections have different client ports and do not share the interactive pane's TTY.
- `probe_remote.py local` reports local tmux panes and sanitized `ssh` client argv (program/flags like `-p`/`-l` + destination host only, dropping `-o ProxyCommand=...`, env assignments and remote command strings). Matching a local pane to a remote target for independent screen verification requires proving both (1) that local pane's ssh goes to the same host and (2) that the target lives inside that exact remote tmux session/pane reachable from that window. For plain `ssh_tty` outside tmux, local pane screen content only proves what is visible in that local window — use human observation or `verified_local_ssh_pane` evidence with explicit confirmation.

### P20. Process scan and receiver marker heuristics (doctor hints, not identity proofs)
- `probe_remote.py` matches executable basenames: Claude (`claude*`), Pi (exact `pi` or `pi-coding-agent` — never substring `pi` in `pipewire`/`python`), OMP (`omp`). It reports only `{agent, pid, tty, in_tmux, ssh_context, cwd?, name, ...}` (plus `exe` path when readable), never `args` strings.
- `ssh_context` (`sshd` ancestor or `SSH_TTY` in process environ) and `in_tmux` (tty in explicit-socket tmux pane tty list) are lightweight doctor heuristics, not Hub identity proof. Hub's own verified registration (`live == true`, `location_type == "ssh_tty"`) is authoritative for registration.
- Receiver markers (`~/.pi/agent/extensions/s2t-receiver/.s2t-install.json`, `~/.omp/agent/extensions/s2t-receiver/.s2t-install.json` with `owned_by == "s2t-nvim"`, and Claude `installed_plugins.json` + `enabledPlugins`) prove files on disk, not that a currently running Agent process has loaded them. Pi/OMP custom config-dir overrides (if user moved their agent dir via env) are not scanned by default — mention this if markers look missing while files exist in a custom directory.
