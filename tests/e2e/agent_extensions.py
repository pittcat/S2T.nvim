#!/usr/bin/env python3
"""Real TUI end-to-end tests for the Pi and OMP receiver extensions.

Isolated agents: temporary PI_CODING_AGENT_DIR, empty work directory, unique
CMUX_TUI_TERMINAL_ID/CMUX_SURFACE_ID/CMUX_WORKSPACE_ID, Go receiver hub with a private temp state file.
Pi 0.73.1 is expected via --pi-cli / S2T_E2E_PI (installed outside the repo);
OMP 19.7.0 via --omp-cli / S2T_E2E_OMP or PATH. Model calls use the test
machine's DEEPSEEK_API_KEY with synthetic markers only.

Covered for each agent:
  * Lua :S2T<Agent>Install rendering + Go setup-agent + live hub enable
  * real client auto-discovery of the rendered extension and signed registration
  * fill receipt + visible draft + second fill rejected draft_present
  * submit rejected draft_present when a real draft exists
  * fresh-session submit receipt correlated to the visible user message
  * live uninstall/revoke: hub session disappears and is not re-registered

Usage:
  python3 tests/e2e/agent_extensions.py --pi-cli /path/to/pi --omp-cli omp
"""
from __future__ import annotations

import argparse
import json
import os
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests" / "integration"))
import hub_contract as hc  # noqa: E402

HUB_SCRIPT = ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"
TMUX = shutil.which("tmux") or "/opt/homebrew/bin/tmux"


def run(cmd, cwd=None, env=None, timeout=60, check=True):
    proc = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True,
                          timeout=timeout)
    if check and proc.returncode != 0:
        raise AssertionError(f"command failed ({proc.returncode}): {cmd}\n"
                             f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}")
    return proc


def build_go_hub(tmp: Path) -> Path:
    out = tmp / "s2t-receiver-hub"
    run(["go", "build", "-o", str(out), "."], cwd=ROOT / "receiver", timeout=120)
    os.chmod(out, 0o700)
    return out


def create_state(tmp: Path, port: int) -> tuple[Path, dict, Path]:
    state_file = tmp / "state.json"
    plugin_dir = tmp / "plugin"
    sessions_dir = tmp / "claude-sessions"
    sessions_dir.mkdir(mode=0o700, parents=True)
    run([
        sys.executable, str(HUB_SCRIPT), "setup",
        "--state-file", str(state_file),
        "--plugin-dir", str(plugin_dir),
        "--port", str(port),
        "--claude-sessions-dir", str(sessions_dir),
    ], cwd=ROOT, timeout=30)
    state = hc.read_json(state_file)
    assert state and state.get("protocol") == 2, "state setup failed"
    return state_file, state, sessions_dir


class Hub:
    def __init__(self, tmp: Path, binary: Path, port: int, state_file: Path, state: dict):
        self.tmp = tmp
        self.binary = binary
        self.port = port
        self.state_file = state_file
        self.state = state
        self.proc = None
        self.out = (tmp / "hub.out").open("w")
        self.err = (tmp / "hub.err").open("w")

    def start(self):
        self.proc = subprocess.Popen([
            str(self.binary), "serve", "--state-file", str(self.state_file), "--managed",
        ], cwd=ROOT, stdout=self.out, stderr=self.err)
        def ready():
            if self.proc.poll() is not None:
                raise RuntimeError((self.tmp / "hub.err").read_text()[-1000:])
            st, data, _ = hc.send_health(self.port, timeout=0.3)
            return st == 200 and data and data.get("service") == "s2t-claude-receiver"
        hc.wait_until(ready, 8.0, msg="go hub ready")

    def stop(self):
        if self.proc and self.proc.poll() is None:
            try:
                hc.signed_request(self.port, "/control/shutdown", {"drain_ms": 100},
                                  "control", self.state["control_token"], timeout=2.0)
            except Exception:
                pass
            try:
                self.proc.wait(timeout=4.0)
            except subprocess.TimeoutExpired:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
        for f in (self.out, self.err):
            try:
                f.close()
            except Exception:
                pass

    def status(self) -> dict:
        st, data = hc.signed_request(self.port, "/status", {}, "control",
                                     self.state["control_token"], timeout=2.0)
        assert st == 200 and data and data.get("ok") is True, (st, data)
        return data

    def request(self, session: dict, action: str, text: str, timeout_ms: int = 3000) -> dict:
        rid = secrets.token_hex(8)
        payload = {
            "request_id": rid,
            "target_version": int(time.time() * 1000) % 1000000,
            "action": action,
            "text": text,
            "target": {
                "session_id": session["session_id"],
                "surface_id": session["surface_id"],
                "workspace_id": session["workspace_id"],
                "agent": session.get("agent", "claude"),
                "generation": session.get("generation"),
            },
            "timeout_ms": timeout_ms,
        }
        st, reply = hc.signed_request(self.port, "/request", payload, "control",
                                      self.state["control_token"],
                                      timeout=timeout_ms / 1000.0 + 6.0)
        assert st == 200 and isinstance(reply, dict), (st, reply)
        return reply


