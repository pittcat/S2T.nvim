#!/usr/bin/env python3
"""Read-only local/remote probes for S2T.nvim SSH targets (plain SSH TTY and remote tmux).

Never writes local or remote files, never starts or stops Hub/tmux/Claude/Pi/OMP,
and never emits tokens, API keys, raw command lines, process environments or
terminal text.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

PANE_FORMAT = "#{pane_id}\t#{session_name}\t#{window_name}\t#{pane_index}\t#{pane_current_command}\t#{pane_current_path}\t#{pane_tty}\t#{pane_pid}"


def clean_env(base=None):
    env = dict(os.environ if base is None else base)
    env.pop("TMUX", None)
    env.pop("TMUX_PANE", None)
    return env


def tmux_socket_flags(socket):
    if socket:
        s = str(socket)
        return ["-S", s] if s.startswith("/") else ["-L", s]
    return ["-L", "default"]


def tmux_list_panes_argv(socket=None, binary="tmux", fmt=PANE_FORMAT):
    return [binary] + tmux_socket_flags(socket) + ["list-panes", "-a", "-F", fmt]


def sanitize_ssh_argv(argv_text):
    tokens = (argv_text or "").split()
    out = ["ssh"]
    i = 1 if tokens and os.path.basename(tokens[0]) == "ssh" else 0
    value_opts = {"-p", "-l", "-i", "-F", "-J", "-b", "-c", "-D", "-E", "-I", "-L", "-m", "-O", "-Q", "-R", "-S", "-W", "-w"}
    safe_o_keys = ("BatchMode", "ConnectTimeout", "StrictHostKeyChecking", "User", "HostName", "Port")
    while i < len(tokens):
        tok = tokens[i]
        if tok in value_opts:
            if tok in ("-p", "-l") and i + 1 < len(tokens):
                out.extend([tok, tokens[i + 1]])
            i += 2
            continue
        if tok == "-o":
            if i + 1 < len(tokens):
                opt = tokens[i + 1]
                key = opt.split("=", 1)[0]
                if key in safe_o_keys:
                    out.extend(["-o", opt])
            i += 2
            continue
        if tok.startswith("-"):
            out.append(tok if re.match(r"^-[46AaCcfGgKkMNnqsTtVvXxYy]+$", tok) else "-<flag>")
            i += 1
            continue
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok):
            i += 1
            continue
        out.append(tok)
        break
    return out


def match_agent_name(base):
    b = (base or "").strip()
    if b.startswith("claude"):
        return "claude"
    if b in ("pi", "pi-coding-agent"):
        return "pi"
    if b == "omp":
        return "omp"
    return None


def run_local(argv, timeout=8):
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, env=clean_env())
        return {"code": proc.returncode, "stdout": proc.stdout or "", "stderr": (proc.stderr or "")[-600:]}
    except subprocess.TimeoutExpired:
        return {"code": -1, "stdout": "", "stderr": "timeout", "timeout": True}
    except OSError as exc:
        return {"code": -1, "stdout": "", "stderr": str(exc)}


def parse_ssh_g(text):
    out = {}
    for line in (text or "").splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0] in ("hostname", "user", "port"):
            out.setdefault(parts[0], parts[1].strip())
    return out


def parse_route_get_mac(text):
    out = {}
    for line in (text or "").splitlines():
        m = re.match(r"^\s*(interface|gateway):\s*(\S+)", line)
        if m:
            out["interface" if m.group(1) == "interface" else "gateway"] = m.group(2)
    return out


def parse_ip_route_get(text):
    first = next((l.strip() for l in (text or "").splitlines() if l.strip()), "")
    tokens = first.split()
    out = {"raw": first}
    for key in ("dev", "src"):
        if key in tokens:
            idx = tokens.index(key)
            if idx + 1 < len(tokens):
                out[key] = tokens[idx + 1]
    return out


def parse_networksetup_ports(text):
    ports = []
    cur = None
    for line in (text or "").splitlines():
        if line.startswith("Hardware Port:"):
            cur = {"hardware_port": line.split(":", 1)[1].strip(), "device": None}
            ports.append(cur)
        elif line.startswith("Device:") and cur is not None:
            cur["device"] = line.split(":", 1)[1].strip()
    return ports


def classify_interface(name, operstate=None, has_wireless_dir=False):
    base = (name or "").split("@", 1)[0]
    if base.startswith("lo"):
        return "loopback"
    if base.startswith(("wl", "wlan")) or has_wireless_dir:
        return "wireless"
    virtual_prefixes = ("veth", "docker", "br-", "virbr", "bridge", "tun", "tap", "utun")
    if base.startswith(virtual_prefixes):
        return "virtual_or_loopback"
    if base.startswith(("en", "eth")):
        return "ethernet"
    return "other"


def parse_ip_brief(text, wireless_names=()):
    rows = []
    wset = set(wireless_names or [])
    for line in (text or "").splitlines():
        parts = line.split()
        if len(parts) < 2:
            continue
        raw_name = parts[0]
        name = raw_name.split("@", 1)[0]
        state = parts[1]
        v4 = []
        for item in parts[2:]:
            if "/" in item and "." in item:
                v4.append(item.split("/", 1)[0])
        rows.append({
            "name": name,
            "operstate": state,
            "kind": classify_interface(name, state, name in wset),
            "ipv4": v4,
        })
    return rows


def classify_mac_port(hardware_port):
    label = (hardware_port or "").lower()
    if "wi-fi" in label or "airport" in label:
        return "wireless"
    if "ethernet" in label or "lan" in label:
        return "ethernet"
    return "other"


def s2t_valid_ssh_alias(alias):
    if not isinstance(alias, str) or not alias or len(alias) > 255:
        return False
    if alias.startswith("-") or re.search(r"[\s\x00-\x1f\x7f]", alias):
        return False
    return re.match(r"^[\w][\w._@:\-]*$", alias, flags=re.ASCII) is not None


def ssh_base_argv(target, user=None, connect_timeout=4):
    argv = [
        "ssh", "-T",
        "-o", "BatchMode=yes",
        "-o", "StrictHostKeyChecking=yes",
        "-o", f"ConnectTimeout={int(connect_timeout)}",
    ]
    if user:
        argv += ["-l", user]
    return argv + [target]


def local_probe(args):
    result = {"mode": "local", "ok": True}
    if args.ssh:
        g_argv = ["ssh", "-G"]
        if args.user:
            g_argv += ["-l", args.user]
        g_argv.append(args.ssh)
        g = run_local(g_argv, timeout=5)
        resolved = parse_ssh_g(g["stdout"]) if g["code"] == 0 else {}
        result["ssh_config"] = {
            "target": args.ssh,
            "user_arg": args.user,
            "code": g["code"],
            "resolved": resolved,
            "stderr": g["stderr"] if g["code"] != 0 else "",
        }
        host_ip = resolved.get("hostname") or args.ssh
        result["target_ip"] = host_ip
        result["s2t_alias_validation"] = {
            "target_valid": s2t_valid_ssh_alias(args.ssh),
            "user_at_host_valid": s2t_valid_ssh_alias(f"{args.user}@{host_ip}") if args.user else None,
            "note": "S2T passes hosts[].ssh positionally to ssh (no -l); non-default user must come from user@ip or ~/.ssh/config User.",
        }
        if sys.platform == "darwin":
            r = run_local(["route", "-n", "get", host_ip], timeout=5)
            parsed = parse_route_get_mac(r["stdout"])
            iface = parsed.get("interface")
            medium = None
            hw_port = None
            if iface:
                ns = run_local(["networksetup", "-listallhardwareports"], timeout=5)
                for p in parse_networksetup_ports(ns["stdout"]):
                    if p["device"] == iface:
                        hw_port = p["hardware_port"]
                        medium = classify_mac_port(hw_port)
            status_text = ""
            if iface:
                ifc = run_local(["ifconfig", iface], timeout=5)
                status_text = ifc["stdout"]
            inet_match = re.search(r"^\s*inet\s+(\S+)", status_text, flags=re.M)
            result["route"] = {
                "code": r["code"],
                "interface": iface,
                "gateway": parsed.get("gateway"),
                "hardware_port": hw_port,
                "medium": medium,
                "inactive": "status: inactive" in status_text,
                "local_ip": inet_match.group(1) if inet_match else None,
            }
        else:
            r = run_local(["ip", "route", "get", host_ip], timeout=5)
            parsed = parse_ip_route_get(r["stdout"])
            dev = parsed.get("dev")
            rows = parse_ip_brief(run_local(["ip", "-brief", "addr"], timeout=5)["stdout"]) if dev else []
            kind = next((row["kind"] for row in rows if row["name"] == dev), None)
            result["route"] = {
                "code": r["code"],
                "interface": dev,
                "local_ip": parsed.get("src"),
                "medium": kind,
                "raw": parsed.get("raw"),
            }

    tmux_argv = tmux_list_panes_argv(args.tmux_socket)
    panes_out = run_local(tmux_argv, timeout=5)
    ssh_rows = []
    ps_out = run_local(["ps", "-eo", "pid=,ppid=,tty=,comm=,args="], timeout=5)
    if ps_out["code"] == 0:
        for line in ps_out["stdout"].splitlines():
            parts = line.strip().split(None, 4)
            if len(parts) < 5:
                continue
            comm_base = os.path.basename(parts[3])
            argv0_base = os.path.basename(parts[4].split(None, 1)[0]) if parts[4].split() else ""
            if comm_base != "ssh" and argv0_base != "ssh":
                continue
            ssh_rows.append({
                "pid": int(parts[0]), "ppid": int(parts[1]),
                "tty": parts[2], "argv": sanitize_ssh_argv(parts[4]),
            })
    children_by_ppid = {}
    for line in ps_out["stdout"].splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
            children_by_ppid.setdefault(int(parts[1]), []).append(int(parts[0]))

    def pane_descendants(root_pid):
        seen, frontier, found = {int(root_pid)}, [int(root_pid)], set()
        for _ in range(6):
            nxt = []
            for p in frontier:
                for ch in children_by_ppid.get(p, []):
                    if ch not in seen:
                        seen.add(ch)
                        found.add(ch)
                        nxt.append(ch)
            frontier = nxt
            if not frontier:
                break
        return found

    panes = []
    for line in panes_out["stdout"].splitlines():
        cols = line.split("\t")
        if len(cols) >= 8:
            pids = pane_descendants(int(cols[7])) if cols[7].isdigit() else set()
            pane_ssh = [
                {"pid": s["pid"], "ppid": s["ppid"], "tty": s["tty"], "ssh_argv": s["argv"]}
                for s in ssh_rows
                if s["tty"] == cols[6] or s["pid"] in pids
            ]
            panes.append({
                "pane_id": cols[0], "session_name": cols[1], "window_name": cols[2],
                "pane_index": cols[3], "command": cols[4], "cwd": cols[5],
                "tty": cols[6], "pane_pid": cols[7], "ssh": pane_ssh,
            })
    result["tmux"] = {
        "code": panes_out["code"],
        "socket_args": tmux_socket_flags(args.tmux_socket),
        "panes": panes,
        "stderr": panes_out["stderr"][:200] if panes_out["code"] != 0 else "",
    }
    return result


REMOTE_PY = r'''
import hashlib, hmac, http.client, json, os, platform, pwd, re, secrets, shutil, stat, subprocess, sys, time, urllib.parse, urllib.request
from pathlib import Path

def clean_env():
    env = dict(os.environ)
    env.pop("TMUX", None)
    env.pop("TMUX_PANE", None)
    return env

def sh(argv, timeout=4):
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, env=clean_env())
        return p.returncode, p.stdout or "", (p.stderr or "")[-400:]
    except Exception as e:
        return -1, "", type(e).__name__

def cls_iface(name, operstate=None, wireless=False):
    base = (name or "").split("@", 1)[0]
    if base.startswith("lo"):
        return "loopback"
    if base.startswith(("wl", "wlan")) or wireless:
        return "wireless"
    if base.startswith(("veth", "docker", "br-", "virbr", "bridge", "tun", "tap", "utun")):
        return "virtual"
    if base.startswith(("en", "eth")):
        return "ethernet"
    return "other"

def norm_tty(t):
    t = (t or "").strip()
    if t in ("", "?", "??", "-"):
        return ""
    if t.startswith("/dev/"):
        return t
    if t.startswith("pts/") or t.startswith("tty"):
        return "/dev/" + t
    return t

def match_agent_name(base):
    b = (base or "").strip()
    if b.startswith("claude"):
        return "claude"
    if b in ("pi", "pi-coding-agent"):
        return "pi"
    if b == "omp":
        return "omp"
    return None

def http_json(port, method, path, raw=None, headers=None, timeout=2.0):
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

def signed_post(state, path, payload, timeout=3.0):
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    nonce = secrets.token_hex(16)
    ts = str(int(time.time() * 1000))
    canonical = "\n".join(["s2t-receiver-v2", "POST", path, "control", nonce, ts, hashlib.sha256(raw).hexdigest()])
    mac = hmac.new(str(state.get("control_token", "")).encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256).hexdigest()
    headers = {
        "Content-Type": "application/json",
        "Connection": "close",
        "X-S2T-Protocol": "2",
        "X-S2T-Role": "control",
        "X-S2T-Nonce": nonce,
        "X-S2T-Ts": ts,
        "X-S2T-Mac": mac,
    }
    return http_json(state["port"], "POST", path, raw=raw, headers=headers, timeout=timeout)

def safe_str(val, limit=64):
    if not isinstance(val, str) or not val:
        return None
    return val[:limit] if re.match(r"^[\w.@:/+-]+$", val) else None

def norm_actions(raw):
    if isinstance(raw, list):
        return [a for a in raw if a in ("fill", "submit")]
    if isinstance(raw, dict):
        return {"fill": raw.get("fill") is True, "submit": raw.get("submit") is True}
    return None

out = {}
out["hostname"] = platform.node()
out["user"] = pwd.getpwuid(os.getuid()).pw_name
ssh_conn = os.environ.get("SSH_CONNECTION", "").split()
out["ssh_connection"] = {
    "client_ip": ssh_conn[0] if len(ssh_conn) == 4 else None,
    "client_port": int(ssh_conn[1]) if len(ssh_conn) == 4 and ssh_conn[1].isdigit() else None,
    "server_ip": ssh_conn[2] if len(ssh_conn) == 4 else None,
    "server_port": int(ssh_conn[3]) if len(ssh_conn) == 4 and ssh_conn[3].isdigit() else None,
}
out["platform"] = platform.system().lower()
out["machine"] = platform.machine()
out["python_version"] = platform.python_version()

w_names = []
try:
    for n in os.listdir("/sys/class/net"):
        if os.path.isdir(f"/sys/class/net/{n}/wireless") or os.path.exists(f"/sys/class/net/{n}/wireless"):
            w_names.append(n)
except Exception:
    pass
rc, brief, err = sh(["ip", "-brief", "addr"])
interfaces = []
for line in brief.splitlines():
    parts = line.split()
    if len(parts) < 2:
        continue
    name = parts[0].split("@", 1)[0]
    state = parts[1]
    v4 = [x.split("/", 1)[0] for x in parts[2:] if "/" in x and "." in x]
    interfaces.append({"name": name, "operstate": state, "kind": cls_iface(name, state, name in w_names), "ipv4": v4})
out["interfaces"] = interfaces
srv_ip = out["ssh_connection"]["server_ip"]
out["serving_interface"] = next((i for i in interfaces if srv_ip in i["ipv4"]), None)
client_ip = out["ssh_connection"]["client_ip"]
if client_ip:
    rc, rt, _ = sh(["ip", "route", "get", client_ip])
    first = next((l.strip() for l in rt.splitlines() if l.strip()), "")
    toks = first.split()
    dev = toks[toks.index("dev") + 1] if "dev" in toks and toks.index("dev") + 1 < len(toks) else None
    src = toks[toks.index("src") + 1] if "src" in toks and toks.index("src") + 1 < len(toks) else None
    rkind = next((i["kind"] for i in interfaces if i["name"] == dev), None)
    out["return_route"] = {"dev": dev, "src": src, "kind": rkind, "raw": first}

data_dir = Path(os.environ.get("S2T_REMOTE_DATA_DIR") or (Path(os.environ.get("XDG_DATA_HOME") or (Path.home() / ".local/share/nvim")) / "s2t"))
data_dir = Path(data_dir)
cfg = {}
try:
    cfg = json.loads((data_dir / "config.json").read_text())
except Exception:
    cfg = {}
tmux_cfg = (cfg.get("output") or {}).get("tmux") or {}
sock_cfg = os.environ.get("S2T_REMOTE_TMUX_SOCKET") or (tmux_cfg.get("socket") if isinstance(tmux_cfg, dict) else None)
tbin = shutil.which("tmux") or next((p for p in ("/usr/bin/tmux", "/usr/local/bin/tmux", "/opt/homebrew/bin/tmux") if os.access(p, os.X_OK)), None)
sock_args = (["-S", str(sock_cfg)] if str(sock_cfg).startswith("/") else ["-L", str(sock_cfg)]) if sock_cfg else ["-L", "default"]
t_argv = [tbin] + sock_args if tbin else None
out["tmux"] = {
    "binary": tbin,
    "available": tbin is not None,
    "configured_socket": sock_cfg,
    "socket_args": sock_args,
    "server_running": False,
    "version": None,
    "panes": [],
}
if tbin:
    rc, ver, _ = sh([tbin, "-V"])
    out["tmux"]["version"] = ver.strip() or None
    rc, panes_raw, terr = sh(t_argv + ["list-panes", "-a", "-F", "#{pane_id}\t#{session_name}\t#{window_name}\t#{pane_current_command}\t#{pane_current_path}\t#{pane_tty}\t#{pane_pid}\t#{session_attached}\t#{window_active}\t#{pane_active}"])
    panes = []
    if rc == 0:
        out["tmux"]["server_running"] = True
        for line in panes_raw.splitlines():
            c = line.split("\t")
            if len(c) >= 10:
                att = c[7] != "0" and c[7] != ""
                vis = att and c[8] == "1" and c[9] == "1"
                panes.append({"pane_id": c[0], "session_name": c[1], "window_name": c[2], "command": c[3], "cwd": c[4], "pane_tty": norm_tty(c[5]), "pane_pid": c[6], "visible": vis})
    else:
        out["tmux"]["error"] = "no_server_or_socket_error"
out["tmux"]["panes"] = panes
tty_map = {}
for p in out["tmux"]["panes"]:
    tty_map.setdefault(p["pane_tty"], []).append(p["pane_id"])

claude_bin_local = Path.home() / ".local" / "bin" / "claude"
claude_which = shutil.which("claude")
probe_bin = str(claude_bin_local) if os.access(str(claude_bin_local), os.X_OK) else claude_which
claude_ver = None
if probe_bin:
    rc, ver_out, ver_err = sh([probe_bin, "--version"], timeout=6)
    claude_ver = (ver_out or ver_err).strip().splitlines()[0][:80] if (ver_out or ver_err).strip() else None
symlink_target = None
try:
    symlink_target = str(claude_bin_local.resolve())
except Exception:
    pass

comm_by_pid = {}
rc_c, comm_out, _ = sh(["ps", "-eo", "pid=,comm="])
if rc_c == 0:
    for line in comm_out.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            comm_by_pid[int(parts[0])] = os.path.basename(parts[1])

rc, ps_out, _ = sh(["ps", "-eo", "pid=,ppid=,tty=,args="])
ppid_map = {}
ps_rows = []
if rc == 0:
    for line in ps_out.splitlines():
        parts = line.strip().split(None, 3)
        if len(parts) < 4 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        pid, ppid = int(parts[0]), int(parts[1])
        ppid_map[pid] = ppid
        ps_rows.append((pid, ppid, parts[2], parts[3]))

def has_sshd_ancestor(ppid):
    cur = ppid
    seen = set()
    for _ in range(12):
        if cur <= 1 or cur in seen:
            break
        seen.add(cur)
        cname = comm_by_pid.get(cur, "")
        if cname == "sshd" or cname.startswith("sshd"):
            return True
        cur = ppid_map.get(cur, 0)
    return False

def has_ssh_tty_env(pid):
    try:
        with open(f"/proc/{pid}/environ", "rb") as f:
            data = f.read(65536)
        for item in data.split(b"\x00"):
            if item.startswith(b"SSH_TTY=") and len(item) > 8:
                return True
    except Exception:
        pass
    return False

agents = {"claude": [], "pi": [], "omp": []}
for pid, ppid, tty_s, cmd in ps_rows:
    comm_base = comm_by_pid.get(pid, "")
    toks = cmd.split()
    argv0_base = os.path.basename(toks[0]) if toks else ""
    agent = match_agent_name(comm_base) or match_agent_name(argv0_base)
    if agent is None and argv0_base in ("node", "bun", "deno") and len(toks) > 1:
        for tok in toks[1:3]:
            agent = match_agent_name(os.path.basename(tok))
            if agent is None and "pi-coding-agent" in tok.split("/"):
                agent = "pi"
            if agent:
                break
    if agent is None:
        continue
    tty = norm_tty(tty_s)
    exe = None
    try:
        exe = os.readlink(f"/proc/{pid}/exe")
    except Exception:
        pass
    cwd = None
    try:
        cwd = os.readlink(f"/proc/{pid}/cwd")
    except Exception:
        pass
    ssh_ctx = has_sshd_ancestor(ppid) or has_ssh_tty_env(pid)
    rec = {
        "agent": agent, "pid": pid, "ppid": ppid, "tty": tty,
        "in_tmux": tty in tty_map, "tmux_pane_ids": tty_map.get(tty, []),
        "ssh_context": ssh_ctx, "exe": exe, "cwd": cwd,
        "name": comm_base or argv0_base,
    }
    agents[agent].append(rec)

out["agents"] = agents
claude_procs = agents["claude"]
out["claude"] = {"binary_path": probe_bin, "symlink_target": symlink_target, "version": claude_ver, "processes": claude_procs}

def read_marker(path, agent):
    p = Path(path)
    out_m = {"present": p.is_file(), "owned": False, "owned_by": None, "version": None, "template_version": None, "agent": agent}
    if out_m["present"]:
        try:
            data = json.loads(p.read_text())
            if isinstance(data, dict):
                ob = data.get("owned_by")
                out_m["owned_by"] = ob if isinstance(ob, str) else None
                out_m["owned"] = ob == "s2t-nvim"
                tv = data.get("template_version")
                ver = data.get("version") or data.get("client_version")
                out_m["template_version"] = tv if isinstance(tv, str) else None
                out_m["version"] = ver if isinstance(ver, str) else None
                if isinstance(data.get("agent"), str):
                    out_m["agent"] = data["agent"]
        except Exception:
            pass
    return out_m

installed = []
try:
    ip_data = json.loads((Path.home() / ".claude/plugins/installed_plugins.json").read_text())
    for key, entries in (ip_data.get("plugins") or {}).items():
        if key.startswith("s2t-claude-receiver@"):
            for e in entries or []:
                if isinstance(e, dict):
                    installed.append({"key": key, "version": e.get("version"), "scope": e.get("scope")})
except Exception:
    pass
enabled_plugin = None
try:
    st = json.loads((Path.home() / ".claude/settings.json").read_text())
    ep = st.get("enabledPlugins") or {}
    for k, v in ep.items():
        if k.startswith("s2t-claude-receiver@"):
            enabled_plugin = v is True
except Exception:
    pass

claude_marker_path = Path(os.environ.get("S2T_REMOTE_DATA_DIR") or (Path(os.environ.get("XDG_DATA_HOME") or (Path.home() / ".local/share/nvim")) / "s2t")) / "claude-receiver-plugin" / ".s2t-install.json"
claude_recv_marker = read_marker(claude_marker_path, "claude")
if not claude_recv_marker.get("present") and installed:
    claude_recv_marker["present"] = True
    claude_recv_marker["owned"] = True
    claude_recv_marker["version"] = installed[0].get("version")
    claude_recv_marker["template_version"] = installed[0].get("version")
    claude_recv_marker["source"] = "installed_plugins.json"
claude_recv_marker["installed_plugins_count"] = len(installed)
claude_recv_marker["plugin_enabled"] = enabled_plugin
pi_marker = read_marker(Path.home() / ".pi/agent/extensions/s2t-receiver/.s2t-install.json", "pi")
omp_marker = read_marker(Path.home() / ".omp/agent/extensions/s2t-receiver/.s2t-install.json", "omp")

out["s2t"] = {
    "data_dir": str(data_dir),
    "helper_present": (data_dir / "bin/s2t-remote.py").is_file(),
    "helper_readable": os.access(str(data_dir / "bin/s2t-remote.py"), os.R_OK),
    "hub_binary_present": (data_dir / "bin/s2t-receiver-hub").is_file(),
    "hub_binary_executable": os.access(str(data_dir / "bin/s2t-receiver-hub"), os.X_OK),
    "state_file_present": (data_dir / "claude-receiver.json").is_file(),
    "claude_plugin_installed": installed,
    "claude_plugin_enabled": enabled_plugin,
    "receivers": {"claude": claude_recv_marker, "pi": pi_marker, "omp": omp_marker},
    "backend_config": (((cfg.get("output") or {}).get("cmux") or {}).get("claude_receiver") or {}).get("backend"),
}

hub = {"healthy": False, "error": "state_missing", "capabilities": [], "sessions": []}
state_file = data_dir / "claude-receiver.json"
st_state = None
try:
    lst = os.lstat(state_file)
    if stat.S_ISLNK(lst.st_mode) or not stat.S_ISREG(lst.st_mode) or lst.st_uid != os.getuid() or (lst.st_mode & 0o077):
        hub["error"] = "state_insecure"
    else:
        st_state = json.loads(state_file.read_text())
except Exception:
    st_state = None
if st_state is not None and hub.get("error") != "state_insecure":
    try:
        port = int(st_state.get("port"))
        challenge = secrets.token_hex(16)
        code_h, body_h = http_json(port, "GET", "/health?challenge=" + challenge, timeout=0.8)
        expect = hmac.new(str(st_state.get("control_token", "")).encode("utf-8"), ("s2t-health-v2\n" + challenge).encode("utf-8"), hashlib.sha256).hexdigest()
        if code_h == 200 and isinstance(body_h, dict) and body_h.get("service") == "s2t-claude-receiver" and body_h.get("protocol") == 2 and body_h.get("instance_id") == st_state.get("instance_id") and hmac.compare_digest(str(body_h.get("proof", "")), expect):
            caps = body_h.get("capabilities") if isinstance(body_h.get("capabilities"), list) else []
            hub = {
                "healthy": True,
                "backend": body_h.get("backend"),
                "version": body_h.get("version"),
                "template_version": body_h.get("template_version"),
                "agent_extension_version": body_h.get("agent_extension_version"),
                "instance_id": body_h.get("instance_id"),
                "capabilities": [str(c) for c in caps if isinstance(c, str)],
                "sessions": [],
            }
            if hub["capabilities"]:
                code_s, body_s = signed_post(st_state, "/status", {}, timeout=3.0)
                if code_s == 200 and isinstance(body_s, dict) and body_s.get("ok") is True:
                    hub["status_ok"] = True
                    if not hub["capabilities"] and isinstance(body_s.get("capabilities"), list):
                        hub["capabilities"] = [str(c) for c in body_s["capabilities"] if isinstance(c, str)]
                    for s in body_s.get("sessions") or []:
                        if not isinstance(s, dict):
                            continue
                        loc = s.get("location") if isinstance(s.get("location"), dict) else {}
                        ltype = loc.get("type") if isinstance(loc.get("type"), str) else None
                        tty = norm_tty(loc.get("tty") or loc.get("pane_tty"))
                        pane_id = loc.get("pane_id") if isinstance(loc.get("pane_id"), str) else None
                        sid_raw = str(s.get("session_id") or "")
                        sid_alnum = re.sub(r"[^A-Za-z0-9]", "", sid_raw)[:8]
                        cr = s.get("capability_reason")
                        hub["sessions"].append({
                            "agent": safe_str(s.get("agent") or "claude", 32) or "claude",
                            "session_short": sid_alnum or None,
                            "location_type": ltype,
                            "location_id": safe_str(loc.get("location_id"), 64),
                            "tty": tty or None,
                            "pane_id": pane_id,
                            "generation": s.get("generation"),
                            "live": s.get("live") is True,
                            "foreground": s.get("foreground") if isinstance(s.get("foreground"), bool) else None,
                            "actions": norm_actions(s.get("actions")),
                            "capability_reason": safe_str(cr, 80),
                        })
                else:
                    hub["status_ok"] = False
                    hub["status_error"] = "hub_status_failed"
        else:
            hub = {"healthy": False, "error": "identity_mismatch", "capabilities": [], "sessions": []}
    except Exception as e:
        hub = {"healthy": False, "error": type(e).__name__, "capabilities": [], "sessions": []}
out["hub"] = hub
sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")
'''


def _receiver_marker_ok(facts, agent):
    s2t = facts.get("s2t") or {}
    if agent == "claude":
        installed = s2t.get("claude_plugin_installed") or []
        enabled = s2t.get("claude_plugin_enabled")
        recv = ((s2t.get("receivers") or {}).get("claude")) or {}
        present = bool(installed) or bool(recv.get("present"))
        owned = bool(installed) or bool(recv.get("owned"))
        return bool(present and owned and enabled is not False)
    marker = ((s2t.get("receivers") or {}).get(agent)) or {}
    return bool(marker.get("present") and marker.get("owned"))


def _safe_code(val, default="unknown"):
    s = str(val or default)
    return re.sub(r"[^A-Za-z0-9_.:-]", "_", s)[:64]


def remote_hints(facts):
    facts = facts or {}
    hints = []
    tmux = facts.get("tmux") or {}
    hub = facts.get("hub") or {}
    s2t = facts.get("s2t") or {}
    caps = hub.get("capabilities") or []
    hub_healthy = hub.get("healthy") is True
    sessions = [s for s in (hub.get("sessions") or []) if isinstance(s, dict)]

    if not s2t.get("helper_present"):
        hints.append("helper_missing: remote s2t-remote.py helper not installed; run S2TRemoteInstall / remote_install only when user authorizes setup")

    if not tmux.get("available") and tmux.get("binary") is None:
        hints.append("tmux_missing: tmux binary not found on remote (informational for tmux path only; plain SSH ssh_tty targets do not need tmux)")
    elif not tmux.get("server_running"):
        hints.append("remote_tmux_missing: no running tmux server on remote configured/default socket (informational for tmux path only; plain SSH ssh_tty targets unaffected)")

    if tmux.get("server_running") and hub_healthy and "tmux_v1" not in caps:
        hints.append("hub_capability_gap: Hub healthy but missing tmux_v1 capability — remote tmux targets may be blocked (ssh_tty targets unaffected when ssh_tty_v1 present)")

    live_tty_sessions = [s for s in sessions if s.get("location_type") == "ssh_tty" and s.get("live") is True]
    if live_tty_sessions:
        by_agent = {}
        for s in live_tty_sessions:
            a = str(s.get("agent") or "claude")
            by_agent.setdefault(a, []).append(s)
        parts = []
        for a in sorted(by_agent):
            items = by_agent[a]
            ttys = sorted({str(x.get("tty") or "?") for x in items})
            idents = [str(x.get("location_id") or x.get("session_short") or "?") for x in items]
            parts.append(f"{a} count={len(items)} ttys={','.join(ttys)} ids={','.join(idents)}")
        hints.append("ssh_tty_registered: live plain-SSH Hub sessions ready as :S2TTarget candidates when host configured in output.tmux.hosts with tmux.enabled=true (" + "; ".join(parts) + ")")

    agents = facts.get("agents") or {}
    if not agents and isinstance((facts.get("claude") or {}).get("processes"), list):
        agents = {"claude": facts["claude"]["processes"]}
    procs = []
    for a in ("claude", "pi", "omp"):
        for p in (agents.get(a) or []):
            if isinstance(p, dict):
                rec = dict(p)
                rec.setdefault("agent", a)
                procs.append(rec)

    registered_ttys = {s.get("tty") for s in live_tty_sessions if s.get("tty")}
    unmatched = {}
    for p in procs:
        tty = p.get("tty")
        if p.get("in_tmux") is False and p.get("ssh_context") is True and tty and tty not in registered_ttys:
            unmatched[(str(p.get("agent") or "unknown"), tty)] = p

    emitted_hub_gap = False
    emitted_hub_offline = False
    for (agent, tty) in sorted(unmatched):
        if not hub_healthy:
            if not emitted_hub_offline:
                err_code = _safe_code(hub.get("error"), "offline")
                hints.append(f"hub_offline: Hub 未运行或不可达（healthy=false, error={err_code}）— 非 SSH 网络配置问题；Hub 离线时探测不自动启动，请检查远端 Hub 服务状态/版本后再验证普通 SSH 目标")
                emitted_hub_offline = True
            continue
        if "ssh_tty_v1" not in caps:
            if not emitted_hub_gap:
                hints.append("hub_ssh_tty_unsupported: Hub 健康但缺少 ssh_tty_v1 能力（Hub 版本过旧不支持普通 SSH TTY）；远端 tmux 路径仍按 tmux_v1 能力可用，普通 SSH 目标需升级远端 Go Hub 与接收端插件/扩展")
                emitted_hub_gap = True
            continue
        if not _receiver_marker_ok(facts, agent):
            hints.append(f"receiver_not_installed:{agent}: {agent} 在 {tty} 的 SSH 会话中运行但接收器安装标记缺失或插件未启用（不读取扩展代码/密钥）— 需在用户授权的安装窗口安装接收端")
        else:
            hints.append(f"receiver_not_loaded:{agent}: {agent} 在 {tty} 运行且接收器标记已安装，但 Hub 无匹配的 live ssh_tty 会话 — 插件/扩展未加载、版本过旧或 Claude 需用户自行重启会话加载新插件（探测不重启 Agent）")

    if (facts.get("claude") or {}).get("processes") and s2t.get("claude_plugin_enabled") is False:
        hints.append("claude_receiver_plugin_disabled: enable s2t-claude-receiver in ~/.claude/settings.json (manual step by user)")

    for s in sessions:
        reason = s.get("capability_reason")
        if reason and (str(reason) in ("agent_disabled", "protocol_version_unverified") or s.get("live") is True):
            rcode = _safe_code(reason)
            hints.append(f"receiver_capability_blocked: agent={s.get('agent') or 'claude'} tty={s.get('tty') or '?'} location_type={s.get('location_type') or '?'} reason={rcode} — 接收端被禁用或协议/模板版本未通过核验，请升级或启用对应接收插件/扩展")

    srv_iface = facts.get("serving_interface")
    ret = facts.get("return_route") or {}
    if srv_iface and srv_iface.get("kind") == "wireless":
        hints.append("target_ip_is_wifi: destination IP belongs to wireless interface; probe wired IPs in facts.interfaces if preferring wired")
    if srv_iface and ret.get("kind") and srv_iface.get("kind") != ret.get("kind"):
        hints.append("asymmetric_link_medium: inbound interface medium differs from return route medium")
    return hints


def verify_verdict(receipt=None, independent=None, composer_empty=True):
    receipt = receipt or {}
    status = str(receipt.get("status") or ("failed" if receipt.get("ok") is False else "unknown"))
    receipt_ok = receipt.get("ok") is True and status in ("filled", "submitted") and receipt.get("definite", True) is not False
    if status in ("unknown", "accepted") or receipt.get("timeout") is True:
        return {
            "verified": False, "verification_status": "unknown",
            "receipt_status": status, "receipt_confirmed": False,
            "reason": "结果未知或已接收但未确认，保留 unknown 锁且绝不重试", "retry": False,
        }
    if composer_empty is False:
        return {
            "verified": False, "verification_status": "skipped",
            "receipt_status": status, "receipt_confirmed": False,
            "reason": "输入框草稿状态非空或未确认，跳过写入", "retry": False,
        }
    indep = independent or {}
    evidence_ok = (
        indep.get("confirmed") is True
        and indep.get("kind") in ("human_observation", "verified_local_ssh_pane", "verified_local_tmux_pane")
        and (indep.get("kind") == "human_observation" or (indep.get("matched_host") is True and indep.get("matched_location") is True))
        and (indep.get("found_marker") is True or status == "submitted")
    )
    if receipt_ok and evidence_ok:
        return {
            "verified": True, "verification_status": "verified",
            "receipt_status": status, "receipt_confirmed": True,
            "reason": "Hub 回执与独立证据一致", "retry": False,
        }
    return {
        "verified": False, "verification_status": "unverified",
        "receipt_status": status, "receipt_confirmed": receipt_ok,
        "reason": "回执与独立证据分离：当前缺少有效独立证据确认标记已进入目标输入框/会话" if receipt_ok else "回执本身未确认成功投递",
        "retry": False,
    }


def remote_probe(args):
    argv = ssh_base_argv(args.ssh, user=args.user, connect_timeout=args.connect_timeout) + ["python3 -I -B -"]
    try:
        proc = subprocess.run(
            argv, input=REMOTE_PY.encode("utf-8"), capture_output=True, timeout=args.timeout, env=clean_env()
        )
    except subprocess.TimeoutExpired:
        return {"mode": "remote", "ok": False, "error": "ssh_timeout", "target": args.ssh, "user": args.user}
    except OSError as exc:
        return {"mode": "remote", "ok": False, "error": "ssh_spawn_failed", "message": str(exc), "target": args.ssh}
    stderr = (proc.stderr or b"").decode("utf-8", errors="replace")[-600:]
    raw_out = (proc.stdout or b"").decode("utf-8", errors="replace").strip()
    facts = None
    for line in reversed(raw_out.splitlines()):
        try:
            cand = json.loads(line)
            if isinstance(cand, dict):
                facts = cand
                break
        except json.JSONDecodeError:
            continue
    resolved = None
    g_argv = ["ssh", "-G"]
    if args.user:
        g_argv += ["-l", args.user]
    g_argv.append(args.ssh)
    g = run_local(g_argv, timeout=5)
    if g["code"] == 0:
        resolved = parse_ssh_g(g["stdout"])
    if proc.returncode != 0 or facts is None:
        if "Host key verification failed" in stderr:
            code = "host_key_failed"
        elif "Permission denied" in stderr:
            code = "ssh_auth_failed"
        elif "Could not resolve hostname" in stderr or "Connection timed out" in stderr or "Connection refused" in stderr:
            code = "ssh_unreachable"
        else:
            code = "ssh_or_remote_python_failed"
        return {
            "mode": "remote", "ok": False, "error": code, "ssh_exit_code": proc.returncode,
            "stderr": stderr, "resolved_ssh_config": resolved, "target": args.ssh, "user": args.user,
        }
    hints = remote_hints(facts)
    return {
        "mode": "remote", "ok": True, "target": args.ssh, "user": args.user,
        "resolved_ssh_config": resolved, "facts": facts, "hints": hints,
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_local = sub.add_parser("local", help="read-only local ssh config, route/NIC medium and tmux probe")
    p_local.add_argument("--ssh", help="ssh alias or IP (resolved via ssh -G without connecting)")
    p_local.add_argument("--user", help="optional ssh user override")
    p_local.add_argument("--tmux-socket", help="optional local tmux socket name (-L) or path (-S)")
    p_local.add_argument("--pretty", action="store_true")

    p_remote = sub.add_parser("remote", help="read-only remote probe over BatchMode SSH")
    p_remote.add_argument("--ssh", required=True, help="ssh alias or IP")
    p_remote.add_argument("--user", help="optional ssh user override (-l)")
    p_remote.add_argument("--connect-timeout", type=int, default=4)
    p_remote.add_argument("--timeout", type=float, default=20)
    p_remote.add_argument("--pretty", action="store_true")

    args = parser.parse_args(argv)
    result = local_probe(args) if args.cmd == "local" else remote_probe(args)
    print(json.dumps(result, ensure_ascii=False, indent=2 if args.pretty else None))
    return 0 if result.get("ok") else 2


if __name__ == "__main__":
    sys.exit(main())
