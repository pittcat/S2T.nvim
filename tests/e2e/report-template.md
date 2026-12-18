# S2T.nvim cmux Live Acceptance Report — <RUN_ID>

## Run header

| Field | Value |
|---|---|
| Run ID | `<RUN_ID>` |
| Date/time (timezone) | `<YYYY-MM-DD HH:MM:SS TZ>` |
| Commit / working tree | `<git rev-parse HEAD>` (+ local changes described) |
| OS / architecture | `<macOS version; arm64/x86_64>` |
| Neovim | `<version>` |
| cmux | `<version/build>` |
| Claude Code | `<version>` |
| Codex CLI | `<version>` |
| Pi | Not in scope; not verified; not marked compatible |
| Test workspace / hidden workspace | `<anonymous refs>` |
| Test target (Claude) | `<anonymous surface/session id>` |
| Test target (Codex) | `<anonymous surface/thread/process id>` |
| Control target | `<anonymous id>` |
| Evidence root | `<local path>` |
| Reviewer | `<name>` |

## Automated checks

| Check | Command | Result | Evidence |
|---|---|---|---|
| U1 simulated protocol | `nvim --headless -u tests/minimal_init.lua -l tests/run.lua` | `<PASS/FAIL>` | `<log>` |
| U2 target unit | `<suite>` | `<PASS/FAIL>` | `<log>` |
| U3 dispatch unit | `<suite>` | `<PASS/FAIL>` | `<log>` |
| U3 receiver integration | `<suite>` | `<PASS/FAIL>` | `<log>` |
| U4 confirm integration | `<suite>` | `<PASS/FAIL>` | `<log>` |
| U5 offline headless E2E | `<suite>` | `<PASS/FAIL>` | `<log>` |
| Assertion failure exits nonzero | injected failing suite | `<child rc>` | `<log>` |
| Real Neovim MCP verification | plugin load, commands, popup keys/state | `<summary>` | `<log/screenshots>` |
| Real cmux topology/flash/focus | tree + trigger-flash frames | `<summary>` | `<screenshots/focus log>` |

## Per-client live matrix

### Claude Code

| ID | Client version | Target / control (anon) | Method | Expected | Actual | Evidence | Verdict | Reviewer |
|---|---|---|---|---|---|---|---|---|
| V1 | | | | | | | `<通过/失败/阻塞/未执行>` | |
| V2 | | | | | | | | |
| V3 | | | | | | | | |
| V4 | | | | | | | | |
| V5 | | | | | | | | |
| V6 | | | | | | | | |
| V7 | | | | | | | | |
| V8 | | | | | | | | |
| V9 | | | | | | | | |
| V10 | | | | | | | | |

### Codex

| ID | Client version | Target / control (anon) | Method | Expected | Actual | Evidence | Verdict | Reviewer |
|---|---|---|---|---|---|---|---|---|
| V1 | | | | | | | `<通过/失败/阻塞/未执行>` | |
| V2 | | | | | | | | |
| V3 | | | | | | | | |
| V4 | | | | | | | | |
| V5 | | | | | | | | |
| V6 | | | | | | | | |
| V7 | | | | | | | | |
| V8 | | | | | | | | |
| V9 | | | | | | | | |
| V10 | | | | | | | | |

## Blockers and external dependencies

- List each blocked capability with version, exact missing upstream interface,
  observed evidence, and what was not executed. Do not convert skipped/blocked
  rows into passes.

## Retest linkage

| Retest of | Original run | New run | Reason | Verdict |
|---|---|---|---|---|
| | | | | |

## Remaining risks and cleanup

- Residual security/privacy risk:
- Temporary files/workspaces/sessions removed:
- Unverified items:
