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
        ov_loc = override.get("location") if isinstance(override.get("location"), dict) else {}
        if override.get("kind") == "ssh_tty" or ov_loc.get("type") == "ssh_tty":
            tty = ov_loc.get("tty") or "/dev/pts/2"
            tty_short = tty.replace("/dev/", "")
            sess_id = override.get("session_id") or f"tty-sess-{host_id}"
            agent = override.get("agent") or "claude"
            agent_label = {"claude": "Claude", "pi": "Pi", "omp": "OMP"}.get(agent, agent)
            sess_short = "".join(ch for ch in sess_id if ch.isalnum())[:8]
            location = {
                "type": "ssh_tty", "tty": tty,
                "location_id": ov_loc.get("location_id") or f"loc-{host_id}-{tty.replace('/', '_')}",
            }
            cand = {
                "source": "ssh",
                "location": location,
                "tty": tty,
                "short_id": tty_short,
                "session_id": sess_id,
                "agent": agent,
                "generation": override.get("generation", 3),
                "actions": override.get("actions") or {"fill": True, "submit": True},
                "capability_reason": override.get("capability_reason"),
                "receiver_status": "connected",
                "receiver_ready": True,
                "delivery_status": "connected",
                "delivery_status_text": "已连接",
                "terminal": {"kind": "ssh_tty", "tty": tty},
                "metadata_only": True,
                "screen_preview": False,
                "label": f"{host_alias} · SSH · {tty_short} · {agent_label} · {sess_short}",
                "cwd": override.get("cwd") or "/remote/project",
            }
            for k, v in override.items():
                if k not in ("kind", "location"):
                    cand[k] = v
            return cand
        merged = dict(default)
        merged.update(override)
        if isinstance(override.get("location"), dict):
            merged["location"] = {**default["location"], **override["location"]}
        return merged
    return default


def loc_match(a: dict, b: dict) -> bool:
    if not isinstance(a, dict) or not isinstance(b, dict):
        return False
    if a.get("type") != b.get("type"):
        return False
    if a.get("type") == "ssh_tty":
        return bool(a.get("location_id")) and a.get("location_id") == b.get("location_id") \
            and a.get("tty") == b.get("tty")
    if a.get("type") == "tmux":
        return (str(a.get("pane_id")) == str(b.get("pane_id"))
                and str(a.get("socket")) == str(b.get("socket"))
                and str(a.get("server_pid")) == str(b.get("server_pid"))
                and str(a.get("server_start")) == str(b.get("server_start")))
    return False


def make_binding(loc: dict, target: dict, host_id: str, actions=None, gen=None) -> dict:
    actions = actions if actions is not None else target.get("actions") or {"fill": True, "submit": True}
    gen = gen if gen is not None else target.get("generation")
    if loc.get("type") == "ssh_tty":
        tty = loc.get("tty")
        clean_loc = {"type": "ssh_tty", "tty": tty, "location_id": loc.get("location_id")}
        b = {
            "session_id": target.get("session_id"),
            "agent": target.get("agent") or "claude",
            "generation": gen,
            "location": clean_loc,
            "actions": actions,
            "tty": tty,
            "terminal": {"kind": "ssh_tty", "tty": tty},
            "host_instance": f"inst-{host_id}",
            "metadata_only": True,
            "screen_preview": False,
            "foreground": True,
        }
        return b
    return {
        "session_id": target.get("session_id"),
        "agent": target.get("agent") or "claude",
        "generation": gen,
        "location": loc,
        "actions": actions,
        "session_name": "remote", "window_name": "claude",
        "window_index": 0, "pane_index": 0, "pane_tty": loc.get("pane_tty"),
        "visible": True, "attached": True, "hidden_reason": None,
        "terminal": {"kind": "tmux", "session": "remote", "window": "claude",
                      "window_index": 0, "pane": loc.get("pane_id"), "pane_index": 0},
        "host_instance": f"inst-{host_id}",
    }


