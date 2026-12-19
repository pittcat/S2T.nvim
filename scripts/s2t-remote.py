#!/usr/bin/env python3
"""Remote stdio helper for S2T.nvim SSH tmux targets (KTD4/KTD5).

Launched over a fixed OpenSSH command (no PTY). Speaks length-limited
newline-delimited JSON frames on stdin/stdout. Supported operations:
  list, verify, preview, deliver, diagnose
The helper reads only the invoking user's private receiver state, talks to the
loopback receiver hub with the existing v2 signed/connection-proof protocol,
and never logs or echoes prompt text or long-term secrets.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import platform
import secrets
import select
import shutil
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path

PROTOCOL = 1
MAX_FRAME_BYTES = 65536
HUB_SERVICE = "s2t-claude-receiver"
HUB_PROTOCOL = 2
HUB_CAPABILITIES_TMUX = "tmux_v1"
HUB_CAPABILITIES_MULTI = "multi_agent_v1"

PANE_FORMAT = "\t".join([
    "#{pane_id}", "#{pane_tty}", "#{session_id}", "#{window_id}", "#{pane_pid}",
    "#{session_name}", "#{window_name}", "#{window_index}", "#{pane_index}",
    "#{session_attached}", "#{window_active}", "#{pane_active}",
    "#{pane_current_command}", "#{pane_title}",
])


def data_dir() -> Path:
    override = os.environ.get("S2T_REMOTE_DATA_DIR")
    if override:
        return Path(override).expanduser()
    xdg = os.environ.get("XDG_DATA_HOME")
    base = Path(xdg) / "nvim" if xdg else Path.home() / ".local" / "share" / "nvim"
    return base / "s2t"


def state_path() -> Path:
    override = os.environ.get("S2T_REMOTE_STATE_FILE")
    if override:
        return Path(override).expanduser()
    return data_dir() / "claude-receiver.json"


def config_path() -> Path:
    return data_dir() / "config.json"


def read_json(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None


def load_private_state():
    path = state_path()
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None, "unconfigured", "state_missing"
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        return None, "state_insecure", "state_not_regular_file"
    if st.st_uid != os.getuid():
        return None, "state_insecure", "state_not_owned"
    if st.st_mode & 0o077:
        return None, "state_insecure", "state_world_or_group_accessible"
    data = read_json(path)
    if not isinstance(data, dict):
        return None, "state_corrupt", "invalid_json"
    if data.get("protocol") != HUB_PROTOCOL:
        return None, "legacy_state", "protocol_mismatch"
    for key in ("port", "url", "bootstrap_token", "control_token", "instance_id"):
        if not data.get(key):
            return None, "state_corrupt", "missing_" + key
    return data, None, None


# ---------- hub client ----------
def http_json(port: int, method: str, path: str, raw: bytes | None = None,
              headers: dict | None = None, timeout: float = 2.0):
    import http.client
    conn = http.client.HTTPConnection("127.0.0.1", int(port), timeout=timeout)
    try:
        conn.request(method, path, body=raw, headers=headers or {})
        resp = conn.getresponse()
        data = resp.read()
        try:
            parsed = json.loads(data.decode("utf-8")) if data else None
        except Exception:
            parsed = None
        return resp.status, parsed
    except Exception:
        return 0, None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def health_proof(secret: str, challenge: str) -> str:
    msg = ("s2t-health-v2\n" + challenge).encode("utf-8")
    return hmac.new(secret.encode("utf-8"), msg, hashlib.sha256).hexdigest()


def probe_hub(state: dict, timeout: float = 0.5):
    challenge = secrets.token_hex(16)
    status, data = http_json(
        state["port"], "GET", "/health?challenge=" + challenge, timeout=timeout
    )
    if status != 200 or not isinstance(data, dict):
        return None, "hub_unavailable"
    if data.get("service") != HUB_SERVICE:
        return None, "unknown_listener"
    if data.get("protocol") != HUB_PROTOCOL:
        return None, "legacy_hub"
    if data.get("instance_id") != state.get("instance_id"):
        return None, "identity_mismatch"
    if data.get("challenge") != challenge or data.get("proof") != health_proof(
            str(state.get("control_token", "")), challenge):
        return None, "identity_mismatch"
    return data, None


def signed_post(state: dict, path: str, payload: dict, timeout: float = 3.0):
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    nonce = secrets.token_hex(16)
    ts = str(int(time.time() * 1000))
    canonical = "\n".join([
        "s2t-receiver-v2", "POST", path, "control", nonce, ts,
        hashlib.sha256(raw).hexdigest(),
    ])
    mac = hmac.new(str(state["control_token"]).encode("utf-8"),
                   canonical.encode("utf-8"), hashlib.sha256).hexdigest()
    headers = {
        "Content-Type": "application/json",
        "Connection": "close",
        "X-S2T-Protocol": str(HUB_PROTOCOL),
        "X-S2T-Role": "control",
        "X-S2T-Nonce": nonce,
        "X-S2T-Ts": ts,
        "X-S2T-Mac": mac,
    }
    return http_json(state["port"], "POST", path, raw=raw, headers=headers, timeout=timeout)


def hub_script_candidates():
    env = os.environ.get("S2T_REMOTE_HUB_SCRIPT")
    out = []
    if env:
        out.append(Path(env))
    here = Path(__file__).resolve()
    out += [
        here.with_name("claude_receiver_hub.py"),
        here.parent.parent / "lua" / "s2t" / "output" / "claude_receiver_hub.py",
        data_dir() / "bin" / "claude_receiver_hub.py",
    ]
    return out


def go_binary_candidates():
    env = os.environ.get("S2T_REMOTE_HUB_BIN")
    out = []
    if env:
        out.append(Path(env))
    out.append(data_dir() / "bin" / "s2t-receiver-hub")
    return out


def ensure_hub(state: dict, state_file: Path):
    health, err = probe_hub(state, timeout=0.4)
    if health:
        return health, None
    if err in ("identity_mismatch", "legacy_hub", "unknown_listener"):
        return None, err
    cmd = None
    go_bin = None
    for candidate in go_binary_candidates():
        if candidate.is_file() and os.access(candidate, os.X_OK):
            go_bin = candidate
            break
    cfg = read_json(config_path()) or {}
    backend = (((cfg.get("output") or {}).get("cmux") or {}).get("claude_receiver") or {}).get("backend")
    if go_bin is not None and backend != "python":
        cmd = [str(go_bin), "serve", "--state-file", str(state_file), "--managed"]
    if cmd is None:
        script = None
        for candidate in hub_script_candidates():
            if candidate.is_file():
                script = candidate
                break
        if script is None:
            return None, "hub_script_missing"
        cmd = [shutil.which("python3") or sys.executable, str(script),
               "serve", "--state-file", str(state_file), "--managed"]
    try:
        subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, close_fds=True,
                         start_new_session=True)
    except Exception:
        return None, "hub_start_failed"
    deadline = time.monotonic() + 7.0
    last_err = "hub_unavailable"
    while time.monotonic() < deadline:
        time.sleep(0.08)
        health, err = probe_hub(state, timeout=0.35)
        if health:
            return health, None
        last_err = err or last_err
    return None, last_err


def get_status(state: dict, state_file: Path):
    health, err = ensure_hub(state, state_file)
    if health is None:
        return None, None, err or "hub_unavailable"
    caps = health.get("capabilities") if isinstance(health.get("capabilities"), list) else []
    status, data = signed_post(state, "/status", {}, timeout=3.0)
    if status != 200 or not isinstance(data, dict) or not data.get("ok"):
        return None, caps, "hub_status_failed"
    if isinstance(data.get("capabilities"), list):
        caps = data["capabilities"]
    return data, caps, None


# ---------- process / tmux observation ----------
def ps_run(args: list[str], timeout: float = 1.5) -> str:
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout).stdout
    except Exception:
        return ""


def normalize_tty(raw: str) -> str:
    value = (raw or "").strip()
    if not value or value in ("?", "??", "-"):
        return ""
    if value.startswith("/dev/"):
        return value
    if value.startswith("pts/") or value.startswith("tty"):
        return "/dev/" + value
    return ""


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def ps_env(pid: int, keys: tuple[str, ...]) -> dict:
    if sys.platform == "darwin":
        out = ps_run(["/bin/ps", "-E", "-ww", "-p", str(pid)])
    else:
        out = ps_run(["/bin/ps", "eww", "-p", str(pid)])
    found = {}
    for token in out.split():
        key, sep, value = token.partition("=")
        if sep and key in keys:
            found[key] = value
    return found


def tmux_binary() -> str:
    override = os.environ.get("S2T_TMUX_BIN")
    if override and os.path.isfile(override):
        return override
    found = shutil.which("tmux")
    if found:
        return found
    for candidate in ("/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"):
        if os.path.isfile(candidate):
            return candidate
    return ""


def configured_tmux_socket():
    override = os.environ.get("S2T_REMOTE_TMUX_SOCKET")
    if override is not None:
        return override if override else None
    cfg = read_json(config_path()) or {}
    value = ((cfg.get("output") or {}).get("tmux") or {}).get("socket")
    return value if isinstance(value, str) and value else None


def tmux_prefix(socket_override: str | None = None):
    binary = tmux_binary()
    if not binary:
        return None
    argv = [binary]
    socket = socket_override
    if socket is None:
        socket = configured_tmux_socket()
    if socket:
        if str(socket).startswith("/"):
            argv += ["-S", str(socket)]
        else:
            argv += ["-L", str(socket)]
    return argv


def run_tmux(socket_override: str | None, args: list[str], timeout: float = 2.0):
    prefix = tmux_prefix(socket_override)
    if not prefix:
        return None, "tmux_missing"
    try:
        proc = subprocess.run(prefix + args, capture_output=True, text=True, timeout=timeout)
    except Exception:
        return None, "tmux_unavailable"
    if proc.returncode != 0:
        return None, "tmux_unavailable"
    return proc.stdout, None


def process_start(pid: int) -> str:
    out = ps_run(["/bin/ps", "-o", "lstart=", "-p", str(pid)]).strip()
    return " ".join(out.split()) if out else ""


def build_topology(socket_override: str | None = None):
    out, err = run_tmux(socket_override, ["display-message", "-p", "#{pid}\t#{socket_path}"])
    if out is None:
        return None, err or "tmux_unavailable"
    first = out.splitlines()[0] if out.splitlines() else ""
    parts = first.split("\t")
    if len(parts) < 2:
        return None, "invalid_topology"
    try:
        server_pid = int(parts[0].strip())
    except ValueError:
        return None, "invalid_topology"
    socket_path = parts[1].strip()
    out, err = run_tmux(socket_path, ["list-panes", "-a", "-F", PANE_FORMAT])
    if out is None:
        return None, err or "tmux_unavailable"
    server_start = process_start(server_pid)
    panes = {}
    order = []
    for line in out.splitlines():
        cols = line.split("\t")
        if len(cols) < 14:
            continue
        pane_id, tty, tmux_session_id, window_id = cols[0], normalize_tty(cols[1]), cols[2], cols[3]
        if not pane_id or not tmux_session_id or not window_id:
            continue
        try:
            pane_pid = int(cols[4])
            window_index = int(cols[7])
            pane_index = int(cols[8])
            attached_n = int(cols[9])
        except ValueError:
            continue
        window_active = cols[10] == "1"
        pane_active = cols[11] == "1"
        if attached_n <= 0:
            visible, hidden_reason = False, "detached"
        elif not window_active:
            visible, hidden_reason = False, "window_background"
        elif not pane_active:
            visible, hidden_reason = False, "pane_background"
        else:
            visible, hidden_reason = True, None
        entry = {
            "pane_id": pane_id, "pane_tty": tty, "tmux_session_id": tmux_session_id,
            "window_id": window_id, "pane_pid": pane_pid,
            "session_name": cols[5], "window_name": cols[6],
            "window_index": window_index, "pane_index": pane_index,
            "session_attached": attached_n, "attached": attached_n > 0,
            "window_active": window_active, "pane_active": pane_active,
            "visible": visible, "hidden_reason": hidden_reason,
            "current_command": cols[12], "title": "\t".join(cols[13:]),
        }
        existing = panes.get(pane_id)
        if existing is not None:
            def rank(row):
                return 3 if row.get("visible") else (2 if row.get("attached") else 1)
            if (rank(entry) > rank(existing)
                    or (rank(entry) == rank(existing)
                        and tmux_session_id < existing["tmux_session_id"])):
                panes[pane_id] = entry
        else:
            panes[pane_id] = entry
            order.append(pane_id)
    def pane_num(pid: str):
        try:
            return int(pid[1:])
        except Exception:
            return 0
    order.sort(key=pane_num)
    return {
        "source": "tmux",
        "socket": socket_path,
        "server_pid": server_pid,
        "server_start": server_start,
        "panes": panes,
        "order": order,
    }, None


def location_from(state: dict, pane: dict) -> dict:
    return {
        "type": "tmux",
        "pane_id": pane["pane_id"],
        "tmux_session_id": pane["tmux_session_id"],
        "window_id": pane["window_id"],
        "pane_tty": pane["pane_tty"],
        "socket": state["socket"],
        "server_pid": state["server_pid"],
        "server_start": state["server_start"],
    }


def location_matches(session_loc, pane_loc) -> bool:
    if not isinstance(session_loc, dict) or not isinstance(pane_loc, dict):
        return False
    if session_loc.get("type") != "tmux" or pane_loc.get("type") != "tmux":
        return False
    for key in ("pane_id", "socket", "server_pid", "server_start"):
        if str(session_loc.get(key)) != str(pane_loc.get(key)):
            return False
    return True


def discover_local_claude_sessions():
    sessions_dir = Path(os.environ.get("S2T_CLAUDE_SESSIONS_DIR")
                        or os.path.expanduser("~/.claude/sessions"))
    out = []
    if not sessions_dir.is_dir():
        return out
    for path in sessions_dir.glob("*.json"):
        data = read_json(path)
        if not isinstance(data, dict) or data.get("kind") != "interactive":
            continue
        try:
            pid = int(data.get("pid"))
        except Exception:
            continue
        if not pid_alive(pid):
            continue
        env = ps_env(pid, ("TMUX", "TMUX_PANE"))
        if not env.get("TMUX") or not env.get("TMUX_PANE"):
            continue
        tty = normalize_tty(ps_run(["/bin/ps", "-o", "tty=", "-p", str(pid)]).strip())
        if not tty:
            continue
        out.append({
            "agent": "claude", "session_id": data.get("sessionId"), "pid": pid,
            "name": data.get("name"), "status": data.get("status") or "unknown",
            "cwd": data.get("cwd"), "tty": tty,
        })
    return out


# ---------- readiness classification (mirrors Lua receiver_manager) ----------
STATUS_TEXT = {
    "connected": "已连接", "unregistered": "未注册", "identity_stale": "会话身份失效",
    "capability_blocked": "接收端版本或能力不兼容，动作已禁用", "hub_unavailable": "服务未启动/不可达",
    "disabled": "集成已禁用", "state_corrupt": "状态文件损坏", "state_insecure": "状态文件权限不安全",
    "legacy_state": "旧版状态文件未升级", "identity_mismatch": "服务身份不匹配",
}
NEXT_STEPS = {
    "hub_tmux_unsupported": "更新远端 Hub 与接收端插件/扩展并重启会话后重新选择目标；或仅复制文本",
    "hub_multi_agent_unsupported": "更新远端 Go Hub 与扩展后重试；或仅复制文本",
    "no_verified_declared_action": "更新客户端插件/扩展或仅复制文本",
    "unregistered": "在目标中启动并加载接收插件/扩展后重新选择目标",
    "identity_stale": "目标会话已退出或被替换；重新选择目标，原文不会自动重发",
    "hub_unavailable": "查看远端诊断；远端 Hub 会按需启动",
}


def normalize_actions(raw):
    if not isinstance(raw, list):
        return None
    out = {"fill": False, "submit": False}
    for item in raw:
        if item in ("fill", "submit"):
            out[item] = True
    return out


def session_actions(session: dict, caps: list):
    agent = session.get("agent") or "claude"
    actions = normalize_actions(session.get("actions") or [])
    reason = session.get("capability_reason")
    if agent != "claude" and HUB_CAPABILITIES_MULTI not in caps:
        return {"fill": False, "submit": False}, "hub_multi_agent_unsupported"
    if actions and (actions["fill"] or actions["submit"]):
        return actions, None
    if agent == "claude" and not session.get("actions"):
        return {"fill": True, "submit": True}, None
    return {"fill": False, "submit": False}, reason or "no_verified_declared_action"


def classify_session(status_data: dict | None, caps: list, target_location: dict,
                     session_id: str | None, agent: str | None,
                     generation=None):
    if HUB_CAPABILITIES_TMUX not in (caps or []):
        return {
            "status": "capability_blocked", "reason": "hub_tmux_unsupported",
            "next_step": NEXT_STEPS["hub_tmux_unsupported"],
            "actions": {"fill": False, "submit": False},
            "capability_reason": "hub_tmux_unsupported",
        }, None
    sessions = (status_data or {}).get("sessions") or []
    match = None
    replaced = False
    for session in sessions:
        if not isinstance(session, dict):
            continue
        loc = session.get("location")
        if not location_matches(loc, target_location):
            continue
        if session_id and session.get("session_id") != session_id:
            replaced = True
            continue
        sess_agent = session.get("agent") or "claude"
        if agent and sess_agent != agent:
            replaced = True
            continue
        match = session
        break
    if match is None:
        if replaced:
            return {
                "status": "identity_stale", "reason": "session_replaced",
                "next_step": NEXT_STEPS["identity_stale"], "session": None,
            }, None
        return {
            "status": "unregistered", "reason": "session_not_registered",
            "next_step": NEXT_STEPS["unregistered"], "session": None,
        }, None
    if match.get("live") is not True:
        return {
            "status": "identity_stale", "reason": "session_not_live",
            "next_step": NEXT_STEPS["identity_stale"], "session": match,
        }, match
    if generation is not None and str(generation) != "" and match.get("generation") is not None:
        if str(match.get("generation")) != str(generation):
            return {
                "status": "identity_stale", "reason": "generation_changed",
                "next_step": NEXT_STEPS["identity_stale"], "session": match,
            }, match
    agent_eff = match.get("agent") or "claude"
    actions, action_reason = session_actions(match, caps or [])
    if not actions["fill"] and not actions["submit"]:
        reason = action_reason or "no_verified_action"
        return {
            "status": "capability_blocked", "reason": reason,
            "next_step": NEXT_STEPS.get(reason, "更新接收端插件/扩展；或仅复制文本"),
            "actions": actions, "generation": match.get("generation"),
            "capability_reason": match.get("capability_reason") or reason, "session": match,
        }, match
    return {
        "status": "connected", "reason": "ok",
        "next_step": "可发送 Ctrl+S 填入 / Enter 提交", "actions": actions,
        "generation": match.get("generation"),
        "capability_reason": match.get("capability_reason"), "session": match,
    }, match


def candidate_from_pane(state: dict, pane: dict, host_label: str = "本机") -> dict:
    loc = location_from(state, pane)
    label = f"{host_label} · {pane.get('session_name') or '?'} · {pane.get('window_name') or '?'} · {pane['pane_id']}"
    return {
        "source": "tmux", "location": loc, "pane_id": pane["pane_id"],
        "pane_tty": pane["pane_tty"], "short_id": pane["pane_id"],
        "session_name": pane.get("session_name"), "session_title": pane.get("session_name"),
        "window_name": pane.get("window_name"), "window_title": pane.get("window_name"),
        "window_index": pane.get("window_index"), "pane_index": pane.get("pane_index"),
        "attached": pane.get("attached") is True, "visible": pane.get("visible") is True,
        "hidden_reason": pane.get("hidden_reason"), "reason": pane.get("hidden_reason"),
        "label": label, "available": True, "require_reselect": False,
        "terminal": {"kind": "tmux", "session": pane.get("session_name"),
                      "window": pane.get("window_name"),
                      "window_index": pane.get("window_index"),
                      "pane": pane["pane_id"], "pane_index": pane.get("pane_index")},
    }


def enrich_candidate(cand: dict, status_data, caps: list, pane_target: dict,
                     sessions_by_tty: dict):
    if not pane_target.get("session_id"):
        cand.update({
            "receiver_status": "unregistered", "receiver_ready": False,
            "receiver_reason": "no_session", "receiver_next_step": NEXT_STEPS["unregistered"],
            "receiver_status_text": STATUS_TEXT["unregistered"],
            "delivery_status": "unregistered", "delivery_status_text": STATUS_TEXT["unregistered"],
            "delivery_reason": "no_session", "delivery_next_step": NEXT_STEPS["unregistered"],
        })
        return
    result, session = classify_session(
        status_data, caps, cand["location"], pane_target.get("session_id"),
        pane_target.get("agent"), pane_target.get("generation"),
    )
    status = result["status"]
    cand.update({
        "agent": pane_target.get("agent") or "claude",
        "session_id": pane_target.get("session_id"),
        "generation": result.get("generation", pane_target.get("generation")),
        "actions": result.get("actions", pane_target.get("actions")),
        "capability_reason": result.get("capability_reason", pane_target.get("capability_reason")),
        "receiver_status": status,
        "receiver_ready": status == "connected",
        "receiver_reason": result.get("reason"),
        "receiver_next_step": result.get("next_step"),
        "receiver_status_text": STATUS_TEXT.get(status, status),
        "delivery_status": status if status != "connected" else "connected",
        "delivery_status_text": STATUS_TEXT.get(status, status),
        "delivery_reason": "ok" if status == "connected" else result.get("reason"),
        "delivery_next_step": result.get("next_step"),
    })
    if session:
        if session.get("location"):
            cand["location"] = session.get("location")
        if session.get("name"):
            cand["session_name"] = session.get("name")
        if pane_target.get("status"):
            cand["session_status"] = pane_target.get("status")


def build_remote_candidates(state: dict, status_data, caps: list):
    local_sessions = discover_local_claude_sessions()
    by_tty = {}
    for sess in local_sessions:
        by_tty.setdefault(sess.get("tty"), sess)
    sessions = (status_data or {}).get("sessions") or []
    candidates = []
    for pane_id in state.get("order") or []:
        pane = state["panes"].get(pane_id)
        if not pane:
            continue
        loc = location_from(state, pane)
        hub_session = None
        for session in sessions:
            if isinstance(session, dict) and location_matches(session.get("location"), loc):
                hub_session = session
                break
        local = by_tty.get(pane.get("pane_tty"))
        if not hub_session and not local:
            continue
        cand = candidate_from_pane(state, pane)
        if hub_session:
            target = {
                "session_id": hub_session.get("session_id"),
                "agent": hub_session.get("agent") or "claude",
                "generation": hub_session.get("generation"),
                "location": hub_session.get("location") or loc,
            }
        else:
            target = {
                "session_id": local.get("session_id"),
                "agent": local.get("agent") or "claude",
                "generation": None,
                "location": loc,
            }
        enrich_candidate(cand, status_data, caps, target, by_tty)
        if local:
            if local.get("name"):
                cand["session_name"] = local.get("name")
            cand["session_status"] = local.get("status")
            cand["session_pid"] = local.get("pid")
            cand["cwd"] = local.get("cwd")
        candidates.append(cand)
    return candidates


def public_topology(state: dict, host: str) -> dict:
    out = dict(state)
    out["host"] = host
    return out


def validate_target_dict(target) -> bool:
    if not isinstance(target, dict):
        return False
    if not isinstance(target.get("session_id"), str) or not target.get("session_id"):
        return False
    loc = target.get("location")
    if not isinstance(loc, dict) or loc.get("type") != "tmux":
        return False
    if not isinstance(loc.get("pane_id"), str) or not loc.get("pane_id"):
        return False
    if not isinstance(loc.get("socket"), str) or not loc.get("socket"):
        return False
    if not isinstance(loc.get("server_pid"), int) or loc.get("server_pid") <= 0:
        return False
    if not isinstance(loc.get("server_start"), str) or not loc.get("server_start"):
        return False
    return True


def verify_target(target: dict, state: dict, state_file: Path):
    """Return (ready_result, binding, auth_context, error_code)."""
    if not validate_target_dict(target):
        return {
            "ready": False, "status": "failed", "reason": "invalid_target",
            "next_step": "重新选择目标", "code": "invalid_target",
        }, None, None, None
    loc = target["location"]
    topology, terr = build_topology(loc["socket"])
    if topology is None:
        return {
            "ready": False, "status": "failed", "reason": "target_unavailable",
            "next_step": "确认远端 tmux 服务与目标 pane", "code": terr or "tmux_unavailable",
        }, None, None, None
    if (str(topology.get("server_pid")) != str(loc.get("server_pid"))
            or str(topology.get("socket")) != str(loc.get("socket"))
            or (loc.get("server_start") and topology.get("server_start")
                and str(topology.get("server_start")) != str(loc.get("server_start")))):
        return {
            "ready": False, "status": "identity_changed", "reason": "server_changed",
            "next_step": "目标服务器已重启；重新选择目标", "code": "server_changed",
        }, None, None, None
    pane = topology.get("panes", {}).get(loc.get("pane_id"))
    if not pane:
        return {
            "ready": False, "status": "missing", "reason": "target_missing",
            "next_step": "目标 pane 已消失；重新选择目标", "code": "target_missing",
        }, None, None, None
    observed_loc = location_from(topology, pane)
    if loc.get("pane_tty") and observed_loc.get("pane_tty") != loc.get("pane_tty"):
        return {
            "ready": False, "status": "identity_changed", "reason": "tty_changed",
            "next_step": "目标终端已变化；重新选择目标", "code": "tty_changed",
        }, None, None, None
    status_data, caps, herr = get_status(state, state_file)
    if status_data is None:
        return {
            "ready": False, "status": herr if herr in ("identity_mismatch", "state_insecure", "state_corrupt", "legacy_state") else "hub_unavailable",
            "reason": herr or "hub_unavailable",
            "next_step": NEXT_STEPS["hub_unavailable"], "code": herr or "hub_unavailable",
        }, None, None, None
    session_id = target.get("session_id")
    agent = target.get("agent")
    generation = target.get("generation")
    result, session = classify_session(status_data, caps, observed_loc, session_id, agent, generation)
    if result["status"] != "connected":
        return {
            "ready": False, "status": result["status"], "reason": result.get("reason"),
            "next_step": result.get("next_step"), "code": result.get("reason") or result["status"],
            "actions": result.get("actions"), "generation": result.get("generation"),
            "capability_reason": result.get("capability_reason"),
        }, None, None, None
    # Generation is mandatory for non-Claude agents; optional historical nil for Claude.
    if session and session.get("agent") not in (None, "", "claude") and (generation is None or generation == ""):
        return {
            "ready": False, "status": "identity_stale", "reason": "generation_missing",
            "next_step": NEXT_STEPS["identity_stale"], "code": "generation_missing",
        }, None, None, None
    verified_location = session.get("location") if session and session.get("location") else observed_loc
    binding = {
        "session_id": session_id,
        "agent": session.get("agent") or agent or "claude",
        "generation": session.get("generation"),
        "location": verified_location,
        "actions": result.get("actions"),
        "capability_reason": result.get("capability_reason"),
        "session_name": pane.get("session_name"),
        "window_name": pane.get("window_name"),
        "window_index": pane.get("window_index"),
        "pane_index": pane.get("pane_index"),
        "pane_tty": pane.get("pane_tty"),
        "visible": pane.get("visible") is True,
        "attached": pane.get("attached") is True,
        "hidden_reason": pane.get("hidden_reason"),
        "terminal": {
            "kind": "tmux", "session": pane.get("session_name"),
            "window": pane.get("window_name"), "window_index": pane.get("window_index"),
            "pane": pane.get("pane_id"), "pane_index": pane.get("pane_index"),
        },
        "host_instance": state.get("instance_id"),
    }
    return {"ready": True, "status": "ok", "reason": "ok"}, binding, {
        "session": session, "caps": caps, "status_data": status_data,
        "observed_location": verified_location, "state_path": str(state_file),
    }, None


# ---------- frames ----------
class FrameError(Exception):
    def __init__(self, code: str):
        super().__init__(code)
        self.code = code


class FrameReader:
    def __init__(self, fd: int):
        self.fd = fd
        self.buf = bytearray()

    def read(self, timeout: float | None = None):
        while True:
            idx = self.buf.find(b"\n")
            if idx >= 0:
                line = bytes(self.buf[:idx])
                del self.buf[:idx + 1]
                if len(line) > MAX_FRAME_BYTES:
                    raise FrameError("frame_too_large")
                try:
                    obj = json.loads(line.decode("utf-8"))
                except Exception:
                    raise FrameError("invalid_json")
                if not isinstance(obj, dict):
                    raise FrameError("invalid_frame")
                return obj
            if len(self.buf) > MAX_FRAME_BYTES:
                raise FrameError("frame_too_large")
            if timeout is not None:
                ready, _, _ = select.select([self.fd], [], [], max(0, timeout))
                if not ready:
                    return None
            chunk = os.read(self.fd, 4096)
            if not chunk:
                if self.buf:
                    raise FrameError("incomplete_frame")
                return None
            self.buf.extend(chunk)


def write_frame(obj: dict):
    raw = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(raw) > MAX_FRAME_BYTES:
        raise FrameError("response_too_large")
    sys.stdout.buffer.write(raw + b"\n")
    sys.stdout.buffer.flush()


def error_reply(rid, op, code, message=None, definite=True):
    return {
        "ok": False, "rid": rid, "op": op, "code": code,
        "reason": code, "status": "failed", "definite": definite,
        "message": message or "远程代理拒绝了请求",
    }


def host_name() -> str:
    try:
        return socket.gethostname()
    except Exception:
        return "unknown"


def hub_instance_id(state: dict):
    return state.get("instance_id") if isinstance(state, dict) else None


def handle_list(rid, frame, state, state_file, host):
    status_data, caps, herr = get_status(state, state_file)
    topology, terr = build_topology()
    if topology is None:
        if status_data is None:
            return error_reply(rid, "list", herr or terr or "hub_unavailable"), True
        return {
            "ok": True, "rid": rid, "op": "list", "host": host,
            "instance_id": hub_instance_id(state),
            "candidates": [], "topology": None, "provider_error": terr or "tmux_unavailable",
        }, True
    if status_data is None:
        # Hub unavailable: list panes as unregistered? Keep honest: report error and no ready candidates.
        return {
            "ok": True, "rid": rid, "op": "list", "host": host,
            "instance_id": hub_instance_id(state),
            "candidates": [], "topology": public_topology(topology, host),
            "provider_error": herr or "hub_unavailable",
            "hub_capabilities": [],
        }, True
    candidates = build_remote_candidates(topology, status_data, caps)
    return {
        "ok": True, "rid": rid, "op": "list", "host": host,
        "instance_id": hub_instance_id(state),
        "candidates": candidates, "topology": public_topology(topology, host),
        "hub_capabilities": caps,
    }, True


def handle_preview(rid, frame, state, state_file, host):
    target = frame.get("target")
    flash = frame.get("flash") is not False
    if target is None:
        topology, terr = build_topology()
        if topology is None:
            return {"ok": False, "rid": rid, "op": "preview", "code": terr or "tmux_unavailable",
                    "reason": terr or "tmux_unavailable", "status": "error"}, True
        return {
            "ok": True, "rid": rid, "op": "preview", "host": host,
            "instance_id": hub_instance_id(state),
            "state": public_topology(topology, host),
        }, True
    if not validate_target_dict(target):
        return {"ok": True, "rid": rid, "op": "preview", "ready": False,
                "status": "missing", "reason": "target_missing"}, True
    ready_result, binding, ctx, _err = verify_target(target, state, state_file)
    if not ready_result.get("ready"):
        return {
            "ok": True, "rid": rid, "op": "preview", "ready": False,
            "status": ready_result.get("status") or "error",
            "reason": ready_result.get("reason") or "target_unavailable",
            "next_step": ready_result.get("next_step"),
        }, True
    loc = binding["location"]
    topology, terr = build_topology(loc.get("socket"))
    pane = (topology or {}).get("panes", {}).get(loc.get("pane_id")) or {}
    visible = pane.get("visible") is True
    result = {
        "ok": True, "rid": rid, "op": "preview", "ready": True,
        "status": "ok", "visible": visible, "flashed": False,
        "background": not visible, "reason": pane.get("hidden_reason"),
        "label": frame.get("label"), "binding": binding,
        "host": host, "instance_id": hub_instance_id(state),
    }
    if not visible or not flash:
        return result, True
    out, ferr = run_tmux(loc.get("socket"), [
        "display-message", "-t", loc.get("pane_id"),
        "-d", "1500", "S2T 目标: " + str(frame.get("label") or loc.get("pane_id")),
    ])
    if out is not None:
        result["flashed"] = True
    else:
        result["flash_failed"] = True
        result["flash_error"] = ferr or "highlight_unavailable"
        result["reason"] = result["flash_error"]
    return result, True


def handle_diagnose(rid, state, state_file, host):
    state_ok, state_err, state_reason = load_private_state()
    health = None
    health_err = state_err or state_reason
    if state_ok:
        health, health_err = probe_hub(state_ok, timeout=0.4)
    tmux_version = ""
    binary = tmux_binary()
    if binary:
        try:
            proc = subprocess.run([binary, "-V"], capture_output=True, text=True, timeout=1.5)
            tmux_version = (proc.stdout or proc.stderr or "").strip()
        except Exception:
            tmux_version = ""
    installed = {
        "hub_state": bool(state_ok),
        "hub_state_error": state_err,
        "hub_healthy": bool(health),
        "hub_error": None if health else health_err,
        "hub_backend": (health or {}).get("backend") if health else None,
        "hub_version": (health or {}).get("version") if health else None,
        "hub_capabilities": (health or {}).get("capabilities") if health else [],
        "claude_plugin": (data_dir() / "claude-receiver-plugin" / ".s2t-install.json").is_file(),
        "pi_extension": (Path.home() / ".pi" / "agent" / "extensions" / "s2t-receiver" / ".s2t-install.json").is_file(),
        "omp_extension": (Path.home() / ".omp" / "agent" / "extensions" / "s2t-receiver" / ".s2t-install.json").is_file(),
    }
    return {
        "ok": True, "rid": rid, "op": "diagnose", "host": host,
        "instance_id": hub_instance_id(state) if isinstance(state, dict) else None,
        "system": {
            "platform": platform.system().lower(),
            "machine": platform.machine().lower(),
            "python": platform.python_version(),
            "tmux": tmux_version,
            "home": str(Path.home()),
        },
        "installed": installed,
        "restart_required": False,
    }, True


def handle_verify(rid, frame, state, state_file, host):
    target = frame.get("target")
    ready_result, binding, ctx, _ = verify_target(target, state, state_file)
    host_inst = hub_instance_id(state)
    if not ready_result.get("ready"):
        reply = {
            "ok": True, "rid": rid, "op": "verify", "ready": False,
            "host": host, "instance_id": host_inst,
            "status": ready_result.get("status") or "failed",
            "reason": ready_result.get("reason") or "target_unavailable",
            "code": ready_result.get("code") or ready_result.get("reason"),
            "next_step": ready_result.get("next_step"),
        }
        for key in ("actions", "generation", "capability_reason"):
            if key in ready_result:
                reply[key] = ready_result[key]
        return reply, None
    auth_token = secrets.token_hex(16)
    reply = {
        "ok": True, "rid": rid, "op": "verify", "ready": True,
        "host": host, "instance_id": host_inst,
        "hub": {
            "instance_id": host_inst,
            "port": state.get("port"),
            "backend": (ctx or {}).get("health", {}).get("backend") if ctx else None,
        },
        "binding": binding,
        "auth_token": auth_token,
    }
    context = {
        "rid": rid, "target": target, "binding": binding,
        "auth_token": auth_token, "state": state, "state_file": state_file,
        "host": host, "instance_id": host_inst,
    }
    return reply, context


def handle_deliver(rid, frame, context):
    if not isinstance(context, dict):
        return error_reply(rid, "deliver", "not_verified",
                           "必须先在同一通道完成目标复核"), True
    if frame.get("rid") != context.get("rid"):
        return error_reply(rid, "deliver", "rid_mismatch", "请求关联不匹配"), True
    if frame.get("auth_token") != context.get("auth_token"):
        return error_reply(rid, "deliver", "authorization_invalid", "通道授权无效"), True
    state = context["state"]
    state_file = Path(context["state_file"])
    request_id = frame.get("request_id") or context.get("rid")
    if request_id != context.get("rid"):
        return error_reply(rid, "deliver", "request_id_mismatch", "请求关联不匹配"), True
    target_version = frame.get("target_version")
    action = frame.get("action")
    text = frame.get("text")
    if action not in ("fill", "submit") or not isinstance(text, str) or not text.strip() \
            or target_version is None:
        return error_reply(rid, "deliver", "invalid_request", "无效的请求参数"), True
    # Re-verify the connection-bound authorization immediately before any body
    # can be handed to the hub. If anything changed, reject definitively.
    original_target = context["target"]
    fresh_ready, fresh_binding, fresh_ctx, _ = verify_target(original_target, state, state_file)
    if not fresh_ready.get("ready"):
        reply = error_reply(rid, "deliver",
                            fresh_ready.get("reason") or "target_changed",
                            "写入前复核失败，未发送", True)
        reply["request_id"] = request_id
        reply["target_version"] = target_version
        reply["action"] = action
        return reply, True
    old_binding = context["binding"]
    for key in ("session_id", "agent", "generation"):
        if str(fresh_binding.get(key)) != str(old_binding.get(key)):
            reply = error_reply(rid, "deliver", "target_changed", "目标已变化，未发送", True)
            reply["request_id"] = request_id
            reply["target_version"] = target_version
            reply["action"] = action
            return reply, True
    if not location_matches(fresh_binding.get("location"), old_binding.get("location")):
        reply = error_reply(rid, "deliver", "target_changed", "目标位置已变化，未发送", True)
        reply["request_id"] = request_id
        reply["target_version"] = target_version
        reply["action"] = action
        return reply, True
    actions = fresh_binding.get("actions") or {}
    if not actions.get(action):
        reply = error_reply(rid, "deliver", "unsupported_action", "目标不支持该动作，未发送", True)
        reply["request_id"] = request_id
        reply["target_version"] = target_version
        reply["action"] = action
        return reply, True
    try:
        timeout_ms = int(frame.get("timeout_ms") or 4000)
    except Exception:
        timeout_ms = 4000
    timeout_ms = max(100, min(timeout_ms, 60000))
    hub_target = {
        "session_id": fresh_binding.get("session_id"),
        "agent": fresh_binding.get("agent"),
        "generation": fresh_binding.get("generation"),
        "location": fresh_binding.get("location"),
        "source": "ssh",
    }
    payload = {
        "request_id": request_id,
        "target_version": target_version,
        "action": action,
        "text": text,
        "target": hub_target,
        "timeout_ms": timeout_ms,
    }
    # Clear local references as soon as the hub call is issued; never retain/log text.
    text = None
    status, data = signed_post(state, "/request", payload, timeout=timeout_ms / 1000.0 + 3.0)
    payload["text"] = None
    if status == 0 or not isinstance(data, dict):
        receipt = {
            "ok": False, "status": "unknown", "definite": False,
            "code": "receipt_lost", "request_id": request_id,
            "target_version": target_version, "action": action,
            "message": "远端 Hub 回执丢失，结果未知；请先核对接收端",
        }
        return {
            "ok": True, "rid": rid, "op": "deliver", "request_id": request_id,
            "host": context["host"], "instance_id": context["instance_id"],
            "receipt": receipt,
        }, True
    if data.get("request_id") is None:
        data["request_id"] = request_id
    if data.get("target_version") is None:
        data["target_version"] = target_version
    if data.get("action") is None:
        data["action"] = action
    return {
        "ok": True, "rid": rid, "op": "deliver", "request_id": request_id,
        "host": context["host"], "instance_id": context["instance_id"],
        "receipt": data,
    }, True


def serve_stdio() -> int:
    host = host_name()
    reader = FrameReader(sys.stdin.fileno())
    context = None
    while True:
        try:
            frame = reader.read(timeout=None if context is not None else None)
        except FrameError as exc:
            try:
                write_frame(error_reply(None, None, exc.code, "协议帧无效", True))
            except Exception:
                pass
            return 2
        if frame is None:
            return 0
        op = frame.get("op")
        rid = frame.get("rid")
        if op not in ("list", "verify", "preview", "deliver", "diagnose"):
            try:
                write_frame(error_reply(rid, op, "unsupported_op", "不支持的远程操作", True))
            except Exception:
                pass
            return 2
        state, state_err, state_reason = load_private_state()
        state_file = state_path()
        try:
            if op in ("list", "verify", "preview", "diagnose") and state is None:
                current_state = state
                reply = error_reply(rid, op, state_err or "unconfigured",
                                    "远端接收端未配置或状态文件不可用", True)
                reply["status"] = state_err or "unconfigured"
                reply["reason"] = state_reason or state_err or "unconfigured"
                write_frame(reply)
                return 0
            if op == "list":
                reply, done = handle_list(rid, frame, state, state_file, host)
            elif op == "preview":
                reply, done = handle_preview(rid, frame, state, state_file, host)
            elif op == "diagnose":
                reply, done = handle_diagnose(rid, state, state_file, host)
            elif op == "verify":
                reply, context = handle_verify(rid, frame, state, state_file, host)
                done = not (reply.get("ok") is True and reply.get("ready") is True and context is not None)
            elif op == "deliver":
                reply, done = handle_deliver(rid, frame, context)
            else:
                reply, done = error_reply(rid, op, "unsupported_op"), True
            write_frame(reply)
            if done:
                return 0
        except FrameError as exc:
            try:
                write_frame(error_reply(rid, op, exc.code, "响应帧过大", True))
            except Exception:
                pass
            return 2
        except Exception:
            try:
                write_frame(error_reply(rid, op, "internal_error", "远程代理内部错误", True))
            except Exception:
                pass
            return 2


def main(argv: list[str]) -> int:
    if len(argv) >= 1 and argv[0] == "serve":
        return serve_stdio()
    if len(argv) >= 1 and argv[0] == "version":
        print(json.dumps({
            "ok": True, "service": "s2t-remote-helper", "protocol": PROTOCOL,
            "max_frame_bytes": MAX_FRAME_BYTES, "python": platform.python_version(),
        }, ensure_ascii=False))
        return 0
    if len(argv) >= 1 and argv[0] == "diagnose":
        state, state_err, state_reason = load_private_state()
        host = host_name()
        reply, _ = handle_diagnose(None, state, state_path(), host)
        reply["state_error"] = state_err
        print(json.dumps(reply, ensure_ascii=False))
        return 0
    print("usage: s2t-remote.py serve|version|diagnose", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
