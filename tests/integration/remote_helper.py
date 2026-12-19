#!/usr/bin/env python3
"""Integration tests for scripts/s2t-remote.py against an isolated HOME with a
real Python receiver hub and a real tmux server/pane on this machine.

This is a localhost precheck for the helper protocol (length limits, op
whitelist, host instance/request correlation, verify-before-deliver and hub
autostart). Real cross-host OpenSSH acceptance is performed separately.
"""
from __future__ import annotations

import json
import os
import secrets
import select
import shutil
import subprocess
import sys
import tempfile
import time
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
    assert not (empty_home / ".local" / "share" / "nvim" / "s2t" / "claude-receiver.json").exists()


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
                   "plugin_template_version": state.get("plugin_template_version", "0.4.0")},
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
    print(json.dumps({{"ok": True, "backend": "go", "protocol": 2, "version": "2.1.0",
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
    good_go = tmp / "fake-go-good"
    good_go.write_text(_fake_go_script(template, extension), encoding="utf-8")
    os.chmod(good_go, 0o700)
    pkg, pkg_info = _build_package(tmp, "good", good_go)
    manifest = json.loads((pkg / "manifest.json").read_text(encoding="utf-8"))
    assert manifest["template_version"] == template and manifest["extension_version"] == extension
    assert "scripts/s2t-remote.py" in manifest["files"]
    assert "lua/s2t/output/claude_plugin/hooks/receiver.js" in manifest["files"]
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
    snap_after_install = _tree_snapshot(home)
    doc1 = _run_lifecycle(home, fake_claude, "doctor", rid="doc-1")
    assert doc1["ok"] is True and doc1["installed"]["installed"] is True, doc1
    inst_view = doc1["installed"]
    assert inst_view["files_private"] is True and inst_view["helper_present"] is True
    assert inst_view["hub_binary_present"] is True and inst_view["hub_state_present"] is True
    assert inst_view["claude_plugin"] is True, inst_view
    assert doc1["restart_required"] is False, doc1
    assert _tree_snapshot(home) == snap_after_install, "doctor must be read-only after install"
    state1["agent_secrets"] = {**(state1.get("agent_secrets") or {}), "pi": "PRESERVE-PI-SECRET"}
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


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="s2t-remote-helper-test-"))
    try:
        test_protocol_edges(tmp)
        print("PASS remote helper: protocol_edges")
        test_real_helper_flow(tmp)
        print("PASS remote helper: real_helper_flow")
        life_tmp = tmp / "lifecycle"
        life_tmp.mkdir(mode=0o700)
        test_lifecycle(life_tmp)
        print("PASS remote helper: lifecycle")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
