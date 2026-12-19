#!/usr/bin/env python3
"""End-to-end user-scope installation tests for the S2T Claude receiver.

Part 1 (always when claude/tmux available, CLI-only): isolated CLAUDE_CONFIG_DIR
install/update/rotate/uninstall, permission checks, idempotency, unrelated setting
preservation, manual-config preservation, cancellation/policy failure rollback,
old-token invalidation, non-owned directory refusal.

Part 2 (real Claude Code interactive hook verification, skipped if prerequisites
are unavailable): ordinary `claude` launch across two projects in isolated config,
recovery when hub starts after the session, non-cmux negative, existing session
without loaded plugin remaining unregistered, and a draft fill observed in the TUI.

Usage:
  python3 tests/e2e/claude_install.py [--skip-real] [--real-only]
"""
from __future__ import annotations

import argparse
import hashlib
import hmac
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
HUB = ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"
sys.path.insert(0, str(ROOT / "tests" / "integration"))
import hub_contract as hc  # noqa: E402

TMUX = shutil.which("tmux") or "/opt/homebrew/bin/tmux"


def real_claude_bin() -> str | None:
    candidates = [
        os.environ.get("S2T_E2E_CLAUDE"),
        str(Path.home() / ".local" / "bin" / "claude"),
        shutil.which("claude"),
    ]
    for c in candidates:
        if c and Path(c).exists():
            # Prefer the actual binary over the cmux wrapper when both exist.
            if Path(c).name == "claude" and (Path.home() / ".local" / "bin" / "claude").exists():
                return str(Path.home() / ".local" / "bin" / "claude")
            return c
    return None


class Result:
    def __init__(self, proc: subprocess.CompletedProcess, parsed=None):
        self.code = proc.returncode
        self.stdout = proc.stdout or ""
        self.stderr = proc.stderr or ""
        self.parsed = parsed


def run_hub(args: list[str], env: dict | None = None, timeout: float = 90.0) -> Result:
    cmd = [sys.executable, str(HUB)] + args
    proc = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True,
                          env=env, timeout=timeout)
    parsed = None
    lines = [l for l in (proc.stdout or "").splitlines() if l.strip()]
    for line in reversed(lines):
        try:
            obj = json.loads(line)
            if isinstance(obj, dict):
                parsed = obj
                break
        except Exception:
            continue
    return Result(proc, parsed)


def install_args(tmp: Path, cfg: Path, *, state: Path | None = None,
                 market: Path | None = None, port: int | None = None,
                 claude_cli: str | None = None, sessions_dir: Path | None = None,
                 extra: list[str] | None = None) -> list[str]:
    args = [
        "install",
        "--state-file", str(state or tmp / "state.json"),
        "--marketplace-dir", str(market or tmp / "marketplace"),
        "--claude-config-dir", str(cfg),
        "--claude-sessions-dir", str(sessions_dir or cfg / "sessions"),
        "--json",
    ]
    if port is not None:
        args += ["--port", str(port)]
    if claude_cli:
        args += ["--claude-cli", claude_cli]
    if extra:
        args += extra
    return args


def mode_tree(root: Path) -> list[tuple[str, int]]:
    out = []
    for dirpath, dirnames, filenames in os.walk(root):
        for name in dirnames + filenames:
            p = Path(dirpath) / name
            out.append((str(p), os.lstat(p).st_mode & 0o777))
    return out


def assert_private_tree(root: Path, label: str) -> None:
    st = os.lstat(root)
    assert st.st_mode & 0o077 == 0, f"{label} root dir too open: {oct(st.st_mode & 0o777)}"
    for path, mode in mode_tree(root):
        assert mode & 0o077 == 0, f"{label} entry too open: {path} {oct(mode)}"


