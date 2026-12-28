# S2T.nvim agent skills

Source directory for S2T.nvim skills and their standalone installer. Installed skills are plain directories with `SKILL.md` plus optional `references/` and `scripts/` — no Neovim restart or plugin build is needed for skills themselves.

## Skills

- `s2t-remote-target` — S2T.nvim SSH remote target troubleshooting (`doctor`, read-only), delivery verification (`verify`), and configuration/binding (`setup`) for Claude Code, Pi, and OMP in **both plain interactive SSH terminals** (`location.type == "ssh_tty"`) and **remote tmux panes** (`location.type == "tmux"`). Given an SSH IP/alias (and optional user), it checks `output.tmux.hosts`/`tmux.enabled`, wired/Wi-Fi routing, SSH key/host-key identity, remote helper/Hub read-only status and capabilities (`ssh_tty_v1`/`tmux_v1`/`multi_agent_v1`), receiver install markers and sanitized processes, then merges full `hosts` without wiping other entries, runs remote install only when needed and authorized, and discovers/reuses already-running Agents — never creating tmux sessions/windows/panes, attaching, restarting Agents, sending keys, clearing drafts, or auto-confirming trust prompts. `verify` separates Hub dispatch receipts from independent evidence (verified local pane or human observation) and marks insufficient evidence as 未验证.

## Install, verify, uninstall

From this repo (`skills/` directory):

```sh
# Install into default skill roots: ~/.agents/skills and ~/.claude/skills
./skills/install.sh

# Also or only install to a specific root (repeatable --dest), or a subset (--skill)
python3 skills/install.py --dest ~/.kimi-code/skills --skill s2t-remote-target

# Dry run (prints plan as JSON with --json, writes nothing)
./skills/install.sh --dry-run --json

# Read-only verification against source hashes and ownership markers
./skills/install.sh --verify-only

# Uninstall only directories owned by this installer (.s2t-skill-install.json)
./skills/install.sh --uninstall

# Explicitly allow replacing a pre-existing NON-owned directory (symlinks are never allowed)
./skills/install.sh --force
```

Safety properties of `install.py`:
- Ownership marker `.s2t-skill-install.json` (`owned_by: "s2t-nvim-skills"`, schema 1) with per-file `sha256` and size.
- Refuses to overwrite or uninstall directories without the marker unless `--force` is explicitly given; refuses symlinks always.
- Stages the complete skill directory first, validates frontmatter (`name` matches directory name, non-empty `description`) and compiles Python scripts in memory (`compile()`, no `.pyc` files written), then swaps directories with rollback on failure.
- Ignores `.DS_Store`, `__pycache__` and `*.pyc` in source copies and verification so macOS metadata never causes false failures.
- `--verify-only` checks marker, hashes, unexpected/missing files and that installed content matches current source manifest; exits non-zero on any drift.

## Tests

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/tests -v
```

## Using the skill

In an agent session, mention the skill or give a natural request with an SSH IP/alias (and user if non-default), e.g.:

- `排查一下 S2T 在 192.168.31.67 连不到 remote` → `doctor` (read-only)
- 配置到 `192.168.31.67`，用户 `pittcat`，帮我装好并验收 → `setup` (full `hosts` merge + needed install only + discover/reuse running plain-SSH or remote-tmux Agent + explicit choice if multiple + bind + verify)
- `校验一下当前 Neovim 的 S2T 远端投递（只 fill，不要 submit）` → `verify`

For live Neovim binding/dispatch, pass `@nvim-pilot` (`:NvimPilotCopy`) or the Neovim pid/socket so the skill pins the exact instance. Without it, the skill only selects a Neovim when the tmux-pane evidence points to a unique instance.
