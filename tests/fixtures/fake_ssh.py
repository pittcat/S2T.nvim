#!/usr/bin/env python3
"""Fake ssh transport for offline SSH target tests.

Simulates one or more remote hosts speaking the s2t remote helper JSON-frame
protocol over stdio. Fault modes are read from a JSON file on every invocation
so tests can inject host-key, availability, framing, lost-receipt and
delayed-receipt failures deterministically. This is a protocol/fault simulator,
not a substitute for real OpenSSH or real receiver processes.
"""
from __future__ import annotations

import atexit
import json
import os
import secrets
import signal
import sys
import time
from pathlib import Path

MAX_FRAME = 65536


def state_dir() -> Path:
    return Path(os.environ.get("FAKE_SSH_DIR", "/tmp/fake-ssh-state"))


def load_json(path: Path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def write_json(path: Path, obj) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp." + secrets.token_hex(4))
    tmp.write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


def read_frame(stream) -> dict | None:
    line = stream.readline(MAX_FRAME + 2)
    if not line:
        return None
    if len(line) > MAX_FRAME + 1 or (len(line) == MAX_FRAME + 1 and not line.endswith(b"\n")):
        raise ValueError("frame_too_large")
    if not line.endswith(b"\n") and len(line) >= MAX_FRAME + 1:
        raise ValueError("frame_too_large")
    try:
        obj = json.loads(line.decode("utf-8"))
    except Exception:
        raise ValueError("invalid_json")
    if not isinstance(obj, dict):
        raise ValueError("invalid_frame")
    return obj


def write_frame(obj: dict) -> None:
    raw = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    sys.stdout.buffer.write(raw + b"\n")
    sys.stdout.buffer.flush()


def pid_trackers():
    pids = state_dir() / "pids"
    pids.mkdir(parents=True, exist_ok=True)
    pidfile = pids / f"{os.getpid()}.pid"
    try:
        pidfile.write_text(str(os.getpid()), encoding="utf-8")
    except Exception:
        pass

    def cleanup(*_):
        try:
            if pidfile.exists():
                pidfile.unlink()
        except Exception:
            pass
        raise SystemExit(0)

    def on_term(signum, frame):
        cleanup()

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)
    atexit.register(lambda: pidfile.exists() and pidfile.unlink())
    return pidfile


def host_candidate(host_id: str, host_alias: str, fault: dict) -> dict:
    override = fault.get("candidate") if isinstance(fault.get("candidate"), dict) else {}
    default = {
        "source": "tmux",
        "location": {
            "type": "tmux", "pane_id": "%3", "tmux_session_id": "$1", "window_id": "@2",
            "pane_tty": f"/dev/ttys{ord(host_id[-1]) if host_id else 1}",
            "socket": f"/tmp/fake-tmux-{host_id}", "server_pid": 1000 + ord(host_id[-1]),
            "server_start": f"start-{host_id}",
        },
        "pane_id": "%3", "pane_tty": f"/dev/ttys{ord(host_id[-1]) if host_id else 1}",
        "short_id": "%3", "session_name": f"remote-{host_id}",
        "session_title": f"remote-{host_id}", "window_name": "claude",
        "window_title": "claude", "window_index": 0, "pane_index": 0,
        "attached": True, "visible": True, "available": True,
        "require_reselect": False, "reason": None, "hidden_reason": None,
        "label": f"remote-{host_id} · claude · %3",
        "terminal": {"kind": "tmux", "session": f"remote-{host_id}", "window": "claude",
                      "window_index": 0, "pane": "%3", "pane_index": 0},
        "agent": "claude", "session_id": f"sess-{host_id}", "generation": 5,
        "actions": {"fill": True, "submit": True},
        "receiver_status": "connected", "receiver_ready": True,
        "receiver_reason": "ok", "receiver_next_step": "ok",
        "receiver_status_text": "已连接", "delivery_status": "connected",
        "delivery_status_text": "已连接", "delivery_reason": "ok",
        "delivery_next_step": "ok",
    }
    if override:
        merged = dict(default)
        merged.update(override)
        if isinstance(override.get("location"), dict):
            merged["location"] = {**default["location"], **override["location"]}
        return merged
    return default