def start_hub(state_file: Path, state: dict) -> subprocess.Popen:
    out = (state_file.parent / "hub-e2e.out").open("w")
    err = (state_file.parent / "hub-e2e.err").open("w")
    proc = subprocess.Popen(
        [sys.executable, str(HUB), "serve", "--state-file", str(state_file), "--managed"],
        cwd=str(ROOT), stdout=out, stderr=err,
    )
    def ok():
        if proc.poll() is not None:
            raise RuntimeError((state_file.parent / "hub-e2e.err").read_text()[-1000:])
        try:
            st, data, _ = hc.send_health(state["port"], timeout=0.3)
            return st == 200 and data and data.get("service") == "s2t-claude-receiver"
        except Exception:
            return False
    hc.wait_until(ok, 8.0, msg="hub ready")
    return proc


def stop_hub(state: dict, proc: subprocess.Popen | None) -> None:
    try:
        hc.signed_request(state["port"], "/control/shutdown", {"drain_ms": 100},
                          "control", state["control_token"], timeout=2.0)
    except Exception:
        pass
    if proc is not None and proc.poll() is None:
        try:
            proc.wait(timeout=4.0)
        except subprocess.TimeoutExpired:
            proc.terminate()
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                proc.kill()


# ---------- CLI-only contract ----------
def test_install_contract(claude_cli: str) -> None:
    tmp = Path(tempfile.mkdtemp(prefix="s2t-install-cli-"))
    cfg = tmp / "cfg"
    (cfg / "sessions").mkdir(parents=True)
    os.chmod(cfg, 0o700)
    # Pre-existing unrelated settings/file that install/update/uninstall must preserve.
    settings_path = cfg / "settings.json"
    settings_path.write_text(json.dumps({
        "theme": "dark",
        "enabledPlugins": {"unrelated-plugin@other-marketplace": True},
        "customUnrelatedSetting": {"keep": True},
    }, indent=2))
    notes = cfg / "notes-keep.txt"
    notes.write_text("keep me\n")
    sessions_dir = cfg / "sessions"
    try:
        # Non-owned marketplace directory refusal (no overwrite, no unrelated changes).
        nonown = tmp / "marketplace-nonown"
        nonown.mkdir()
        (nonown / "unrelated.txt").write_text("do not delete\n")
        nonown_port = hc.free_port()
        r = run_hub(install_args(tmp, cfg, market=nonown, port=nonown_port, claude_cli=claude_cli))
        assert r.code != 0 and "refusing_to_overwrite_non_owned_directory" in r.stderr, r.stderr
        assert (nonown / "unrelated.txt").read_text() == "do not delete\n"
        assert "s2t-claude-receiver" not in (cfg / "settings.json").read_text()

        # Clean install.
        state_file = tmp / "state.json"
        market = tmp / "marketplace"
        state_port = hc.free_port()
        r = run_hub(install_args(tmp, cfg, state=state_file, market=market,
                                 port=state_port,
                                 claude_cli=claude_cli, sessions_dir=sessions_dir))
        assert r.code == 0, r.stderr + r.stdout
        data = r.parsed["data"]
        install_path = Path(data["install_path"])
        assert data["scope"] == "user" and data["template_version"] == "0.3.0"
        state = json.loads(state_file.read_text())
        assert state["protocol"] == 2 and state["instance_id"]
        assert_private_tree(market, "marketplace")
        assert_private_tree(install_path, "installed copy")
        assert (os.stat(state_file).st_mode & 0o077) == 0
        assert (os.stat(state_file.parent).st_mode & 0o077) == 0
        # No extra manual plugin directory created by user-scope install.
        assert not (tmp / "claude-receiver-plugin").exists()
        # Rendered copy contains URL/bootstrap, never control token/placeholders.
        js = (install_path / "hooks" / "receiver.js").read_text()
        assert "__S2T_HUB_URL__" not in js and "__S2T_BOOTSTRAP_TOKEN__" not in js
        assert state["url"] in js and state["bootstrap_token"] in js
        assert state["control_token"] not in js
        # Plugin is user-scope enabled and unrelated settings preserved.
        st, list_data, _ = hc.http_request(0, "GET", "/") if False else (0, None, None)
        listing = subprocess.run([claude_cli, "plugin", "list", "--json"],
                                 env={**os.environ, "CLAUDE_CONFIG_DIR": str(cfg)},
                                 capture_output=True, text=True, timeout=60)
        items = json.loads(listing.stdout)
        mine = [x for x in items if isinstance(x, dict) and x.get("id") == "s2t-claude-receiver@s2t-local"]
        assert len(mine) == 1 and mine[0]["enabled"] is True and mine[0]["scope"] == "user"
        cfg_settings = json.loads(settings_path.read_text())
        assert cfg_settings["enabledPlugins"].get("unrelated-plugin@other-marketplace") is True
        assert cfg_settings.get("customUnrelatedSetting") == {"keep": True}
        assert cfg_settings["enabledPlugins"].get("s2t-claude-receiver@s2t-local") is True
        assert notes.read_text() == "keep me\n"
        # Existing manual config preservation: create an owned manual plugin copy/state
        # before repeat install/update; tokens must stay and manual dir remains owned.
        manual_state = tmp / "manual-state.json"
        manual_state.write_text(state_file.read_text())
        os.chmod(manual_state, 0o600)
        manual_dir = tmp / "claude-receiver-plugin"
        setup_proc = run_hub(["setup", "--state-file", str(manual_state),
                              "--plugin-dir", str(manual_dir), "--port", str(state["port"]),
                              "--claude-sessions-dir", str(sessions_dir)])
        assert setup_proc.code == 0, setup_proc.stderr
        manual_before = {p.relative_to(manual_dir): p.read_bytes()
                         for p in manual_dir.rglob("*") if p.is_file()}
        # Repeat install / update is idempotent and preserves tokens/settings/manual copy.
        for sub in ("install", "update"):
            args = install_args(tmp, cfg, state=state_file, market=market,
                                port=state["port"],
                                claude_cli=claude_cli, sessions_dir=sessions_dir)
            args[0] = sub
            r2 = run_hub(args)
            assert r2.code == 0, f"{sub} failed: {r2.stderr}"
            assert json.loads(state_file.read_text())["control_token"] == state["control_token"]
            assert json.loads(state_file.read_text())["bootstrap_token"] == state["bootstrap_token"]
        assert json.loads(settings_path.read_text())["enabledPlugins"].get(
            "unrelated-plugin@other-marketplace") is True
        for rel, content in manual_before.items():
            assert (manual_dir / rel).read_bytes() == content, "manual plugin copy was modified by install/update"

        # Rotation: stops a verified managed hub, invalidates old tokens on new hub,
        # refreshes installed copy and owned manual copy.
        old_bootstrap = state["bootstrap_token"]
        old_control = state["control_token"]
        old_hub = start_hub(state_file, state)
        rot_args = install_args(tmp, cfg, state=state_file, market=market,
                                port=state["port"],
                                claude_cli=claude_cli, sessions_dir=sessions_dir)
        rot_args[0] = "rotate"
        r3 = run_hub(rot_args)
        try:
            old_hub.wait(timeout=5)
        except subprocess.TimeoutExpired:
            old_hub.kill()
            raise AssertionError("rotate did not stop verified managed hub")
        assert r3.code == 0, r3.stderr
        new_state = json.loads(state_file.read_text())
        assert new_state["bootstrap_token"] != old_bootstrap
        assert new_state["control_token"] != old_control
        new_js = (install_path / "hooks" / "receiver.js").read_text()
        assert new_state["bootstrap_token"] in new_js and old_bootstrap not in new_js
        manual_js = (manual_dir / "hooks" / "receiver.js").read_text()
        assert new_state["bootstrap_token"] in manual_js and old_bootstrap not in manual_js
        hub = start_hub(state_file, new_state)
        try:
            st, data = hc.signed_request(new_state["port"], "/status", {}, "control", old_control)
            assert st == 401 and data["error"] == "control_auth_failed", (st, data)
            st, data = hc.signed_request(new_state["port"], "/status", {}, "control", new_state["control_token"])
            assert st == 200 and data["ok"] is True
            st, data = hc.signed_request(new_state["port"], "/register", {}, "bootstrap", old_bootstrap)
            assert st == 401 and data["error"] == "bootstrap_auth_failed", (st, data)
            # New bootstrap accepted past auth (identity unavailable for a non-session process).
            st, data = hc.signed_request(new_state["port"], "/register", {}, "bootstrap", new_state["bootstrap_token"])
            assert st != 401, (st, data)
        finally:
            stop_hub(new_state, hub)

        # Uninstall removes only our plugin/marketplace; preserves unrelated settings & state/manual.
        un_args = [
            "uninstall", "--state-file", str(state_file), "--marketplace-dir", str(market),
            "--claude-config-dir", str(cfg), "--claude-cli", claude_cli, "--json",
        ]
        r4 = run_hub(un_args)
        assert r4.code == 0, r4.stderr
        assert not market.exists(), "owned marketplace dir should be removed"
        cfg_settings = json.loads(settings_path.read_text())
        assert cfg_settings["enabledPlugins"].get("unrelated-plugin@other-marketplace") is True
        assert cfg_settings.get("customUnrelatedSetting") == {"keep": True}
        assert "s2t-claude-receiver@s2t-local" not in cfg_settings.get("enabledPlugins", {})
        assert state_file.exists(), "uninstall keeps state unless --purge-state"
        assert manual_dir.exists() and notes.read_text() == "keep me\n"
        listing = subprocess.run([claude_cli, "plugin", "list", "--json"],
                                 env={**os.environ, "CLAUDE_CONFIG_DIR": str(cfg)},
                                 capture_output=True, text=True, timeout=60)
        items = json.loads(listing.stdout)
        assert not any(isinstance(x, dict) and x.get("id") == "s2t-claude-receiver@s2t-local" for x in items)

        # Cancellation and policy restriction: fail cleanly, rollback our marketplace, preserve unrelated.
        for mode, expected in (("cancel", "cancelled by user"),
                               ("policy", "blocked by managed policy")):
            tmp2 = Path(tempfile.mkdtemp(prefix=f"s2t-install-{mode}-"))
            cfg2 = tmp2 / "cfg"
            (cfg2 / "sessions").mkdir(parents=True)
            os.chmod(cfg2, 0o700)
            settings2 = cfg2 / "settings.json"
            settings2.write_text(json.dumps({
                "theme": "dark",
                "enabledPlugins": {"unrelated-plugin@other-marketplace": True},
            }))
            fake = tmp2 / "fake-claude"
            fake.write_text(
                "#!/bin/sh\n"
                "MODE=\"$S2T_FAKE_CLAUDE_MODE\"\n"
                "case \"$*\" in\n"
                "  *'plugin install'*) echo \"{\\\"outcome\\\":\\\"error\\\",\\\"message\\\":\\\"cancelled by user\\\"}\"; exit 1;;\n"
                "  *'marketplace add'*)\n"
                "    if [ \"$MODE\" = policy ]; then echo \"blocked by managed policy\" >&2; exit 1; fi;;\n"
                "esac\n"
                "exec \"$REAL_CLAUDE\" \"$@\"\n"
            )
            os.chmod(fake, 0o700)
            env = {**os.environ, "S2T_FAKE_CLAUDE_MODE": mode, "REAL_CLAUDE": claude_cli}
            r5 = run_hub(install_args(tmp2, cfg2, market=tmp2 / "market",
                                      port=hc.free_port(),
                                      claude_cli=str(fake),
                                      sessions_dir=cfg2 / "sessions"),
                         env=env)
            assert r5.code != 0, f"{mode} unexpectedly succeeded"
            if mode == "cancel":
                assert "plugin_install_failed" in r5.stderr, r5.stderr
            else:
                assert "marketplace_add_failed" in r5.stderr and expected in r5.stderr, r5.stderr
            # Our marketplace declaration rolled back / not left behind.
            settings_after = json.loads(settings2.read_text())
            assert settings_after["enabledPlugins"].get("unrelated-plugin@other-marketplace") is True
            assert "s2t-claude-receiver@s2t-local" not in settings_after.get("enabledPlugins", {})
            mlist = subprocess.run([claude_cli, "plugin", "marketplace", "list", "--json"],
                                   env={**os.environ, "CLAUDE_CONFIG_DIR": str(cfg2)},
                                   capture_output=True, text=True, timeout=60)
            assert "s2t-local" not in (mlist.stdout or ""), "failed install left marketplace behind"
            shutil.rmtree(tmp2, ignore_errors=True)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# ---------- real Claude Code interactive verification ----------
