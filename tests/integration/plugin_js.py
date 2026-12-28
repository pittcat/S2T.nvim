#!/usr/bin/env python3
"""Node-harness tests for the rendered receiver.js plugin module.

Verifies signed wire traffic (no long-term secrets), long-poll delivery, busy/draft
guards, backoff/auto-register after hub recovery, timeout release without hanging
request accumulation, and stop-on-not_in_cmux. This is protocol load testing, not
a substitute for real Claude Code hook verification (see tests/e2e/claude_install.py).
"""
from __future__ import annotations

import argparse
import json
import os
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import hub_contract as hc  # noqa: E402

HARNESS = ROOT / "tests" / "fixtures" / "plugin_harness.mjs"


def read_jsonl(path: Path) -> list[dict]:
    if not path.exists():
        return []
    out = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.strip():
            try:
                out.append(json.loads(line))
            except Exception:
                pass
    return out


def wait_event(path: Path, name: str, count: int = 1, timeout: float = 5.0) -> list[dict]:
    result = {}

    def check():
        evs = [e for e in read_jsonl(path) if e.get("event") == name]
        if len(evs) >= count:
            result["evs"] = evs
            return True
        return False

    hc.wait_until(check, timeout, msg=f"harness event {name} x{count}")
    return result["evs"]