def handle_normal(host_id: str, host_alias: str, fault: dict, reader_fd: int) -> int:
    import io
    stream = os.fdopen(reader_fd, "rb", buffering=0)
    buffered = bytearray()

    def read_frame_local():
        while True:
            idx = buffered.find(b"\n")
            if idx >= 0:
                line = bytes(buffered[:idx])
                del buffered[:idx + 1]
                if len(line) > MAX_FRAME:
                    raise ValueError("frame_too_large")
                try:
                    obj = json.loads(line.decode("utf-8"))
                except Exception:
                    raise ValueError("invalid_json")
                if not isinstance(obj, dict):
                    raise ValueError("invalid_frame")
                return obj
            chunk = stream.read(4096)
            if not chunk:
                return None
            buffered.extend(chunk)
            if len(buffered) > MAX_FRAME + 1:
                raise ValueError("frame_too_large")

    context = None
    while True:
        try:
            frame = read_frame_local()
        except ValueError as exc:
            try:
                write_frame({"ok": False, "rid": None, "op": None, "code": str(exc),
                             "reason": str(exc), "status": "failed", "definite": True})
            except Exception:
                pass
            return 2
        if frame is None:
            return 0
        op = frame.get("op")
        rid = frame.get("rid")
        delay = int(fault.get("delay_ready_ms") or 0)
        if delay > 0 and op != "deliver":
            time.sleep(delay / 1000.0)
        if op not in ("list", "verify", "preview", "deliver", "diagnose"):
            write_frame({"ok": False, "rid": rid, "op": op, "code": "unsupported_op",
                         "reason": "unsupported_op", "status": "failed", "definite": True})
            return 2
        if op == "list":
            if fault.get("list_error"):
                write_frame({"ok": True, "rid": rid, "op": "list", "host": f"fake-{host_id}",
                             "instance_id": f"inst-{host_id}", "candidates": [],
                             "provider_error": fault.get("list_error")})
                return 0
            candidates = [host_candidate(host_id, host_alias, fault)]
            write_frame({"ok": True, "rid": rid, "op": "list", "host": f"fake-{host_id}",
                         "instance_id": f"inst-{host_id}", "candidates": candidates,
                         "hub_capabilities": ["tmux_v1", "multi_agent_v1"]})
            return 0
        if op == "preview":
            target = frame.get("target")
            if not isinstance(target, dict):
                cand = host_candidate(host_id, host_alias, fault)
                loc = cand["location"]
                pane = {
                    "pane_id": loc["pane_id"], "pane_tty": loc["pane_tty"],
                    "tmux_session_id": loc["tmux_session_id"], "window_id": loc["window_id"],
                    "pane_pid": 4321, "session_name": cand["session_name"],
                    "window_name": cand["window_name"], "window_index": 0,
                    "pane_index": 0, "attached": True, "visible": True,
                    "hidden_reason": None, "session_attached": 1,
                    "window_active": True, "pane_active": True,
                    "current_command": "claude", "title": "claude",
                }
                state = {
                    "source": "tmux", "host": host_alias,
                    "socket": loc["socket"], "server_pid": loc["server_pid"],
                    "server_start": loc["server_start"],
                    "panes": {loc["pane_id"]: pane}, "order": [loc["pane_id"]],
                }
                write_frame({"ok": True, "rid": rid, "op": "preview", "host": f"fake-{host_id}",
                             "instance_id": f"inst-{host_id}", "state": state})
                return 0
            binding = {
                "session_id": target.get("session_id"),
                "agent": target.get("agent") or "claude",
                "generation": target.get("generation"),
                "location": target.get("location"),
                "actions": {"fill": True, "submit": True},
                "session_name": "remote", "window_name": "claude",
                "window_index": 0, "pane_index": 0,
                "pane_tty": (target.get("location") or {}).get("pane_tty"),
                "visible": True, "attached": True, "hidden_reason": None,
                "terminal": {"kind": "tmux", "session": "remote", "window": "claude",
                              "window_index": 0,
                              "pane": (target.get("location") or {}).get("pane_id"),
                              "pane_index": 0},
                "host_instance": f"inst-{host_id}",
            }
            write_frame({"ok": True, "rid": rid, "op": "preview", "host": f"fake-{host_id}",
                         "instance_id": f"inst-{host_id}", "ready": True, "status": "ok",
                         "visible": True, "flashed": frame.get("flash") is not False,
                         "background": False, "reason": None,
                         "label": frame.get("label"), "binding": binding})
            return 0
        if op == "diagnose":
            write_frame({"ok": True, "rid": rid, "op": "diagnose", "host": f"fake-{host_id}",
                         "instance_id": f"inst-{host_id}", "system": {"platform": "linux"},
                         "installed": {}, "restart_required": False})
            return 0
        if op == "verify":
            target = frame.get("target")
            if not isinstance(target, dict) or not isinstance(target.get("location"), dict):
                write_frame({"ok": True, "rid": rid, "op": "verify", "host": f"fake-{host_id}",
                             "instance_id": f"inst-{host_id}", "ready": False,
                             "status": "failed", "reason": "invalid_target", "code": "invalid_target"})
                return 0
            if fault.get("verify_not_ready"):
                reason = fault.get("verify_not_ready")
                write_frame({"ok": True, "rid": rid, "op": "verify", "host": f"fake-{host_id}",
                             "instance_id": f"inst-{host_id}", "ready": False,
                             "status": "capability_blocked" if "unsupported" in str(reason) else "failed",
                             "reason": reason, "code": reason, "next_step": "升级远端接收端或重选目标"})
                return 0
            loc = target.get("location") or {}
            binding = {
                "session_id": target.get("session_id"),
                "agent": target.get("agent") or "claude",
                "generation": target.get("generation"),
                "location": loc,
                "actions": {"fill": True, "submit": True},
                "session_name": "remote", "window_name": "claude",
                "window_index": 0, "pane_index": 0, "pane_tty": loc.get("pane_tty"),
                "visible": True, "attached": True, "hidden_reason": None,
                "terminal": {"kind": "tmux", "session": "remote", "window": "claude",
                              "window_index": 0, "pane": loc.get("pane_id"), "pane_index": 0},
                "host_instance": f"inst-{host_id}",
            }
            resp_rid = "wrong-rid" if fault.get("ready_wrong_rid") else rid
            reply = {
                "ok": True, "rid": resp_rid, "op": "verify", "ready": True,
                "host": f"fake-{host_id}", "instance_id": f"inst-{host_id}",
                "hub": {"instance_id": f"inst-{host_id}", "backend": "go"},
                "binding": binding, "auth_token": "tok-" + str(rid),
            }
            if fault.get("missing_instance"):
                reply.pop("instance_id", None)
            write_frame(reply)
            context = {"rid": rid, "host": f"fake-{host_id}", "instance_id": f"inst-{host_id}",
                       "auth_token": "tok-" + str(rid), "target": target}
            continue
        if op == "deliver":
            if not context:
                write_frame({"ok": False, "rid": rid, "op": "deliver", "code": "not_verified",
                             "reason": "not_verified", "status": "failed", "definite": True})
                return 2
            if frame.get("rid") != context["rid"]:
                write_frame({"ok": False, "rid": rid, "op": "deliver", "code": "rid_mismatch",
                             "reason": "rid_mismatch", "status": "failed", "definite": True})
                return 2
            if frame.get("auth_token") != context["auth_token"]:
                write_frame({"ok": False, "rid": rid, "op": "deliver",
                             "code": "authorization_invalid", "reason": "authorization_invalid",
                             "status": "failed", "definite": True})
                return 2
            request_id = frame.get("request_id") or rid
            action = frame.get("action")
            text = frame.get("text")
            target_version = frame.get("target_version")
            if action not in ("fill", "submit") or not isinstance(text, str) or not text.strip():
                write_frame({"ok": False, "rid": rid, "op": "deliver", "code": "invalid_request",
                             "reason": "invalid_request", "status": "failed", "definite": True})
                return 2
            if action not in (context.get("binding", {}).get("actions") or {"fill": True, "submit": True}):
                write_frame({"ok": False, "rid": rid, "op": "deliver", "code": "unsupported_action",
                             "reason": "unsupported_action", "status": "failed", "definite": True})
                return 0
            if fault.get("deliver_reject"):
                code = fault.get("deliver_reject") if isinstance(fault.get("deliver_reject"), str) else "target_changed"
                write_frame({"ok": False, "rid": rid, "op": "deliver", "code": code,
                             "reason": code, "status": "failed", "definite": True,
                             "message": "目标已变化，未发送"})
                return 0
            if fault.get("drop_deliver"):
                return 255
            hosts_file = state_dir() / f"{host_id}.json"
            host_state = load_json(hosts_file, {"messages": []})
            messages = host_state.setdefault("messages", [])
            messages.append({
                "request_id": request_id, "action": action, "text": text,
                "target_version": target_version, "session_id": context["target"].get("session_id"),
                "at_ms": int(time.time() * 1000),
            })
            write_json(hosts_file, host_state)
            delay = int(fault.get("deliver_delay_ms") or 0)
            if delay > 0:
                time.sleep(delay / 1000.0)
            if fault.get("drop_receipt"):
                return 0
            receipt = {
                "request_id": request_id, "target_version": target_version, "action": action,
                "ok": True, "status": "filled" if action == "fill" else "submitted",
                "definite": True,
            }
            resp_rid = rid
            if fault.get("wrong_receipt_version"):
                receipt["target_version"] = (int(target_version) if isinstance(target_version, int) else 1) + 1
            if fault.get("wrong_receipt_request_id"):
                receipt["request_id"] = "other-request"
            if fault.get("wrong_receipt_rid"):
                resp_rid = "wrong-rid"
            write_frame({
                "ok": True, "rid": resp_rid, "op": "deliver", "request_id": request_id,
                "host": context["host"], "instance_id": context["instance_id"],
                "receipt": receipt,
            })
            return 0


