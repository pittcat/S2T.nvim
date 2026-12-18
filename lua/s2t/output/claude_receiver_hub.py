#!/usr/bin/env python3
"""Local loopback receiver hub for S2T.nvim's Claude Code in-session plugin.

Subcommands:
  setup  Generate state file (0600) and render the receiver plugin directory.
  serve  Run the loopback HTTP hub (foreground).

Design constraints:
- Only binds 127.0.0.1; the current user owns every process verified through lsof/ps.
- Control clients authenticate with a per-install control token from the 0600 state file.
- Session plugins authenticate with a bootstrap token and are bound to the live Claude
  Code process (PID) and its session registry entry (sessionId), plus CMUX_SURFACE_ID.
- Text and tokens are never written to logs or process arguments of the hub.
"""

from __future__ import annotations

import argparse
import hmac
import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

MAX_BODY_BYTES = 2 * 1024 * 1024


def default_data_dir() -> Path:
    xdg = os.environ.get("XDG_DATA_HOME")
    base = Path(xdg) / "nvim" if xdg else Path.home() / ".local" / "share" / "nvim"
    return base / "s2t"


def default_state_file() -> Path:
    return default_data_dir() / "claude-receiver.json"


def default_plugin_dir() -> Path:
    return default_data_dir() / "claude-receiver-plugin"


def template_dir() -> Path:
    return Path(__file__).resolve().with_name("claude_plugin")


