#!/usr/bin/env python3
"""Read-only local/remote probes for S2T.nvim SSH tmux target troubleshooting.

Never writes local or remote files, never starts or stops Hub/tmux/Claude,
and never emits tokens, API keys or raw settings.json contents.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

PANE_FORMAT = "#{pane_id}\t#{session_name}\t#{window_name}\t#{pane_index}\t#{pane_current_command}\t#{pane_current_path}\t#{pane_tty}\t#{pane_pid}"


def run_local(argv, timeout=8):
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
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

    tmux_argv = ["tmux"]
    if args.tmux_socket:
        sock = args.tmux_socket
        tmux_argv += ["-S", sock] if sock.startswith("/") else ["-L", sock]
    panes_out = run_local(tmux_argv + ["list-panes", "-a", "-F", PANE_FORMAT], timeout=5)
    panes = []
    for line in panes_out["stdout"].splitlines():
        cols = line.split("\t")
        if len(cols) >= 8:
            panes.append({
                "pane_id": cols[0], "session_name": cols[1], "window_name": cols[2],
                "pane_index": cols[3], "command": cols[4], "cwd": cols[5],
                "tty": cols[6], "pane_pid": cols[7],
            })
    result["tmux"] = {"code": panes_out["code"], "panes": panes, "stderr": panes_out["stderr"][:200] if panes_out["code"] != 0 else ""}
    return result


REMOTE_PY = r'''
import hashlib, hmac, json, os, platform, pwd, re, secrets, shutil, stat, subprocess, sys, urllib.request
from pathlib import Path

def sh(argv, timeout=4):
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout or "", (p.stderr or "")[-400:]
    except Exception as e:
        return -1, "", str(e)[:200]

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
sock_cfg = tmux_cfg.get("socket") if isinstance(tmux_cfg, dict) else None
tbin = shutil.which("tmux") or next((p for p in ("/usr/bin/tmux", "/usr/local/bin/tmux", "/opt/homebrew/bin/tmux") if os.access(p, os.X_OK)), None)
t_argv = [tbin] if tbin else ["tmux"]
if sock_cfg:
    s = str(sock_cfg)
    t_argv += ["-S", s] if s.startswith("/") else ["-L", s]
out["tmux"] = {"binary": tbin, "configured_socket": sock_cfg, "server_running": False, "version": None, "panes": []}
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
        out["tmux"]["error"] = terr[:200] if terr else "tmux_unavailable"
out["tmux"]["panes"] = panes
tty_map = {}
for p in panes:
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
rc, ps_out, _ = sh(["ps", "-eo", "pid=,ppid=,tty=,args="])
claude_procs = []
if rc == 0:
    for line in ps_out.splitlines():
        parts = line.strip().split(None, 3)
        if len(parts) < 4:
            continue
        pid_s, ppid_s, tty_s, cmd = parts
        first = cmd.split()[0] if cmd.split() else ""
        if not os.path.basename(first).startswith("claude"):
            continue
        pid = int(pid_s)
        tty = norm_tty(tty_s)
        exe = None
        try:
            exe = os.readlink(f"/proc/{pid}/exe")
        except Exception:
            pass
        claude_procs.append({"pid": pid, "ppid": int(ppid_s), "tty": tty, "in_tmux": tty in tty_map, "tmux_pane_ids": tty_map.get(tty, []), "exe": exe, "args_prefix": cmd[:120]})
out["claude"] = {"binary_path": probe_bin, "symlink_target": symlink_target, "version": claude_ver, "processes": claude_procs}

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
out["s2t"] = {
    "data_dir": str(data_dir),
    "helper_present": (data_dir / "bin/s2t-remote.py").is_file(),
    "helper_readable": os.access(str(data_dir / "bin/s2t-remote.py"), os.R_OK),
    "hub_binary_present": (data_dir / "bin/s2t-receiver-hub").is_file(),
    "hub_binary_executable": os.access(str(data_dir / "bin/s2t-receiver-hub"), os.X_OK),
    "state_file_present": (data_dir / "claude-receiver.json").is_file(),
    "claude_plugin_installed": installed,
    "claude_plugin_enabled": enabled_plugin,
    "backend_config": (((cfg.get("output") or {}).get("cmux") or {}).get("claude_receiver") or {}).get("backend"),
}

hub = {"healthy": False, "error": "state_missing"}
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
        req = urllib.request.Request(f"http://127.0.0.1:{port}/health?challenge={challenge}", method="GET")
        with urllib.request.urlopen(req, timeout=0.8) as resp:
            body = json.loads(resp.read().decode("utf-8"))
        expect = hmac.new(str(st_state.get("control_token", "")).encode("utf-8"), ("s2t-health-v2\n" + challenge).encode("utf-8"), hashlib.sha256).hexdigest()
        if body.get("service") == "s2t-claude-receiver" and body.get("protocol") == 2 and body.get("instance_id") == st_state.get("instance_id") and hmac.compare_digest(str(body.get("proof", "")), expect):
            hub = {"healthy": True, "backend": body.get("backend"), "version": body.get("version"), "template_version": body.get("template_version"), "capabilities": body.get("capabilities") or []}
        else:
            hub = {"healthy": False, "error": "identity_mismatch"}
    except Exception as e:
        hub = {"healthy": False, "error": type(e).__name__}
out["hub"] = hub
sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")
'''


def remote_probe(args):
    argv = ssh_base_argv(args.ssh, user=args.user, connect_timeout=args.connect_timeout) + ["python3 -I -B -"]
    try:
        proc = subprocess.run(
            argv, input=REMOTE_PY.encode("utf-8"), capture_output=True, timeout=args.timeout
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
    hints = []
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
    s2t_facts = facts.get("s2t") or {}
    if not s2t_facts.get("helper_present"):
        hints.append("helper_missing: run S2TRemoteInstall (remote helper not installed)")
    if not facts.get("tmux", {}).get("server_running"):
        hints.append("remote_tmux_missing: no running tmux server on remote helper's socket")
    claude = facts.get("claude") or {}
    procs = claude.get("processes") or []
    in_tmux_procs = [p for p in procs if p.get("in_tmux")]
    if procs and not in_tmux_procs:
        hints.append("claude_outside_tmux: running Claude is on a plain SSH pts, not inside remote tmux")
    if in_tmux_procs and s2t_facts.get("claude_plugin_enabled") is False:
        hints.append("claude_receiver_plugin_disabled: enable s2t-claude-receiver in ~/.claude/settings.json")
    srv_iface = facts.get("serving_interface")
    ret = facts.get("return_route") or {}
    if srv_iface and srv_iface.get("kind") == "wireless":
        hints.append("target_ip_is_wifi: destination IP belongs to wireless interface; probe wired IPs in facts.interfaces if preferring wired")
    if srv_iface and ret.get("kind") and srv_iface.get("kind") != ret.get("kind"):
        hints.append("asymmetric_link_medium: inbound interface medium differs from return route medium")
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