class Harness:
    def __init__(self, receiver: Path, sessions_dir: Path, tmp: Path, *,
                 name: str = "h", cmux: bool = True, initial_draft: str = "",
                 env_extra: dict | None = None, host_env: dict | None = None):
        self.tmp = tmp
        self.events_path = tmp / f"events-{name}.jsonl"
        self.ready_file = tmp / f"ready-{name}.json"
        self.stderr_path = tmp / f"stderr-{name}.log"
        surface = f"node-surf-{secrets.token_hex(4)}"
        workspace = f"node-ws-{secrets.token_hex(4)}"
        self.session_id = f"node-sess-{secrets.token_hex(4)}"
        self.surface_id = surface
        self.workspace_id = workspace
        cmd = [
            "node", str(HARNESS),
            "--receiver", str(receiver),
            "--sessions-dir", str(sessions_dir),
            "--session-id", self.session_id,
            "--surface-id", surface,
            "--workspace-id", workspace,
            "--events", str(self.events_path),
            "--ready-file", str(self.ready_file),
            "--initial-draft", initial_draft,
        ]
        if host_env is not None:
            host_env_path = tmp / f"host-env-{name}.json"
            host_env_path.write_text(json.dumps(host_env), encoding="utf-8")
            cmd += ["--host-env-file", str(host_env_path)]
        env = dict(os.environ)
        # Host tests may run inside tmux/SSH/cmux; the plugin would otherwise
        # report the host terminal as its location. Explicit tests set these back.
        for key in ("TMUX", "TMUX_PANE", "SSH_TTY", "SSH_CONNECTION",
                    "CMUX_TUI_TERMINAL_ID"):
            env.pop(key, None)
        if env_extra:
            env.update(env_extra)
        if cmux:
            env["CMUX_SURFACE_ID"] = surface
            env["CMUX_WORKSPACE_ID"] = workspace
        else:
            env.pop("CMUX_SURFACE_ID", None)
            env.pop("CMUX_WORKSPACE_ID", None)
        self.err_file = self.stderr_path.open("w")
        self.proc = subprocess.Popen(cmd, cwd=str(ROOT), env=env, stdin=subprocess.PIPE,
                                     stdout=subprocess.DEVNULL, stderr=self.err_file, text=True)

    def wait_ready(self, timeout: float = 5.0) -> None:
        hc.wait_until(lambda: self.ready_file.is_file() and hc.read_json(self.ready_file),
                      timeout, msg="node harness ready")

    def send(self, cmd: dict) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(cmd, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()

    def events(self) -> list[dict]:
        return read_jsonl(self.events_path)

    def fetches(self) -> list[dict]:
        return [e for e in self.events() if e.get("event") == "fetch"]

    def stop(self) -> None:
        if self.proc.poll() is None:
            try:
                self.send({"cmd": "exit"})
            except Exception:
                pass
            try:
                self.proc.wait(timeout=1.5)
            except subprocess.TimeoutExpired:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
        try:
            self.err_file.close()
        except Exception:
            pass


def hub_sessions(hub: hc.HubProc) -> list[dict]:
    st, data = hub.status()
    if st != 200 or not data:
        return []
    return data.get("sessions") or []


def wait_session_live(hub: hc.HubProc, session_id: str, timeout: float = 6.0,
                      require_waiting: bool = False) -> dict:
    box = {}

    def check():
        for s in hub_sessions(hub):
            if s.get("session_id") == session_id and s.get("live") is True:
                if require_waiting and not s.get("waiting"):
                    return False
                box["s"] = s
                return True
        return False

    hc.wait_until(check, timeout, msg=f"session {session_id} live")
    return box["s"]


def control_fill_request(hub: hc.HubProc, target: dict, action: str = "fill",
                         text: str = "hello", request_id: str | None = None,
                         timeout_ms: int = 3000):
    rid = request_id or secrets.token_hex(8)
    payload = {
        "request_id": rid,
        "target_version": 1,
        "action": action,
        "text": text,
        "target": target,
        "timeout_ms": timeout_ms,
    }
    st, data = hc.signed_request(hub.port, "/request", payload, "control",
                                 hub.state["control_token"], timeout=timeout_ms / 1000.0 + 4.0)
    return rid, st, data


def test_plugin_interaction() -> None:
    hub = hc.HubProc("python")
    tmp = Path(tempfile.mkdtemp(prefix="s2t-plugin-js-"))
    harness = None
    try:
        receiver = hub.plugin_dir / "hooks" / "receiver.js"
        harness = Harness(receiver, hub.sessions_dir, tmp, name="main")
        harness.wait_ready()
        s = wait_session_live(hub, harness.session_id, require_waiting=True)
        target = {"session_id": s["session_id"], "surface_id": s["surface_id"],
                  "workspace_id": s["workspace_id"]}
        # 1) Fill request reaches plugin; mock prompt updated; signed wire has no long-term secret.
        rid, st, data = control_fill_request(hub, target, "fill", "第一条 中文 draft\n第二行")
        assert st == 200 and data and data["ok"] is True, data
        assert data["status"] == "filled" and data["request_id"] == rid, data
        wait_event(harness.events_path, "fill", 1)
        fills = [e for e in harness.events() if e.get("event") == "fill"]
        assert fills[0]["text"] == "第一条 中文 draft\n第二行"
        all_wire = json.dumps(harness.fetches(), ensure_ascii=False)
        assert hub.state["bootstrap_token"] not in all_wire, "bootstrap secret leaked on wire"
        assert hub.state["control_token"] not in all_wire, "control secret leaked on wire"
        fetch_paths = [e["url"] for e in harness.fetches()]
        assert any(p.endswith("/register") for p in fetch_paths)
        assert any(p.endswith("/poll") for p in fetch_paths)
        # 2) Draft protection: second fill and submit while draft present are rejected.
        rid2, st, data = control_fill_request(hub, target, "fill", "overwrite")
        assert st == 200 and data["ok"] is False and data["code"] == "draft_present", data
        assert len([e for e in harness.events() if e.get("event") == "fill"]) == 1
        rid3, st, data = control_fill_request(hub, target, "submit", "overwrite submit")
        assert st == 200 and data["ok"] is False and data["code"] == "draft_present", data
        assert len([e for e in harness.events() if e.get("event") == "submit"]) == 0
        # 3) Busy guard: turn active rejects submit; completion allows submit once.
        harness.send({"cmd": "set_draft", "text": ""})
        wait_event(harness.events_path, "draft_set", 1)
        harness.send({"cmd": "turn_start"})
        wait_event(harness.events_path, "turn_started", 1)
        rid4, st, data = control_fill_request(hub, target, "submit", "busy attempt")
        assert st == 200 and data["ok"] is False and data["code"] == "busy", data
        assert len([e for e in harness.events() if e.get("event") == "submit"]) == 0
        harness.send({"cmd": "turn_complete"})
        wait_event(harness.events_path, "turn_completed", 1)
        rid5, st, data = control_fill_request(hub, target, "submit", "hello submit 中文")
        assert st == 200 and data["ok"] is True and data["status"] == "submitted", data
        submits = wait_event(harness.events_path, "submit", 1)
        assert submits[0]["text"] == "hello submit 中文"
        assert submits[0]["asUser"] is True
        # No duplicate submit after result; wait for next long poll and ensure counts stay 1.
        wait_session_live(hub, harness.session_id, require_waiting=True)
        time.sleep(0.2)
        assert len([e for e in harness.events() if e.get("event") == "submit"]) == 1
        # Wire never carries secrets in result frames either.
        all_wire = json.dumps(harness.fetches(), ensure_ascii=False)
        assert hub.state["bootstrap_token"] not in all_wire
        assert hub.state["control_token"] not in all_wire

        # 4) PromptSubmitResult handling: success without origin is still submitted;
        # a drop is a definite failure with its reason; unknown shape stays unknown.
        harness.send({"cmd": "turn_complete"})
        wait_event(harness.events_path, "turn_completed", 2)
        harness.send({"cmd": "set_submit_result", "mode": "no_origin"})
        wait_event(harness.events_path, "submit_result_set", 1)
        rid6, st, data = control_fill_request(hub, target, "submit", "no origin success")
        assert st == 200 and data["ok"] is True and data["status"] == "submitted", data

        harness.send({"cmd": "turn_complete"})
        wait_event(harness.events_path, "turn_completed", 3)
        harness.send({"cmd": "set_submit_result", "mode": "drop", "reason": "policy removed prompt"})
        wait_event(harness.events_path, "submit_result_set", 2)
        rid7, st, data = control_fill_request(hub, target, "submit", "dropped prompt")
        assert st == 200 and data["ok"] is False, data
        assert data["status"] == "failed" and data["definite"] is True, data
        assert data["code"] == "submit_dropped" and data["message"] == "policy removed prompt", data

        harness.send({"cmd": "turn_complete"})
        wait_event(harness.events_path, "turn_completed", 4)
        harness.send({"cmd": "set_submit_result", "mode": "unverified"})
        wait_event(harness.events_path, "submit_result_set", 3)
        rid8, st, data = control_fill_request(hub, target, "submit", "unverified shape")
        assert st == 200 and data["ok"] is False, data
        assert data["status"] == "unknown" and data["definite"] is False, data
        assert data["code"] == "submit_unverified", data
    finally:
        if harness:
            harness.stop()
        hub.cleanup()
        shutil.rmtree(tmp, ignore_errors=True)


def test_backoff_and_recovery() -> None:
    hub = hc.HubProc("python", start=False)
    tmp = Path(tempfile.mkdtemp(prefix="s2t-plugin-js-"))
    harness = None
    try:
        receiver = hub.plugin_dir / "hooks" / "receiver.js"
        harness = Harness(receiver, hub.sessions_dir, tmp, name="backoff")
        harness.wait_ready()
        time.sleep(2.0)
        attempts = [e for e in harness.fetches() if e["url"].endswith("/register")]
        assert 2 <= len(attempts) <= 8, f"register attempts without backoff? {len(attempts)}"
        times = [e["at_ms"] for e in attempts]
        gaps = [times[i + 1] - times[i] for i in range(len(times) - 1)]
        if len(gaps) >= 2:
            assert max(gaps) > gaps[0], f"attempt gaps did not grow: {gaps}"
        # Start hub; plugin recovers and auto-registers without restart.
        hub.start()
        wait_session_live(hub, harness.session_id, timeout=8.0)
        s = wait_session_live(hub, harness.session_id)
        target = {"session_id": s["session_id"], "surface_id": s["surface_id"],
                  "workspace_id": s["workspace_id"]}
        rid, st, data = control_fill_request(hub, target, "fill", "recovered fill")
        assert st == 200 and data["ok"] is True and data["request_id"] == rid, data
    finally:
        if harness:
            harness.stop()
        hub.cleanup()
        shutil.rmtree(tmp, ignore_errors=True)


class DummyServer:
    """Accepts TCP connections and never responds; tracks open/max/closed counts."""
    def __init__(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(8)
        self.sock.settimeout(0.2)
        self.lock = threading.Lock()
        self.open = 0
        self.max_open = 0
        self.closed = 0
        self.received = 0
        self.stop_evt = threading.Event()
        self.thread = threading.Thread(target=self._accept_loop, daemon=True)
        self.thread.start()

    def _accept_loop(self):
        while not self.stop_evt.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with self.lock:
                self.open += 1
                self.max_open = max(self.max_open, self.open)
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn):
        try:
            conn.settimeout(0.5)
            while not self.stop_evt.is_set():
                try:
                    data = conn.recv(4096)
                    if not data:
                        break
                    with self.lock:
                        self.received += len(data)
                except socket.timeout:
                    continue
                except OSError:
                    break
        finally:
            try:
                conn.close()
            except Exception:
                pass
            with self.lock:
                self.open -= 1
                self.closed += 1

    def close(self):
        self.stop_evt.set()
        try:
            self.sock.close()
        except Exception:
            pass


def test_hung_server_timeout() -> None:
    server = DummyServer()
    tmp = Path(tempfile.mkdtemp(prefix="s2t-plugin-js-"))
    harness = None
    try:
        state = tmp / "state.json"
        plugin = tmp / "plugin"
        sessions = tmp / "sessions"
        sessions.mkdir()
        proc = subprocess.run([
            sys.executable, str(ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"),
            "setup", "--state-file", str(state), "--plugin-dir", str(plugin),
            "--port", str(server.port), "--claude-sessions-dir", str(sessions),
        ], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        assert proc.returncode == 0, proc.stderr
        harness = Harness(plugin / "hooks" / "receiver.js", sessions, tmp, name="hung")
        harness.wait_ready()
        # Register fetch timeout is 4000ms; wait past first timeout + backoff + second attempt start.
        time.sleep(5.2)
        with server.lock:
            max_open = server.max_open
            closed = server.closed
            opened = server.open
            received = server.received
        attempts = [e for e in harness.fetches() if e["url"].endswith("/register")]
        assert 1 <= len(attempts) <= 2, f"unexpected attempt count: {len(attempts)}"
        assert received > 0, "dummy server saw no request bytes"
        assert max_open <= 1, f"hanging requests accumulated: max_open={max_open}"
        assert closed >= 1, "timed-out underlying fetch did not end/close connection"
        assert opened <= 1, "too many simultaneous hanging connections"
    finally:
        if harness:
            harness.stop()
        server.close()
        shutil.rmtree(tmp, ignore_errors=True)


def test_non_cmux_stops_retrying() -> None:
    hub = hc.HubProc("python")
    tmp = Path(tempfile.mkdtemp(prefix="s2t-plugin-js-"))
    harness = None
    try:
        receiver = hub.plugin_dir / "hooks" / "receiver.js"
        harness = Harness(receiver, hub.sessions_dir, tmp, name="noncmux", cmux=False)
        harness.wait_ready()
        time.sleep(1.5)
        fetches = harness.fetches()
        assert len(fetches) == 1, f"non-cmux plugin kept retrying: {len(fetches)} fetches"
        assert fetches[0]["url"].endswith("/register")
        assert "location" not in json.loads(fetches[0].get("body") or "{}")
        done = [e for e in harness.events() if e.get("event") == "fetch_done"]
        assert len(done) == 1 and done[0]["status"] == 403, done
        assert hub_sessions(hub) == [], "non-cmux session registered"
    finally:
        if harness:
            harness.stop()
        hub.cleanup()
        shutil.rmtree(tmp, ignore_errors=True)




def test_tmux_location_env_report() -> None:
    hub = hc.HubProc("python")
    tmp = Path(tempfile.mkdtemp(prefix="s2t-plugin-js-"))
    harness = None
    try:
        receiver = hub.plugin_dir / "hooks" / "receiver.js"
        harness = Harness(receiver, hub.sessions_dir, tmp, name="tmuxloc", cmux=False,
                          env_extra={"TMUX": "/tmp/tmux-1000/default,4321,0", "TMUX_PANE": "%7"})
        harness.wait_ready()

        def register_body():
            for ev in harness.fetches():
                if ev.get("url", "").endswith("/register"):
                    return json.loads(ev.get("body") or "{}")
            return None
        hc.wait_until(lambda: register_body() is not None, 3.0, msg="register fetch body")
        body = register_body()
        assert body.get("location") == {
            "type": "tmux", "pane_id": "%7",
            "socket": "/tmp/tmux-1000/default", "server_pid": 4321,
        }, body
    finally:
        if harness:
            harness.stop()
        hub.cleanup()
        shutil.rmtree(tmp, ignore_errors=True)


def test_ssh_tty_location_env_report() -> None:
    hub = hc.HubProc("python")
    tmp = Path(tempfile.mkdtemp(prefix="s2t-plugin-js-"))
    harnesses = []
    try:
        receiver = hub.plugin_dir / "hooks" / "receiver.js"

        def first_register_location(name: str, *, cmux: bool = False,
                                    env_extra: dict | None = None,
                                    host_env: dict | None = None):
            h = Harness(receiver, hub.sessions_dir, tmp, name=name, cmux=cmux,
                        env_extra=env_extra, host_env=host_env)
            harnesses.append(h)
            h.wait_ready()

            def register_body():
                for ev in h.fetches():
                    if ev.get("url", "").endswith("/register"):
                        return json.loads(ev.get("body") or "{}")
                return None
            hc.wait_until(lambda: register_body() is not None, 3.0, msg=f"{name} register body")
            return h, register_body()

        ssh_env = {"SSH_TTY": "/dev/pts/2", "SSH_CONNECTION": "192.0.2.1 40000 192.0.2.2 22"}
        h, loc = first_register_location("ssh-both", env_extra=ssh_env)
        assert loc.get("location") == {"type": "ssh_tty", "tty": "/dev/pts/2"}, loc

        _, loc = first_register_location(
            "ssh-conn-only", env_extra={"SSH_CONNECTION": "192.0.2.1 40000 192.0.2.2 22"})
        assert loc.get("location") == {"type": "ssh_tty"}, loc

        _, loc = first_register_location("ssh-tty-only", env_extra={"SSH_TTY": "/dev/pts/3"})
        assert loc.get("location") == {"type": "ssh_tty", "tty": "/dev/pts/3"}, loc

        _, loc = first_register_location("tmux-over-ssh", env_extra={
            **ssh_env, "TMUX": "/tmp/tmux-1000/default,4321,0", "TMUX_PANE": "%7",
        })
        assert loc.get("location") == {
            "type": "tmux", "pane_id": "%7",
            "socket": "/tmp/tmux-1000/default", "server_pid": 4321,
        }, loc

        _, loc = first_register_location("cmux-over-ssh", cmux=True, env_extra=ssh_env)
        assert "location" not in loc, loc

        _, loc = first_register_location("cmux-terminal-over-ssh", cmux=False, env_extra={
            **ssh_env, "CMUX_TUI_TERMINAL_ID": "cmux-term-123",
        })
        assert "location" not in loc, loc

        # Values read from host $.env.get (literal call sites) are used directly.
        _, loc = first_register_location(
            "ssh-host-env", host_env={"SSH_TTY": "/dev/pts/9", "SSH_CONNECTION": "x"})
        assert loc.get("location") == {"type": "ssh_tty", "tty": "/dev/pts/9"}, loc

        # When $.env.get throws, process.env fallback still supplies the hint.
        _, loc = first_register_location(
            "ssh-host-throw", env_extra=ssh_env,
            host_env={"SSH_TTY": {"__throw": True}, "SSH_CONNECTION": {"__throw": True}})
        assert loc.get("location") == {"type": "ssh_tty", "tty": "/dev/pts/2"}, loc

        # Old hub without ssh_tty_v1 falls back to cmux and answers 403 not_in_cmux;
        # the receiver must stop registration permanently (no hot loop).
        time.sleep(1.2)
        ssh_fetches = [e for e in h.fetches() if e["url"].endswith("/register")]
        assert len(ssh_fetches) == 1, f"ssh_tty hint kept retrying after 403: {len(ssh_fetches)}"
        done = [e for e in h.events() if e.get("event") == "fetch_done"]
        assert done and done[0]["status"] == 403, done
    finally:
        for h in harnesses:
            h.stop()
        hub.cleanup()
        shutil.rmtree(tmp, ignore_errors=True)


def test_ssh_tty_reregisters_after_session_closed() -> None:
    lock = threading.Lock()
    state = {"reg_count": 0, "bodies": [], "closed_once": False}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b"{}"
            try:
                body = json.loads(raw.decode("utf-8"))
            except Exception:
                body = {}
            status, payload = 200, {}
            with lock:
                if self.path == "/register":
                    state["reg_count"] += 1
                    n = state["reg_count"]
                    state["bodies"].append(body)
                    status, payload = 200, {
                        "ok": True,
                        "key_id": f"key-{n}",
                        "session_secret": f"secret-{n}",
                        "credential_expires_at_ms": int(time.time() * 1000) + 300000,
                        "server_wait_max_ms": 150,
                        "session_expires_ms": 30000,
                    }
                elif self.path == "/poll":
                    if state["reg_count"] == 1 and not state["closed_once"]:
                        state["closed_once"] = True
                        status, payload = 401, {"ok": False, "error": "session_closed"}
                    else:
                        status, payload = 200, {"ok": True, "next": None}
                else:
                    status, payload = 404, {"ok": False, "error": "not_found"}
            raw_out = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw_out)))
            self.end_headers()
            self.wfile.write(raw_out)

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    tmp = Path(tempfile.mkdtemp(prefix="s2t-plugin-js-ssh-"))
    harness = None
    try:
        state_file = tmp / "state.json"
        plugin = tmp / "plugin"
        sessions = tmp / "sessions"
        sessions.mkdir()
        proc = subprocess.run([
            sys.executable, str(ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"),
            "setup", "--state-file", str(state_file), "--plugin-dir", str(plugin),
            "--port", str(server.server_address[1]), "--claude-sessions-dir", str(sessions),
        ], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        assert proc.returncode == 0, proc.stderr
        harness = Harness(plugin / "hooks" / "receiver.js", sessions, tmp, name="sshrereg",
                          cmux=False, env_extra={
                              "SSH_TTY": "/dev/pts/2",
                              "SSH_CONNECTION": "192.0.2.1 40000 192.0.2.2 22",
                          })
        harness.wait_ready()

        def registered_twice():
            with lock:
                return state["reg_count"] >= 2 and state["closed_once"]
        hc.wait_until(registered_twice, 6.0, msg="re-register after 401 session_closed")
        with lock:
            bodies = list(state["bodies"][:2])
        for body in bodies:
            assert body.get("location") == {"type": "ssh_tty", "tty": "/dev/pts/2"}, body
    finally:
        if harness:
            harness.stop()
        server.shutdown()
        server.server_close()
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.parse_args(argv)
    if not shutil.which("node"):
        print("SKIP plugin JS suite: node not installed")
        return 0
    tests = [
        ("plugin_interaction", test_plugin_interaction),
        ("backoff_and_recovery", test_backoff_and_recovery),
        ("hung_server_timeout", test_hung_server_timeout),
        ("non_cmux_stops_retrying", test_non_cmux_stops_retrying),
        ("tmux_location_env_report", test_tmux_location_env_report),
        ("ssh_tty_location_env_report", test_ssh_tty_location_env_report),
        ("ssh_tty_reregisters_after_session_closed", test_ssh_tty_reregisters_after_session_closed),
    ]
    failed = False
    for name, fn in tests:
        try:
            fn()
            print(f"PASS plugin JS: {name}", flush=True)
        except Exception as exc:
            failed = True
            import traceback
            traceback.print_exc()
            print(f"FAIL plugin JS: {name}: {exc}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
