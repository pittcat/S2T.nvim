# S2T.nvim agent skills

Source directory for S2T.nvim skills and their standalone installer. Installed skills are plain directories with `SKILL.md` plus optional `references/` and `scripts/` — no Neovim restart or plugin build is needed for skills themselves.

## Skills

- `s2t-remote-target` — S2T.nvim SSH remote target troubleshooting (`doctor`, read-only), end-to-end verification (`verify`), and full setup (`setup`). Given an SSH IP/alias (and optional user), it checks `output.tmux.hosts`, wired/Wi-Fi interface routing, SSH key/host-key identity, remote helper/Hub, remote tmux socket and Claude function-hook plugin registration, then configures `hosts`, runs remote install, prepares a Claude session in remote tmux, and proves `fill`/`submit` receipts with independent remote screen evidence.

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
- 配置到 `192.168.31.67`，用户 `pittcat`，帮我装好并验收 → `setup` (config + install + remote tmux Claude + verify + bind)
- `校验一下当前 Neovim 的 S2T 远端投递（只 fill，不要 submit）` → `verify`

For live Neovim binding/dispatch, pass `@nvim-pilot` (`:NvimPilotCopy`) or the Neovim pid/socket so the skill pins the exact instance. Without it, the skill only selects a Neovim when the tmux-pane evidence points to a unique instance.