TMUX_KEYS = {"trust": ["Down", "Enter"], "apikey": ["Up", "Enter"], "confirm": ["Enter"]}


def tmux_capture(sock: Path, session: str) -> str:
    return subprocess.run([TMUX, "-S", str(sock), "capture-pane", "-p", "-t", session],
                          capture_output=True, text=True).stdout


def tmux_keys(sock: Path, session: str, *keys: str) -> None:
    subprocess.run([TMUX, "-S", str(sock), "send-keys", "-t", session, *keys],
                   capture_output=True, text=True)


def tmux_alive(sock: Path, session: str) -> bool:
    return subprocess.run([TMUX, "-S", str(sock), "has-session", "-t", session],
                          capture_output=True).returncode == 0


def write_run_script(path: Path, work: Path, env_base: dict, *, surface: str | None,
                     workspace: str | None, claude_bin: str, extra_args: list[str]) -> None:
    lines = ["#!/bin/sh"]
    # Drop nested Claude Code / cmux session markers inherited from the parent shell.
    unset_keys = [k for k in env_base if k.startswith(("CLAUDE_CODE_", "CMUX_"))]
    unset_keys += ["CLAUDECODE", "CLAUDE_PID"]
    lines.append("unset " + " ".join(shlex.quote(k) for k in sorted(set(unset_keys))) + " 2>/dev/null || true")
    lines.append("cd " + shlex.quote(str(work)))
    filtered = {
        k: v for k, v in env_base.items()
        if not k.startswith(("CLAUDE_CODE_", "CMUX_")) and k not in ("CLAUDECODE", "CLAUDE_PID")
    }
    if surface:
        filtered["CMUX_SURFACE_ID"] = surface
    if workspace:
        filtered["CMUX_WORKSPACE_ID"] = workspace
    for k, v in filtered.items():
        lines.append("export " + k + "=" + shlex.quote(v))
    lines.append("exec " + shlex.quote(claude_bin) + " " + " ".join(shlex.quote(a) for a in extra_args))
    path.write_text("\n".join(lines) + "\n")
    os.chmod(path, 0o700)