def main() -> int:
    args = sys.argv[1:]
    log_path = os.environ.get("FAKE_SSH_LOG")
    alias = args[-2] if len(args) >= 2 else (args[-1] if args else "")
    remote_cmd = args[-1] if args else ""
    if log_path:
        try:
            with open(log_path, "a", encoding="utf-8") as f:
                f.write(json.dumps({"alias": alias, "argv": args, "remote_command": remote_cmd},
                                   ensure_ascii=False) + "\n")
        except Exception:
            pass
    if alias.startswith("-"):
        sys.stderr.write("ssh: illegal option -- " + alias + "\n")
        return 255
    mapping = load_json(Path(os.environ.get("FAKE_SSH_MAP", "")), {}) if os.environ.get("FAKE_SSH_MAP") else {}
    host_id = mapping.get(alias)
    if not host_id:
        sys.stderr.write(f"ssh: Could not resolve hostname {alias}: nodename nor servname provided\n")
        return 255
    pid_trackers()
    faults = load_json(state_dir() / "faults.json", {}) if (state_dir() / "faults.json").exists() else {}
    fault = faults.get(alias) or faults.get(host_id) or {}
    if not isinstance(fault, dict):
        fault = {}
    mode = fault.get("mode")
    if mode == "host_key_changed":
        sys.stderr.write("@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n"
                         "@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @\n"
                         "Host key verification failed.\n")
        return 255
    if mode == "helper_missing":
        sys.stderr.write("bash: python3: command not found\n")
        return 127
    if mode == "unreachable":
        sys.stderr.write(f"ssh: Could not resolve hostname {alias}: nodename nor servname provided\n")
        return 255
    if mode == "garbage":
        sys.stdout.write("Welcome to fake host\n{this is not json\n")
        sys.stdout.flush()
        return 0
    if mode == "oversize_stdout":
        sys.stdout.write("x" * 70000 + "\n")
        sys.stdout.flush()
        return 0
    if mode == "drop_before_ready":
        return 255
    return handle_normal(host_id, alias, fault, sys.stdin.fileno())


if __name__ == "__main__":
    raise SystemExit(main())
