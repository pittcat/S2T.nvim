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
| Receiver protocol black-box (Python+Go) | `python3 tests/integration/hub_contract.py` | `<PASS/FAIL>` | `<log>` |
| Rendered plugin JS protocol | `python3 tests/integration/plugin_js.py` | `<PASS/FAIL>` | `<log>` |
| Receiver manager lifecycle | `tests/integration/receiver_manager.lua` (inside run.lua) | `<PASS/FAIL>` | `<log>` |
| User-scope Claude install hook | `python3 tests/e2e/claude_install.py` | `<PASS/FAIL/SKIP>` | `<log>` |
| Go race tests | `(cd receiver && go test -race ./...)` | `<PASS/FAIL>` | `<log>` |
| Receiver benchmark | `python3 tests/bench/receiver.py ...` | `<report>` | `docs/acceptance/claude-receiver-performance.md` |
| Assertion failure exits nonzero | injected failing suite | `<child rc>` | `<log>` |
| Real Neovim MCP verification | plugin load, commands, popup keys/state | `<summary>` | `<log/screenshots>` |
| Real cmux topology/flash/focus | snapshot + window-list + `action run triggerFlash` frames | `<summary>` | `<screenshots/focus log>` |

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

## Receiver lifecycle / performance matrix (R1-R7)

| Scenario | Method | Expected | Actual | Evidence | Verdict |
|---|---|---|---|---|---|
| AE1 two editors / two sessions shared hub | isolated random target list + helper/real sessions | one hub PID, both see sessions, closing first editor leaves other usable | | | `<通过/失败/未执行>` |
| AE2 same-window Claude restart stale binding | restart target, inspect readiness | old binding identity_stale / unregistered reason shown, text retained until reselect | | | |
| AE3 submitted but receipt lost | drop result fault / hub restart or backend switch | unknown receipt_lost, no second submit after restart/switch | | | |
| Ordinary launch user-scope install | `claude_install.py` isolated `CLAUDE_CONFIG_DIR` | no `--plugin-dir`, hook registers, draft fill observed, existing session without plugin stays unregistered | | | |
| Non-cmux terminal stops registration | real Claude without CMUX env / JS harness | zero hub session, single register attempt then stop | | | |
| Hub unreachable backoff and recover | real launch + delayed hub start / JS harness | bounded exponential retries then auto register | | | |
| Python/Go parity vectors | `hub_contract.py --backends python go` | identical auth/routing/receipt/timeout/cancel semantics | | | |
| Measurements (idle RSS/CPU/requests, P95 latency, churn) | `tests/bench/receiver.py` with recorded params | see Success Criteria and deviations | | | |

## Remaining risks and cleanup

- Residual security/privacy risk:
- Temporary files/workspaces/sessions removed:
- Unverified items:
