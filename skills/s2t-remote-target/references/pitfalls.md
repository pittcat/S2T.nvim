# S2T SSH remote targets — architecture boundaries and pitfalls

All items below were observed or verified against S2T.nvim code (`lua/s2t/output/ssh.lua`, `lua/s2t/core/target.lua`, `lua/s2t/output/tmux.lua`, `lua/s2t/commands.lua`, `lua/s2t/output/dispatch.lua`, `scripts/s2t-remote.py`).

## Architecture boundary (read first)

- S2T SSH delivery does **not** reuse an interactive `ssh` process running in a local tmux pane and does **not** inject text via local `tmux send-keys` into that pane.
- For remote delivery, local Neovim spawns its own `ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=... -o ControlMaster=auto -o ControlPersist=60 -o ControlPath=... <alias> 'exec python3 -I -B "$HOME/.local/share/nvim/s2t/bin/s2t-remote.py" serve'` (`ssh.lua` `M.ssh_argv`).
- The remote helper only exposes tmux panes (`location.type == "tmux"`) and cross-checks Hub `/status` sessions for Claude/Pi/OMP registration (`classify_session` in `scripts/s2t-remote.py`). A `claude` process running directly on an SSH login shell pts (`sshd -> zsh -> claude`) is never a ready remote candidate.
- `location` identity includes `socket`, `server_pid`, `server_start` (`ps -o lstart=` under `LC_ALL=C`), `pane_id`, plus `session_id`, `agent`, `generation`. Any restart changes identity; old bindings fail closed (`identity_changed` / `identity_stale`), never silently reroute.

## Pitfall catalog

### P1. `hosts = {}` → `tmux_remote = false`
- Default `output.tmux.enabled = false`, `hosts = {}`. Even when user config sets `enabled = true`, `hosts = {}` means only local tmux (`tmux_remote = false`).
- S2T explicitly does no SSH host auto-discovery (`docs/acceptance/tmux-targets.md`: "explicit alias; no auto discovery"). Seeing `ssh pittcat@...` in a neighboring pane does not add a remote candidate.
- Lazy.nvim variant: a stray early `require("s2t")` or module reference before lazy `config` runs can leave `config.get()` at defaults (`tmux.enabled=false`). Always check **runtime** `package.loaded["s2t.config"].get()`, not just `s2t_conf.lua` text.

### P2. `hosts[].ssh` is passed positionally (no `-l`)
- `ssh.lua` builds argv with `alias` as one positional arg. A user configured in `~/.ssh/config` works; a separate `user` field does not exist in `hosts`.
- If remote user differs from local default user, use `{ ssh = "user@192.168.x.x", alias = "Friendly" }` (`@` passes `is_valid_ssh_alias`) or a `~/.ssh/config` `Host` block with `User`.

### P3. `host_config()` matches `host.ssh`, not `alias`; headless config defaults
- `ssh.host_config(alias)` compares `host.ssh == alias`. Calling `ssh.remote_install("Nuc", ...)` when `ssh = "192.168.31.67", alias = "Nuc"` returns `host_not_configured` locally without touching remote. Pass `entry.ssh` (`"192.168.31.67"`) to Lua API. User command `:S2TRemoteDoctor Nuc` works because `commands.lua` matches `host.ssh == wanted or host.alias == wanted` and passes `found.ssh`.
- A fresh headless `nvim -u tests/minimal_init.lua` does not load the user's `s2t_conf.lua`; `tmux.enabled` is `false` and `hosts` is `{}`. Call `require("s2t.config").setup({ output = { tmux = { enabled = true, hosts = ... } } })` before `remote_install` in headless scripts.

### P4. List merge wipes existing hosts
- `config.deep_merge` replaces lists wholesale (`vim.islist`). Overriding `hosts` with `{ new_host }` at runtime erases existing remote hosts from the in-memory table. Always read `cfg.get().output.tmux.hosts`, merge/dedupe by `ssh`, and pass the full list.

### P5. `doctor` reports `hub_healthy=false` right after install (by design)
- Remote `doctor` runs `--op doctor` in read-only mode and does not start Hub. `ensure_hub` runs inside `list` / `preview` / `verify` (`get_status` → `ensure_hub`).
- `hub_binary_present=true`, `hub_binary_version` printed, but `hub_healthy=false` with `hub_error="hub_unavailable"` in doctor is not an install failure. Trigger one `list_candidates` and re-check `/health`.

### P6. Transient `unregistered` right after Claude starts
- When Hub was down at Claude launch or Hub just cold-started, the plugin's initial handshake may still be in progress. In observed runs, the first `list_candidates` (immediately after Claude prompt appeared) showed `unregistered` with `actions=nil`, and a subsequent poll ~10s later showed `connected` with `actions={fill=true, submit=true}` and `generation=1`.
- Use bounded polling (up to 30s, 1s interval) and verify Claude isn't sitting on a modal dialog before restarting it. Restart Claude once only after `restart_required` install or confirmed persistent `unregistered`.

### P7. Non-interactive PATH lacks `claude`; wrong `claude` binary version
- `ssh host 'command -v claude'` often fails because non-interactive shell PATH skips `~/.local/bin`, even though interactive `.zshrc` exports it. Inside tmux created by non-interactive ssh, export `PATH="$HOME/.local/bin:$PATH"` before `tmux new-session` and pass `set-environment -g PATH` or launch `claude` from an interactive shell.
- Remote install's lifecycle sets `S2T_CLAUDE_CLI` fallback to `~/.local/bin/claude` when `shutil.which("claude")` is nil.
- Function hooks require a compatible Claude Code version. Acceptance history: symlink `2.1.347` failed function-hook loading even though installed; `2.1.353` and `2.1.358` worked. Check `~/.local/bin/claude` symlink target and `claude --version`, and restart Claude after receiver install/update (`restart_required=true`).

### P8. `Trust this folder?` modal blocks startup
- Fresh Claude in a directory shows `Trust this folder?` with default selection `No, exit` on home folders ("Yes lasts for this session only"). Until answered, receiver plugin hooks don't establish a ready composer.
- Only confirm Yes with authorization for that directory/host; otherwise report the exact screen and leave process untouched.

### P9. tmux socket confusion
- Local `output.tmux.hosts[].socket` is parsed into `host_cfg.socket` but `ssh.list_candidates` sends `{ op="list" }` without a socket field. Remote `build_topology()` calls `configured_tmux_socket()` on the **remote host**: remote `s2t/config.json` `output.tmux.socket` if present, else default tmux socket.
- If you start remote tmux with a custom `-L foo` socket while remote config has no `output.tmux.socket`, S2T `list` queries default socket and reports `provider_error: tmux_unavailable` (or empty topology). Either run remote tmux on default socket or set remote `config.json` `output.tmux.socket`.
- Stale socket files under `/tmp/tmux-<uid>/default` survive server death. `tmux list-panes` exit code is the truth.

### P10. Wired vs wireless, and asymmetric routing
- On a Mac with several interfaces (built-in Wi-Fi `en0`, USB Ethernet `en9`, Thunderbolt etc.), `route get <ip>` chooses interface; map via `networksetup -listallhardwareports` (`Hardware Port: USB 10/100/1000 LAN` = ethernet, `Wi-Fi` = wireless) rather than assuming `en0` is always Wi-Fi.
- Target IP may belong to remote Wi-Fi NIC (`wlp0s20f3`) even when remote Ethernet `eno1` is also up and remote default route prefers `eno1` (lower metric). Result: packets sent to Wi-Fi IP, replies leave Ethernet NIC (`ip route get <client_ip>` shows `dev eno1 src <ethernet_ip>`).
- S2T connections work in that asymmetric state, but for stable low-latency control use the wired NIC IP in `output.tmux.hosts` after verifying it belongs to the same host (same `hostname`, same SSH host key fingerprint, `StrictHostKeyChecking=yes` passes) and default login user matches.

### P11. `exec_lua` constraints and binding authorization
- `generate-safe-nvim-lua` `lint_rules.py` blocks `require` and `vim.cmd` inside code sent via `exec_lua` to the working instance. Use `package.loaded["s2t.core.target"]`, `package.loaded["s2t.output.dispatch"]`, etc.
- `package.loaded["s2t.output.dispatch"]` is populated after `target.bind()` (bind calls `revoke_tab_auth` which internally `require`s dispatch), or earlier if orchestrator loaded it. Check non-nil and return clean error rather than crashing.
- `dispatch.request` requires `target.version` and, when present, `target.auth_id` passing `target.is_authorized(tabpage, auth_id)`. Build via `target.snapshot(tabpage)` after `target.bind`, not a hand-copied candidate.
- `dispatch` blocks duplicate in-flight sends (`in_flight`) and locks `unknown`/`accepted` outcomes (`unknown_locks`) against automatic retries. Do not bypass with direct `ssh.request` in production verification — use `dispatch.request` so revalidation and locking are exercised.

### P12. Verification pitfalls
- TUI `capture-pane | tail -n 20` often shows only blank lines under the input box and misses the submitted `hello` above. Search with `grep -n -C 3` for unique marker or `❯ <text>`.
- `session_name` in enriched candidate can be Claude's session title (e.g. `pittcat-ef`) while `terminal.session` is actual tmux session (`s2t`); compare identity via `session_id`, `generation`, and `location` fields, not display label string alone.
- `claude-receiver.json` on remote contains `control_token` / `bootstrap_token` / `agent_secrets`. Never `cat` it into transcripts. `/health` uses HMAC proof of `control_token` (`s2t-health-v2\n<challenge>`) — compute in memory and return only boolean/version/capabilities.
- `~/.claude/settings.json` has an `env` section (often containing API base URLs and keys). Only read `enabledPlugins` and boolean `true` for the `s2t-claude-receiver@...` key.