def write_private(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(path.parent, 0o700)
    except OSError:
        pass
    tmp = path.with_name(path.name + ".tmp." + secrets.token_hex(4))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(content)
    os.replace(tmp, path)
    os.chmod(path, 0o600)


def cmd_setup(args: argparse.Namespace) -> int:
    state_path = Path(args.state_file).expanduser() if args.state_file else default_state_file()
    plugin_dir = Path(args.plugin_dir).expanduser() if args.plugin_dir else default_plugin_dir()
    state = {}
    if state_path.exists() and not args.rotate:
        try:
            state = json.loads(state_path.read_text(encoding="utf-8"))
        except Exception:
            state = {}
    port = int(args.port or state.get("port") or 39271)
    bootstrap_token = state.get("bootstrap_token") or secrets.token_hex(24)
    control_token = state.get("control_token") or secrets.token_hex(24)
    url = f"http://127.0.0.1:{port}"
    new_state = {
        "port": port,
        "url": url,
        "bootstrap_token": bootstrap_token,
        "control_token": control_token,
    }
    if args.claude_sessions_dir:
        new_state["claude_sessions_dir"] = str(Path(args.claude_sessions_dir).expanduser())
    write_private(state_path, json.dumps(new_state, indent=2) + "\n")

    src = template_dir()
    if not src.is_dir():
        print(f"FAIL missing plugin template: {src}", file=sys.stderr)
        return 2
    if plugin_dir.exists():
        marker = plugin_dir / ".claude-plugin" / "plugin.json"
        ours = False
        try:
            ours = marker.is_file() and "s2t-claude-receiver" in marker.read_text(encoding="utf-8")
        except OSError:
            ours = False
        if not ours and any(plugin_dir.iterdir()):
            print(
                "FAIL plugin directory exists and is not an S2T receiver plugin; refusing to overwrite: "
                + str(plugin_dir),
                file=sys.stderr,
            )
            return 2
        shutil.rmtree(plugin_dir)
    plugin_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(plugin_dir, 0o700)
    for root, dirs, files in os.walk(src):
        rel = Path(root).relative_to(src)
        dst_root = plugin_dir / rel
        dst_root.mkdir(parents=True, exist_ok=True)
        os.chmod(dst_root, 0o700)
        for name in files:
            src_file = Path(root) / name
            dst_file = dst_root / name
            text = src_file.read_text(encoding="utf-8")
            if name == "receiver.js":
                text = text.replace("__S2T_HUB_URL__", url)
                text = text.replace("__S2T_BOOTSTRAP_TOKEN__", bootstrap_token)
            write_private(dst_file, text)
    print(f"STATE {state_path}")
    print(f"PLUGIN {plugin_dir}")
    print(f"URL {url}")
    return 0


class Hub:
    def __init__(self, configuration: dict, test_faults: bool = False):
        self.port = int(configuration["port"])
        self.test_faults = bool(test_faults)
        self.fault_drop_results = 0
        self.bootstrap_token = str(configuration["bootstrap_token"])
        self.control_token = str(configuration["control_token"])
        self.claude_sessions_dir = Path(
            configuration.get("claude_sessions_dir")
            or os.environ.get("S2T_CLAUDE_SESSIONS_DIR")
            or os.path.expanduser("~/.claude/sessions")
        )
        self.heartbeat_timeout = float(configuration.get("heartbeat_timeout_s", 2.0))
        self.lock = threading.Lock()
        self.sessions_by_token: dict[str, dict] = {}
        self.sessions_by_pid: dict[int, dict] = {}

    # ---------- OS identity helpers ----------
    @staticmethod
    def pid_alive(pid: int) -> bool:
        try:
            os.kill(pid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True

    @staticmethod
    def pid_uid(pid: int) -> int | None:
        try:
            out = subprocess.run(
                ["/bin/ps", "-o", "uid=", "-p", str(pid)],
                capture_output=True, text=True, timeout=1,
            ).stdout.strip()
            return int(out) if out else None
        except Exception:
            return None

    @staticmethod
    def ps_env_identity(pid: int) -> dict:
        """Return only the cmux identity environment values, never other env."""
        try:
            out = subprocess.run(
                ["/bin/ps", "eww", "-p", str(pid)],
                capture_output=True, text=True, timeout=1,
            ).stdout
        except Exception:
            return {}
        wanted = {"CMUX_SURFACE_ID", "CMUX_WORKSPACE_ID", "CMUX_TAB_ID"}
        found = {}
        for token in out.split():
            key, sep, value = token.partition("=")
            if sep and key in wanted:
                found[key] = value
        return found

    @staticmethod
    def parent_pid(pid: int) -> int | None:
        try:
            out = subprocess.run(
                ["/bin/ps", "-o", "ppid=", "-p", str(pid)],
                capture_output=True, text=True, timeout=1,
            ).stdout.strip()
            return int(out) if out else None
        except Exception:
            return None

    def lsof_client_pids(self, client_port: int) -> list[int]:
        lsof = shutil.which("lsof") or "/usr/sbin/lsof"
        try:
            out = subprocess.run(
                [lsof, "-nP", "-iTCP:" + str(client_port), "-sTCP:ESTABLISHED", "-Fpcu"],
                capture_output=True, text=True, timeout=1.5,
            ).stdout
        except Exception:
            return []
        records = []
        current = {}
        for line in out.splitlines():
            if not line:
                continue
            kind, value = line[0], line[1:]
            if kind == "p":
                if current.get("pid") is not None:
                    records.append(current)
                current = {"pid": int(value)}
            elif kind == "u":
                try:
                    current["uid"] = int(value)
                except ValueError:
                    current["uid"] = None
            elif kind == "c":
                current["cmd"] = value
        if current.get("pid") is not None:
            records.append(current)
        uid = os.getuid()
        my_pid = os.getpid()
        return [
            r["pid"] for r in records
            if r.get("pid") not in (None, my_pid) and r.get("uid") in (None, uid)
        ]

    def registry_for_pid(self, pid: int) -> dict | None:
        path = self.claude_sessions_dir / f"{pid}.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            return None
        if not isinstance(data, dict):
            return None
        if data.get("pid") != pid or data.get("kind") != "interactive":
            return None
        session_id = data.get("sessionId")
        if not isinstance(session_id, str) or not session_id:
            return None
        return data

    def identify_client_session(self, client_port: int) -> dict | None:
        uid = os.getuid()
        candidates = self.lsof_client_pids(client_port)
        for pid in candidates:
            if self.pid_uid(pid) != uid:
                continue
            seen = set()
            probe = pid
            while probe and probe > 1 and probe not in seen and len(seen) < 6:
                seen.add(probe)
                registry = self.registry_for_pid(probe)
                if registry is not None and self.pid_alive(probe) and self.pid_uid(probe) == uid:
                    env = self.ps_env_identity(probe)
                    surface_id = env.get("CMUX_SURFACE_ID")
                    if not surface_id:
                        return {"error": "not_in_cmux"}
                    return {
                        "pid": probe,
                        "session_id": registry.get("sessionId"),
                        "surface_id": surface_id,
                        "workspace_id": env.get("CMUX_WORKSPACE_ID"),
                        "name": registry.get("name"),
                        "cwd": registry.get("cwd"),
                        "claude_version": registry.get("version"),
                    }
                probe = self.parent_pid(probe)
        return None

    # ---------- session state ----------
    def session_live(self, record: dict, now: float | None = None) -> bool:
        now = now or time.time()
        if not self.pid_alive(record["pid"]):
            return False
        registry = self.registry_for_pid(record["pid"])
        if registry is None or registry.get("sessionId") != record["session_id"]:
            return False
        if now - record.get("last_poll", 0.0) > self.heartbeat_timeout:
            return False
        return True

    def remove_session_record(self, record: dict) -> None:
        old_token = record.get("token")
        if old_token and self.sessions_by_token.get(old_token) is record:
            self.sessions_by_token.pop(old_token, None)
        if self.sessions_by_pid.get(record["pid"]) is record:
            self.sessions_by_pid.pop(record["pid"], None)
        pending = record.get("pending")
        if pending and not pending.get("event").is_set():
            pending["response"] = canonical_response(
                pending, ok=False, status="unknown", definite=False,
                code="receipt_lost",
            )
            pending["event"].set()

    def register(self, bootstrap_token: str, client_port: int) -> tuple[int, dict]:
        if not hmac.compare_digest(bootstrap_token or "", self.bootstrap_token):
            return 401, {"ok": False, "error": "invalid_bootstrap_token"}
        identity = self.identify_client_session(client_port)
        if identity == {"error": "not_in_cmux"}:
            return 403, {"ok": False, "error": "not_in_cmux"}
        if not identity:
            return 403, {"ok": False, "error": "identity_unavailable"}
        now = time.time()
        with self.lock:
            existing = self.sessions_by_pid.get(identity["pid"])
            if existing is not None:
                # On re-register, make any in-flight request indeterminate rather than
                # silently retrying or losing its owner.
                self.remove_session_record(existing)
            token = secrets.token_hex(24)
            record = {
                **identity,
                "token": token,
                "registered_at": now,
                "last_poll": now,
                "pending": None,
            }
            self.sessions_by_token[token] = record
            self.sessions_by_pid[identity["pid"]] = record
        return 200, {"ok": True, "token": token}

    def poll(self, token: str) -> tuple[int, dict]:
        token = token or ""
        with self.lock:
            record = self.sessions_by_token.get(token)
            if record is None:
                return 401, {"ok": False, "error": "unknown_session"}
            if not self.session_live(record):
                self.remove_session_record(record)
                return 401, {"ok": False, "error": "session_closed"}
            record["last_poll"] = time.time()
            next_item = None
            pending = record.get("pending")
            if pending is not None and not pending.get("delivered"):
                pending["delivered"] = True
                pending["delivered_at"] = time.time()
                next_item = {
                    "request_id": pending["request_id"],
                    "target_version": pending["target_version"],
                    "action": pending["action"],
                    "text": pending.get("text", ""),
                }
                # Text only needs to cross once to the session plugin; do not retain it.
                pending["text"] = None
            return 200, {"ok": True, "next": next_item}

    def result(self, token: str, body: dict) -> tuple[int, dict]:
        token = token or ""
        with self.lock:
            record = self.sessions_by_token.get(token)
            if record is None:
                return 401, {"ok": False, "error": "unknown_session"}
            pending = record.get("pending")
            if pending is None or not pending.get("delivered"):
                return 200, {"ok": False, "error": "no_pending_request"}
            if (body.get("request_id") != pending["request_id"]
                    or str(body.get("target_version")) != str(pending["target_version"])
                    or body.get("action") != pending["action"]):
                return 400, {"ok": False, "error": "request_mismatch"}
            if self.test_faults and self.fault_drop_results > 0:
                # Simulate a lost control receipt after the receiver acted. The
                # plugin's result is discarded and the waiting control request
                # times out to unknown without any retry.
                self.fault_drop_results -= 1
                return 200, {"ok": True}
            ok = bool(body.get("ok"))
            status = body.get("status")
            definite = body.get("definite")
            if definite is None:
                definite = status != "unknown"
            pending["response"] = canonical_response(
                pending, ok=ok, status=status, definite=bool(definite),
                code=body.get("code"), message=body.get("message"),
            )
            pending["event"].set()
            return 200, {"ok": True}

    def find_live_session(self, target: dict, now: float) -> tuple[dict | None, str | None]:
        session_id = target.get("session_id")
        if not isinstance(session_id, str) or not session_id:
            return None, "invalid_target"
        requests_surface = target.get("surface_id")
        requests_workspace = target.get("workspace_id")
        matched_by_surface = None
        for record in list(self.sessions_by_token.values()):
            if not self.session_live(record, now):
                continue
            if record.get("session_id") != session_id:
                continue
            if requests_surface and record.get("surface_id") != requests_surface:
                matched_by_surface = record
                continue
            if requests_workspace and record.get("workspace_id") and record.get("workspace_id") != requests_workspace:
                continue
            return record, None
        if matched_by_surface is not None:
            return None, "target_mismatch"
        return None, "target_unavailable"

    def control_request(self, body: dict) -> tuple[int, dict]:
        request_id = body.get("request_id")
        target = body.get("target")
        target_version = body.get("target_version")
        action = body.get("action")
        text = body.get("text")
        if (not isinstance(request_id, str) or not request_id
                or not isinstance(target, dict)
                or target_version is None
                or action not in ("fill", "submit")
                or not isinstance(text, str) or not text.strip()):
            return 400, {
                "ok": False, "status": "failed", "definite": True,
                "code": "invalid_request", "request_id": request_id,
                "target_version": target_version, "action": action,
                "message": "接收端收到无效的请求参数",
            }
        timeout_ms = body.get("timeout_ms", 4000)
        try:
            timeout_ms = int(timeout_ms)
        except Exception:
            timeout_ms = 4000
        timeout_ms = max(100, min(timeout_ms, 60000))
        now = time.time()
        with self.lock:
            record, reason = self.find_live_session(target, now)
            if record is None:
                return 200, {
                    "ok": False,
                    "status": "failed",
                    "definite": True,
                    "code": reason or "target_unavailable",
                    "request_id": request_id,
                    "target_version": target_version,
                    "action": action,
                    "message": "目标会话不可用或身份不匹配，已停止写入",
                }
            if record.get("pending") is not None:
                return 200, {
                    "ok": False,
                    "status": "failed",
                    "definite": False,
                    "code": "in_flight",
                    "request_id": request_id,
                    "target_version": target_version,
                    "action": action,
                    "message": "该目标已有发送中的请求",
                }
            pending = {
                "request_id": request_id,
                "target_version": target_version,
                "action": action,
                "text": text,
                "delivered": False,
                "created_at": now,
                "event": threading.Event(),
                "response": None,
            }
            record["pending"] = pending

        deadline = time.monotonic() + timeout_ms / 1000.0
        pending["event"].wait(max(0.0, deadline - time.monotonic()))
        with self.lock:
            if not pending["event"].is_set():
                if pending.get("delivered"):
                    response = canonical_response(
                        pending, ok=False, status="unknown", definite=False,
                        code="receipt_lost",
                    )
                else:
                    response = canonical_response(
                        pending, ok=False, status="failed", definite=True,
                        code="target_timeout",
                        message="等待目标会话接收超时，未确认写入",
                    )
            else:
                response = pending["response"]
            if record.get("pending") is pending:
                record["pending"] = None
            if isinstance(pending.get("text"), str):
                pending["text"] = None
        return 200, response

    def status(self) -> dict:
        now = time.time()
        with self.lock:
            sessions = []
            for record in self.sessions_by_token.values():
                pending = record.get("pending")
                sessions.append({
                    "pid": record.get("pid"),
                    "session_id": record.get("session_id"),
                    "surface_id": record.get("surface_id"),
                    "workspace_id": record.get("workspace_id"),
                    "name": record.get("name"),
                    "live": self.session_live(record, now),
                    "last_poll_age_ms": int(max(0.0, now - record.get("last_poll", now)) * 1000),
                    "pending_request_id": pending.get("request_id") if pending else None,
                    "pending_action": pending.get("action") if pending else None,
                    "pending_delivered": bool(pending.get("delivered")) if pending else False,
                })
            return {"ok": True, "pid": os.getpid(), "port": self.port, "sessions": sessions}


CODE_MESSAGES = {
    "busy": "目标忙碌、对话进行中或等待授权，已拒绝写入",
    "draft_present": "目标输入框已有草稿，已拒绝覆盖",
    "composer_unavailable": "目标输入框当前不可用（对话框占用或未就绪）",
    "fill_failed": "填入失败，未确认写入",
    "fill_unverified": "填入后校验不一致，结果未知；请先核对接收端",
    "submit_error": "提交结果未知，请先核对接收端；禁止自动重试",
    "submit_unverified": "提交结果未知，请先核对接收端；禁止自动重试",
    "unsupported_action": "接收端不支持该动作",
    "receipt_lost": "等待接收回执超时，结果未知；请先核对接收端，禁止自动重试",
    "target_timeout": "等待目标会话接收超时，未确认写入",
    "in_flight": "该目标已有发送中的请求，已屏蔽重复确认",
}


def canonical_response(pending: dict, *, ok: bool, status: str | None,
                       definite: bool, code: str | None = None,
                       message: str | None = None) -> dict:
    action = pending.get("action")
    if status is None:
        status = ("filled" if action == "fill" else "submitted") if ok else (
            "unknown" if not definite else "failed"
        )
    if ok:
        status = status if status in ("filled", "submitted") else (
            "filled" if action == "fill" else "submitted"
        )
        definite = True
        code = None
    elif not definite and status != "unknown":
        status = "unknown"
    elif definite and status == "unknown":
        status = "failed"
    if not ok:
        if not code:
            code = "receipt_lost" if not definite else "rejected"
        if not message:
            message = CODE_MESSAGES.get(code, "目标拒绝写入")
    return {
        "ok": ok,
        "status": status,
        "definite": definite,
        "code": code,
        "message": message,
        "request_id": pending.get("request_id"),
        "target_version": pending.get("target_version"),
        "action": action,
    }


def make_handler(hub: Hub):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # no request paths/tokens/text in logs
            return

        def _send_json(self, status: int, obj: dict) -> None:
            body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                self.wfile.write(body)
            except BrokenPipeError:
                pass
            self.close_connection = True

        def _read_json(self) -> tuple[dict | None, str | None]:
            try:
                length = int(self.headers.get("Content-Length", "0") or "0")
            except ValueError:
                return None, "invalid_length"
            if length < 0 or length > MAX_BODY_BYTES:
                return None, "body_too_large"
            raw = self.rfile.read(length) if length else b""
            if not raw:
                return {}, None
            try:
                data = json.loads(raw.decode("utf-8"))
            except Exception:
                return None, "invalid_json"
            if not isinstance(data, dict):
                return None, "invalid_json"
            return data, None

        def _require_control(self) -> bool:
            supplied = (self.headers.get("X-S2T-Control-Token") or "").encode()
            return hmac.compare_digest(
                supplied, hub.control_token.encode()
            )

        def do_GET(self):
            parsed = urlparse(self.path)
            if parsed.path == "/health":
                self._send_json(200, {
                    "ok": True, "service": "s2t-claude-receiver",
                    "pid": os.getpid(), "port": hub.port,
                })
            else:
                self._send_json(404, {"ok": False, "error": "not_found"})

        def do_POST(self):
            parsed = urlparse(self.path)
            body, err = self._read_json()
            if err:
                self._send_json(400, {"ok": False, "error": err})
                return
            path = parsed.path
            if path == "/register":
                status, reply = hub.register(
                    str(body.get("bootstrap_token") or ""),
                    self.client_address[1],
                )
                self._send_json(status, reply)
                return
            if path == "/poll":
                status, reply = hub.poll(str(body.get("token") or ""))
                self._send_json(status, reply)
                return
            if path == "/result":
                status, reply = hub.result(str(body.get("token") or ""), body)
                self._send_json(status, reply)
                return
            if path == "/request":
                if not self._require_control():
                    self._send_json(401, {"ok": False, "error": "control_auth_failed"})
                    return
                status, reply = hub.control_request(body)
                self._send_json(status, reply)
                return
            if path == "/status":
                if not self._require_control():
                    self._send_json(401, {"ok": False, "error": "control_auth_failed"})
                    return
                self._send_json(200, hub.status())
                return
            if path == "/control/fault":
                if not self._require_control():
                    self._send_json(401, {"ok": False, "error": "control_auth_failed"})
                    return
                if not hub.test_faults:
                    self._send_json(404, {"ok": False, "error": "test_faults_disabled"})
                    return
                with hub.lock:
                    if body.get("drop_next_result") is True:
                        hub.fault_drop_results += 1
                    self._send_json(200, {"ok": True, "drop_results": hub.fault_drop_results})
                return
            self._send_json(404, {"ok": False, "error": "not_found"})

    return Handler


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def cmd_serve(args: argparse.Namespace) -> int:
    state_path = Path(args.state_file).expanduser() if args.state_file else default_state_file()
    try:
        configuration = json.loads(state_path.read_text(encoding="utf-8"))
    except Exception as exc:
        print(f"FAIL cannot read state file: {exc}", file=sys.stderr)
        return 2
    if not all(configuration.get(k) for k in ("port", "bootstrap_token", "control_token")):
        print("FAIL state file is incomplete; run setup first", file=sys.stderr)
        return 2
    hub = Hub(configuration, test_faults=bool(args.test_faults))
    server = ReusableThreadingHTTPServer(("127.0.0.1", hub.port), make_handler(hub))

    def stop_handler(signum, _frame):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop_handler)
    signal.signal(signal.SIGINT, stop_handler)
    print(f"READY 127.0.0.1:{hub.port} pid={os.getpid()}", flush=True)
    try:
        server.serve_forever(poll_interval=0.1)
    finally:
        server.server_close()
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="S2T.nvim Claude Code receiver hub")
    sub = parser.add_subparsers(dest="command", required=True)

    setup = sub.add_parser("setup")
    setup.add_argument("--state-file", default=None)
    setup.add_argument("--plugin-dir", default=None)
    setup.add_argument("--port", type=int, default=None)
    setup.add_argument("--claude-sessions-dir", default=None)
    setup.add_argument("--rotate", action="store_true")
    setup.set_defaults(func=cmd_setup)

    serve = sub.add_parser("serve")
    serve.add_argument("--state-file", default=None)
    serve.add_argument("--test-faults", action="store_true")
    serve.set_defaults(func=cmd_serve)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
