#!/usr/bin/env python3
"""Integration tests for scripts/s2t-remote.py against an isolated HOME with a
real Python receiver hub and a real tmux server/pane on this machine.

This is a localhost precheck for the helper protocol (length limits, op
whitelist, host instance/request correlation, verify-before-deliver and hub
autostart). Real cross-host OpenSSH acceptance is performed separately.
"""
from __future__ import annotations

import copy
import hashlib
import hmac
import http.server
import json
import os
import secrets
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
HUB_SCRIPT = ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"
HELPER = ROOT / "scripts" / "s2t-remote.py"
sys.path.insert(0, str(ROOT / "tests" / "integration"))
import hub_contract as hc  # noqa: E402


def read_json_line(proc, timeout: float = 8.0) -> tuple[dict | None, bytes]:
    ready, _, _ = select.select([proc.stdout], [], [], timeout)
    if not ready:
        raise AssertionError("timed out reading helper frame")
    raw = proc.stdout.readline()
    if not raw:
        return None, b""
    obj = None
    try:
        obj = json.loads(raw.decode("utf-8"))
    except Exception:
        pass
    return obj, raw


def send_frame(proc, obj: dict) -> None:
    proc.stdin.write((json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8"))
    proc.stdin.flush()


def spawn_helper(env: dict, extra_args: list[str] | None = None) -> subprocess.Popen:
    return subprocess.Popen(
        [sys.executable, str(HELPER)] + (extra_args or ["serve"]),
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=env, bufsize=0,
    )


def stop_proc(proc: subprocess.Popen | None) -> None:
    if proc is None:
        return
    if proc.poll() is None:
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
                proc.wait(timeout=2)
            except Exception:
                pass
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        try:
            if stream:
                stream.close()
        except Exception:
            pass


def helper_env(home: Path, sessions_dir: Path, tmux_bin: str) -> dict:
    env = dict(os.environ)
    env["HOME"] = str(home)
    for key in ("XDG_DATA_HOME", "S2T_REMOTE_DATA_DIR", "S2T_REMOTE_STATE_FILE", "S2T_REMOTE_HUB_SCRIPT",
                "S2T_REMOTE_HUB_BIN", "S2T_REMOTE_TMUX_SOCKET"):
        env.pop(key, None)
    env["S2T_TMUX_BIN"] = tmux_bin
    env["S2T_CLAUDE_SESSIONS_DIR"] = str(sessions_dir)
    return env


def test_protocol_edges(tmp: Path) -> None:
    empty_home = tmp / "empty-home"
    empty_home.mkdir(mode=0o700)
    tmux_bin = hc.find_tmux_binary()
    env = helper_env(empty_home, empty_home / "sessions", tmux_bin or "tmux")
    # Unsupported operation is rejected by the op whitelist.
    proc = spawn_helper(env)
    send_frame(proc, {"op": "install", "rid": "x"})
    reply, _ = read_json_line(proc)
    assert reply and reply.get("ok") is False and reply.get("code") == "unsupported_op", reply
    proc.wait(timeout=3)
    assert proc.returncode == 2, proc.returncode
    stop_proc(proc)
    # Oversized frame rejected.
    proc = spawn_helper(env)
    proc.stdin.write(b'{"op":"list","rid":"x","pad":"' + b"a" * 70000 + b'"}\n')
    proc.stdin.flush()
    reply, _ = read_json_line(proc)
    assert reply and reply.get("code") == "frame_too_large", reply
    proc.wait(timeout=3)
    assert proc.returncode == 2, proc.returncode
    stop_proc(proc)
    # Invalid JSON rejected.
    proc = spawn_helper(env)
    proc.stdin.write(b"not json at all\n")
    proc.stdin.flush()
    reply, _ = read_json_line(proc)
    assert reply and reply.get("code") == "invalid_json", reply
    proc.wait(timeout=3)
    stop_proc(proc)
    # Read-only diagnose with no state creates nothing and contains no secrets.
    diag = subprocess.run([sys.executable, str(HELPER), "diagnose"], env=env,
                          capture_output=True, text=True, timeout=5)
    assert diag.returncode == 0, diag.stderr
    data = json.loads(diag.stdout)
    assert data["ok"] is True
    assert data["installed"]["hub_state"] is False
    assert data["helper_version"] == "1.1.0"
    assert data["helper_capabilities"] == ["ssh_tty_v1", "read_only_status_v1"]
    assert not (empty_home / ".local" / "share" / "nvim" / "s2t" / "claude-receiver.json").exists()
    # Version CLI advertises helper capabilities/version without dropping old keys.
    ver = subprocess.run([sys.executable, str(HELPER), "version"], env=env,
                         capture_output=True, text=True, timeout=5)
    assert ver.returncode == 0
    vdata = json.loads(ver.stdout)
    assert vdata["ok"] is True and vdata["protocol"] == 1 and vdata["service"] == "s2t-remote-helper"
    assert vdata["helper_version"] == "1.1.0"
    assert "ssh_tty_v1" in vdata["capabilities"] and "read_only_status_v1" in vdata["capabilities"]
    assert vdata["helper_capabilities"] == ["ssh_tty_v1", "read_only_status_v1"]


def test_real_helper_flow(tmp: Path) -> None:
    tmux_bin = hc.find_tmux_binary()
    if not tmux_bin:
        print("SKIP remote helper real flow (tmux not installed)")
        return
    home = tmp / "home"
    home.mkdir(mode=0o700)
    sessions_dir = home / ".claude" / "sessions"
    sessions_dir.mkdir(parents=True, mode=0o700)
    data = home / ".local" / "share" / "nvim" / "s2t"
    data.mkdir(parents=True, mode=0o700)
    port = hc.free_port()
    state_file = data / "claude-receiver.json"
    proc = subprocess.run([
        sys.executable, str(HUB_SCRIPT), "setup",
        "--state-file", str(state_file),
        "--plugin-dir", str(home / "plugin"),
        "--port", str(port),
        "--claude-sessions-dir", str(sessions_dir),
        "--skip-plugin",
    ], capture_output=True, text=True, timeout=15)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    state = hc.read_json(state_file)
    assert state and state.get("control_token") and state.get("bootstrap_token")
    env = helper_env(home, sessions_dir, tmux_bin)
    server = hc.TmuxServer(tmux_bin, prefix="s2t-helper-tmux-")
    helpers: list[subprocess.Popen] = []
    try:
        server.start()
        # First list autostarts an isolated same-user hub detached from helper.
        h1 = spawn_helper(env)
        helpers.append(h1)
        send_frame(h1, {"op": "list", "rid": "list-1", "protocol": 1})
        reply, raw = read_json_line(h1, timeout=10.0)
        assert reply and reply.get("ok") is True and reply.get("rid") == "list-1", reply
        assert reply.get("host"), reply
        assert reply.get("instance_id") == state["instance_id"], reply
        for secret in (state["control_token"], state["bootstrap_token"]):
            assert secret.encode() not in raw, "secret leaked in list response"
        h1.wait(timeout=3)
        assert h1.returncode == 0, h1.returncode
        stop_proc(h1)
        # Hub is now reachable with verified proof.
        health, err = None, None
        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline:
            cfg = SimpleNamespace(port=port)
            try:
                import http.client
                import hashlib
                import hmac as _hmac
                challenge = secrets.token_hex(8)
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=0.5)
                conn.request("GET", "/health?challenge=" + challenge)
                resp = conn.getresponse()
                health = json.loads(resp.read().decode())
                conn.close()
                expected = _hmac.new(state["control_token"].encode(),
                                     ("s2t-health-v2\n" + challenge).encode(),
                                     hashlib.sha256).hexdigest()
                assert health.get("instance_id") == state["instance_id"]
                assert health.get("proof") == expected
                break
            except Exception as exc:
                err = exc
                health = None
                time.sleep(0.1)
        assert health is not None, f"helper did not start verified hub: {err}"
        assert "tmux_v1" in (health.get("capabilities") or []), health
        # Spawn a real tmux pane with the fake Claude session reporting tmux location.
        fakehub = SimpleNamespace(
            tmp=tmp, url=state.get("url") or f"http://127.0.0.1:{port}",
            state={"bootstrap_token": state["bootstrap_token"],
                   "plugin_template_version": state.get("plugin_template_version", "0.5.0")},
            sessions_dir=sessions_dir,
        )
        agent = hc.TmuxAgent(fakehub, "remote-helper-session")
        server.start_command("agent", agent.argv)
        info = agent.info(timeout=8.0)
        session_box = {}

        def find_live():
            st, data = hc.signed_request(port, "/status", {}, "control",
                                         state["control_token"], timeout=2.0)
            if st != 200 or not data:
                return False
            for row in data.get("sessions", []):
                if row.get("session_id") == "remote-helper-session" and row.get("live") is True:
                    session_box["row"] = row
                    return True
            return False
        hc.wait_until(find_live, 6.0, msg="fake tmux session live")
        session_row = session_box["row"]
        target = {
            "session_id": "remote-helper-session",
            "agent": "claude",
            "generation": session_row["generation"],
            "location": session_row["location"],
            "source": "ssh",
        }
        # Verify ready -> deliver on the same stdio channel.
        h2 = spawn_helper(env)
        helpers.append(h2)
        send_frame(h2, {"op": "verify", "rid": "rid-1", "protocol": 1, "target": target})
        ready, raw = read_json_line(h2, timeout=8.0)
        assert ready and ready.get("ok") is True and ready.get("rid") == "rid-1", ready
        assert ready.get("ready") is True, ready
        assert ready.get("host"), ready
        assert ready.get("instance_id") == state["instance_id"], ready
        token = ready.get("auth_token")
        assert isinstance(token, str) and len(token) >= 16
        binding = ready.get("binding") or {}
        assert binding.get("session_id") == "remote-helper-session"
        assert binding.get("location", {}).get("pane_id") == session_row["location"]["pane_id"]
        assert "fill" in (binding.get("actions") or [])
        for secret in (state["control_token"], state["bootstrap_token"], info["session_secret"]):
            assert secret.encode() not in raw, "secret leaked in verify response"
        assert b"hello remote" not in raw
        send_frame(h2, {
            "op": "deliver", "rid": "rid-1", "auth_token": token,
            "request_id": "rid-1", "target_version": 1, "action": "fill",
            "text": "hello remote helper", "timeout_ms": 3000,
        })
        reply, raw2 = read_json_line(h2, timeout=10.0)
        assert reply and reply.get("ok") is True and reply.get("rid") == "rid-1", reply
        assert reply.get("request_id") == "rid-1", reply
        assert reply.get("host"), reply
        assert reply.get("instance_id") == state["instance_id"], reply
        receipt = reply.get("receipt") or {}
        assert receipt.get("ok") is True and receipt.get("status") == "filled", receipt
        assert receipt.get("request_id") == "rid-1" and receipt.get("action") == "fill", receipt
        for secret in (state["control_token"], state["bootstrap_token"], info["session_secret"]):
            assert secret.encode() not in raw2, "secret leaked in deliver response"
        assert b"hello remote helper" not in raw2, "prompt text echoed back"
        h2.wait(timeout=3)
        assert h2.returncode == 0
        stop_proc(h2)
        hc.wait_until(lambda: len(agent.delivered()) >= 1, 4.0, msg="delivered event")
        delivered = agent.delivered()
        assert len(delivered) == 1 and delivered[0]["text"] == "hello remote helper", delivered
        # Verify then close the channel without deliver: zero delivery.
        h3 = spawn_helper(env)
        helpers.append(h3)
        send_frame(h3, {"op": "verify", "rid": "rid-2", "protocol": 1, "target": target})
        ready3, _ = read_json_line(h3, timeout=8.0)
        assert ready3 and ready3.get("ready") is True, ready3
        h3.stdin.close()
        h3.wait(timeout=5)
        assert h3.returncode == 0
        stop_proc(h3)
        time.sleep(0.3)
        assert len(agent.delivered()) == 1, "verify without deliver must not deliver body"
        # Invalid channel authorization is rejected before hub delivery.
        h4 = spawn_helper(env)
        helpers.append(h4)
        send_frame(h4, {"op": "verify", "rid": "rid-3", "protocol": 1, "target": target})
        ready4, _ = read_json_line(h4, timeout=8.0)
        assert ready4 and ready4.get("ready") is True
        send_frame(h4, {
            "op": "deliver", "rid": "rid-3", "auth_token": "wrong-token",
            "request_id": "rid-3", "target_version": 1, "action": "fill",
            "text": "must not deliver", "timeout_ms": 1500,
        })
        bad_reply, _ = read_json_line(h4, timeout=8.0)
        assert bad_reply and bad_reply.get("ok") is False and bad_reply.get("code") == "authorization_invalid", bad_reply
        h4.wait(timeout=3)
        stop_proc(h4)
        time.sleep(0.3)
        assert len(agent.delivered()) == 1, "invalid token must not deliver"
        # Stale target location is rejected ready=false without touching sessions.
        h5 = spawn_helper(env)
        helpers.append(h5)
        stale = dict(target)
        stale["location"] = {**target["location"], "pane_id": "%9999"}
        send_frame(h5, {"op": "verify", "rid": "rid-4", "protocol": 1, "target": stale})
        stale_reply, _ = read_json_line(h5, timeout=8.0)
        assert stale_reply and stale_reply.get("ok") is True and stale_reply.get("ready") is False, stale_reply
        assert stale_reply.get("code") in ("target_missing", "target_unavailable"), stale_reply
        h5.wait(timeout=3)
        stop_proc(h5)
        # Diagnose report is read-only and secret-free.
        diag = subprocess.run([sys.executable, str(HELPER), "diagnose"], env=env,
                              capture_output=True, text=True, timeout=5)
        assert diag.returncode == 0, diag.stderr
        assert state["control_token"] not in diag.stdout
        assert state["bootstrap_token"] not in diag.stdout
        ddata = json.loads(diag.stdout)
        assert ddata["installed"]["hub_state"] is True
        assert ddata["system"]["tmux"]
    finally:
        for h in helpers:
            stop_proc(h)
        try:
            hc.signed_request(port, "/control/shutdown", {"drain_ms": 80}, "control",
                              state["control_token"], timeout=2.0)
        except Exception:
            pass
        try:
            server.cleanup()
        except Exception:
            pass
        time.sleep(0.3)



def _fake_go_script(template: str, extension: str, bad_template: str | None = None) -> str:
    shown_template = bad_template or template
    return f'''#!/usr/bin/env python3
import json, os, secrets, sys, tempfile
args = sys.argv[1:]
if args and args[0] == "version":
    print(json.dumps({{"ok": True, "backend": "go", "protocol": 2, "version": "2.2.0",
                       "template_version": "{shown_template}", "agent_extension_version": "{extension}"}}))
    raise SystemExit(0)
if not args or args[0] != "setup-agent":
    raise SystemExit(2)
opts = {{}}
i = 1
while i < len(args):
    key = args[i]
    if key.startswith("--"):
        name = key[2:]
        if name in ("ensure", "remove", "json"):
            opts[name] = True
            i += 1
        else:
            opts[name] = args[i + 1]
            i += 2
    else:
        i += 1
state_path = opts["state-file"]
agent = opts["agent"]
state = json.loads(open(state_path, encoding="utf-8").read())
secrets_map = state.get("agent_secrets") or {{}}
if opts.get("remove"):
    secrets_map.pop(agent, None)
    secret = ""
else:
    if opts.get("ensure") and secrets_map.get(agent):
        secret = secrets_map[agent]
    else:
        secret = "FAKE-" + agent + "-" + secrets.token_hex(8)
        secrets_map[agent] = secret
state["agent_secrets"] = secrets_map
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(state_path))
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write(json.dumps(state, indent=2) + "\\n")
os.chmod(tmp, 0o600)
os.replace(tmp, state_path)
reply = {{"ok": True, "agent": agent, "state_file": state_path,
         "configured": not opts.get("remove"), "removed": bool(opts.get("remove")),
         "url": state.get("url")}}
if secret:
    reply["secret"] = secret
print(json.dumps(reply))
'''


def _constants() -> dict:
    proc = subprocess.run([sys.executable, str(ROOT / "scripts" / "install-receiver-plugins.py"),
                           "--constants-json"], capture_output=True, text=True, timeout=10)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    return json.loads(proc.stdout.strip().splitlines()[-1])


def _lifecycle_env(home: Path, fake_claude: Path) -> dict:
    env = dict(os.environ)
    env["HOME"] = str(home)
    for key in ("XDG_DATA_HOME", "S2T_DATA_DIR", "S2T_REMOTE_DATA_DIR", "S2T_REMOTE_STATE_FILE",
                "S2T_REMOTE_TMUX_SOCKET", "CLAUDE_CONFIG_DIR"):
        env.pop(key, None)
    env["S2T_CLAUDE_CLI"] = str(fake_claude)
    tools_bin = fake_claude.parent / "fake-tools-bin"
    if tools_bin.is_dir():
        env["PATH"] = str(tools_bin) + os.pathsep + (env.get("PATH") or "")
    return env


def _build_package(tmp: Path, name: str, go_script: Path, goarch: str | None = None) -> tuple[Path, dict]:
    out = tmp / f"pkg-{name}"
    cmd = [sys.executable, str(HELPER), "package", "--out", str(out),
           "--go-binary", str(go_script), "--json"]
    if goarch:
        cmd += ["--goarch", goarch]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    result = json.loads(proc.stdout.strip().splitlines()[-1])
    assert result.get("ok") is True, result
    return out / "pkg", result


def _run_lifecycle(home: Path, fake_claude: Path, op: str, *, rid: str,
                   package_dir: Path | None = None, data_override: Path | None = None) -> dict:
    data = data_override or (home / ".local" / "share" / "nvim" / "s2t")
    cmd = [sys.executable, str(HELPER), "lifecycle", "--op", op, "--rid", rid,
           "--data-dir", str(data), "--json"]
    if package_dir is not None:
        cmd += ["--package-dir", str(package_dir)]
    proc = subprocess.run(cmd, env=_lifecycle_env(home, fake_claude),
                          capture_output=True, text=True, timeout=240)
    lines = [ln for ln in (proc.stdout or "").splitlines() if ln.strip()]
    assert lines, f"lifecycle {op} produced no output: rc={proc.returncode} err={proc.stderr}"
    result = json.loads(lines[-1])
    assert result.get("rid") == rid, result
    return result


def hashlib_hint(path: Path) -> str:
    import hashlib
    h = hashlib.sha256()
    with open(path, "rb") as f:
        h.update(f.read())
    return h.hexdigest()


def _tree_snapshot(root: Path) -> dict:
    out = {}
    if not root.exists():
        return out
    for p in sorted(root.rglob("*")):
        try:
            st = os.lstat(p)
        except OSError:
            continue
        rel = p.relative_to(root).as_posix()
        if p.is_file() and not p.is_symlink():
            out[rel] = (st.st_size, hashlib_hint(p))
        else:
            out[rel] = ("dir" if p.is_dir() else "other", st.st_mode & 0o777)
    return out


def test_lifecycle(tmp: Path) -> None:
    constants = _constants()
    template = constants["template_version"]
    extension = constants["extension_version"]
    fake_claude = tmp / "fake-claude"
    shutil.copyfile(ROOT / "tests" / "fixtures" / "fake_claude_cli.py", fake_claude)
    os.chmod(fake_claude, 0o700)
    tools_bin = tmp / "fake-tools-bin"
    tools_bin.mkdir(mode=0o700)
    for tool_name in ("pi", "omp"):
        script = tools_bin / tool_name
        script.write_text('#!/bin/sh\necho "1.4.2"\n', encoding="utf-8")
        os.chmod(script, 0o700)
    good_go = tmp / "fake-go-good"
    good_go.write_text(_fake_go_script(template, extension), encoding="utf-8")
    os.chmod(good_go, 0o700)
    pkg, pkg_info = _build_package(tmp, "good", good_go)
    manifest = json.loads((pkg / "manifest.json").read_text(encoding="utf-8"))
    assert manifest["template_version"] == template and manifest["extension_version"] == extension
    assert "scripts/s2t-remote.py" in manifest["files"]
    assert "scripts/install-receiver-plugins.py" in manifest["files"]
    assert "lua/s2t/output/claude_plugin/hooks/receiver.js" in manifest["files"]
    for ext_rel in ("receiver/extensions/shared.ts", "receiver/extensions/pi.ts",
                    "receiver/extensions/omp.ts"):
        assert ext_rel in manifest["files"], f"missing extension source {ext_rel}"
        assert (pkg / ext_rel).is_file(), ext_rel
    home = tmp / "life-home"
    home.mkdir(mode=0o700)
    data = home / ".local" / "share" / "nvim" / "s2t"
    before = _tree_snapshot(home)
    doc0 = _run_lifecycle(home, fake_claude, "doctor", rid="doc-0")
    assert doc0["ok"] is True and doc0["installed"]["installed"] is False, doc0
    assert doc0["system"]["platform"] and doc0["installed"]["hub_state_present"] is False, doc0
    assert _tree_snapshot(home) == before, "doctor must not modify remote home"
    inst = _run_lifecycle(home, fake_claude, "install", rid="install-1", package_dir=pkg)
    assert inst["ok"] is True and inst["installed"] is True, inst
    assert inst["package_digest"] == pkg_info["package_digest"], inst
    for rel, mode in (("bin/s2t-remote.py", 0o700), ("bin/s2t-receiver-hub", 0o700),
                      ("bin/claude_receiver_hub.py", 0o600)):
        path = data / rel
        assert path.is_file(), rel
        assert os.lstat(path).st_mode & 0o777 == mode, (rel, oct(os.lstat(path).st_mode))
    assert (data / "bin" / "claude_plugin" / "hooks" / "receiver.js").is_file()
    state_file = data / "claude-receiver.json"
    assert state_file.is_file() and os.lstat(state_file).st_mode & 0o777 == 0o600
    marker = json.loads((data / "remote-install" / ".s2t-install.json").read_text(encoding="utf-8"))
    assert marker["owned_by"] == "s2t-nvim-remote" and marker["package_digest"] == pkg_info["package_digest"]
    assert os.lstat(data / "remote-install" / ".s2t-install.json").st_mode & 0o777 == 0o600
    state1 = json.loads(state_file.read_text(encoding="utf-8"))
    assert state1.get("control_token") and state1.get("bootstrap_token")
    claude_plugins = json.loads((home / ".claude" / "plugins" / "fake-claude-state.json").read_text(encoding="utf-8"))
    assert claude_plugins.get("install_path") and Path(claude_plugins["install_path"]).is_dir()
    for agent in ("pi", "omp"):
        marker_file = home / f".{agent}" / "agent" / "extensions" / "s2t-receiver" / ".s2t-install.json"
        assert marker_file.is_file(), f"{agent} extension marker missing"
        m = json.loads(marker_file.read_text(encoding="utf-8"))
        assert m.get("owned_by") == "s2t-nvim" and m.get("agent") == agent, m
        assert m.get("template_version") == extension, m
        secret_val = (state1.get("agent_secrets") or {}).get(agent)
        assert isinstance(secret_val, str) and secret_val, f"{agent} secret not generated"
        assert secret_val not in marker_file.read_text(encoding="utf-8"), "secret leaked into marker"
    snap_after_install = _tree_snapshot(home)
    doc1 = _run_lifecycle(home, fake_claude, "doctor", rid="doc-1")
    assert doc1["ok"] is True and doc1["installed"]["installed"] is True, doc1
    inst_view = doc1["installed"]
    assert inst_view["files_private"] is True and inst_view["helper_present"] is True
    assert inst_view["hub_binary_present"] is True and inst_view["hub_state_present"] is True
    assert inst_view["claude_plugin"] is True, inst_view
    assert inst_view["pi_extension"] is True and inst_view["omp_extension"] is True, inst_view
    assert doc1["restart_required"] is False, doc1
    assert _tree_snapshot(home) == snap_after_install, "doctor must be read-only after install"
    # Helper diagnose (stdio op) reports extension markers read-only without secrets.
    home_data = home / ".local" / "share" / "nvim" / "s2t"
    diag_env = _lifecycle_env(home, fake_claude)
    diag_env["S2T_REMOTE_DATA_DIR"] = str(home_data)
    diag_proc = subprocess.run([sys.executable, str(HELPER), "diagnose"], env=diag_env,
                              capture_output=True, text=True, timeout=10)
    assert diag_proc.returncode == 0 and state1["control_token"] not in diag_proc.stdout
    diag_json = json.loads(diag_proc.stdout)
    assert diag_json["helper_version"] == "1.1.0" and "ssh_tty_v1" in diag_json["helper_capabilities"]
    for agent in ("pi", "omp"):
        info = diag_json["installed"]["extensions"][agent]
        assert info["installed"] is True and info["owned_by"] == "s2t-nvim", info
        assert info["template_version"] == extension, info
        assert state1["agent_secrets"][agent] not in diag_proc.stdout
    state1["agent_secrets"] = {
        **(state1.get("agent_secrets") or {}),
        "pi": "PRESERVE-PI-SECRET", "omp": "PRESERVE-OMP-SECRET",
    }
    tmp_state = state_file.with_name(state_file.name + ".tmp")
    tmp_state.write_text(json.dumps(state1, indent=2) + "\n", encoding="utf-8")
    os.chmod(tmp_state, 0o600)
    os.replace(tmp_state, state_file)
    state1 = json.loads(state_file.read_text(encoding="utf-8"))
    upd = _run_lifecycle(home, fake_claude, "update", rid="update-1", package_dir=pkg)
    assert upd["ok"] is True and upd["installed"] is True, upd
    assert upd["secrets_preserved"] is True, upd
    state2 = json.loads(state_file.read_text(encoding="utf-8"))
    assert state2["control_token"] == state1["control_token"]
    assert state2["bootstrap_token"] == state1["bootstrap_token"]
    assert state2["agent_secrets"]["pi"] == "PRESERVE-PI-SECRET"
    assert state2["agent_secrets"]["omp"] == "PRESERVE-OMP-SECRET"
    assert state2["agent_secrets"] == state1["agent_secrets"]
    marker_digest = json.loads((data / "remote-install" / ".s2t-install.json").read_text(encoding="utf-8"))["package_digest"]
    hub_hash_before = hashlib_hint(data / "bin" / "s2t-receiver-hub")
    bad_arch = tmp / "fake-go-badarch"
    bad_arch.write_text(_fake_go_script(template, extension), encoding="utf-8")
    os.chmod(bad_arch, 0o700)
    pkg_badarch, _ = _build_package(tmp, "badarch", bad_arch, goarch="sparc")
    res_arch = _run_lifecycle(home, fake_claude, "update", rid="update-arch", package_dir=pkg_badarch)
    assert res_arch["ok"] is False and res_arch["code"] == "incompatible_arch", res_arch
    assert json.loads((data / "remote-install" / ".s2t-install.json").read_text(encoding="utf-8"))["package_digest"] == marker_digest
    tampered = tmp / "pkg-tampered"
    shutil.copytree(pkg, tampered)
    with open(tampered / "lua" / "s2t" / "output" / "claude_receiver_hub.py", "ab") as f:
        f.write(b"\n# tampered\n")
    res_tamper = _run_lifecycle(home, fake_claude, "update", rid="update-tamper", package_dir=tampered)
    assert res_tamper["ok"] is False and res_tamper["code"] == "package_integrity_failed", res_tamper
    assert hashlib_hint(data / "bin" / "s2t-receiver-hub") == hub_hash_before
    bad_go = tmp / "fake-go-badversion"
    bad_go.write_text(_fake_go_script(template, extension, bad_template="9.9.9"), encoding="utf-8")
    os.chmod(bad_go, 0o700)
    pkg_badver, _ = _build_package(tmp, "badversion", bad_go)
    secrets_before_fail = json.loads(state_file.read_text(encoding="utf-8"))["agent_secrets"]
    res_rollback = _run_lifecycle(home, fake_claude, "update", rid="update-rollback", package_dir=pkg_badver)
    assert res_rollback["ok"] is False, res_rollback
    assert res_rollback["code"] in ("binary_version_incompatible", "installer_failed"), res_rollback
    assert res_rollback["rolled_back"] is True, res_rollback
    assert hashlib_hint(data / "bin" / "s2t-receiver-hub") == hub_hash_before, "old binary restored"
    assert json.loads((data / "remote-install" / ".s2t-install.json").read_text(encoding="utf-8"))["package_digest"] == marker_digest
    assert json.loads(state_file.read_text(encoding="utf-8"))["agent_secrets"] == secrets_before_fail
    ver_proc = subprocess.run([str(data / "bin" / "s2t-receiver-hub"), "version"],
                              capture_output=True, text=True, timeout=5)
    ver = json.loads(ver_proc.stdout.strip().splitlines()[-1])
    assert ver["ok"] is True and ver["template_version"] == template, ver
    home_nonowned = tmp / "life-nonowned"
    home_nonowned.mkdir(mode=0o700)
    data_ne = home_nonowned / ".local" / "share" / "nvim" / "s2t"
    (data_ne / "bin").mkdir(parents=True, mode=0o700)
    (data_ne / "bin" / "s2t-remote.py").write_text("keep-me\n", encoding="utf-8")
    res_ne = _run_lifecycle(home_nonowned, fake_claude, "install", rid="install-ne", package_dir=pkg)
    assert res_ne["ok"] is False and res_ne["code"] == "refusing_to_overwrite_non_owned_directory", res_ne
    assert (data_ne / "bin" / "s2t-remote.py").read_text(encoding="utf-8") == "keep-me\n"
    assert not (data_ne / "remote-install" / ".s2t-install.json").exists()
    other_agent = home / ".omp" / "agent" / "extensions" / "other-tool"
    other_agent.mkdir(parents=True, exist_ok=True)
    (other_agent / "keep.txt").write_text("other-client\n", encoding="utf-8")
    state_before_uninstall = json.loads(state_file.read_text(encoding="utf-8"))
    un = _run_lifecycle(home, fake_claude, "uninstall", rid="uninstall-1")
    assert un["ok"] is True and un["uninstalled"] is True, un
    assert not (data / "bin" / "s2t-remote.py").exists()
    assert not (data / "bin" / "s2t-receiver-hub").exists()
    assert not (data / "bin" / "claude_plugin").exists()
    assert not (data / "remote-install").exists()
    assert (other_agent / "keep.txt").read_text(encoding="utf-8") == "other-client\n"
    assert state_file.is_file(), "state file preserved"
    state_after_uninstall = json.loads(state_file.read_text(encoding="utf-8"))
    assert state_after_uninstall["control_token"] == state_before_uninstall["control_token"]
    assert state_after_uninstall["agent_secrets"] == state_before_uninstall["agent_secrets"]
    fake_state = json.loads((home / ".claude" / "plugins" / "fake-claude-state.json").read_text(encoding="utf-8"))
    assert not fake_state.get("install_path"), "Claude plugin reference removed"
    doc_after = _run_lifecycle(home, fake_claude, "doctor", rid="doc-after")
    assert doc_after["ok"] is True and doc_after["installed"]["installed"] is False, doc_after
    assert doc_after["installed"]["hub_state_present"] is True
    home_fresh = tmp / "life-fresh"
    home_fresh.mkdir(mode=0o700)
    un2 = _run_lifecycle(home_fresh, fake_claude, "uninstall", rid="uninstall-fresh")
    assert un2["ok"] is True and un2["uninstalled"] is False, un2


class _FakeHubHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def _start_fake_hub(port: int, model: dict, token: str, instance_id: str):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"

        def log_message(self, *args):
            pass

        def _json(self, code: int, obj: dict):
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(raw)
            self.wfile.flush()

        def do_GET(self):
            parsed = urllib.parse.urlsplit(self.path)
            if parsed.path != "/health":
                self._json(404, {"ok": False, "error": "not_found"})
                return
            qs = urllib.parse.parse_qs(parsed.query)
            challenge = (qs.get("challenge") or [""])[0]
            with model["lock"]:
                caps = list(model["caps"])
            proof = hmac.new(token.encode(), ("s2t-health-v2\n" + challenge).encode(),
                             hashlib.sha256).hexdigest()
            self._json(200, {
                "ok": True, "service": "s2t-claude-receiver", "protocol": 2,
                "version": "2.3.0", "backend": "go", "managed": True,
                "instance_id": instance_id, "challenge": challenge, "proof": proof,
                "capabilities": caps,
            })

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            path = urllib.parse.urlsplit(self.path).path
            role = self.headers.get("X-S2T-Role") or ""
            nonce = self.headers.get("X-S2T-Nonce") or ""
            ts = self.headers.get("X-S2T-Ts") or ""
            mac = self.headers.get("X-S2T-Mac") or ""
            canonical = "\n".join([
                "s2t-receiver-v2", "POST", path, role, nonce, ts,
                hashlib.sha256(raw).hexdigest(),
            ])
            expected = hmac.new(token.encode(), canonical.encode(), hashlib.sha256).hexdigest()
            if role != "control" or not hmac.compare_digest(mac, expected):
                self._json(401, {"ok": False, "error": "unauthorized"})
                return
            body = json.loads(raw.decode("utf-8")) if raw else {}
            if path == "/status":
                with model["lock"]:
                    model["status_calls"] += 1
                    sessions = copy.deepcopy(model["sessions"])
                    caps = list(model["caps"])
                self._json(200, {
                    "ok": True, "service": "s2t-claude-receiver", "protocol": 2,
                    "version": "2.3.0", "backend": "go", "instance_id": instance_id,
                    "capabilities": caps, "sessions": sessions,
                })
                return
            if path == "/request":
                with model["lock"]:
                    model["requests"].append(copy.deepcopy(body))
                    mode = model.get("request_mode", "ok")
                if mode == "drop":
                    # Close without writing any response: receipt is lost, never retried.
                    self.close_connection = True
                    return
                action = body.get("action")
                self._json(200, {
                    "request_id": body.get("request_id"),
                    "target_version": body.get("target_version"),
                    "action": action,
                    "ok": True,
                    "status": "filled" if action == "fill" else "submitted",
                    "definite": True, "code": "ok", "message": "ok",
                })
                return
            self._json(404, {"ok": False, "error": "not_found"})

    server = _FakeHubHTTPServer(("127.0.0.1", port), Handler)
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()
    server._s2t_thread = thread  # type: ignore[attr-defined]
    return server


def _stop_fake_hub(server) -> None:
    if server is None:
        return
    server.shutdown()
    server.server_close()
    thread = getattr(server, "_s2t_thread", None)
    if thread is not None:
        thread.join(timeout=3)


def _port_closed(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.settimeout(0.3)
        return s.connect_ex(("127.0.0.1", port)) != 0


def _run_one_shot(env: dict, frame: dict, timeout: float = 8.0) -> tuple[dict, bytes]:
    proc = spawn_helper(env)
    try:
        send_frame(proc, frame)
        reply, raw = read_json_line(proc, timeout=timeout)
        assert reply is not None, f"helper closed without replying to {frame.get('op')}"
        rc = proc.wait(timeout=5)
        err = proc.stderr.read() if proc.stderr else b""
        assert rc == 0, (rc, err, reply)
        assert reply.get("helper_capabilities") == ["ssh_tty_v1", "read_only_status_v1"], reply
        return reply, raw
    finally:
        stop_proc(proc)


def test_ssh_tty_helper_flow(tmp: Path) -> None:
    home = tmp / "tty-home"
    home.mkdir(mode=0o700)
    data = home / ".local" / "share" / "nvim" / "s2t"
    data.mkdir(parents=True, mode=0o700)
    tmux_log = tmp / "fake-tmux.log"
    fake_tmux = tmp / "fake-tmux"
    fake_tmux.write_text(
        '#!/bin/sh\nprintf "%s\\n" "$*" >> "' + str(tmux_log) + '"\nexit 1\n',
        encoding="utf-8",
    )
    os.chmod(fake_tmux, 0o700)
    port = hc.free_port()
    state = {
        "protocol": 2, "port": port, "url": f"http://127.0.0.1:{port}",
        "bootstrap_token": secrets.token_hex(16), "control_token": secrets.token_hex(16),
        "instance_id": secrets.token_hex(8),
        "agent_secrets": {"pi": "TTY-PI-SECRET", "omp": "TTY-OMP-SECRET"},
    }
    state_file = data / "claude-receiver.json"
    state_file.write_text(json.dumps(state), encoding="utf-8")
    os.chmod(state_file, 0o600)
    env = helper_env(home, home / ".claude" / "sessions", str(fake_tmux))
    env["S2T_REMOTE_DATA_DIR"] = str(data)
    env["S2T_REMOTE_TMUX_SOCKET"] = str(tmp / "stale-tmux.sock")

    def tmux_calls() -> int:
        return len(tmux_log.read_text(encoding="utf-8").splitlines()) if tmux_log.exists() else 0

    s_claude = {
        "session_id": "aab4fad9-1111-2222-3333-444444444444", "agent": "claude",
        "generation": 7, "live": True, "foreground": True,
        "actions": ["fill", "submit"], "capability_reason": None,
        "location": {"type": "ssh_tty", "tty": "/dev/pts/2", "location_id": "a" * 24},
        "pid": 4321, "cwd": "/srv/work-a", "name": "alpha",
    }
    s_pi = {
        "session_id": "pi000002-aaaa-bbbb-cccc-222222222222", "agent": "pi",
        "generation": 2, "live": True, "foreground": True,
        "actions": ["fill", "submit"], "capability_reason": None,
        "location": {"type": "ssh_tty", "tty": "/dev/pts/3", "location_id": "b" * 24},
        "pid": 4322, "cwd": "/srv/work-b", "name": "beta",
    }
    s_omp = {
        "session_id": "omp00003-cccc-dddd-eeee-333333333333", "agent": "omp",
        "generation": 5, "live": True, "foreground": True,
        "actions": ["fill", "submit"], "capability_reason": None,
        "location": {"type": "ssh_tty", "tty": "/dev/pts/4", "location_id": "c" * 24},
        "pid": 4323, "cwd": "/srv/work-c", "name": "gamma",
    }
    model = {
        "lock": threading.Lock(), "caps": ["multi_agent_v1", "ssh_tty_v1"],
        "sessions": [s_claude, s_pi, s_omp], "requests": [],
        "status_calls": 0, "request_mode": "ok",
    }

    def make_target(sess: dict) -> dict:
        return {
            "session_id": sess["session_id"], "agent": sess["agent"],
            "generation": sess["generation"], "location": dict(sess["location"]),
            "source": "ssh",
        }

    def find_sess(model_session_id: str) -> dict:
        for row in model["sessions"]:
            if row["session_id"] == model_session_id:
                return row
        raise AssertionError("session row missing")

    def assert_no_leak(raw: bytes) -> None:
        for secret in (state["control_token"], state["bootstrap_token"],
                       state["agent_secrets"]["pi"], state["agent_secrets"]["omp"]):
            assert secret.encode() not in raw, "secret leaked in reply"

    t_claude = make_target(s_claude)
    # Phase 1: Hub offline -> read-only ops never start Hub, never touch files or tmux.
    snap_before = _tree_snapshot(data)
    assert tmux_calls() == 0
    r_off, _ = _run_one_shot(env, {"op": "status", "rid": "off-1", "protocol": 1, "target": t_claude})
    assert r_off["ok"] is True and r_off["hub_online"] is False and r_off["status"] == "offline", r_off
    assert "hub" not in r_off and r_off["instance_id"] == state["instance_id"], r_off
    assert r_off["reason"] == "hub_unavailable" and r_off["hub_capabilities"] == []
    assert r_off["next_step"] and "不会自动启动" in r_off["next_step"], r_off
    r_off_all, _ = _run_one_shot(env, {"op": "status", "rid": "off-2", "protocol": 1})
    assert r_off_all["ok"] is True and r_off_all["hub_online"] is False and "hub" not in r_off_all, r_off_all
    assert r_off_all["candidates"] == []
    r_ver_off, _ = _run_one_shot(env, {"op": "verify", "rid": "v-off", "protocol": 1, "target": t_claude})
    assert r_ver_off["ok"] is True and r_ver_off["ready"] is False and r_ver_off["status"] == "offline", r_ver_off
    assert r_ver_off["reason"] == "hub_unavailable", r_ver_off
    r_prev_off, _ = _run_one_shot(env, {"op": "preview", "rid": "p-off", "protocol": 1, "target": t_claude})
    assert r_prev_off["ok"] is True and r_prev_off["ready"] is False, r_prev_off
    assert r_prev_off["reason"] == "hub_unavailable", r_prev_off
    assert _port_closed(port), "read-only op auto-started Hub while offline"
    assert _tree_snapshot(data) == snap_before, "read-only ops modified remote data dir"
    assert tmux_calls() == 0, "ssh_tty status/verify/preview invoked tmux"

    server = _start_fake_hub(port, model, state["control_token"], state["instance_id"])
    try:
        # list discovery: fake tmux fails, ssh_tty candidates still returned non-fatally.
        r_list, raw_list = _run_one_shot(env, {"op": "list", "rid": "l1", "protocol": 1})
        assert r_list["ok"] is True and r_list.get("partial") is True and r_list.get("tmux_error"), r_list
        assert "provider_error" not in r_list, r_list
        assert r_list.get("topology") is None, r_list
        cands = r_list["candidates"]
        assert len(cands) == 3, cands
        assert_no_leak(raw_list)
        by_agent = {c["agent"]: c for c in cands}
        assert set(by_agent) == {"claude", "pi", "omp"}, by_agent.keys()
        for agent, label_a, tty_s, sess in (
                ("claude", "Claude", "pts/2", s_claude),
                ("pi", "Pi", "pts/3", s_pi),
                ("omp", "OMP", "pts/4", s_omp)):
            c = by_agent[agent]
            assert c["source"] == "ssh", c
            assert "pane_id" not in c and "visible" not in c, c
            assert c["metadata_only"] is True and c["screen_preview"] is False, c
            assert c["location"] == sess["location"], c["location"]
            assert c["terminal"] == {"kind": "ssh_tty", "tty": sess["location"]["tty"]}, c
            assert c["short_id"] == tty_s and c["tty"] == sess["location"]["tty"], c
            parts = c["label"].split(" · ")
            assert len(parts) == 5 and parts[1:] == ["SSH", tty_s, label_a, sess["session_id"][:8]], c["label"]
            assert parts[0], c["label"]
            assert isinstance(c["actions"], dict) and c["actions"] == {"fill": True, "submit": True}, c
            assert c["receiver_status"] == "connected" and c["receiver_ready"] is True, c

        # status without target covers ssh_tty sessions with tmux partial error and one /status fetch.
        sc_before = model["status_calls"]
        r_st_all, _ = _run_one_shot(env, {"op": "status", "rid": "st-all", "protocol": 1})
        assert model["status_calls"] - sc_before == 1, "status op must fetch Hub /status once"
        assert r_st_all["hub_online"] is True and r_st_all["partial"] is True and r_st_all.get("tmux_error"), r_st_all
        assert "provider_error" not in r_st_all and len(r_st_all["candidates"]) == 3, r_st_all
        assert r_st_all["hub"]["version"] == "2.3.0" and r_st_all["hub"]["backend"] == "go", r_st_all
        assert "port" not in r_st_all["hub"], r_st_all["hub"]

        # status with ssh_tty target: ok + binding, never touches tmux, one /status fetch.
        tmux_before = tmux_calls()
        sc_before = model["status_calls"]
        r_st, raw_st = _run_one_shot(env, {"op": "status", "rid": "st-ok", "protocol": 1, "target": t_claude})
        assert model["status_calls"] - sc_before == 1, model["status_calls"]
        assert tmux_calls() == tmux_before, "status on ssh_tty target called tmux"
        assert r_st["ready"] is True and r_st["status"] == "ok" and r_st["hub_online"] is True, r_st
        assert r_st["actions"] == {"fill": True, "submit": True} and isinstance(r_st["actions"], dict), r_st
        assert "port" not in r_st["hub"] and r_st["instance_id"] == state["instance_id"], r_st
        b = r_st["binding"]
        assert b["session_id"] == s_claude["session_id"] and b["generation"] == 7, b
        assert b["location"] == s_claude["location"] and "pane_id" not in b["location"], b
        assert "pane_id" not in b and "visible" not in b and "session_name" not in b, b
        assert b["metadata_only"] is True and b["screen_preview"] is False, b
        assert b["terminal"] == {"kind": "ssh_tty", "tty": "/dev/pts/2"} and b["tty"] == "/dev/pts/2", b
        assert isinstance(b["actions"], dict) and b["actions"]["fill"] is True, b
        assert_no_leak(raw_st)

        # Invalid target for status: clean ok=True ready=False status="invalid_target".
        r_inv, _ = _run_one_shot(env, {
            "op": "status", "rid": "st-inv", "protocol": 1,
            "target": {"session_id": "x", "location": {"type": "unknown"}},
        })
        assert r_inv["ok"] is True and r_inv["ready"] is False and r_inv["status"] == "invalid_target", r_inv

        # R5 distinctions: unregistered, identity_stale variants, capability_blocked, backgrounded.
        t_unreg = make_target({**s_claude, "session_id": "never-seen", "location": {
            "type": "ssh_tty", "tty": "/dev/pts/9", "location_id": "d" * 24}})
        r_un, _ = _run_one_shot(env, {"op": "status", "rid": "st-un", "protocol": 1, "target": t_unreg})
        assert r_un["status"] == "unregistered" and r_un["reason"] == "session_not_registered", r_un
        assert not r_un.get("binding") and r_un["ready"] is False, r_un

        t_gen_bad = {**t_claude, "generation": 999}
        r_gb, _ = _run_one_shot(env, {"op": "status", "rid": "st-gb", "protocol": 1, "target": t_gen_bad})
        assert r_gb["status"] == "identity_stale" and r_gb["reason"] == "generation_changed", r_gb
        assert not r_gb.get("binding"), r_gb

        t_gen_missing = {k: v for k, v in t_claude.items() if k != "generation"}
        r_gm, _ = _run_one_shot(env, {"op": "status", "rid": "st-gm", "protocol": 1, "target": t_gen_missing})
        assert r_gm["status"] == "identity_stale" and r_gm["reason"] == "generation_missing", r_gm

        # Location replaced on same tty by different location_id: never adopt replacement.
        orig_loc_id = s_claude["location"]["location_id"]
        s_claude["location"]["location_id"] = "e" * 24
        s_claude["session_id"] = "replacement-session-id"
        try:
            r_rep, _ = _run_one_shot(env, {"op": "status", "rid": "st-rep", "protocol": 1, "target": t_claude})
            assert r_rep["status"] == "identity_stale" and r_rep["reason"] in ("location_replaced", "session_replaced"), r_rep
            assert not r_rep.get("binding"), r_rep
        finally:
            s_claude["location"]["location_id"] = orig_loc_id
            s_claude["session_id"] = "aab4fad9-1111-2222-3333-444444444444"

        model["caps"] = ["multi_agent_v1"]
        try:
            r_cb, _ = _run_one_shot(env, {"op": "status", "rid": "st-cb", "protocol": 1, "target": t_claude})
            assert r_cb["status"] == "capability_blocked" and r_cb["reason"] == "hub_ssh_tty_unsupported", r_cb
            assert r_cb["actions"] == {"fill": False, "submit": False}, r_cb
        finally:
            model["caps"] = ["multi_agent_v1", "ssh_tty_v1"]

        s_claude["capability_reason"] = "protocol_version_unverified"
        try:
            r_cr, _ = _run_one_shot(env, {"op": "status", "rid": "st-cr", "protocol": 1, "target": t_claude})
            assert r_cr["status"] == "capability_blocked" and r_cr["reason"] == "protocol_version_unverified", r_cr
        finally:
            s_claude["capability_reason"] = None

        s_claude["foreground"] = False
        try:
            r_bg, _ = _run_one_shot(env, {"op": "status", "rid": "st-bg", "protocol": 1, "target": t_claude})
            assert r_bg["status"] == "backgrounded" and r_bg["reason"] == "not_foreground", r_bg
            assert r_bg["ready"] is False and r_bg.get("foreground") is False, r_bg
            assert r_bg["actions"] == {"fill": True, "submit": True}, r_bg
            assert not r_bg.get("binding") and r_bg["next_step"], r_bg
            assert s_claude["live"] is True
            r_bg_v, _ = _run_one_shot(env, {"op": "verify", "rid": "v-bg", "protocol": 1, "target": t_claude})
            assert r_bg_v["ready"] is False and r_bg_v["status"] == "backgrounded" and r_bg_v["reason"] == "not_foreground", r_bg_v
        finally:
            s_claude["foreground"] = True

        # verify -> deliver for all three agents on a single stdio channel, no tmux.
        for sess, action in ((s_claude, "fill"), (s_pi, "submit"), (s_omp, "fill")):
            target = make_target(sess)
            proc = spawn_helper(env)
            try:
                send_frame(proc, {"op": "verify", "rid": f"v-{sess['agent']}", "protocol": 1, "target": target})
                vr, vraw = read_json_line(proc, timeout=8.0)
                assert vr and vr.get("ok") is True and vr.get("ready") is True, vr
                assert vr.get("helper_capabilities") == ["ssh_tty_v1", "read_only_status_v1"], vr
                assert "ssh_tty_v1" in (vr.get("hub_capabilities") or []), vr
                assert vr.get("hub", {}).get("version") == "2.3.0" and vr["hub"].get("backend") == "go", vr
                assert tmux_calls() == tmux_before, "verify ssh_tty called tmux"
                assert_no_leak(vraw)
                req_before = len(model["requests"])
                marker = f"tty-secret-body-{sess['agent']}-{secrets.token_hex(4)}"
                send_frame(proc, {
                    "op": "deliver", "rid": vr["rid"], "auth_token": vr["auth_token"],
                    "request_id": vr["rid"], "target_version": 1, "action": action,
                    "text": marker, "timeout_ms": 3000,
                })
                dr, draw = read_json_line(proc, timeout=8.0)
                assert dr and dr.get("ok") is True and dr.get("request_id") == vr["rid"], dr
                rcpt = dr.get("receipt") or {}
                assert rcpt.get("ok") is True and rcpt.get("request_id") == vr["rid"], rcpt
                assert rcpt.get("action") == action and rcpt.get("target_version") == 1, rcpt
                assert marker.encode() not in draw, "prompt text echoed in deliver reply"
                reqs = model["requests"][req_before:]
                assert len(reqs) == 1, reqs
                ht = reqs[0]["target"]
                assert ht["source"] == "ssh" and ht["session_id"] == sess["session_id"], ht
                assert ht["generation"] == sess["generation"] and ht["agent"] == sess["agent"], ht
                assert ht["location"] == sess["location"], ht
                for bad_key in ("pane_id", "surface_id", "socket"):
                    assert bad_key not in ht["location"], ht
                assert tmux_calls() == tmux_before, "deliver ssh_tty called tmux"
                proc.wait(timeout=3)
                assert proc.returncode == 0
            finally:
                stop_proc(proc)

        # Single-action session: submit rejected before /request with unsupported_action.
        orig_actions = list(s_claude["actions"])
        s_claude["actions"] = ["fill"]
        try:
            proc = spawn_helper(env)
            try:
                send_frame(proc, {"op": "verify", "rid": "v-one", "protocol": 1, "target": t_claude})
                vr, _ = read_json_line(proc, timeout=8.0)
                assert vr and vr.get("ready") is True, vr
                assert vr["binding"]["actions"] == {"fill": True, "submit": False}, vr["binding"]
                req_before = len(model["requests"])
                send_frame(proc, {
                    "op": "deliver", "rid": "v-one", "auth_token": vr["auth_token"],
                    "request_id": "v-one", "target_version": 1, "action": "submit",
                    "text": "must not be sent", "timeout_ms": 2000,
                })
                dr, _ = read_json_line(proc, timeout=8.0)
                assert dr and dr.get("ok") is False and dr.get("code") == "unsupported_action", dr
                assert dr.get("definite") is True, dr
                assert len(model["requests"]) == req_before, "unsupported submit reached Hub /request"
                proc.wait(timeout=3)
                assert proc.returncode == 0
            finally:
                stop_proc(proc)
            # fill still succeeds on that session.
            proc = spawn_helper(env)
            try:
                send_frame(proc, {"op": "verify", "rid": "v-fill", "protocol": 1, "target": t_claude})
                vr, _ = read_json_line(proc, timeout=8.0)
                assert vr and vr.get("ready") is True
                req_before = len(model["requests"])
                send_frame(proc, {
                    "op": "deliver", "rid": "v-fill", "auth_token": vr["auth_token"],
                    "request_id": "v-fill", "target_version": 1, "action": "fill",
                    "text": "allowed fill", "timeout_ms": 2000,
                })
                dr, _ = read_json_line(proc, timeout=8.0)
                assert dr and dr.get("ok") is True and dr["receipt"]["ok"] is True, dr
                assert len(model["requests"]) == req_before + 1
                proc.wait(timeout=3)
            finally:
                stop_proc(proc)
        finally:
            s_claude["actions"] = orig_actions

        # Disconnect/replacement between verify and deliver: pre-body reject, zero /request.
        orig_gen = s_claude["generation"]
        orig_lid = s_claude["location"]["location_id"]
        proc = spawn_helper(env)
        try:
            send_frame(proc, {"op": "verify", "rid": "v-race", "protocol": 1, "target": t_claude})
            vr, _ = read_json_line(proc, timeout=8.0)
            assert vr and vr.get("ready") is True
            s_claude["generation"] = orig_gen + 1
            s_claude["location"]["location_id"] = "9" * 24
            req_before = len(model["requests"])
            send_frame(proc, {
                "op": "deliver", "rid": "v-race", "auth_token": vr["auth_token"],
                "request_id": "v-race", "target_version": 1, "action": "fill",
                "text": "stale binding body", "timeout_ms": 2000,
            })
            dr, _ = read_json_line(proc, timeout=8.0)
            assert dr and dr.get("ok") is False and dr.get("definite") is True, dr
            assert dr.get("code") in ("generation_changed", "location_replaced", "session_replaced",
                                      "target_changed", "not_verified", "identity_stale"), dr
            assert len(model["requests"]) == req_before, "stale deliver reached Hub /request"
            proc.wait(timeout=3)
            assert proc.returncode == 0
        finally:
            s_claude["generation"] = orig_gen
            s_claude["location"]["location_id"] = orig_lid
            stop_proc(proc)

        # preview on ssh_tty: metadata_only, no visible=False, no flash, no tmux.
        r_prev, _ = _run_one_shot(env, {
            "op": "preview", "rid": "p-tty", "protocol": 1, "target": t_claude,
            "label": "label-x", "flash": True,
        })
        assert r_prev["ok"] is True and r_prev["ready"] is True and r_prev["status"] == "ok", r_prev
        assert r_prev["metadata_only"] is True and r_prev["screen_preview"] is False, r_prev
        assert r_prev["flashed"] is False and r_prev["flash"] is False and r_prev["label"] == "label-x", r_prev
        assert "visible" not in r_prev and "background" not in r_prev, r_prev
        assert r_prev["binding"]["location"] == s_claude["location"] and r_prev["terminal"]["kind"] == "ssh_tty"
        assert tmux_calls() == tmux_before, "preview ssh_tty called tmux"

        # Unknown receipt: fake Hub drops /request connection -> receipt_lost, no retry.
        proc = spawn_helper(env)
        try:
            send_frame(proc, {"op": "verify", "rid": "v-lost", "protocol": 1, "target": t_claude})
            vr, _ = read_json_line(proc, timeout=8.0)
            assert vr and vr.get("ready") is True
            model["request_mode"] = "drop"
            req_before = len(model["requests"])
            send_frame(proc, {
                "op": "deliver", "rid": "v-lost", "auth_token": vr["auth_token"],
                "request_id": "v-lost", "target_version": 1, "action": "fill",
                "text": "lost receipt body", "timeout_ms": 1000,
            })
            dr, _ = read_json_line(proc, timeout=10.0)
            assert dr and dr.get("ok") is True and dr.get("request_id") == "v-lost", dr
            rcpt = dr.get("receipt") or {}
            assert rcpt.get("status") == "unknown" and rcpt.get("definite") is False, rcpt
            assert rcpt.get("code") == "receipt_lost" and rcpt.get("request_id") == "v-lost", rcpt
            assert len(model["requests"]) == req_before + 1, "receipt_lost retried /request"
            proc.wait(timeout=3)
            assert proc.returncode == 0
        finally:
            model["request_mode"] = "ok"
            stop_proc(proc)
        assert tmux_calls() == tmux_before, "ssh_tty flow invoked tmux outside list/status-all"
    finally:
        _stop_fake_hub(server)

    # After stopping Hub, status/preview must not restart it even when sessions model existed.
    r_after_stop, _ = _run_one_shot(env, {"op": "status", "rid": "after-stop", "protocol": 1, "target": t_claude})
    assert r_after_stop["hub_online"] is False and r_after_stop["status"] == "offline" and "hub" not in r_after_stop
    r_after_prev, _ = _run_one_shot(env, {"op": "preview", "rid": "after-prev", "protocol": 1, "target": t_claude})
    assert r_after_prev["ready"] is False
    assert _port_closed(port), "helper restarted Hub after it was stopped"


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="s2t-remote-helper-test-"))
    try:
        test_protocol_edges(tmp)
        print("PASS remote helper: protocol_edges")
        test_real_helper_flow(tmp)
        print("PASS remote helper: real_helper_flow")
        test_ssh_tty_helper_flow(tmp)
        print("PASS remote helper: ssh_tty_helper_flow")
        life_tmp = tmp / "lifecycle"
        life_tmp.mkdir(mode=0o700)
        test_lifecycle(life_tmp)
        print("PASS remote helper: lifecycle")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