class RealClaude:
    def __init__(self, tmp: Path, cfg: Path, sock: Path, claude_bin: str, hub_port: int, state: dict):
        self.tmp = tmp
        self.cfg = cfg
        self.sock = sock
        self.claude_bin = claude_bin
        self.hub_port = hub_port
        self.state = state
        self.sessions: dict[str, str] = {}

    def prepare_config(self, works: list[Path]) -> None:
        self.cfg.mkdir(mode=0o700, parents=True, exist_ok=True)
        (self.cfg / "sessions").mkdir(mode=0o700, exist_ok=True)
        projects = {
            str(w.resolve()): {
                "hasTrustDialogAccepted": True,
                "hasCompletedProjectOnboarding": True,
                "allowedTools": [],
            } for w in works
        }
        cj = self.cfg / ".claude.json"
        data = {
            "hasCompletedOnboarding": True,
            "lastOnboardingVersion": "2.1.352",
            "numStartups": 50,
            "theme": "dark",
            "hasSeenTasksHint": True,
            "autoUpdates": False,
            "projects": projects,
        }
        cj.write_text(json.dumps(data))
        os.chmod(cj, 0o600)

    def registry_files(self) -> set[str]:
        sess = self.cfg / "sessions"
        if not sess.exists():
            return set()
        return {p.name for p in sess.glob("*.json")}

    def launch(self, name: str, work: Path, *, surface: str | None, workspace: str | None,
               extra_args: list[str] | None = None, cfg: Path | None = None) -> None:
        work.mkdir(parents=True, exist_ok=True)
        run = self.tmp / f"run-{name}.sh"
        env = dict(os.environ)
        env["CLAUDE_CONFIG_DIR"] = str(cfg or self.cfg)
        write_run_script(run, work, env, surface=surface, workspace=workspace,
                         claude_bin=self.claude_bin, extra_args=extra_args or [])
        subprocess.run([TMUX, "-S", str(self.sock), "new-session", "-d", "-s", name,
                        "-x", "140", "-y", "40", str(run)], check=True)
        self.sessions[name] = surface or ""

    def advance(self, name: str, deadline: float, done) -> bool:
        """Advance onboarding/API-key dialogs until done() is true or deadline."""
        last_keys = None
        while time.monotonic() < deadline:
            if done():
                return True
            if not tmux_alive(self.sock, name):
                return False
            out = tmux_capture(self.sock, name)
            low = out.lower()
            keys = None
            if "trust this folder" in low or "quick safety check" in low:
                keys = TMUX_KEYS["trust"]
            elif "custom api key" in low or "do you want to use this api key" in low:
                keys = TMUX_KEYS["apikey"]
            elif "enter to confirm" in low and ("onboarding" in low or "theme" in low or "choose" in low):
                keys = TMUX_KEYS["confirm"]
            if keys and keys != last_keys:
                tmux_keys(self.sock, name, *keys)
                last_keys = keys
                time.sleep(0.6)
            else:
                time.sleep(0.5)
        return done()

    def step_dialogs(self, name: str, deadline: float, hub_sessions_fn=None,
                     expect_surface: str | None = None) -> bool:
        """Advance onboarding/API-key dialogs until session registers or deadline."""
        def done():
            if not (hub_sessions_fn and expect_surface):
                return False
            return any(s.get("surface_id") == expect_surface and s.get("live") is True
                       for s in hub_sessions_fn())
        return self.advance(name, deadline, done)

    def stop(self) -> None:
        for name in list(self.sessions):
            if tmux_alive(self.sock, name):
                try:
                    tmux_keys(self.sock, name, "/exit")
                    time.sleep(0.1)
                    tmux_keys(self.sock, name, "Enter")
                except Exception:
                    pass
        time.sleep(0.4)
        for name in list(self.sessions):
            if tmux_alive(self.sock, name):
                try:
                    subprocess.run([TMUX, "-S", str(self.sock), "kill-session", "-t", name],
                                   capture_output=True)
                except Exception:
                    pass
        try:
            subprocess.run([TMUX, "-S", str(self.sock), "kill-server"], capture_output=True)
        except Exception:
            pass