def run_lua_action(agent: str, action: str, spec: dict, timeout: float = 40.0) -> dict:
    lua_spec = Path(spec["lua_spec"])
    lua_script = Path(spec["lua_script"])
    spec = {**spec, "action": action}
    lua_spec.write_text(json.dumps(spec), encoding="utf-8")
    lua_script.write_text(f"""
vim.opt.runtimepath:prepend({json.dumps(str(ROOT))})
local support = dofile("tests/support.lua")
local f = assert(io.open({json.dumps(str(lua_spec))}, "r"))
local spec = vim.json.decode(f:read("*a"))
f:close()
support.configure({{
  output = {{
    cmux = {{
      enabled = true,
      cli = spec.cmux_cli or "cmux",
      dispatch_timeout_ms = 4000,
      claude_receiver = {{
        state_file = spec.state_file,
        backend = "go",
        go_binary = spec.go_binary,
        fallback_to_python = false,
        auto_start = false,
      }},
      agent_extensions = {{
        pi_cli = spec.pi_cli,
        omp_cli = spec.omp_cli,
        pi_dir = spec.pi_dir,
        omp_dir = spec.omp_dir,
      }},
    }},
  }},
}})
local ae = require("s2t.core.agent_extensions")
local done, res = false, nil
local fn = spec.action == "uninstall" and ae.uninstall or ae.install
fn(spec.agent, {{}}, function(r) res = r; done = true end)
assert(vim.wait(30000, function() return done end, 20), "Lua action timeout")
local out = {{
  ok = res and res.ok == true,
  error = res and res.error,
  detail = res and res.detail,
  install_dir = res and res.install_dir,
  client_version = res and res.client_version,
  template_version = res and res.template_version,
  removed = res and res.removed,
  secret_removed = res and res.secret_removed,
  hub_ok = res and res.hub and res.hub.ok == true,
  hub_skipped = res and res.hub and res.hub.skipped == true,
  hub_error = res and (res.hub_error or (res.hub and res.hub.error)),
  warning = res and res.warning,
}}
print("RESULT " .. vim.json.encode(out))
vim.cmd("quitall!")
""", encoding="utf-8")
    env = {**os.environ, "S2T_CONFIG_TEST_ISOLATED": "1"}
    proc = run([
        "nvim", "--headless", "-u", "tests/minimal_init.lua", "-l", str(lua_script),
    ], cwd=ROOT, env=env, timeout=timeout)
    lines = [l for l in proc.stdout.splitlines() if l.startswith("RESULT ")]
    assert lines, f"Lua {action} produced no result:\n{proc.stdout}\n{proc.stderr}"
    return json.loads(lines[-1][len("RESULT "):])


