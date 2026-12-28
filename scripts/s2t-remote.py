#!/usr/bin/env python3
"""Remote stdio helper for S2T.nvim SSH tmux and ssh_tty targets (KTD4/KTD5).

Launched over a fixed OpenSSH command (no PTY). Speaks length-limited
newline-delimited JSON frames on stdin/stdout. Supported operations:
  list, status, verify, preview, deliver, diagnose
`list` is discovery/bootstrap and may auto-start the Hub; `status`, `verify`,
`preview` (target detail) and pre-send re-verification are read-only and never
start the Hub. ssh_tty operations never invoke tmux.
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
HUB_CAPABILITIES_SSH_TTY = "ssh_tty_v1"
HELPER_CAPABILITIES = ["ssh_tty_v1", "read_only_status_v1"]
HELPER_VERSION = "1.1.0"
READONLY_HUB_NEXT_STEP = "远端接收 Hub 未运行或无法核实；请检查接收端安装或启动 Hub，不会自动启动"
BACKGROUND_NEXT_STEP = "目标当前在后台或已暂停；切回该终端前台后再发送"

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


def get_readonly_status(state: dict, timeout: float = 2.0):
    """Read-only Hub status: (status_data, caps, err, health_info). Never starts Hub."""
    health, herr = probe_hub(state, timeout=min(0.5, timeout))
    if health is None:
        return None, [], herr or "hub_unavailable", None
    caps = health.get("capabilities") if isinstance(health.get("capabilities"), list) else []
    status, data = signed_post(state, "/status", {}, timeout=timeout)
    if status != 200 or not isinstance(data, dict) or not data.get("ok"):
        err = "hub_unavailable" if status == 0 else "hub_status_failed"
        return None, caps, err, health
    if isinstance(data.get("capabilities"), list):
        caps = data["capabilities"]
    return data, caps, None, health


# ---------- process / tmux observation ----------
def ps_run(args: list[str], timeout: float = 1.5) -> str:
    # Keep process start identities locale-independent (see hub.go psRun).
    env = {**os.environ, "LC_ALL": "C", "LC_TIME": "C", "LANG": "C"}
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout, env=env).stdout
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
    loc_type = session_loc.get("type")
    if loc_type != pane_loc.get("type"):
        return False
    if loc_type == "ssh_tty":
        lid_a = session_loc.get("location_id")
        lid_b = pane_loc.get("location_id")
        tty_a = session_loc.get("tty")
        tty_b = pane_loc.get("tty")
        if not isinstance(lid_a, str) or not lid_a or not isinstance(lid_b, str) or not lid_b:
            return False
        if not tty_a or not tty_b:
            return False
        return lid_a == lid_b and str(tty_a) == str(tty_b)
    if loc_type != "tmux":
        return False
    for key in ("pane_id", "socket", "server_pid", "server_start"):
        if str(session_loc.get(key)) != str(pane_loc.get(key)):
            return False
    return True


def location_from_session(session_loc: dict) -> dict:
    return {
        "type": "ssh_tty",
        "tty": session_loc["tty"],
        "location_id": session_loc["location_id"],
    }


ssh_tty_location_from = location_from_session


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
    "connected": "已连接", "ok": "已连接", "backgrounded": "目标在后台",
    "offline": "离线", "unregistered": "未注册", "identity_stale": "会话身份失效",
    "capability_blocked": "接收端版本或能力不兼容，动作已禁用", "hub_unavailable": "服务未启动/不可达",
    "target_missing": "目标不存在", "invalid_target": "目标无效",
    "disabled": "集成已禁用", "state_corrupt": "状态文件损坏", "state_insecure": "状态文件权限不安全",
    "legacy_state": "旧版状态文件未升级", "identity_mismatch": "服务身份不匹配",
}
NEXT_STEPS = {
    "hub_tmux_unsupported": "更新远端 Hub 与接收端插件/扩展并重启会话后重新选择目标；或仅复制文本",
    "hub_ssh_tty_unsupported": "升级远端 Hub、helper 或接收端插件以支持普通 SSH 终端投递",
    "hub_multi_agent_unsupported": "更新远端 Go Hub 与扩展后重试；或仅复制文本",
    "no_verified_declared_action": "更新客户端插件/扩展或仅复制文本",
    "unregistered": "在目标中启动并加载接收插件/扩展后重新选择目标",
    "session_not_registered": "目标会话未注册；确认接收插件/扩展已加载后重新选择目标（:S2TTarget）",
    "session_replaced": "目标会话已被替换；请用 :S2TTarget 重新选择目标，原文不会自动重发",
    "location_replaced": "目标终端位置已被新会话占用；请用 :S2TTarget 重新选择目标",
    "location_mismatch": "目标位置与会话不匹配；请用 :S2TTarget 重新选择目标",
    "generation_missing": "目标缺少注册代次；请用 :S2TTarget 重新选择目标",
    "identity_stale": "目标会话已退出或被替换；重新选择目标（:S2TTarget），原文不会自动重发",
    "not_foreground": BACKGROUND_NEXT_STEP,
    "target_missing": "目标 pane 已消失；请用 :S2TTarget 重新选择目标",
    "hub_unavailable": "查看远端诊断；远端 Hub 会按需启动",
    "readonly_hub_unavailable": READONLY_HUB_NEXT_STEP,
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
    loc_type = target_location.get("type") if isinstance(target_location, dict) else None
    caps = caps or []
    if loc_type == "ssh_tty":
        if HUB_CAPABILITIES_SSH_TTY not in caps:
            return {
                "status": "capability_blocked", "reason": "hub_ssh_tty_unsupported",
                "next_step": NEXT_STEPS["hub_ssh_tty_unsupported"],
                "actions": {"fill": False, "submit": False},
                "capability_reason": "hub_ssh_tty_unsupported", "session": None,
            }, None
    elif loc_type == "tmux":
        if HUB_CAPABILITIES_TMUX not in caps:
            return {
                "status": "capability_blocked", "reason": "hub_tmux_unsupported",
                "next_step": NEXT_STEPS["hub_tmux_unsupported"],
                "actions": {"fill": False, "submit": False},
                "capability_reason": "hub_tmux_unsupported", "session": None,
            }, None
    else:
        return {
            "status": "capability_blocked", "reason": "invalid_target",
            "next_step": "重新选择目标",
            "actions": {"fill": False, "submit": False},
            "capability_reason": "invalid_target", "session": None,
        }, None
    sessions = (status_data or {}).get("sessions") or []
    match = None
    replaced_reason = None
    for session in sessions:
        if not isinstance(session, dict):
            continue
        loc = session.get("location")
        if not location_matches(loc, target_location):
            continue
        if session_id and session.get("session_id") != session_id:
            replaced_reason = replaced_reason or "session_replaced"
            continue
        sess_agent = session.get("agent") or "claude"
        if agent and sess_agent != agent:
            replaced_reason = replaced_reason or "session_replaced"
            continue
        match = session
        break
    if match is None and loc_type == "ssh_tty" and target_location.get("tty"):
        for session in sessions:
            if not isinstance(session, dict):
                continue
            loc = session.get("location")
            if isinstance(loc, dict) and loc.get("type") == "ssh_tty" \
                    and loc.get("tty") == target_location.get("tty"):
                replaced_reason = "location_replaced"
                break
    if match is None and replaced_reason is None and session_id:
        for session in sessions:
            if isinstance(session, dict) and session.get("session_id") == session_id \
                    and isinstance(session.get("location"), dict):
                replaced_reason = "location_mismatch"
                break
    if match is None:
        if replaced_reason:
            return {
                "status": "identity_stale", "reason": replaced_reason,
                "next_step": NEXT_STEPS.get(replaced_reason, NEXT_STEPS["identity_stale"]),
                "actions": {"fill": False, "submit": False}, "session": None,
            }, None
        return {
            "status": "unregistered", "reason": "session_not_registered",
            "next_step": NEXT_STEPS["unregistered"], "actions": {"fill": False, "submit": False},
            "session": None,
        }, None
    if match.get("live") is not True:
        return {
            "status": "identity_stale", "reason": "session_not_live",
            "next_step": NEXT_STEPS["identity_stale"], "actions": {"fill": False, "submit": False},
            "generation": match.get("generation"), "session": match,
        }, match
    if loc_type == "ssh_tty" and (generation is None or generation == ""):
        return {
            "status": "identity_stale", "reason": "generation_missing",
            "next_step": NEXT_STEPS["generation_missing"],
            "generation": match.get("generation"), "session": match,
        }, match
    if generation is not None and str(generation) != "" and match.get("generation") is not None:
        if str(match.get("generation")) != str(generation):
            return {
                "status": "identity_stale", "reason": "generation_changed",
                "next_step": NEXT_STEPS["identity_stale"],
                "generation": match.get("generation"), "session": match,
            }, match
    actions, action_reason = session_actions(match, caps)
    cap_reason = match.get("capability_reason")
    if cap_reason or not actions["fill"] and not actions["submit"]:
        reason = cap_reason or action_reason or "no_verified_action"
        return {
            "status": "capability_blocked", "reason": reason,
            "next_step": NEXT_STEPS.get(reason, "更新接收端插件/扩展；或仅复制文本"),
            "actions": actions, "generation": match.get("generation"),
            "capability_reason": cap_reason or reason, "session": match,
        }, match
    if loc_type == "ssh_tty" and match.get("foreground") is False:
        return {
            "status": "backgrounded", "reason": "not_foreground",
            "next_step": BACKGROUND_NEXT_STEP, "actions": actions,
            "generation": match.get("generation"), "foreground": False,
            "capability_reason": cap_reason, "session": match,
        }, match
    return {
        "status": "connected", "reason": "ok",
        "next_step": "可发送 Ctrl+S 填入 / Enter 提交", "actions": actions,
        "generation": match.get("generation"),
        "capability_reason": cap_reason, "session": match,
        "foreground": match.get("foreground"),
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
        if session.get("cwd"):
            cand["cwd"] = session.get("cwd")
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
    if not isinstance(loc, dict):
        return False
    if loc.get("type") == "ssh_tty":
        if not isinstance(loc.get("location_id"), str) or not loc.get("location_id"):
            return False
        if not isinstance(loc.get("tty"), str) or not loc.get("tty"):
            return False
        return True
    if loc.get("type") != "tmux":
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


def build_ssh_tty_binding(state: dict, session: dict, result: dict) -> dict:
    tty = session["location"]["tty"]
    binding = {
        "session_id": session.get("session_id"),
        "agent": session.get("agent") or "claude",
        "generation": session.get("generation"),
        "location": location_from_session(session["location"]),
        "actions": result.get("actions"),
        "capability_reason": result.get("capability_reason"),
        "tty": tty,
        "terminal": {"kind": "ssh_tty", "tty": tty},
        "host_instance": state.get("instance_id"),
        "metadata_only": True,
        "screen_preview": False,
    }
    if "foreground" in session:
        binding["foreground"] = session.get("foreground")
    return binding


def build_tmux_binding(state: dict, session: dict, result: dict, pane: dict,
                       verified_location: dict, session_id: str, agent) -> dict:
    return {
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


def hub_public_meta(state: dict, ctx: dict | None, include_port: bool = False) -> dict:
    ctx = ctx or {}
    sd = ctx.get("status_data") or {}
    health = ctx.get("health") or {}
    meta = {
        "instance_id": state.get("instance_id"),
        "version": sd.get("version") or health.get("version"),
        "backend": sd.get("backend") or health.get("backend"),
    }
    if include_port:
        meta["port"] = state.get("port")
    return meta


def verify_target(target: dict, state: dict, state_file: Path):
    """Read-only target verification: (ready_result, binding, auth_context, error_code)."""
    if not validate_target_dict(target):
        return {
            "ready": False, "status": "failed", "reason": "invalid_target",
            "next_step": "重新选择目标（:S2TTarget）", "code": "invalid_target",
        }, None, None, None
    loc = target["location"]
    loc_type = loc["type"]
    if loc_type == "ssh_tty":
        status_data, caps, herr, health = get_readonly_status(state)
        if status_data is None:
            return {
                "ready": False, "status": "offline", "reason": herr or "hub_unavailable",
                "next_step": READONLY_HUB_NEXT_STEP, "code": herr or "hub_unavailable",
                "hub_online": False, "hub_capabilities": caps or [],
            }, None, None, None
        session_id = target.get("session_id")
        agent = target.get("agent")
        generation = target.get("generation")
        result, session = classify_session(status_data, caps, loc, session_id, agent, generation)
        if result["status"] != "connected" or session is None:
            reason = result.get("reason") or result["status"]
            rr = {
                "ready": False, "status": result["status"], "reason": reason,
                "next_step": result.get("next_step") or NEXT_STEPS.get(reason),
                "code": reason, "actions": result.get("actions"),
                "generation": result.get("generation"),
                "capability_reason": result.get("capability_reason"),
                "hub_online": True, "hub_capabilities": caps,
            }
            if result.get("foreground") is not None:
                rr["foreground"] = result.get("foreground")
            elif result["status"] == "backgrounded":
                rr["foreground"] = False
            return rr, None, None, None
        verified_location = location_from_session(session["location"])
        binding = build_ssh_tty_binding(state, session, result)
        return {"ready": True, "status": "ok", "reason": "ok", "hub_online": True,
                "hub_capabilities": caps}, binding, {
            "session": session, "caps": caps, "status_data": status_data, "health": health,
            "observed_location": verified_location, "state_path": str(state_file),
        }, None

    topology, terr = build_topology(loc["socket"])
    if topology is None:
        return {
            "ready": False, "status": "failed", "reason": "target_unavailable",
            "next_step": "确认远端 tmux 服务与目标 pane", "code": terr or "tmux_unavailable",
            "hub_online": True,
        }, None, None, None
    if (str(topology.get("server_pid")) != str(loc.get("server_pid"))
            or str(topology.get("socket")) != str(loc.get("socket"))
            or (loc.get("server_start") and topology.get("server_start")
                and str(topology.get("server_start")) != str(loc.get("server_start")))):
        return {
            "ready": False, "status": "identity_changed", "reason": "server_changed",
            "next_step": "目标服务器已重启；重新选择目标", "code": "server_changed",
            "hub_online": True,
        }, None, None, None
    pane = topology.get("panes", {}).get(loc.get("pane_id"))
    if not pane:
        return {
            "ready": False, "status": "missing", "reason": "target_missing",
            "next_step": "目标 pane 已消失；重新选择目标", "code": "target_missing",
            "hub_online": True,
        }, None, None, None
    observed_loc = location_from(topology, pane)
    if loc.get("pane_tty") and observed_loc.get("pane_tty") != loc.get("pane_tty"):
        return {
            "ready": False, "status": "identity_changed", "reason": "tty_changed",
            "next_step": "目标终端已变化；重新选择目标", "code": "tty_changed",
            "hub_online": True,
        }, None, None, None
    status_data, caps, herr, health = get_readonly_status(state)
    if status_data is None:
        return {
            "ready": False, "status": "offline" if herr == "hub_unavailable" else herr,
            "reason": herr or "hub_unavailable",
            "next_step": READONLY_HUB_NEXT_STEP if herr == "hub_unavailable" else NEXT_STEPS["hub_unavailable"],
            "code": herr or "hub_unavailable", "hub_online": False, "hub_capabilities": caps or [],
        }, None, None, None
    session_id = target.get("session_id")
    agent = target.get("agent")
    generation = target.get("generation")
    result, session = classify_session(status_data, caps, observed_loc, session_id, agent, generation)
    if result["status"] != "connected" or session is None:
        reason = result.get("reason") or result["status"]
        return {
            "ready": False, "status": result["status"], "reason": reason,
            "next_step": result.get("next_step"), "code": reason,
            "actions": result.get("actions"), "generation": result.get("generation"),
            "capability_reason": result.get("capability_reason"),
            "hub_online": True, "hub_capabilities": caps,
        }, None, None, None
    # Generation is mandatory for non-Claude agents; optional historical nil for Claude.
    if session and session.get("agent") not in (None, "", "claude") and (generation is None or generation == ""):
        return {
            "ready": False, "status": "identity_stale", "reason": "generation_missing",
            "next_step": NEXT_STEPS["identity_stale"], "code": "generation_missing",
            "hub_online": True, "hub_capabilities": caps,
        }, None, None, None
    verified_location = session.get("location") if session and session.get("location") else observed_loc
    binding = build_tmux_binding(state, session, result, pane, verified_location, session_id, agent)
    return {"ready": True, "status": "ok", "reason": "ok", "hub_online": True,
            "hub_capabilities": caps}, binding, {
        "session": session, "caps": caps, "status_data": status_data, "health": health,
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


def candidate_host_label(host, frame=None):
    if isinstance(host, dict):
        label = host.get("label") or host.get("alias") or host.get("ssh")
        if label:
            return str(label)
    if isinstance(frame, dict) and frame.get("host_label"):
        return str(frame["host_label"])
    if isinstance(host, str) and host:
        return host
    return host_name()


def build_ssh_tty_candidates(status_data: dict | None, caps: list, host_label: str) -> list:
    sessions = (status_data or {}).get("sessions") or []
    out = []
    seen = set()
    agent_labels = {"claude": "Claude", "pi": "Pi", "omp": "OMP"}
    for session in sessions:
        if not isinstance(session, dict):
            continue
        loc = session.get("location")
        if not isinstance(loc, dict) or loc.get("type") != "ssh_tty":
            continue
        location_id = loc.get("location_id")
        tty = loc.get("tty")
        session_id = session.get("session_id")
        if not location_id or not tty or not session_id:
            continue
        dedup_key = (session_id, location_id)
        if dedup_key in seen:
            continue
        seen.add(dedup_key)
        agent = session.get("agent") or "claude"
        loc_clean = location_from_session(loc)
        tty_short = tty[5:] if tty.startswith("/dev/") else tty
        agent_label = agent_labels.get(agent, str(agent).capitalize() or "Agent")
        session_short = "".join(ch for ch in str(session_id) if ch.isalnum())[:8] or str(session_id)[:8]
        label = f"{host_label} · SSH · {tty_short} · {agent_label} · {session_short}"
        result, _match = classify_session(
            status_data, caps, loc_clean, session_id, session.get("agent"), session.get("generation"),
        )
        status = result["status"]
        actions = result.get("actions")
        if not isinstance(actions, dict):
            actions = {"fill": False, "submit": False}
        cand = {
            "source": "ssh", "location": loc_clean, "tty": tty,
            "short_id": tty_short, "label": label,
            "agent": agent, "session_id": session_id,
            "generation": result.get("generation", session.get("generation")),
            "actions": actions, "capability_reason": result.get("capability_reason"),
            "receiver_status": status, "receiver_ready": status == "connected",
            "receiver_reason": result.get("reason"),
            "receiver_next_step": result.get("next_step"),
            "receiver_status_text": STATUS_TEXT.get(status, status),
            "delivery_status": status, "delivery_status_text": STATUS_TEXT.get(status, status),
            "delivery_reason": "ok" if status == "connected" else result.get("reason"),
            "delivery_next_step": result.get("next_step"),
            "available": True, "require_reselect": status != "connected",
            "terminal": {"kind": "ssh_tty", "tty": tty},
            "metadata_only": True, "screen_preview": False,
        }
        if session.get("name"):
            cand["name"] = session.get("name")
        if session.get("cwd"):
            cand["cwd"] = session.get("cwd")
        out.append(cand)
    return out


def handle_list(rid, frame, state, state_file, host):
    # `list` is discovery/bootstrap: keep Hub auto-start via get_status so first
    # connection can bring up the managed Hub. `status` is the read-only query.
    status_data, caps, herr = get_status(state, state_file)
    topology, terr = build_topology()
    if topology is None and status_data is None:
        reply = error_reply(rid, "list", herr or terr or "hub_unavailable")
        reply["hub_capabilities"] = caps or []
        return reply, True
    base = {
        "ok": True, "rid": rid, "op": "list", "host": host,
        "instance_id": hub_instance_id(state),
        "helper_capabilities": list(HELPER_CAPABILITIES), "helper_version": HELPER_VERSION,
        "hub_capabilities": caps or [],
    }
    if topology is None:
        base.update({
            "candidates": build_ssh_tty_candidates(status_data, caps or [], candidate_host_label(host, frame)),
            "topology": None, "tmux_error": terr or "tmux_unavailable", "partial": True,
        })
        return base, True
    base["topology"] = public_topology(topology, host)
    if status_data is None:
        base.update({"candidates": [], "provider_error": herr or "hub_unavailable"})
        return base, True
    candidates = build_remote_candidates(topology, status_data, caps)
    candidates += build_ssh_tty_candidates(status_data, caps or [], candidate_host_label(host, frame))
    base["candidates"] = candidates
    return base, True


def _status_actions(result: dict) -> dict:
    actions = result.get("actions")
    if isinstance(actions, dict):
        return {"fill": actions.get("fill") is True, "submit": actions.get("submit") is True}
    return {"fill": False, "submit": False}


def _target_status_reply(rid, host, state, base: dict, target: dict, status_data, caps, health):
    loc = target["location"]
    loc_type = loc["type"]
    pane = None
    observed_loc = None
    if loc_type == "tmux":
        topology, terr = build_topology(loc.get("socket"))
        reply = dict(base)
        if topology is None:
            reason = terr or "target_missing"
            reply.update({
                "ready": False, "status": "target_missing", "reason": reason,
                "next_step": NEXT_STEPS["target_missing"], "actions": {"fill": False, "submit": False},
                "capability_reason": None,
            })
            return reply, True
        if (str(topology.get("server_pid")) != str(loc.get("server_pid"))
                or str(topology.get("socket")) != str(loc.get("socket"))
                or (loc.get("server_start") and topology.get("server_start")
                    and str(topology.get("server_start")) != str(loc.get("server_start")))):
            reply.update({
                "ready": False, "status": "identity_stale", "reason": "server_changed",
                "next_step": NEXT_STEPS["identity_stale"], "actions": {"fill": False, "submit": False},
                "capability_reason": None,
            })
            return reply, True
        pane = topology.get("panes", {}).get(loc.get("pane_id"))
        if not pane:
            reply.update({
                "ready": False, "status": "target_missing", "reason": "target_missing",
                "next_step": NEXT_STEPS["target_missing"], "actions": {"fill": False, "submit": False},
                "capability_reason": None,
            })
            return reply, True
        observed_loc = location_from(topology, pane)
        if loc.get("pane_tty") and observed_loc.get("pane_tty") != loc.get("pane_tty"):
            reply.update({
                "ready": False, "status": "identity_stale", "reason": "tty_changed",
                "next_step": NEXT_STEPS["identity_stale"], "actions": {"fill": False, "submit": False},
                "capability_reason": None,
            })
            return reply, True
        classify_loc = observed_loc
    else:
        classify_loc = loc
    result, session = classify_session(
        status_data, caps, classify_loc, target.get("session_id"),
        target.get("agent"), target.get("generation"),
    )
    c_status = result["status"]
    out_status = "ok" if c_status == "connected" else c_status
    reply = dict(base)
    reply.update({
        "ready": out_status == "ok",
        "status": out_status,
        "reason": result.get("reason") or ("ok" if out_status == "ok" else None),
        "next_step": None if out_status == "ok" else (
            result.get("next_step") or NEXT_STEPS.get(result.get("reason"), NEXT_STEPS.get(out_status))
        ),
        "actions": _status_actions(result),
        "capability_reason": result.get("capability_reason"),
    })
    if isinstance(session, dict):
        reply["observed_generation"] = session.get("generation")
        if "foreground" in session:
            reply["foreground"] = session.get("foreground")
    if out_status == "backgrounded":
        reply["foreground"] = False
    if out_status in ("ok", "backgrounded"):
        reply["generation"] = result.get("generation")
    if out_status == "ok" and isinstance(session, dict):
        if loc_type == "ssh_tty":
            reply["binding"] = build_ssh_tty_binding(state, session, result)
        else:
            verified_location = session.get("location") or observed_loc
            reply["binding"] = build_tmux_binding(
                state, session, result, pane, verified_location,
                target.get("session_id"), target.get("agent"),
            )
    return reply, True


def handle_status(rid, frame, state, state_file, host):
    # Pure read-only query: never calls ensure_hub, writes files or starts Hub.
    # For ssh_tty targets no tmux call is made at all.
    status_data, caps, herr, health = get_readonly_status(state)
    base = {
        "ok": True, "op": "status", "protocol": PROTOCOL, "rid": rid, "host": host,
        "instance_id": state.get("instance_id"),
        "helper_capabilities": list(HELPER_CAPABILITIES), "helper_version": HELPER_VERSION,
    }
    target = frame.get("target")
    if status_data is None:
        hub_err = herr or "hub_unavailable"
        base.update({
            "hub_online": False, "hub_error": hub_err, "hub_capabilities": [],
            "candidates": [], "next_step": READONLY_HUB_NEXT_STEP,
        })
        if isinstance(target, dict):
            base.update({
                "ready": False, "status": "offline", "reason": hub_err,
                "actions": {"fill": False, "submit": False},
            })
        return base, True
    health = health or {}
    hub_meta = {
        "instance_id": status_data.get("instance_id") or health.get("instance_id") or state.get("instance_id"),
        "version": status_data.get("version") or health.get("version"),
        "backend": status_data.get("backend") or health.get("backend"),
    }
    base.update({
        "hub_online": True, "hub": hub_meta, "hub_capabilities": caps or [],
    })
    if target is not None:
        if not validate_target_dict(target):
            base.update({
                "ready": False, "status": "invalid_target", "reason": "invalid_target",
                "next_step": "重新选择目标（:S2TTarget）", "actions": {"fill": False, "submit": False},
                "capability_reason": None,
            })
            return base, True
        return _target_status_reply(rid, host, state, base, target, status_data, caps or [], health)
    topology, terr = build_topology()
    if topology is None:
        base["partial"] = True
        base["tmux_error"] = terr or "tmux_unavailable"
        base["topology"] = None
        tmux_cands = []
    else:
        base["partial"] = False
        base["topology"] = public_topology(topology, host)
        tmux_cands = build_remote_candidates(topology, status_data, caps or [])
    tty_cands = build_ssh_tty_candidates(status_data, caps or [], candidate_host_label(host, frame))
    base["candidates"] = tmux_cands + tty_cands
    return base, True


def _ssh_binding_label(binding: dict) -> str:
    tty = binding.get("tty") or (binding.get("location") or {}).get("tty") or ""
    tty_short = tty[5:] if tty.startswith("/dev/") else tty
    return f"{tty_short} · {binding.get('agent') or 'agent'}"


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
                "status": "invalid_target", "reason": "invalid_target",
                "next_step": "重新选择目标（:S2TTarget）"}, True
    loc_type = target["location"]["type"]
    ready_result, binding, ctx, _err = verify_target(target, state, state_file)
    if not ready_result.get("ready"):
        reply = {
            "ok": True, "rid": rid, "op": "preview", "ready": False,
            "status": ready_result.get("status") or "error",
            "reason": ready_result.get("reason") or "target_unavailable",
            "code": ready_result.get("code") or ready_result.get("reason"),
            "next_step": ready_result.get("next_step"),
            "host": host, "instance_id": hub_instance_id(state),
        }
        for key in ("hub_online", "hub_capabilities", "capability_reason", "actions"):
            if key in ready_result:
                reply[key] = ready_result[key]
        return reply, True
    if loc_type == "ssh_tty":
        return {
            "ok": True, "rid": rid, "op": "preview", "ready": True,
            "status": "ok", "metadata_only": True, "screen_preview": False,
            "flashed": False, "flash": False,
            "label": frame.get("label") or _ssh_binding_label(binding),
            "binding": binding, "terminal": binding["terminal"],
            "hub": hub_public_meta(state, ctx),
            "hub_capabilities": (ctx or {}).get("caps") or [],
            "host": host, "instance_id": hub_instance_id(state),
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


def _extension_marker_info(agent: str) -> dict:
    path = Path.home() / f".{agent}" / "agent" / "extensions" / "s2t-receiver" / ".s2t-install.json"
    exists = path.is_file() and not path.is_symlink()
    marker = read_json(path) if exists else None
    is_dict = isinstance(marker, dict)
    return {
        "installed": exists,
        "marker_present": is_dict,
        "owned_by": marker.get("owned_by") if is_dict else None,
        "agent": marker.get("agent") if is_dict else None,
        "template_version": marker.get("template_version") if is_dict else None,
        "extension_version": marker.get("extension_version") if is_dict else None,
    }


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
        "extensions": {
            "pi": _extension_marker_info("pi"),
            "omp": _extension_marker_info("omp"),
        },
    }
    return {
        "ok": True, "rid": rid, "op": "diagnose", "host": host,
        "helper_capabilities": list(HELPER_CAPABILITIES), "helper_version": HELPER_VERSION,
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
            "protocol": PROTOCOL,
            "host": host, "instance_id": host_inst,
            "status": ready_result.get("status") or "failed",
            "reason": ready_result.get("reason") or "target_unavailable",
            "code": ready_result.get("code") or ready_result.get("reason"),
            "next_step": ready_result.get("next_step"),
            "helper_capabilities": list(HELPER_CAPABILITIES),
            "helper_version": HELPER_VERSION,
            "hub_capabilities": ready_result.get("hub_capabilities") or [],
        }
        for key in ("actions", "generation", "capability_reason", "foreground", "hub_online"):
            if key in ready_result:
                reply[key] = ready_result[key]
        return reply, None
    auth_token = secrets.token_hex(16)
    reply = {
        "ok": True, "rid": rid, "op": "verify", "ready": True, "status": "ok", "reason": "ok",
        "protocol": PROTOCOL,
        "host": host, "instance_id": host_inst,
        "hub": hub_public_meta(state, ctx, include_port=True),
        "hub_capabilities": (ctx or {}).get("caps") or [],
        "helper_capabilities": list(HELPER_CAPABILITIES),
        "helper_version": HELPER_VERSION,
        "binding": binding,
        "auth_token": auth_token,
    }
    context = {
        "rid": rid, "target": target, "binding": binding,
        "auth_token": auth_token, "state": state, "state_file": state_file,
        "host": host, "instance_id": host_inst,
    }
    return reply, context


def action_allowed(actions, action) -> bool:
    if action not in ("fill", "submit"):
        return False
    if isinstance(actions, dict):
        return actions.get(action) is True
    if isinstance(actions, list):
        return action in actions
    return False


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
    if isinstance(original_target.get("location"), dict) \
            and original_target["location"].get("type") == "ssh_tty":
        if fresh_binding.get("generation") is None or str(fresh_binding.get("generation")) != str(original_target.get("generation")):
            reply = error_reply(rid, "deliver", "generation_changed", "目标代次已变化，未发送", True)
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
    if not action_allowed(fresh_binding.get("actions"), action):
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
    fresh_loc = fresh_binding.get("location")
    if isinstance(fresh_loc, dict) and fresh_loc.get("type") == "ssh_tty":
        fresh_loc = location_from_session(fresh_loc)
    hub_target = {
        "session_id": fresh_binding.get("session_id"),
        "agent": fresh_binding.get("agent"),
        "generation": fresh_binding.get("generation"),
        "location": fresh_loc,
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


def write_helper_frame(obj: dict) -> None:
    obj.setdefault("helper_capabilities", list(HELPER_CAPABILITIES))
    obj.setdefault("helper_version", HELPER_VERSION)
    write_frame(obj)


def serve_stdio() -> int:
    host = host_name()
    reader = FrameReader(sys.stdin.fileno())
    context = None
    while True:
        try:
            frame = reader.read(timeout=None if context is not None else None)
        except FrameError as exc:
            try:
                write_helper_frame(error_reply(None, None, exc.code, "协议帧无效", True))
            except Exception:
                pass
            return 2
        if frame is None:
            return 0
        op = frame.get("op")
        rid = frame.get("rid")
        if op not in ("list", "status", "verify", "preview", "deliver", "diagnose"):
            try:
                write_helper_frame(error_reply(rid, op, "unsupported_op", "不支持的远程操作", True))
            except Exception:
                pass
            return 2
        state, state_err, state_reason = load_private_state()
        state_file = state_path()
        try:
            if op in ("list", "status", "verify", "preview", "diagnose") and state is None:
                reply = error_reply(rid, op, state_err or "unconfigured",
                                    "远端接收端未配置或状态文件不可用", True)
                reply["status"] = state_err or "unconfigured"
                reply["reason"] = state_reason or state_err or "unconfigured"
                write_helper_frame(reply)
                return 0
            if op == "list":
                reply, done = handle_list(rid, frame, state, state_file, host)
            elif op == "status":
                reply, done = handle_status(rid, frame, state, state_file, host)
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
            write_helper_frame(reply)
            if done:
                return 0
        except FrameError as exc:
            try:
                write_helper_frame(error_reply(rid, op, exc.code, "响应帧过大", True))
            except Exception:
                pass
            return 2
        except Exception:
            try:
                write_helper_frame(error_reply(rid, op, "internal_error", "远程代理内部错误", True))
            except Exception:
                pass
            return 2



# ---------- packaging and remote lifecycle (KTD6) ----------
OWNER_REMOTE = "s2t-nvim-remote"
LIFECYCLE_SCHEMA = 1


class LifeError(Exception):
    def __init__(self, code: str, detail: str | None = None):
        super().__init__(code)
        self.code = code
        self.detail = detail


def normalize_arch(value: str) -> str:
    v = (value or "").strip().lower()
    return {"x86_64": "amd64", "amd64": "amd64", "x64": "amd64",
            "aarch64": "arm64", "arm64": "arm64"}.get(v, v)


def normalize_platform(value: str) -> str:
    v = (value or "").strip().lower()
    return {"darwin": "darwin", "macos": "darwin", "mac": "darwin", "linux": "linux"}.get(v, v)


def current_platform() -> tuple[str, str]:
    return normalize_platform(platform.system()), normalize_arch(platform.machine())


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def atomic_write_bytes(path: Path, data: bytes, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(path.parent, 0o700)
    except OSError:
        pass
    tmp = path.with_name(path.name + ".tmp." + secrets.token_hex(4))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
        os.chmod(path, mode)
    finally:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass


def read_manifest(package_dir: Path) -> dict:
    data = read_json(package_dir / "manifest.json")
    if not isinstance(data, dict) or data.get("schema") != LIFECYCLE_SCHEMA:
        raise LifeError("invalid_manifest")
    return data


def verify_package(package_dir: Path, manifest: dict) -> None:
    c_platform, c_arch = current_platform()
    if normalize_platform(str(manifest.get("platform") or "")) != c_platform:
        raise LifeError("incompatible_platform",
                        f"{manifest.get('platform')} != {c_platform}")
    if normalize_arch(str(manifest.get("arch") or "")) != c_arch:
        raise LifeError("incompatible_arch", f"{manifest.get('arch')} != {c_arch}")
    files = manifest.get("files")
    if not isinstance(files, dict) or not files:
        raise LifeError("invalid_manifest", "missing_files")
    for rel, meta in files.items():
        if not isinstance(rel, str) or rel.startswith("/") or ".." in Path(rel).parts:
            raise LifeError("invalid_manifest", "bad_path")
        path = package_dir / rel
        try:
            st = os.lstat(path)
        except OSError:
            raise LifeError("package_integrity_failed", rel)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise LifeError("package_integrity_failed", rel)
        if sha256_file(path) != meta.get("sha256"):
            raise LifeError("package_integrity_failed", rel)


def package_digest(manifest: dict) -> str:
    canonical = json.dumps(manifest, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(canonical).hexdigest()


def cmd_package(argv: list[str]) -> int:
    import argparse
    parser = argparse.ArgumentParser(prog="s2t-remote.py package")
    parser.add_argument("--out", required=True)
    parser.add_argument("--go-binary", default=None)
    parser.add_argument("--goos", default=None)
    parser.add_argument("--goarch", default=None)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    root = Path(__file__).resolve().parent.parent
    out = Path(args.out).expanduser()
    out.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(out, 0o700)
    except OSError:
        pass
    pkg = out / "pkg"
    if pkg.exists():
        shutil.rmtree(pkg)
    pkg.mkdir(mode=0o700)
    files = [
        "lua/s2t/output/claude_receiver_hub.py",
        "scripts/install-receiver-plugins.py",
        "scripts/s2t-remote.py",
        "receiver/extensions/shared.ts",
        "receiver/extensions/pi.ts",
        "receiver/extensions/omp.ts",
    ]
    dirs = ["lua/s2t/output/claude_plugin"]
    for rel in files:
        src = root / rel
        if not src.is_file():
            print(json.dumps({"ok": False, "error": "missing_source_file", "detail": rel}))
            return 1
        dst = pkg / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        os.chmod(dst, 0o600)
    for rel in dirs:
        src = root / rel
        if not src.is_dir():
            print(json.dumps({"ok": False, "error": "missing_source_dir", "detail": rel}))
            return 1
        dst = pkg / rel
        shutil.copytree(src, dst)
    if args.go_binary:
        go_src = Path(args.go_binary).expanduser()
        if not go_src.is_file():
            print(json.dumps({"ok": False, "error": "go_binary_missing", "detail": str(go_src)}))
            return 1
        dst = pkg / "bin" / "s2t-receiver-hub"
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(go_src, dst)
        os.chmod(dst, 0o700)
    # Private permissions and executable bits for staged scripts/helpers.
    for dirpath, dirnames, filenames in os.walk(pkg):
        base = Path(dirpath)
        os.chmod(base, 0o700)
        for name in filenames:
            p = base / name
            rel = p.relative_to(pkg).as_posix()
            os.chmod(p, 0o700 if (rel.startswith("bin/") or rel == "scripts/s2t-remote.py") else 0o600)
    try:
        proc = subprocess.run([sys.executable, str(root / "scripts" / "install-receiver-plugins.py"),
                               "--constants-json"], capture_output=True, text=True, timeout=15)
        constants = json.loads(proc.stdout.strip().splitlines()[-1])
    except Exception:
        print(json.dumps({"ok": False, "error": "constants_unavailable"}))
        return 1
    c_platform, c_arch = current_platform()
    manifest = {
        "schema": LIFECYCLE_SCHEMA,
        "package_version": "1",
        "platform": normalize_platform(args.goos) if args.goos else c_platform,
        "arch": normalize_arch(args.goarch) if args.goarch else c_arch,
        "template_version": constants.get("template_version"),
        "extension_version": constants.get("extension_version"),
        "helper_protocol": PROTOCOL,
        "files": {},
    }
    for dirpath, _, filenames in os.walk(pkg):
        base = Path(dirpath)
        for name in sorted(filenames):
            p = base / name
            rel = p.relative_to(pkg).as_posix()
            st = os.lstat(p)
            manifest["files"][rel] = {"sha256": sha256_file(p), "mode": st.st_mode & 0o777}
    manifest_path = pkg / "manifest.json"
    atomic_write_bytes(manifest_path, (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8"), 0o600)
    archive_path = out / "package.tar.gz"
    import io
    import tarfile
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        all_files = sorted([p for p in pkg.rglob("*") if p.is_file()])
        for p in all_files:
            rel = p.relative_to(pkg).as_posix()
            data = p.read_bytes()
            info = tarfile.TarInfo(rel)
            info.size = len(data)
            info.mode = os.lstat(p).st_mode & 0o777
            info.mtime = 0
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            tf.addfile(info, io.BytesIO(data))
    archive_bytes = buf.getvalue()
    atomic_write_bytes(archive_path, archive_bytes, 0o600)
    result = {
        "ok": True,
        "archive_path": str(archive_path),
        "manifest_path": str(manifest_path),
        "sha256": hashlib.sha256(archive_bytes).hexdigest(),
        "size": len(archive_bytes),
        "package_digest": package_digest(manifest),
        "manifest": manifest,
    }
    print(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
    return 0


def _private_dir(path: Path) -> None:
    if path.is_symlink():
        raise LifeError("refusing_to_overwrite_non_owned_directory", str(path))
    path.mkdir(parents=True, exist_ok=True)
    if path.is_symlink() or not path.is_dir():
        raise LifeError("refusing_to_overwrite_non_owned_directory", str(path))
    os.chmod(path, 0o700)


def _copy_tree_private(src: Path, dst: Path) -> None:
    if dst.exists() or dst.is_symlink():
        if dst.is_symlink() or not dst.is_dir():
            raise LifeError("write_failed", str(dst))
        shutil.rmtree(dst)
    shutil.copytree(src, dst)
    for dirpath, _, filenames in os.walk(dst):
        base = Path(dirpath)
        os.chmod(base, 0o700)
        for name in filenames:
            os.chmod(base / name, 0o600)


def _copy_file_mode(src: Path, dst: Path, mode: int) -> None:
    data = src.read_bytes()
    atomic_write_bytes(dst, data, mode)


def _state_at(data: Path) -> tuple[dict | None, str | None, str | None]:
    path = data / "claude-receiver.json"
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None, "unconfigured", "state_missing"
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        return None, "state_insecure", "state_not_regular_file"
    if st.st_uid != os.getuid() or (st.st_mode & 0o077):
        return None, "state_insecure", "state_permissions"
    obj = read_json(path)
    if not isinstance(obj, dict) or obj.get("protocol") != HUB_PROTOCOL:
        return None, "state_corrupt", "invalid_state"
    return obj, None, None


def _stop_managed_hub(state: dict, timeout: float = 3.0) -> bool:
    health, _ = probe_hub(state, timeout=0.4)
    if not health or health.get("managed") is not True:
        return False
    try:
        signed_post(state, "/control/shutdown", {"drain_ms": 250}, timeout=2.0)
    except Exception:
        pass
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        time.sleep(0.08)
        if probe_hub(state, timeout=0.25)[0] is None:
            return True
    return False


def _run_binary_version(binary: Path, manifest: dict) -> dict:
    try:
        os.chmod(binary, 0o700)
        proc = subprocess.run([str(binary), "version"], capture_output=True, text=True, timeout=6)
    except Exception as exc:
        raise LifeError("binary_version_incompatible", str(exc)[:160])
    if proc.returncode != 0:
        raise LifeError("binary_version_incompatible", f"exit_{proc.returncode}")
    parsed = None
    for line in (proc.stdout or "").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
            if isinstance(obj, dict):
                parsed = obj
        except Exception:
            pass
    if not parsed or parsed.get("ok") is not True or parsed.get("backend") != "go":
        raise LifeError("binary_version_incompatible", "unexpected_version_output")
    if int(parsed.get("protocol") or 0) != HUB_PROTOCOL:
        raise LifeError("binary_version_incompatible", f"protocol_{parsed.get('protocol')}")
    if parsed.get("template_version") != manifest.get("template_version"):
        raise LifeError("binary_version_incompatible", f"template_{parsed.get('template_version')}")
    if parsed.get("agent_extension_version") != manifest.get("extension_version"):
        raise LifeError("binary_version_incompatible", f"extension_{parsed.get('agent_extension_version')}")
    return parsed


def _find_free_port() -> int:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]
    finally:
        s.close()


def _current_owner_data(data: Path) -> tuple[Path, Path, Path]:
    marker_dir = data / "remote-install"
    return marker_dir, marker_dir / ".s2t-install.json", marker_dir / "current.json"


def _read_owned_current(data: Path):
    marker_dir, marker_path, current_path = _current_owner_data(data)
    if marker_path.exists():
        if marker_path.is_symlink() or not marker_path.is_file():
            raise LifeError("refusing_to_overwrite_non_owned_directory", str(marker_dir))
        marker = read_json(marker_path)
        if not isinstance(marker, dict) or marker.get("owned_by") != OWNER_REMOTE:
            raise LifeError("refusing_to_overwrite_non_owned_directory", str(marker_dir))
        current = read_json(current_path)
        if not isinstance(current, dict):
            raise LifeError("state_corrupt", "current_manifest_missing")
        return marker, current
    if marker_dir.exists():
        try:
            if any(marker_dir.iterdir()):
                raise LifeError("refusing_to_overwrite_non_owned_directory", str(marker_dir))
        except OSError:
            raise LifeError("refusing_to_overwrite_non_owned_directory", str(marker_dir))
    return None, None


def _target_plan(new_active: Path, data: Path) -> list[tuple[str, str, int]]:
    # (relative data path, kind, mode) kind in file/dir
    plan = [
        ("bin/s2t-remote.py", "file", 0o700),
        ("bin/claude_receiver_hub.py", "file", 0o600),
        ("bin/claude_plugin", "dir", 0o700),
    ]
    if (new_active / "bin" / "s2t-receiver-hub").is_file():
        plan.append(("bin/s2t-receiver-hub", "file", 0o700))
    return plan


def _source_for(rel: str, new_active: Path) -> Path | None:
    mapping = {
        "bin/s2t-remote.py": new_active / "scripts" / "s2t-remote.py",
        "bin/claude_receiver_hub.py": new_active / "lua" / "s2t" / "output" / "claude_receiver_hub.py",
        "bin/claude_plugin": new_active / "lua" / "s2t" / "output" / "claude_plugin",
        "bin/s2t-receiver-hub": new_active / "bin" / "s2t-receiver-hub",
    }
    return mapping.get(rel)


def _install_targets(new_active: Path, data: Path, plan: list) -> list[str]:
    installed = []
    for rel, kind, mode in plan:
        src = _source_for(rel, new_active)
        if src is None or not (src.exists() if kind == "dir" else src.is_file()):
            continue
        dst = data / rel
        if kind == "dir":
            _copy_tree_private(src, dst)
        else:
            _copy_file_mode(src, dst, mode)
        installed.append(rel)
    return installed


def _backup_targets(data: Path, old_targets: list[str], backup_dir: Path) -> None:
    if backup_dir.exists():
        shutil.rmtree(backup_dir)
    backup_dir.mkdir(parents=True, mode=0o700)
    for rel in old_targets:
        src = data / rel
        if not src.exists() and not src.is_symlink():
            continue
        dst = backup_dir / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir() and not src.is_symlink():
            shutil.copytree(src, dst)
        elif src.is_file() or src.is_symlink():
            os.link(src, dst) if False else shutil.copyfile(src, dst)


def _restore_targets(data: Path, old_targets: list[str], backup_dir: Path,
                     new_targets: list[str]) -> None:
    for rel in new_targets:
        if rel in old_targets:
            continue
        dst = data / rel
        try:
            if dst.is_dir() and not dst.is_symlink():
                shutil.rmtree(dst)
            elif dst.exists() or dst.is_symlink():
                dst.unlink()
        except OSError:
            pass
    for rel in old_targets:
        src = backup_dir / rel
        dst = data / rel
        try:
            if src.is_dir():
                if dst.exists() and not dst.is_symlink():
                    shutil.rmtree(dst)
                shutil.copytree(src, dst)
            elif src.is_file():
                if dst.exists() and dst.is_dir() and not dst.is_symlink():
                    shutil.rmtree(dst)
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(src, dst)
        except OSError:
            pass


def _cleanup_new_targets(data: Path, new_targets: list[str]) -> None:
    for rel in new_targets:
        dst = data / rel
        try:
            if dst.is_dir() and not dst.is_symlink():
                shutil.rmtree(dst)
            elif dst.exists() or dst.is_symlink():
                dst.unlink()
        except OSError:
            pass


def lifecycle_install(op: str, package_dir: Path, data: Path, rid: str) -> dict:
    manifest = read_manifest(package_dir)
    verify_package(package_dir, manifest)
    digest = package_digest(manifest)
    _private_dir(data)
    marker_dir, marker_path, current_path = _current_owner_data(data)
    old_marker, old_current = _read_owned_current(data)
    old_installed = old_current is not None
    old_targets = old_current.get("targets", []) if old_installed else []
    old_active_rel = old_current.get("active_dir") if old_installed else None
    old_digest = old_current.get("package_digest") if old_installed else None
    old_marker_bytes = marker_path.read_bytes() if marker_path.is_file() else None
    old_current_bytes = current_path.read_bytes() if current_path.is_file() else None
    # Refuse to overwrite non-owned directories/files before making any change.
    _private_dir(data)
    marker_dir_existed = marker_dir.exists()
    _private_dir(marker_dir)
    bin_dir = data / "bin"
    if bin_dir.exists() and (bin_dir.is_symlink() or not bin_dir.is_dir()):
        raise LifeError("refusing_to_overwrite_non_owned_directory", str(bin_dir))
    # Validate target occupancy against previous owned manifest.
    packages_dir = marker_dir / "packages"
    if packages_dir.exists() and (packages_dir.is_symlink() or not packages_dir.is_dir()):
        raise LifeError("refusing_to_overwrite_non_owned_directory", str(packages_dir))
    if not old_installed:
        # First install: refuse if any of our fixed target paths already exist.
        for rel in ("bin/s2t-remote.py", "bin/claude_receiver_hub.py", "bin/claude_plugin"):
            dst = data / rel
            if dst.exists() or dst.is_symlink():
                raise LifeError("refusing_to_overwrite_non_owned_directory", str(dst))
        if (data / "bin" / "s2t-receiver-hub").exists() and (package_dir / "bin" / "s2t-receiver-hub").is_file():
            raise LifeError("refusing_to_overwrite_non_owned_directory", str(data / "bin" / "s2t-receiver-hub"))
    else:
        for rel in old_targets:
            dst = data / rel
            if dst.is_symlink():
                raise LifeError("refusing_to_overwrite_non_owned_directory", str(dst))
    _private_dir(packages_dir)
    new_active = packages_dir / f"{digest[:12]}-{secrets.token_hex(3)}"
    if new_active.exists():
        shutil.rmtree(new_active)
    shutil.copytree(package_dir, new_active)
    for dirpath, _, filenames in os.walk(new_active):
        base = Path(dirpath)
        os.chmod(base, 0o700)
        for name in filenames:
            p = base / name
            rel = p.relative_to(new_active).as_posix()
            os.chmod(p, 0o700 if rel == "bin/s2t-receiver-hub" else 0o600)
    plan = _target_plan(new_active, data)
    new_targets = [rel for rel, _, _ in plan]
    backup_dir = marker_dir / f"backup-{rid[:8]}-{secrets.token_hex(2)}"
    if old_installed:
        _backup_targets(data, old_targets, backup_dir)
    new_active_rel = new_active.relative_to(data).as_posix()
    state_file = data / "claude-receiver.json"
    state_created = False
    hub_stopped = False
    state_secrets_before = None
    if state_file.is_file():
        try:
            prev = read_json(state_file) or {}
            state_secrets_before = prev.get("agent_secrets")
        except Exception:
            state_secrets_before = None
    switched = False
    try:
        installed_targets = _install_targets(new_active, data, plan)
        switched = True
        bin_rel = data / "bin" / "s2t-receiver-hub"
        if (new_active / "bin" / "s2t-receiver-hub").is_file():
            _run_binary_version(bin_rel, manifest)
        elif manifest.get("files", {}).get("bin/s2t-receiver-hub"):
            raise LifeError("binary_missing", "bin/s2t-receiver-hub")
        # Prepare receiver state once; never rotate existing credentials here.
        if not state_file.exists():
            port = _find_free_port()
            setup_cmd = [sys.executable, "-I", "-B",
                         str(new_active / "lua" / "s2t" / "output" / "claude_receiver_hub.py"),
                         "setup", "--state-file", str(state_file), "--port", str(port), "--skip-plugin"]
            proc = subprocess.run(setup_cmd, capture_output=True, text=True, timeout=30,
                                  stdin=subprocess.DEVNULL)
            if proc.returncode != 0:
                raise LifeError("state_setup_failed", (proc.stderr or proc.stdout or "")[-200:])
            state_created = True
        # Gracefully stop a running managed hub so the installer verifies the new version.
        prev_state, _e, _r = _state_at(data)
        if prev_state is not None:
            hub_stopped = _stop_managed_hub(prev_state)
        installer = new_active / "scripts" / "install-receiver-plugins.py"
        cmd = [sys.executable, "-I", "-B", str(installer),
               "--data-dir", str(data), "--state-file", str(state_file),
               "--go-binary", str(data / "bin" / "s2t-receiver-hub"), "--json"]
        env = dict(os.environ)
        if not env.get("S2T_CLAUDE_CLI") and shutil.which("claude") is None:
            local_claude = Path.home() / ".local" / "bin" / "claude"
            if local_claude.is_file() and os.access(local_claude, os.X_OK):
                env["S2T_CLAUDE_CLI"] = str(local_claude)
        for agent_name, extra_dirs in (
            ("pi", ("~/.npm-global/bin", "~/.local/bin", "~/.bun/bin")),
            ("omp", ("~/.npm-global/bin", "~/.local/bin", "~/.bun/bin")),
        ):
            flag = "--" + agent_name + "-cli"
            if flag not in cmd and shutil.which(agent_name, path=env.get("PATH")) is None:
                for d in extra_dirs:
                    cand = Path(os.path.expanduser(d)) / agent_name
                    if cand.is_file() and os.access(cand, os.X_OK):
                        cmd.extend([flag, str(cand)])
                        break
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=180,
                              stdin=subprocess.DEVNULL, env=env)
        if proc.returncode != 0:
            detail = ""
            try:
                parsed = json.loads(proc.stdout.strip().splitlines()[-1])
                detail = json.dumps(parsed.get("installed", parsed), ensure_ascii=False)[:300]
            except Exception:
                detail = (proc.stderr or proc.stdout or "").strip()[-300:]
            raise LifeError("installer_failed", detail)
        secrets_after = None
        try:
            after = read_json(state_file) or {}
            secrets_after = after.get("agent_secrets")
        except Exception:
            secrets_after = None
        if state_file.exists():
            before_map = state_secrets_before or {}
            after_map = secrets_after or {}
            secrets_same = isinstance(after_map, dict) and all(
                after_map.get(k) == v for k, v in before_map.items()
            )
        else:
            secrets_same = True
        installed_at = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        marker = {
            "owned_by": OWNER_REMOTE,
            "schema": LIFECYCLE_SCHEMA,
            "package_version": manifest.get("package_version"),
            "template_version": manifest.get("template_version"),
            "extension_version": manifest.get("extension_version"),
            "platform": manifest.get("platform"),
            "arch": manifest.get("arch"),
            "package_digest": digest,
            "active_dir": new_active_rel,
            "targets": new_targets,
            "installed_at": installed_at,
        }
        current = {
            "schema": LIFECYCLE_SCHEMA,
            "package_digest": digest,
            "active_dir": new_active_rel,
            "targets": new_targets,
            "installed_at": installed_at,
            "installed_targets": installed_targets,
        }
        atomic_write_bytes(current_path, (json.dumps(current, ensure_ascii=False, indent=2) + "\n").encode("utf-8"), 0o600)
        atomic_write_bytes(marker_path, (json.dumps(marker, ensure_ascii=False, indent=2) + "\n").encode("utf-8"), 0o600)
        if old_installed and old_active_rel:
            old_active = data / old_active_rel
            if old_active != new_active and old_active.is_dir():
                shutil.rmtree(old_active, ignore_errors=True)
        shutil.rmtree(backup_dir, ignore_errors=True)
        return {
            "ok": True, "rid": rid, "op": op, "installed": True,
            "package_digest": digest,
            "active_dir": new_active_rel,
            "template_version": manifest.get("template_version"),
            "extension_version": manifest.get("extension_version"),
            "platform": manifest.get("platform"),
            "arch": manifest.get("arch"),
            "updated_from": old_digest,
            "secrets_preserved": bool(secrets_same),
            "restart_required": True,
            "hub_stopped_for_switch": bool(hub_stopped),
        }
    except Exception as exc:
        code = exc.code if isinstance(exc, LifeError) else "lifecycle_failed"
        detail = exc.detail if isinstance(exc, LifeError) else str(exc)[:200]
        if old_installed:
            _restore_targets(data, old_targets, backup_dir, new_targets)
            if old_marker_bytes is not None:
                atomic_write_bytes(marker_path, old_marker_bytes, 0o600)
            if old_current_bytes is not None:
                atomic_write_bytes(current_path, old_current_bytes, 0o600)
            shutil.rmtree(new_active, ignore_errors=True)
            shutil.rmtree(backup_dir, ignore_errors=True)
            rolled = True
        else:
            if switched:
                _cleanup_new_targets(data, new_targets)
            shutil.rmtree(new_active, ignore_errors=True)
            shutil.rmtree(backup_dir, ignore_errors=True)
            if state_created:
                try:
                    state_file.unlink()
                except OSError:
                    pass
            if not marker_dir_existed:
                shutil.rmtree(marker_dir, ignore_errors=True)
            else:
                for p in (marker_path, current_path):
                    try:
                        if p.exists() and old_marker is None:
                            p.unlink()
                    except OSError:
                        pass
            rolled = False
        return {
            "ok": False, "rid": rid, "op": op, "code": code, "error": detail,
            "rolled_back": rolled,
            "rolling_back_to": old_digest if rolled else None,
        }


def lifecycle_doctor(data: Path, rid: str) -> dict:
    c_platform, c_arch = current_platform()
    tmux_bin = tmux_binary()
    tmux_version = ""
    if tmux_bin:
        try:
            proc = subprocess.run([tmux_bin, "-V"], capture_output=True, text=True, timeout=1.5)
            tmux_version = (proc.stdout or proc.stderr or "").strip()
        except Exception:
            tmux_version = ""
    marker_dir, marker_path, _current_path = _current_owner_data(data)
    marker = read_json(marker_path) if marker_path.is_file() and not marker_path.is_symlink() else None
    current = read_json(_current_path) if _current_path.is_file() and not _current_path.is_symlink() else None
    installed = bool(isinstance(marker, dict) and marker.get("owned_by") == OWNER_REMOTE and isinstance(current, dict))
    helper_path = data / "bin" / "s2t-remote.py"
    hub_bin = data / "bin" / "s2t-receiver-hub"
    hub_py = data / "bin" / "claude_receiver_hub.py"
    plugin_copy = data / "bin" / "claude_plugin"
    state, state_err, state_reason = _state_at(data)
    health = None
    hub_err = state_err or state_reason
    if state is not None:
        health, hub_err = probe_hub(state, timeout=0.4)
    binary_version = None
    binary_error = None
    if hub_bin.is_file() and os.access(hub_bin, os.X_OK):
        try:
            proc = subprocess.run([str(hub_bin), "version"], capture_output=True, text=True, timeout=3)
            lines = [ln for ln in (proc.stdout or "").splitlines() if ln.strip()]
            if lines:
                binary_version = json.loads(lines[-1])
        except Exception as exc:
            binary_error = str(exc)[:120]
    files_private = True
    for p, want_dir in ((data / "bin", True), (helper_path, False), (hub_py, False),
                        (plugin_copy, True), (marker_path, False)):
        if not p.exists():
            continue
        st = os.lstat(p)
        if stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid():
            files_private = False
        if want_dir and not stat.S_ISDIR(st.st_mode):
            files_private = False
        if not want_dir and not stat.S_ISREG(st.st_mode):
            files_private = False
        if stat.S_IMODE(st.st_mode) & 0o077:
            files_private = False
    claude_cfg = Path(os.environ.get("CLAUDE_CONFIG_DIR") or (Path.home() / ".claude"))
    reg = read_json(claude_cfg / "plugins" / "installed_plugins.json") or {}
    claude_installed = False
    plugins = reg.get("plugins") if isinstance(reg, dict) else None
    if isinstance(plugins, dict) and plugins.get("s2t-claude-receiver@s2t-local"):
        claude_installed = True
    if not claude_installed and (data / "claude-receiver-marketplace" / ".s2t-install.json").is_file():
        claude_installed = True
    pi_installed = (Path.home() / ".pi" / "agent" / "extensions" / "s2t-receiver" / ".s2t-install.json").is_file()
    omp_installed = (Path.home() / ".omp" / "agent" / "extensions" / "s2t-receiver" / ".s2t-install.json").is_file()
    restart_required = False
    if health and installed:
        if health.get("template_version") != marker.get("template_version"):
            restart_required = True
        if health.get("backend") == "go" and binary_version:
            if health.get("template_version") is not None and binary_version.get("template_version") != health.get("template_version"):
                restart_required = True
    return {
        "ok": True, "rid": rid, "op": "diagnose", "host": host_name(),
        "read_only": True,
        "system": {
            "platform": c_platform, "machine": c_arch, "python": platform.python_version(),
            "tmux": tmux_version or tmux_bin, "home": str(Path.home()),
        },
        "installed": {
            "installed": installed,
            "owned_by": (marker or {}).get("owned_by") if isinstance(marker, dict) else None,
            "template_version": (marker or {}).get("template_version") if isinstance(marker, dict) else None,
            "extension_version": (marker or {}).get("extension_version") if isinstance(marker, dict) else None,
            "package_digest": (marker or {}).get("package_digest") if isinstance(marker, dict) else None,
            "active_dir": (marker or {}).get("active_dir") if isinstance(marker, dict) else None,
            "files_private": files_private,
            "helper_present": helper_path.is_file(),
            "hub_binary_present": hub_bin.is_file(),
            "hub_binary_version": binary_version,
            "hub_binary_error": binary_error,
            "hub_state_present": state is not None,
            "hub_state_private": state_err not in ("state_insecure",) if state_err else True,
            "hub_state_error": state_err,
            "hub_healthy": bool(health),
            "hub_error": None if health else hub_err,
            "hub_backend": (health or {}).get("backend") if health else None,
            "hub_capabilities": (health or {}).get("capabilities") if health else [],
            "hub_template_version": (health or {}).get("template_version") if health else None,
            "claude_plugin": claude_installed,
            "pi_extension": pi_installed,
            "omp_extension": omp_installed,
            "state_file": str(data / "claude-receiver.json"),
        },
        "restart_required": restart_required,
    }


def lifecycle_uninstall(data: Path, rid: str) -> dict:
    marker_dir, marker_path, current_path = _current_owner_data(data)
    if marker_dir.exists() and not marker_path.is_file():
        return {"ok": False, "rid": rid, "op": "uninstall",
                "code": "refusing_to_overwrite_non_owned_directory",
                "error": str(marker_dir)}
    marker = read_json(marker_path) if marker_path.is_file() else None
    if not isinstance(marker, dict) or marker.get("owned_by") != OWNER_REMOTE:
        if marker_path.is_file():
            return {"ok": False, "rid": rid, "op": "uninstall",
                    "code": "refusing_to_overwrite_non_owned_directory", "error": str(marker_dir)}
        return {"ok": True, "rid": rid, "op": "uninstall", "uninstalled": False,
                "reason": "not_installed", "state_preserved": True, "credentials_preserved": True}
    current = read_json(current_path) or {}
    targets = current.get("targets", []) if isinstance(current, dict) else []
    active_rel = current.get("active_dir") if isinstance(current, dict) else None
    removed = []
    warnings = []
    state, _err, _reason = _state_at(data)
    health = None
    if state is not None:
        health, _ = probe_hub(state, timeout=0.4)
    # Compute other client markers before removing our components.
    other_extensions = []
    for agent, rel in (("pi", Path.home() / ".pi" / "agent" / "extensions" / "s2t-receiver"),
                        ("omp", Path.home() / ".omp" / "agent" / "extensions" / "s2t-receiver")):
        m = read_json(rel / ".s2t-install.json")
        if rel.is_dir() and not (isinstance(m, dict) and m.get("owned_by") == "s2t-nvim"):
            other_extensions.append(agent)
    # Revoke/shutdown first when this managed hub only serves our owned clients.
    hub_shutdown = False
    if health and health.get("managed") is True and not other_extensions and state is not None:
        hub_shutdown = _stop_managed_hub(state)
    # Claude plugin/marketplace removal through packaged hub uninstall if available.
    active_dir = data / active_rel if active_rel else None
    hub_script = None
    if active_dir and (active_dir / "lua" / "s2t" / "output" / "claude_receiver_hub.py").is_file():
        hub_script = active_dir / "lua" / "s2t" / "output" / "claude_receiver_hub.py"
    if hub_script is not None:
        try:
            proc = subprocess.run([
                sys.executable, "-I", "-B", str(hub_script), "uninstall",
                "--state-file", str(data / "claude-receiver.json"),
                "--claude-cli", os.environ.get("S2T_CLAUDE_CLI") or "claude",
            ], capture_output=True, text=True, timeout=90, stdin=subprocess.DEVNULL)
            if proc.returncode == 0:
                removed.append("claude_plugin")
            else:
                warnings.append("claude_plugin_uninstall_incomplete")
        except Exception:
            warnings.append("claude_plugin_uninstall_incomplete")
    # Remove owned Pi/OMP extension dirs only when their ownership marker matches.
    for agent, rel in (("pi", Path.home() / ".pi" / "agent" / "extensions" / "s2t-receiver"),
                        ("omp", Path.home() / ".omp" / "agent" / "extensions" / "s2t-receiver")):
        try:
            m = read_json(rel / ".s2t-install.json")
            if rel.is_dir() and isinstance(m, dict) and m.get("owned_by") == "s2t-nvim":
                shutil.rmtree(rel)
                removed.append(f"{agent}_extension")
        except Exception:
            warnings.append(f"{agent}_extension_uninstall_incomplete")
    # Remove only owned bin targets.
    for rel in targets:
        dst = data / rel
        try:
            if dst.is_dir() and not dst.is_symlink():
                shutil.rmtree(dst)
                removed.append(rel)
            elif dst.exists() and not dst.is_symlink():
                dst.unlink()
                removed.append(rel)
        except OSError:
            warnings.append(f"remove_failed:{rel}")
    # Remove owned active package directories and marker.
    packages_dir = marker_dir / "packages"
    try:
        if packages_dir.is_dir() and not packages_dir.is_symlink():
            shutil.rmtree(packages_dir)
    except OSError:
        warnings.append("active_package_remove_failed")
    for p in (marker_path, current_path):
        try:
            if p.exists():
                p.unlink()
        except OSError:
            pass
    try:
        if marker_dir.is_dir():
            for child in list(marker_dir.iterdir()):
                if child.is_dir() and not child.is_symlink():
                    shutil.rmtree(child, ignore_errors=True)
                else:
                    try:
                        child.unlink()
                    except OSError:
                        pass
            marker_dir.rmdir()
    except OSError:
        pass
    return {
        "ok": True, "rid": rid, "op": "uninstall", "uninstalled": True,
        "removed": removed, "warnings": warnings,
        "state_preserved": (data / "claude-receiver.json").exists(),
        "credentials_preserved": True,
        "hub_shutdown": hub_shutdown,
    }


def cmd_lifecycle(argv: list[str]) -> int:
    import argparse
    parser = argparse.ArgumentParser(prog="s2t-remote.py lifecycle")
    parser.add_argument("--op", required=True, choices=["install", "update", "doctor", "uninstall"])
    parser.add_argument("--rid", default="")
    parser.add_argument("--package-dir", default=None)
    parser.add_argument("--data-dir", default=None)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    rid = args.rid or secrets.token_hex(8)
    data = Path(args.data_dir).expanduser() if args.data_dir else (
        Path(os.environ.get("S2T_REMOTE_DATA_DIR")).expanduser() if os.environ.get("S2T_REMOTE_DATA_DIR")
        else data_dir())
    try:
        if args.op == "doctor":
            result = lifecycle_doctor(data, rid)
        elif args.op == "uninstall":
            result = lifecycle_uninstall(data, rid)
        else:
            if not args.package_dir:
                result = {"ok": False, "rid": rid, "op": args.op,
                          "code": "package_missing", "error": "package_dir_required"}
            else:
                result = lifecycle_install(args.op, Path(args.package_dir).expanduser(), data, rid)
    except LifeError as exc:
        result = {"ok": False, "rid": rid, "op": args.op, "code": exc.code,
                  "error": exc.detail or exc.code}
    except Exception as exc:
        result = {"ok": False, "rid": rid, "op": args.op, "code": "lifecycle_failed",
                  "error": str(exc)[:200]}
    result["rid"] = rid
    result["op"] = args.op
    print(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
    return 0 if result.get("ok") is True else 1


def main(argv: list[str]) -> int:
    if len(argv) >= 1 and argv[0] == "serve":
        return serve_stdio()
    if len(argv) >= 1 and argv[0] == "package":
        return cmd_package(argv[1:])
    if len(argv) >= 1 and argv[0] == "lifecycle":
        return cmd_lifecycle(argv[1:])
    if len(argv) >= 1 and argv[0] == "version":
        print(json.dumps({
            "ok": True, "service": "s2t-remote-helper", "protocol": PROTOCOL,
            "max_frame_bytes": MAX_FRAME_BYTES, "python": platform.python_version(),
            "helper_version": HELPER_VERSION,
            "helper_capabilities": list(HELPER_CAPABILITIES),
            "capabilities": list(HELPER_CAPABILITIES),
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