def hub_sessions(hub_state: dict) -> list[dict]:
    st, data = hc.signed_request(hub_state["port"], "/status", {}, "control",
                                 hub_state["control_token"], timeout=2.0)
    if st != 200 or not data:
        return []
    return data.get("sessions") or []


def test_real_hook(claude_cli: str) -> None:
    if not Path(TMUX).exists():
        print("SKIP real Claude hook test: tmux not installed")
        return
    if not (os.environ.get("ANTHROPIC_BASE_URL") and os.environ.get("ANTHROPIC_API_KEY")):
        print("SKIP real Claude hook test: ANTHROPIC_BASE_URL/ANTHROPIC_API_KEY not set")
        return
    tmp = Path(tempfile.mkdtemp(prefix="s2t-real-hook-"))
    os.chmod(tmp, 0o700)
    cfg = tmp / "cfg"
    cfg.mkdir(mode=0o700)
    sock = tmp / "tmux.sock"
    rc = None
    hub_proc = None
    try:
        works = {name: tmp / name for name in ("unloaded", "recover", "proj-a", "proj-b", "noncmux")}
        for w in works.values():
            w.mkdir(mode=0o700)
        rc = RealClaude(tmp, cfg, sock, claude_cli, 0, {})
        rc.prepare_config(list(works.values()))

        # 1) One-time user-scope install.
        state_file = tmp / "state.json"
        market = tmp / "marketplace"
        r = run_hub(install_args(tmp, cfg, state=state_file, market=market,
                                 port=hc.free_port(),
                                 claude_cli=claude_cli, sessions_dir=cfg / "sessions"))
        assert r.code == 0, r.stderr + r.stdout
        state = json.loads(state_file.read_text())

        # 2) Launch a fresh session before hub exists: plugin must back off then auto-register.
        recover_surface = "recover-surface-1"
        rc.launch("recover", works["recover"], surface=recover_surface, workspace="recover-ws")
        time.sleep(2.0)
        hub_proc = start_hub(state_file, state)
        assert rc.step_dialogs("recover", time.monotonic() + 18, lambda: hub_sessions(state),
                               recover_surface), "recover session did not register after hub start"

        # 3) Ordinary `claude` launch in two projects (user-scope plugin) both register.
        surfaces = {"a": "project-a-surface", "b": "project-b-surface"}
        rc.launch("a", works["proj-a"], surface=surfaces["a"], workspace="ws-a")
        assert rc.step_dialogs("a", time.monotonic() + 18, lambda: hub_sessions(state),
                               surfaces["a"]), "project A session did not register"
        rc.launch("b", works["proj-b"], surface=surfaces["b"], workspace="ws-b")
        assert rc.step_dialogs("b", time.monotonic() + 18, lambda: hub_sessions(state),
                               surfaces["b"]), "project B session did not register"
        sessions = hub_sessions(state)
        live_surfaces = {s.get("surface_id") for s in sessions if s.get("live")}
        assert recover_surface in live_surfaces and surfaces["a"] in live_surfaces and surfaces["b"] in live_surfaces

        # 4) Existing session without loaded plugin (separate isolated config, shared sessions
        # directory): production discovery sees it, but receiver readiness reports unregistered.
        cfg_noplug = tmp / "cfg-noplug"
        cfg_noplug.mkdir(mode=0o700)
        (cfg_noplug / "sessions").symlink_to(cfg / "sessions", target_is_directory=True)
        (cfg_noplug / ".claude.json").write_text(json.dumps({
            "hasCompletedOnboarding": True, "lastOnboardingVersion": "2.1.352",
            "numStartups": 50, "theme": "dark", "hasSeenTasksHint": True, "autoUpdates": False,
            "projects": {str(works["unloaded"].resolve()): {
                "hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True,
                "allowedTools": [],
            }},
        }))
        os.chmod(cfg_noplug / ".claude.json", 0o600)
        unloaded_surface = "unloaded-surface-no-plugin"
        unloaded_before = rc.registry_files()
        rc.launch("unloaded", works["unloaded"], surface=unloaded_surface, workspace="unloaded-ws",
                  cfg=cfg_noplug)
        assert rc.advance("unloaded", time.monotonic() + 18,
                          lambda: bool(rc.registry_files() - unloaded_before)), \
            "unloaded Claude session registry did not appear"
        time.sleep(1.5)
        assert all(s.get("surface_id") != unloaded_surface for s in hub_sessions(state)), \
            "session without loaded plugin unexpectedly registered"

        # 5) Production Lua discovery/readiness reports the unloaded session as
        # unregistered with a next step without starting a service.
        diag_script = tmp / "diag.lua"
        diag_script.write_text(f"""
vim.opt.runtimepath:prepend({json.dumps(str(ROOT))})
local support = dofile("tests/support.lua")
support.configure({{ output = {{ cmux = {{ enabled = true, dispatch_timeout_ms = 2000, claude_receiver = {{ state_file = {json.dumps(str(state_file))} }} }} }} }})
local claude = require("s2t.output.claude")
local manager = require("s2t.output.receiver_manager")
local sessions = claude.discover_sessions({{ sessions_dir = {json.dumps(str(cfg / "sessions"))} }}).sessions
local target = nil
for _, s in ipairs(sessions) do
  if s.surface_id == "unloaded-surface-no-plugin" then
    target = {{ session_id = s.session_id, surface_id = s.surface_id, workspace_id = s.workspace_id, visible = true }}
  end
end
assert(target, "unloaded session not discovered by production Lua discovery")
local done = false
manager.inspect({{ with_status = true }}, function(info)
  local r = manager.readiness_for_target(info, target)
  print("READINESS " .. vim.json.encode({{ status = r.status, reason = r.reason, next_step = r.next_step }}))
  done = true
end)
assert(vim.wait(5000, function() return done end, 20), "inspect timeout")
vim.cmd("quitall!")
""")
        diag = subprocess.run([
            "nvim", "--headless", "-u", "tests/minimal_init.lua", "-l", str(diag_script),
        ], cwd=str(ROOT), capture_output=True, text=True, timeout=15)
        readiness_line = [l for l in diag.stdout.splitlines() if l.startswith("READINESS ")]
        assert readiness_line, diag.stdout + diag.stderr
        readiness = json.loads(readiness_line[0][len("READINESS "):])
        assert readiness["status"] == "unregistered" and readiness["next_step"], readiness

        # 6) Fill draft into project A through the hub (no model submission).
        target_a = next(s for s in sessions if s.get("surface_id") == surfaces["a"])
        text = f"S2T-USER-INSTALL-{secrets.token_hex(3)}-DRAFT"
        rid = secrets.token_hex(8)
        st, reply = hc.signed_request(state_file and state["port"], "/request", {
            "request_id": rid, "target_version": 1, "action": "fill", "text": text,
            "target": {"session_id": target_a["session_id"], "surface_id": target_a["surface_id"],
                       "workspace_id": target_a["workspace_id"]},
            "timeout_ms": 4000,
        }, "control", state["control_token"], timeout=8.0)
        assert st == 200 and reply["ok"] is True and reply["status"] == "filled", reply
        time.sleep(0.4)
        pane_a = tmux_capture(sock, "a")
        assert text in pane_a, f"draft not visible in TUI pane:\n{pane_a[-1500:]}"

        # 7) Non-cmux real session: hub rejects not_in_cmux; session must not register.
        nc_before = rc.registry_files()
        rc.launch("noncmux", works["noncmux"], surface=None, workspace=None)
        assert rc.advance("noncmux", time.monotonic() + 18,
                          lambda: bool(rc.registry_files() - nc_before)), \
            "non-cmux Claude session registry did not appear"
        time.sleep(2.0)
        assert all(s.get("surface_id") != "" and s.get("name") != "noncmux" for s in hub_sessions(state))
        # No session record should have the non-cmux process: count known surfaces only.
        assert all(s.get("surface_id") in {recover_surface, surfaces["a"], surfaces["b"]}
                   for s in hub_sessions(state)), "non-cmux session registered unexpectedly"
    finally:
        if rc:
            rc.stop()
        if hub_proc and 'state' in locals():
            stop_hub(state, hub_proc)
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-real", action="store_true")
    parser.add_argument("--real-only", action="store_true")
    args = parser.parse_args(argv)
    claude_cli = real_claude_bin()
    if not claude_cli:
        if not args.skip_real:
            print("SKIP claude install tests: claude CLI not found")
        return 0
    failed = False
    if not args.real_only:
        try:
            test_install_contract(claude_cli)
            print("PASS claude install contract (CLI-only)")
        except Exception as exc:
            failed = True
            import traceback
            traceback.print_exc()
            print(f"FAIL claude install contract: {exc}")
    if not args.skip_real:
        try:
            test_real_hook(claude_cli)
            print("PASS claude install real hook e2e")
        except Exception as exc:
            failed = True
            import traceback
            traceback.print_exc()
            print(f"FAIL claude install real hook e2e: {exc}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