def lua_dispatch(spec: dict, session: dict, action: str, text: str,
                 timeout_ms: int = 3000) -> dict:
    """Send one action through the real Neovim dispatch/receiver_manager path."""
    spec = dict(spec)
    spec["action"] = "dispatch"
    spec["target"] = {
        "workspace_id": session["workspace_id"],
        "surface_id": session["surface_id"],
        "session_id": session["session_id"],
        "agent": session.get("agent", "claude"),
        "generation": session.get("generation"),
        "actions": session.get("actions") or {},
        "version": 13,
    }
    spec["request_action"] = action
    spec["text"] = text
    spec["request_timeout_ms"] = timeout_ms
    lua_spec = Path(spec["lua_spec"])
    lua_script = Path(spec["lua_script"])
    lua_spec.write_text(json.dumps(spec), encoding="utf-8")
    lua_script.write_text(f"""
vim.opt.runtimepath:prepend({json.dumps(str(ROOT))})
local support = dofile("tests/support.lua")
local f = assert(io.open({json.dumps(str(lua_spec))}, "r"))
local spec = vim.json.decode(f:read("*a"))
f:close()
support.configure({{
  output = {{
    cmux = {{
      enabled = true,
      cli = spec.cmux_cli or "cmux",
      dispatch_timeout_ms = 4000,
      claude_receiver = {{
        state_file = spec.state_file,
        backend = "go",
        go_binary = spec.go_binary,
        fallback_to_python = false,
        auto_start = false,
      }},
      agent_extensions = {{
        pi_cli = spec.pi_cli,
        omp_cli = spec.omp_cli,
        pi_dir = spec.pi_dir,
        omp_dir = spec.omp_dir,
      }},
    }},
  }},
}})
local dispatch = require("s2t.output.dispatch")
local done, res = false, nil
local handle = dispatch.request({{
  target = spec.target,
  action = spec.request_action,
  text = spec.text,
  timeout_ms = spec.request_timeout_ms,
}}, function(r) res = r; done = true end)
assert(vim.wait(spec.request_timeout_ms + 12000, function() return done end, 20), "dispatch timeout")
print("RESULT " .. vim.json.encode({{
  ok = res and res.ok == true,
  status = res and res.status,
  definite = res and res.definite,
  code = res and res.code,
  message = res and res.message,
  action = res and res.action,
  request_id = res and res.request_id,
  target_version = res and res.target_version,
  elapsed_ms = res and res.elapsed_ms,
}}))
vim.cmd("quitall!")
""", encoding="utf-8")
    env = {**os.environ, "S2T_CONFIG_TEST_ISOLATED": "1"}
    proc = run([
        "nvim", "--headless", "-u", "tests/minimal_init.lua", "-l", str(lua_script),
    ], cwd=ROOT, env=env, timeout=timeout_ms / 1000.0 + 20.0)
    lines = [l for l in proc.stdout.splitlines() if l.startswith("RESULT ")]
    assert lines, f"Lua dispatch produced no result:\n{proc.stdout}\n{proc.stderr}"
    return json.loads(lines[-1][len("RESULT "):])


class AgentTui:
    def __init__(self, tmp: Path, name: str, cli: str, agent_dir: Path,
                 work_dir: Path, surface: str, workspace: str, model: str,
                 extra_args: list[str] | None = None):
        self.tmp = tmp
        self.name = name
        self.cli = cli
        self.agent_dir = agent_dir
        self.work_dir = work_dir
        self.surface = surface
        self.workspace = workspace
        self.model = model
        self.extra_args = extra_args or []
        self.sock = tmp / "tmux.sock"

    def launch(self):
        self.work_dir.mkdir(parents=True, exist_ok=True)
        run_script = self.tmp / f"run-{self.name}.sh"
        path_prefix = "/Users/pittcat/.nvm/versions/node/v24.22.1/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        run_script.write_text(f"""#!/bin/sh
unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SSE_PORT CLAUDE_CODE_NO_FLICKER 2>/dev/null || true
export PI_CODING_AGENT_DIR={shlex.quote(str(self.agent_dir))}
export CMUX_TUI_TERMINAL_ID={shlex.quote(self.surface)}
export CMUX_SURFACE_ID={shlex.quote(self.surface)}
export CMUX_WORKSPACE_ID={shlex.quote(self.workspace)}
export PATH={shlex.quote(path_prefix)}
export PI_SKIP_VERSION_CHECK=1
cd {shlex.quote(str(self.work_dir))}
exec {shlex.quote(self.cli)} --no-session --model {shlex.quote(self.model)} --thinking off {' '.join(shlex.quote(a) for a in self.extra_args)}
""", encoding="utf-8")
        os.chmod(run_script, 0o700)
        subprocess.run([TMUX, "-S", str(self.sock), "new-session", "-d", "-s", self.name,
                        "-x", "150", "-y", "42", str(run_script)], check=True)

    def capture(self) -> str:
        return subprocess.run([TMUX, "-S", str(self.sock), "capture-pane", "-p", "-t", self.name],
                              capture_output=True, text=True).stdout

    def keys(self, *keys):
        subprocess.run([TMUX, "-S", str(self.sock), "send-keys", "-t", self.name, *keys],
                       capture_output=True, text=True)

    def type(self, text: str):
        self.keys("-l", text)

    def alive(self) -> bool:
        return subprocess.run([TMUX, "-S", str(self.sock), "has-session", "-t", self.name],
                              capture_output=True).returncode == 0

    def close(self):
        if self.alive():
            subprocess.run([TMUX, "-S", str(self.sock), "kill-session", "-t", self.name],
                           capture_output=True)


def wait_session(hub: Hub, agent: str, surface: str, timeout: float = 25.0) -> dict:
    def find():
        data = hub.status()
        for s in data.get("sessions", []):
            if s.get("surface_id") == surface and s.get("agent") == agent and s.get("live") is True:
                return s
        return None
    return hc.wait_until(find, timeout, interval=0.15, msg=f"{agent} session registration")


def wait_screen(tui: AgentTui, needle: str, timeout: float = 15.0):
    def check():
        return needle in tui.capture()
    hc.wait_until(check, timeout, interval=0.12, msg=f"screen contains {needle}")


def write_agent_config(agent: str, agent_dir: Path):
    agent_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    if agent == "omp":
        (agent_dir / "config.yml").write_text(
            "setupVersion: 3\nmodelRoles:\n  default: deepseek/deepseek-v4-flash\n",
            encoding="utf-8")
        os.chmod(agent_dir / "config.yml", 0o600)
    else:
        (agent_dir / "settings.json").write_text(json.dumps({
            "defaultProvider": "deepseek",
            "defaultModel": "deepseek-v4-flash",
            "packages": [],
            "enableInstallTelemetry": False,
            "theme": "dark",
            "defaultThinkingLevel": "off",
            "quietStartup": True,
        }, indent=2) + "\n", encoding="utf-8")
        os.chmod(agent_dir / "settings.json", 0o600)


def test_agent(agent: str, cli: str, args, tmp: Path, hub: Hub, go_binary: Path):
    token = secrets.token_hex(4)
    agent_dir = tmp / f"{agent}-agent"
    write_agent_config(agent, agent_dir)
    extensions_dir = agent_dir / "extensions"
    model = args.model
    pi_cli = args.pi_cli or "pi"
    omp_cli = args.omp_cli or "omp"
    spec = {
        "state_file": str(tmp / "state.json"),
        "go_binary": str(go_binary),
        "pi_cli": pi_cli,
        "omp_cli": omp_cli,
        "pi_dir": str((tmp / "pi-agent" / "extensions")),
        "omp_dir": str((tmp / "omp-agent" / "extensions")),
        "lua_spec": str(tmp / f"{agent}-lua-spec.json"),
        "lua_script": str(tmp / f"{agent}-lua-action.lua"),
        "cmux_cli": "cmux",
    }
    # Point the agent's discovery directory at the dir the installer renders into.
    spec[f"{agent}_dir"] = str(extensions_dir)
    if agent == "pi":
        write_agent_config("omp", tmp / "omp-agent")
    else:
        write_agent_config("pi", tmp / "pi-agent")
    install = run_lua_action(agent, "install", {**spec, "agent": agent})
    assert install.get("ok") is True, f"{agent} install failed: {install}"
    assert install.get("hub_ok") is True, f"{agent} hub enable not confirmed: {install}"
    install_dir = Path(install["install_dir"])
    assert install_dir == extensions_dir / "s2t-receiver"
    assert (install_dir / "index.ts").is_file() and (install_dir / "shared.ts").is_file()
    assert (os.stat(install_dir).st_mode & 0o777) == 0o700
    assert (os.stat(install_dir / "index.ts").st_mode & 0o777) == 0o600
    # Control/bootstrap secrets must never appear in the rendered copy.
    rendered = (install_dir / "index.ts").read_text(encoding="utf-8")
    assert "__S2T_" not in rendered
    assert hub.state["control_token"] not in rendered
    assert hub.state["bootstrap_token"] not in rendered
    print(f"PASS {agent} install: client={install['client_version']} dir={install_dir.name}")

    active_tui = None
    try:
        # 1) Fill receipt + draft_present (real TUI auto-discovery).
        surface_fill = f"surf-{agent}-fill-{token}"
        workspace = f"ws-{agent}-{token}"
        tui = AgentTui(tmp, f"{agent}-fill", cli, agent_dir, tmp / f"work-{agent}-fill",
                       surface_fill, workspace, model)
        active_tui = tui
        tui.launch()
        try:
            session = wait_session(hub, agent, surface_fill)
        except Exception as exc:
            # Never dump rendered extension files: they contain the agent
            # install secret. Only report the screen tail for diagnosis.
            screen_tail = "\n".join(tui.capture().splitlines()[-12:])
            raise AssertionError(
                f"{agent} session did not register: {exc}\nScreen tail:\n{screen_tail}") from exc
        assert "fill" in session.get("actions", []) and "submit" in session.get("actions", []), session
        print(f"PASS {agent} real registration: actions={session.get('actions')} "
              f"generation={session.get('generation')} client={session.get('client_version')}")
        fill_text = f"S2T-FILL-{agent}-{token}\n第二行 \\n /slash\n\nline4"
        reply = lua_dispatch(spec, session, "fill", fill_text)
        assert reply.get("ok") is True and reply.get("status") == "filled" and reply.get("definite") is True, reply
        wait_screen(tui, f"S2T-FILL-{agent}-{token}")
        screen = tui.capture()
        assert "第二行" in screen, "fill draft second line not visible in TUI"
        print(f"PASS {agent} real fill receipt: status=filled draft_visible=true")
        rejected = lua_dispatch(spec, session, "fill", f"S2T-FILL-REJECT-{agent}-{token}")
        assert rejected.get("ok") is False and rejected.get("code") == "draft_present" and rejected.get("definite") is True, rejected
        screen_after = tui.capture()
        assert f"S2T-FILL-{agent}-{token}" in screen_after
        assert f"S2T-FILL-REJECT-{agent}-{token}" not in screen_after
        print(f"PASS {agent} real fill draft_present rejection: draft preserved")
        tui.close()
        active_tui = None
        time.sleep(0.4)

        # 2) Submit rejected when a real draft exists.
        surface_draft = f"surf-{agent}-draft-{token}"
        tui_d = AgentTui(tmp, f"{agent}-draft", cli, agent_dir, tmp / f"work-{agent}-draft",
                         surface_draft, workspace, model)
        active_tui = tui_d
        tui_d.launch()
        session_d = wait_session(hub, agent, surface_draft)
        draft_marker = f"S2T-DRAFT-KEEP-{agent}-{token}"
        tui_d.type(draft_marker)
        wait_screen(tui_d, draft_marker)
        blocked_marker = f"S2T-SUBMIT-BLOCKED-{agent}-{token}"
        reply = lua_dispatch(spec, session_d, "submit", f"{blocked_marker} Reply with exactly OK")
        assert reply.get("ok") is False and reply.get("code") == "draft_present" and reply.get("definite") is True, reply
        time.sleep(1.2)
        screen = tui_d.capture()
        assert draft_marker in screen, "existing draft lost after submit rejection"
        assert blocked_marker not in screen, "blocked submit text reached TUI"
        print(f"PASS {agent} real submit draft_present rejection: draft preserved, no submission")
        tui_d.close()
        active_tui = None
        time.sleep(0.4)

        # 3) Fresh-session submit: correlated receipt + visible one user message.
        surface_submit = f"surf-{agent}-submit-{token}"
        tui_s = AgentTui(tmp, f"{agent}-submit", cli, agent_dir, tmp / f"work-{agent}-submit",
                         surface_submit, workspace, model)
        active_tui = tui_s
        tui_s.launch()
        session_s = wait_session(hub, agent, surface_submit)
        submit_marker = f"S2T-SUBMIT-{agent}-{token}"
        submit_text = f"{submit_marker} Reply with exactly OK and nothing else. Do not use tools."
        reply = lua_dispatch(spec, session_s, "submit", submit_text, timeout_ms=4000)
        assert reply.get("ok") is True and reply.get("status") == "submitted" and reply.get("definite") is True, reply
        wait_screen(tui_s, submit_marker)
        # Best-effort wait for the assistant reply for evidence; receipt did not depend on it.
        model_reply_seen = False
        try:
            hc.wait_until(lambda: "OK" in tui_s.capture(), 20.0, interval=0.2, msg="assistant reply")
            model_reply_seen = True
        except AssertionError:
            pass
        screen = tui_s.capture()
        marker_count = screen.count(submit_marker)
        assert marker_count >= 1, "submitted user message not visible"
        print(f"PASS {agent} real submit receipt: status=submitted visible={marker_count} "
              f"assistant_reply_seen={model_reply_seen}")

        # 4) Live uninstall revokes/disables this agent while its TUI is still running.
        uninstall = run_lua_action(agent, "uninstall", {**spec, "agent": agent})
        assert uninstall.get("ok") is True and uninstall.get("removed") is True, uninstall
        assert uninstall.get("secret_removed") is True, uninstall
        assert not install_dir.exists(), "install dir not removed"
        def no_session():
            data = hub.status()
            return not any(s.get("agent") == agent for s in data.get("sessions", []))
        hc.wait_until(no_session, 3.0, interval=0.1, msg=f"{agent} revoked from hub")
        time.sleep(1.2)
        assert no_session(), f"{agent} re-registered after uninstall/disable"
        state_now = hc.read_json(tmp / "state.json")
        assert agent not in (state_now.get("agent_secrets") or {}), "agent secret still in state"
        assert state_now["control_token"] == hub.state["control_token"]
        print(f"PASS {agent} real uninstall/revoke: session removed, no re-register, secret removed")
    finally:
        for tui in [active_tui]:
            if tui:
                try:
                    tui.close()
                except Exception:
                    pass
        if not (tmp / "tmux.sock").exists():
            pass


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--agents", nargs="+", default=["pi", "omp"], choices=["pi", "omp"])
    parser.add_argument("--pi-cli", default=os.environ.get("S2T_E2E_PI", shutil.which("pi")))
    parser.add_argument("--omp-cli", default=os.environ.get("S2T_E2E_OMP", shutil.which("omp")))
    parser.add_argument("--model", default="deepseek/deepseek-v4-flash")
    parser.add_argument("--skip-real", action="store_true")
    args = parser.parse_args(argv)
    if args.skip_real:
        print("SKIP real agent extensions e2e (--skip-real)")
        return 0
    if not Path(TMUX).exists():
        print("SKIP real agent extensions e2e: tmux not installed")
        return 0
    if not (os.environ.get("DEEPSEEK_API_KEY") or os.environ.get("S2T_DEEPSEEK_API_KEY")):
        print("SKIP real agent extensions e2e: DEEPSEEK_API_KEY not set")
        return 0
    missing = []
    if "pi" in args.agents and (not args.pi_cli or not Path(args.pi_cli).exists()):
        missing.append("pi")
    if "omp" in args.agents and (not args.omp_cli or not Path(args.omp_cli).exists()):
        missing.append("omp")
    if missing:
        print(f"SKIP real agent extensions e2e: missing CLI for {','.join(missing)}")
        return 0
    tmp = Path(tempfile.mkdtemp(prefix="s2t-agent-ext-e2e-"))
    os.chmod(tmp, 0o700)
    hub = None
    try:
        go_binary = build_go_hub(tmp)
        port = hc.free_port()
        state_file, state, _ = create_state(tmp, port)
        hub = Hub(tmp, go_binary, port, state_file, state)
        hub.start()
        for agent in args.agents:
            cli = args.pi_cli if agent == "pi" else args.omp_cli
            test_agent(agent, cli, args, tmp, hub, go_binary)
        print("PASS real agent extensions e2e")
        return 0
    finally:
        if hub:
            hub.stop()
        subprocess.run([TMUX, "-S", str(tmp / "tmux.sock"), "kill-server"],
                       capture_output=True)
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
