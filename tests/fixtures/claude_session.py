#!/usr/bin/env python3
"""Fake Claude Code interactive session process for receiver tests and benchmarks.

This helper is only a load generator / protocol client. It runs as its own OS
process so the receiver hub can verify its PID through lsof + ps + the session
registry file exactly like a real Claude Code process. It never touches cmux
or terminal input.

Protocols:
  legacy  v1 hub (bootstrap/session token in JSON body, 150 ms short poll)
  v2      signed auth headers + long poll
"""
from __future__ import annotations

import argparse
import hashlib
import hmac
import http.client
import json
import os
import secrets
import shutil
import signal
import sys
import threading
import time
import urllib.parse
from pathlib import Path

PROTOCOL_VERSION = "2"


def now_ms() -> int:
    return int(time.time() * 1000)


def write_json_atomic(path: Path, obj: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp." + secrets.token_hex(4))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False)
    os.replace(tmp, path)


class Events:
    def __init__(self, path: str | None):
        self.path = Path(path) if path else None
        self.lock = None
        if self.path:
            self.path.parent.mkdir(parents=True, exist_ok=True)

    def emit(self, **fields) -> None:
        if not self.path:
            return
        record = {"at_ms": now_ms(), "pid": os.getpid(), **fields}
        with self.path.open("a", encoding="utf-8") as f:
            f.write(json.dumps(record, ensure_ascii=False) + "\n")
            f.flush()


class Stats:
    """Periodic lightweight counters for benchmark request-rate measurement."""
    def __init__(self, path: str | None):
        self.path = Path(path) if path else None
        self.lock = threading.Lock()
        self.data = {"polls": 0, "delivered": 0, "registered": False,
                     "poll_errors": 0, "connected": False}
        if self.path:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            t = threading.Thread(target=self._loop, daemon=True)
            t.start()

    def bump(self, key: str, delta: int = 1) -> None:
        if not self.path:
            return
        with self.lock:
            self.data[key] = int(self.data.get(key, 0)) + delta

    def set(self, key: str, value) -> None:
        if not self.path:
            return
        with self.lock:
            self.data[key] = value

    def _loop(self) -> None:
        while True:
            with self.lock:
                snapshot = dict(self.data)
                snapshot["pid"] = os.getpid()
            try:
                write_json_atomic(self.path, snapshot)
            except Exception:
                pass
            time.sleep(0.5)


class ProtocolError(Exception):
    def __init__(self, status: int, data: dict | None, err: str | None = None):
        super().__init__(err or f"status={status}")
        self.status = status
        self.data = data or {}
        self.err = err


class Client:
    def __init__(self, args: argparse.Namespace, events: Events):
        self.args = args
        self.events = events
        self.parsed = urllib.parse.urlparse(args.url)
        self.host = self.parsed.hostname or "127.0.0.1"
        self.port = self.parsed.port or 80
        self.base_path = self.parsed.path.rstrip("/")
        self.key_id: str | None = None
        self.session_secret: str | None = None
        self.keyring: dict[str, str] = {}
        self.server_wait_max_ms = 15000
        self.session_expires_ms = 30000
        self.credential_expires_at_ms = 0
        self.legacy_token: str | None = None

    # ---------- transport ----------
    def request(self, method: str, path: str, body: dict,
                headers: dict | None = None, timeout_s: float = 5.0) -> tuple[int, dict]:
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
        hdrs = {"Content-Type": "application/json", "Connection": "close"}
        if headers:
            hdrs.update(headers)
        conn = http.client.HTTPConnection(self.host, self.port, timeout=timeout_s)
        try:
            conn.request(method, self.base_path + path, body=raw, headers=hdrs)
            resp = conn.getresponse()
            payload = resp.read()
            status = resp.status
        except Exception as exc:
            raise ProtocolError(0, None, str(exc)) from exc
        finally:
            try:
                conn.close()
            except Exception:
                pass
        data = None
        if payload:
            try:
                data = json.loads(payload.decode("utf-8"))
            except Exception:
                data = None
        return status, data

    def signed_request(self, role: str, method: str, path: str, body: dict,
                       timeout_s: float = 5.0) -> tuple[int, dict]:
        raw_body = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        body_hash = hashlib.sha256(raw_body).hexdigest()
        nonce = secrets.token_hex(16)
        ts = str(now_ms())
        if role == "bootstrap":
            key = self.args.bootstrap_token
            key_id = ""
        elif role == "session":
            key = self.session_secret or ""
            key_id = self.key_id or ""
        else:
            key = self.args.control_token or ""
            key_id = ""
        canonical = "\n".join([
            "s2t-receiver-v2", method.upper(), path, role, nonce, ts, body_hash,
        ])
        mac = hmac.new(key.encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256).hexdigest()
        headers = {
            "Content-Type": "application/json",
            "Connection": "close",
            "X-S2T-Protocol": PROTOCOL_VERSION,
            "X-S2T-Role": role,
            "X-S2T-Nonce": nonce,
            "X-S2T-Ts": ts,
            "X-S2T-Mac": mac,
        }
        if key_id:
            headers["X-S2T-Key"] = key_id
        conn = http.client.HTTPConnection(self.host, self.port, timeout=timeout_s)
        try:
            conn.request(method, self.base_path + path, body=raw_body, headers=headers)
            resp = conn.getresponse()
            payload = resp.read()
            status = resp.status
        except Exception as exc:
            raise ProtocolError(0, None, str(exc)) from exc
        finally:
            try:
                conn.close()
            except Exception:
                pass
        data = None
        if payload:
            try:
                data = json.loads(payload.decode("utf-8"))
            except Exception:
                data = None
        return status, data

    # ---------- protocol operations ----------
    def register(self) -> bool:
        if self.args.protocol == "legacy":
            status, data = self.request(
                "POST", "/register", {"bootstrap_token": self.args.bootstrap_token}
            )
        else:
            body = {
                "protocol_version": self.args.protocol_version,
                "template_version": self.args.template_version,
                "capabilities": {"fill": True, "submit": True},
            }
            override = getattr(self.args, "tmux_location_json", None)
            if override:
                try:
                    body["location"] = json.loads(override)
                except Exception:
                    pass
            elif getattr(self.args, "tmux_location", False) or os.environ.get("S2T_TEST_TMUX_REPORT") == "1":
                tmux_env = os.environ.get("TMUX", "")
                pane = os.environ.get("TMUX_PANE", "")
                parts = tmux_env.split(",")
                if len(parts) >= 2 and parts[0] and pane:
                    try:
                        body["location"] = {
                            "type": "tmux",
                            "pane_id": pane,
                            "socket": parts[0],
                            "server_pid": int(parts[1]),
                        }
                    except ValueError:
                        pass
            status, data = self.signed_request("bootstrap", "POST", "/register", body)
        if status == 200 and data and data.get("ok"):
            if self.args.protocol == "legacy":
                self.legacy_token = str(data.get("token"))
            else:
                self.key_id = str(data.get("key_id"))
                self.session_secret = str(data.get("session_secret"))
                self.credential_expires_at_ms = int(data.get("credential_expires_at_ms") or 0)
                self.server_wait_max_ms = int(data.get("server_wait_max_ms") or 15000)
                self.session_expires_ms = int(data.get("session_expires_ms") or 30000)
            self.events.emit(event="registered", protocol=self.args.protocol)
            stats = getattr(self, "stats", None)
            if stats is not None:
                stats.set("registered", True)
            return True
        self.events.emit(event="register_failed", status=status, error=(data or {}).get("error"))
        return False

    def poll(self, wait_ms: int) -> tuple[int, dict]:
        if self.args.protocol == "legacy":
            return self.request("POST", "/poll", {"token": self.legacy_token})
        body = {"wait_ms": wait_ms} if wait_ms > 0 else {}
        timeout_s = self.server_wait_max_ms / 1000.0 + 5.0
        return self.signed_request("session", "POST", "/poll", body, timeout_s=timeout_s)

    def send_result(self, item: dict, ok: bool = True, status: str | None = None,
                    definite: bool = True, code: str | None = None) -> tuple[int, dict]:
        action = item.get("action")
        if status is None:
            status = ("filled" if action == "fill" else "submitted") if ok else "failed"
        body = {
            "request_id": item.get("request_id"),
            "target_version": item.get("target_version"),
            "action": action,
            "ok": ok,
            "status": status,
            "definite": definite,
        }
        if code:
            body["code"] = code
        if self.args.protocol == "legacy":
            body["token"] = self.legacy_token
            payload = dict(body)
            return self.request("POST", "/result", payload)
        return self.signed_request("session", "POST", "/result", body)


def write_registry(args: argparse.Namespace, pid: int) -> Path:
    sessions_dir = Path(args.sessions_dir)
    sessions_dir.mkdir(parents=True, exist_ok=True)
    record = {
        "pid": pid,
        "sessionId": args.session_id,
        "name": args.name,
        "kind": "interactive",
        "status": "idle",
        "cwd": os.getcwd(),
        "version": "2.1.352",
        "peerProtocol": 1,
        "peerFeatures": [],
    }
    path = sessions_dir / f"{pid}.json"
    write_json_atomic(path, record)
    return path


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://127.0.0.1:39271")
    parser.add_argument("--protocol", choices=["auto", "legacy", "v2"], default="v2")
    parser.add_argument("--bootstrap-token", default="")
    parser.add_argument("--control-token", default="")
    parser.add_argument("--template-version", default="0.4.1")
    parser.add_argument("--protocol-version", default="2")
    parser.add_argument("--sessions-dir", required=True)
    parser.add_argument("--session-id", required=True)
    parser.add_argument("--surface-id", required=True)
    parser.add_argument("--workspace-id", default="")
    parser.add_argument("--name", default="fake-claude")
    parser.add_argument("--events", default=None)
    parser.add_argument("--stats-file", default=None)
    parser.add_argument("--no-registry", action="store_true")
    parser.add_argument("--poll-wait-ms", type=int, default=12000)
    parser.add_argument("--omit-wait", action="store_true")
    parser.add_argument("--legacy-poll-interval-ms", type=int, default=150)
    parser.add_argument("--no-poll", action="store_true",
                        help="register then stay alive without polling")
    parser.add_argument("--poll-count", type=int, default=0,
                        help="if >0, stop polling after this many polls and stay alive")
    parser.add_argument("--result-mode", choices=["ok", "drop", "duplicate", "delayed"],
                        default="ok")
    parser.add_argument("--result-delay-ms", type=int, default=120)
    parser.add_argument("--result-ok", choices=["true", "false"], default="true")
    parser.add_argument("--exit-after-register", action="store_true")
    parser.add_argument("--ready-file", default=None)
    parser.add_argument("--info-file", default=None,
                        help="test-only: write key_id/session_secret (0600) after register")
    parser.add_argument("--start-poll-delay-ms", type=int, default=0)
    parser.add_argument("--tmux-location", action="store_true",
                        help="report a tmux location derived from TMUX/TMUX_PANE env")
    parser.add_argument("--tmux-location-json", default=None,
                        help="override location JSON sent in the registration handshake")
    args = parser.parse_args(argv)

    # Ensure the process environment carries the cmux identity the hub reads.
    os.environ["CMUX_SURFACE_ID"] = args.surface_id
    if args.workspace_id:
        os.environ["CMUX_WORKSPACE_ID"] = args.workspace_id

    events = Events(args.events)
    stats = Stats(args.stats_file)
    if not args.no_registry:
        write_registry(args, os.getpid())
    if args.protocol == "auto":
        # Auto means legacy if the URL points at a v1 hub without protocol field;
        # callers should pass explicitly. Default to v2 for tests.
        args.protocol = "v2"

    client = Client(args, events)
    client.stats = stats
    events.emit(event="started", surface_id=args.surface_id, session_id=args.session_id,
                protocol=args.protocol)
    if args.ready_file:
        write_json_atomic(Path(args.ready_file), {"pid": os.getpid(), "ready": True})

    registered = client.register()
    if registered and args.info_file:
        info = {
            "pid": os.getpid(),
            "key_id": client.key_id,
            "session_secret": client.session_secret,
            "server_wait_max_ms": client.server_wait_max_ms,
            "session_expires_ms": client.session_expires_ms,
            "legacy_token": client.legacy_token,
        }
        write_json_atomic(Path(args.info_file), info)
    if not registered:
        # Non-cmux response stops forever; unreachable retries are handled by
        # the caller. Fake session exits so tests can observe quickly.
        return 2
    if args.exit_after_register:
        return 0
    if args.no_poll:
        while True:
            time.sleep(3600)
    if args.start_poll_delay_ms > 0:
        time.sleep(args.start_poll_delay_ms / 1000.0)

    polls = 0
    consecutive_failures = 0
    first_tick = True
    while True:
        if args.protocol == "legacy" and not first_tick:
            time.sleep(args.legacy_poll_interval_ms / 1000.0)
        first_tick = False
        if args.poll_count and polls >= args.poll_count:
            while True:
                time.sleep(3600)
        if args.protocol != "legacy" and client.credential_expires_at_ms:
            if now_ms() > client.credential_expires_at_ms - 2000:
                # Refresh short-lived credential in the same live session.
                if not client.register():
                    time.sleep(0.2)
                    continue
        wait_ms = 0 if args.omit_wait or args.protocol == "legacy" else max(0, min(
            args.poll_wait_ms, client.server_wait_max_ms))
        try:
            stats.bump("polls")
            status, data = client.poll(wait_ms)
            polls += 1
            stats.set("connected", status == 200)
            events.emit(event="poll", status=status, wait_ms=wait_ms)
        except ProtocolError as exc:
            consecutive_failures += 1
            stats.bump("poll_errors")
            stats.set("connected", False)
            events.emit(event="poll_error", error=exc.err)
            if consecutive_failures > 20:
                time.sleep(0.25)
            time.sleep(0.15)
            continue
        if status == 401:
            if args.protocol != "legacy" and (data or {}).get("error") in (
                    "session_expired", "unknown_session", "session_closed"):
                client.session_secret = None
                client.key_id = None
                client.register()
            elif args.protocol == "legacy":
                client.legacy_token = None
                client.register()
            else:
                client.register()
            continue
        if status == 403 and (data or {}).get("error") == "not_in_cmux":
            events.emit(event="stopped_not_in_cmux")
            return 3
        if status == 0 or data is None:
            consecutive_failures += 1
            time.sleep(min(2.0, 0.1 * (2 ** min(consecutive_failures, 5))))
            continue
        consecutive_failures = 0
        if status != 200 or not data.get("ok"):
            if args.protocol == "legacy":
                time.sleep(args.legacy_poll_interval_ms / 1000.0)
            continue
        item = data.get("next")
        if not item:
            continue
        text = item.get("text") or ""
        stats.bump("delivered")
        events.emit(
            event="delivered", request_id=item.get("request_id"),
            target_version=item.get("target_version"), action=item.get("action"),
            text_sha256=hashlib.sha256(text.encode("utf-8")).hexdigest(),
            text_len=len(text), text=text,
        )
        mode = args.result_mode
        if mode == "drop":
            events.emit(event="result_dropped", request_id=item.get("request_id"))
            continue
        if mode == "delayed":
            time.sleep(max(0, args.result_delay_ms) / 1000.0)
        ok = args.result_ok == "true"
        try:
            rstatus, rdata = client.send_result(item, ok=ok)
            events.emit(event="result_sent", request_id=item.get("request_id"),
                        status=rstatus, ok=(rdata or {}).get("ok"),
                        error=(rdata or {}).get("error"))
            if mode == "duplicate":
                rstatus2, rdata2 = client.send_result(item, ok=ok)
                events.emit(event="duplicate_result_sent", request_id=item.get("request_id"),
                            status=rstatus2, ok=(rdata2 or {}).get("ok"),
                            error=(rdata2 or {}).get("error"))
        except ProtocolError as exc:
            events.emit(event="result_error", error=exc.err)


if __name__ == "__main__":
    def _terminate(signum, frame):
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, _terminate)
    signal.signal(signal.SIGINT, _terminate)
    try:
        raise SystemExit(main(sys.argv[1:]))
    except BrokenPipeError:
        raise SystemExit(1)