def hub_state_for(host_id: str, fault: dict) -> dict:
    path = state_dir() / f"{host_id}-hub.json"
    default = {
        "online": True,
        "capabilities": ["tmux_v1", "multi_agent_v1", "ssh_tty_v1"],
        "version": "2.2.0",
        "backend": "go",
        "sessions": [],
        "candidates": None,
    }
    data = load_json(path, None)
    if isinstance(data, dict):
        merged = dict(default)
        merged.update(data)
        return merged
    override = fault.get("hub")
    if isinstance(override, dict):
        merged = dict(default)
        merged.update(override)
        return merged
    cand = host_candidate(host_id, f"fake-{host_id}", fault)
    sess = [{
        "location": cand["location"], "session_id": cand["session_id"],
        "agent": cand["agent"], "generation": cand["generation"],
        "actions": ["fill", "submit"] if cand.get("actions", {}).get("submit", True) else ["fill"],
        "live": True, "foreground": True, "capability_reason": None,
    }] if fault.get("hub_default_session", True) else []
    default["sessions"] = sess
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
        with open(state_dir() / f"{host_id}-ops.jsonl", "a", encoding="utf-8") as of:
            of.write(json.dumps({"op": op, "rid": rid}) + "\n")
        if op not in ("list", "status", "verify", "preview", "deliver", "diagnose"):
            write_frame({"ok": False, "rid": rid, "op": op, "code": "unsupported_op",
                         "reason": "unsupported_op", "status": "failed", "definite": True})
            return 2
        if op == "list":
            if fault.get("list_error"):
                write_frame({"ok": True, "rid": rid, "op": "list", "host": f"fake-{host_id}",
                             "instance_id": f"inst-{host_id}", "candidates": [],
                             "provider_error": fault.get("list_error")})
                return 0
            hub_file = state_dir() / f"{host_id}-hub.json"
            if hub_file.exists():
                hub_list = load_json(hub_file, {})
                candidates = []
                for s in (hub_list.get("sessions") or []) if hub_list.get("online", True) else []:
                    loc = s.get("location") or {}
                    sid = s.get("session_id") or ""
                    al = {"claude": "Claude", "pi": "Pi", "omp": "OMP"}.get(s.get("agent"), s.get("agent"))
                    ss = "".join(ch for ch in sid if ch.isalnum())[:8]
                    acts = s.get("actions") or []
                    if isinstance(acts, list):
                        acts = {"fill": "fill" in acts, "submit": "submit" in acts}
                    if loc.get("type") == "ssh_tty":
                        tty = loc.get("tty") or ""
                        tshort = tty.replace("/dev/", "")
                        candidates.append({
                            "source": "ssh", "location": loc, "tty": tty, "short_id": tshort,
                            "session_id": sid, "agent": s.get("agent") or "claude",
                            "generation": s.get("generation"), "actions": acts,
                            "capability_reason": s.get("capability_reason"),
                            "receiver_status": "connected" if s.get("live", True) else "unregistered",
                            "delivery_status": "connected" if s.get("live", True) else "unregistered",
                            "label": f"{host_alias} · SSH · {tshort} · {al} · {ss}",
                            "terminal": {"kind": "ssh_tty", "tty": tty},
                            "metadata_only": True, "screen_preview": False,
                        })
                    else:
                        cand = host_candidate(host_id, host_alias, fault)
                        cand["location"] = loc
                        cand["session_id"] = sid
                        cand["generation"] = s.get("generation")
                        candidates.append(cand)
            elif isinstance(fault.get("candidates"), list):
                candidates = fault["candidates"]
            else:
                candidates = [host_candidate(host_id, host_alias, fault)]
                if isinstance(fault.get("extra_candidates"), list):
                    for ec in fault["extra_candidates"]:
                        candidates.append(ec if isinstance(ec, dict) else {})
            write_frame({"ok": True, "rid": rid, "op": "list", "host": f"fake-{host_id}",
                         "instance_id": f"inst-{host_id}", "candidates": candidates,
                         "helper_capabilities": ["ssh_tty_v1", "read_only_status_v1"],
                         "hub_capabilities": ["tmux_v1", "multi_agent_v1", "ssh_tty_v1"]})
            return 0
        if op == "status":
            if fault.get("status_unsupported"):
                write_frame({"ok": False, "rid": rid, "op": "status", "code": "unsupported_op",
                             "reason": "unsupported_op", "status": "failed", "definite": True})
                return 2
            sdelay = int(fault.get("status_delay_ms") or 0)
            if sdelay > 0:
                time.sleep(sdelay / 1000.0)
            hub = hub_state_for(host_id, fault)
            base_reply = {
                "ok": True, "rid": rid, "op": "status", "host": f"fake-{host_id}",
                "instance_id": f"inst-{host_id}",
                "helper_capabilities": ["ssh_tty_v1", "read_only_status_v1"],
                "hub_capabilities": hub.get("capabilities") or [],
            }
            if isinstance(fault.get("status_response"), dict):
                base_reply.update(fault["status_response"])
                if base_reply.get("status") == "ok" and isinstance(base_reply.get("binding"), dict):
                    pass
                write_frame(base_reply)
                return 0
            if not hub.get("online", True):
                base_reply.update({
                    "hub_online": False, "hub_error": "hub_unavailable",
                    "hub_capabilities": [], "status": "offline", "ready": False,
                    "reason": "hub_unavailable",
                    "next_step": "远端 Hub 未运行（只读查询不会自动启动）",
                })
                write_frame(base_reply)
                return 0
            base_reply["hub_online"] = True
            base_reply["hub"] = {
                "instance_id": f"inst-{host_id}",
                "version": hub.get("version") or "2.2.0",
                "backend": hub.get("backend") or "go",
            }
            target = frame.get("target")
            if not isinstance(target, dict):
                write_frame(base_reply)
                return 0
            tloc = target.get("location") or {}
            sessions = hub.get("sessions") or []
            caps = hub.get("capabilities") or []
            match = None
            same_place_other = False
            for s in sessions:
                sloc = s.get("location") or {}
                if s.get("session_id") == target.get("session_id") and loc_match(sloc, tloc):
                    match = s
                    break
                if loc_match(sloc, tloc) or (sloc.get("type") == tloc.get("type") and sloc.get("type") == "ssh_tty"
                        and sloc.get("tty") == tloc.get("tty")):
                    same_place_other = True
            st_status, st_reason, st_ready = "ok", "ok", True
            next_step = None
            if tloc.get("type") == "ssh_tty" and "ssh_tty_v1" not in caps:
                st_status, st_reason, st_ready = "capability_blocked", "hub_ssh_tty_unsupported", False
                next_step = "升级远端 Go Hub 后重试"
            elif match is None:
                if same_place_other:
                    st_status, st_reason, st_ready = "identity_stale", "location_replaced", False
                    next_step = "终端已登录新实例，请重新 :S2TTarget 选择目标"
                else:
                    st_status, st_reason, st_ready = "unregistered", "session_not_registered", False
                    next_step = "确认目标 Agent 接收插件/扩展已加载后重试"
            elif match.get("live") is False:
                st_status, st_reason, st_ready = "unregistered", "session_not_live", False
            elif match.get("generation") is not None and target.get("generation") is not None \
                    and str(match.get("generation")) != str(target.get("generation")):
                st_status, st_reason, st_ready = "identity_stale", "generation_changed", False
                next_step = "目标已重连，请重新 :S2TTarget 选择目标"
            elif match.get("capability_reason"):
                st_status, st_reason, st_ready = "capability_blocked", match["capability_reason"], False
            elif match.get("foreground") is False:
                st_status, st_reason, st_ready = "backgrounded", "not_foreground", False
                next_step = "目标当前不在前台，切回目标终端后重试"
            acts_raw = match.get("actions") if match else None
            if isinstance(acts_raw, list):
                acts_dict = {"fill": "fill" in acts_raw, "submit": "submit" in acts_raw}
            elif isinstance(acts_raw, dict):
                acts_dict = acts_raw
            else:
                acts_dict = {"fill": True, "submit": True}
            if st_ready and not (acts_dict.get("fill") or acts_dict.get("submit")):
                st_status, st_reason, st_ready = "capability_blocked", "no_verified_action", False
            base_reply.update({
                "ready": st_ready, "status": st_status, "reason": st_reason,
                "next_step": next_step, "actions": acts_dict,
                "foreground": (match.get("foreground") if match else None),
            })
            if st_ready and match:
                gen = match.get("generation")
                loc_out = dict(match["location"])
                b = make_binding(loc_out, target, host_id, actions=acts_dict, gen=gen)
                b["foreground"] = match.get("foreground", True)
                if tloc.get("type") != "ssh_tty":
                    b["visible"] = True
                base_reply["binding"] = b
            else:
                base_reply["observed_generation"] = match.get("generation") if match else None
            write_frame(base_reply)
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
            loc0 = target.get("location") or {}
            binding = make_binding(loc0, target, host_id)
            is_tty = loc0.get("type") == "ssh_tty"
            reply = {
                "ok": True, "rid": rid, "op": "preview", "host": f"fake-{host_id}",
                "instance_id": f"inst-{host_id}", "ready": True, "status": "ok",
                "flashed": (not is_tty) and frame.get("flash") is not False,
                "background": False, "reason": None,
                "label": frame.get("label"), "binding": binding,
            }
            if is_tty:
                reply["metadata_only"] = True
                reply["screen_preview"] = False
            else:
                reply["visible"] = True
            write_frame(reply)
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
                vstatus = ("capability_blocked" if "unsupported" in str(reason)
                           else "identity_stale" if reason in ("generation_changed", "session_replaced", "location_replaced")
                           else "backgrounded" if reason == "not_foreground" else "failed")
                write_frame({"ok": True, "rid": rid, "op": "verify", "host": f"fake-{host_id}",
                             "instance_id": f"inst-{host_id}", "ready": False,
                             "status": vstatus,
                             "reason": reason, "code": reason, "next_step": "升级远端接收端或重选目标"})
                return 0
            loc = target.get("location") or {}
            acts_ov = fault.get("verify_actions")
            gen_v = target.get("generation")
            loc_v = loc
            if loc.get("type") == "ssh_tty":
                hub = hub_state_for(host_id, fault)
                caps = hub.get("capabilities") or []
                sessions = hub.get("sessions") or []
                match = None
                for s in sessions:
                    if s.get("session_id") == target.get("session_id") and loc_match(s.get("location") or {}, loc):
                        match = s
                        break
                vstat, vreas = None, None
                if not hub.get("online", True):
                    vstat, vreas = "offline", "hub_unavailable"
                elif "ssh_tty_v1" not in caps:
                    vstat, vreas = "capability_blocked", "hub_ssh_tty_unsupported"
                elif match is None:
                    vstat, vreas = "identity_stale", "location_replaced"
                elif match.get("live") is False:
                    vstat, vreas = "unregistered", "session_not_live"
                elif gen_v is None or str(match.get("generation")) != str(gen_v):
                    vstat, vreas = "identity_stale", "generation_changed"
                elif match.get("foreground") is False:
                    vstat, vreas = "backgrounded", "not_foreground"
                if vstat:
                    write_frame({"ok": True, "rid": rid, "op": "verify", "host": f"fake-{host_id}",
                                 "instance_id": f"inst-{host_id}", "ready": False,
                                 "status": vstat, "reason": vreas, "code": vreas,
                                 "next_step": "重新选择目标或检查远端接收端"})
                    return 0
                if acts_ov is None:
                    ma = match.get("actions") or ["fill", "submit"]
                    acts_ov = ({"fill": "fill" in ma, "submit": "submit" in ma}
                               if isinstance(ma, list) else ma)
                gen_v = match.get("generation")
                loc_v = match.get("location") or loc
            binding = make_binding(loc_v, target, host_id, actions=acts_ov, gen=gen_v)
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
                       "auth_token": "tok-" + str(rid), "target": target, "binding": binding}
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
            cur_acts = fault.get("deliver_actions") or context.get("binding", {}).get("actions") or {"fill": True, "submit": True}
            if isinstance(cur_acts, dict):
                act_ok = cur_acts.get(action) is True
            else:
                act_ok = action in cur_acts
            if not act_ok:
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
                "location": context["target"].get("location"),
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
