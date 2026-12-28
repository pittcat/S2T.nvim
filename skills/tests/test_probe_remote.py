import argparse
import ast
import hashlib
import hmac
import http.server
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock
import importlib.util

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "skills" / "s2t-remote-target" / "scripts" / "probe_remote.py"
spec = importlib.util.spec_from_file_location("probe_remote", SCRIPT)
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


class ProbeParsingTests(unittest.TestCase):
    def test_parse_ssh_g_first_value(self):
        out = probe.parse_ssh_g("hostname 192.168.31.67\nuser pittcat\nport 22\nuser other\n")
        self.assertEqual(out, {"hostname": "192.168.31.67", "user": "pittcat", "port": "22"})

    def test_mac_route_and_ports(self):
        route = probe.parse_route_get_mac("   route to: 192.168.31.182\n interface: en9\n gateway: 192.168.31.1\n")
        self.assertEqual(route["interface"], "en9")
        self.assertEqual(route["gateway"], "192.168.31.1")
        ports = probe.parse_networksetup_ports(
            "Hardware Port: USB 10/100/1000 LAN\nDevice: en9\nEthernet Address: 00:e0:4c:4c:83:68\n\nHardware Port: Wi-Fi\nDevice: en0\n"
        )
        self.assertEqual(ports[0]["device"], "en9")
        self.assertEqual(probe.classify_mac_port(ports[0]["hardware_port"]), "ethernet")
        self.assertEqual(probe.classify_mac_port("Wi-Fi"), "wireless")

    def test_interface_classification_and_brief(self):
        self.assertEqual(probe.classify_interface("lo"), "loopback")
        self.assertEqual(probe.classify_interface("wlp0s20f3"), "wireless")
        self.assertEqual(probe.classify_interface("eno1"), "ethernet")
        self.assertEqual(probe.classify_interface("veth3e0e15e@if8"), "virtual_or_loopback")
        self.assertEqual(probe.classify_interface("custom0", has_wireless_dir=True), "wireless")
        rows = probe.parse_ip_brief(
            "eno1 UP 192.168.31.67/24 2408:1::1/64 fe80::1/64\nwlp0s20f3 UP 192.168.31.182/24\n",
            ["wlp0s20f3"],
        )
        self.assertEqual(rows[0]["ipv4"], ["192.168.31.67"])
        self.assertEqual(rows[0]["kind"], "ethernet")
        self.assertEqual(rows[1]["kind"], "wireless")

    def test_ip_route_get(self):
        r = probe.parse_ip_route_get("192.168.31.210 dev eno1 src 192.168.31.67 uid 1000\n    cache\n")
        self.assertEqual(r["dev"], "eno1")
        self.assertEqual(r["src"], "192.168.31.67")

    def test_ssh_alias_validation(self):
        for good in ("Nuc", "192.168.31.67", "user@192.168.31.67", "box-01.local"):
            self.assertTrue(probe.s2t_valid_ssh_alias(good), good)
        for bad in ("", "-oProxyCommand=evil", "has space", "a;id", "x" * 256, "-Nuc"):
            self.assertFalse(probe.s2t_valid_ssh_alias(bad), bad)

    def test_ssh_base_argv_security_flags(self):
        argv = probe.ssh_base_argv("192.168.31.67", user="alice", connect_timeout=3)
        self.assertIn("BatchMode=yes", argv)
        self.assertIn("StrictHostKeyChecking=yes", argv)
        self.assertIn("ConnectTimeout=3", argv)
        self.assertEqual(argv[-3:], ["-l", "alice", "192.168.31.67"])
        plain = probe.ssh_base_argv("192.168.31.67")
        self.assertNotIn("-l", plain)
        self.assertEqual(plain[-1], "192.168.31.67")


def hint_codes(hints):
    codes = set()
    for h in hints:
        head = h.split(" ", 1)[0]
        codes.add(head)
        codes.add(head.split(":", 1)[0])
    return codes


def base_facts():
    return {
        "tmux": {"binary": "/usr/bin/tmux", "available": True, "server_running": False, "panes": []},
        "s2t": {
            "helper_present": True,
            "claude_plugin_installed": [{"version": "0.5.0"}],
            "claude_plugin_enabled": True,
            "receivers": {
                "claude": {"present": True, "owned": True},
                "pi": {"present": True, "owned": True, "template_version": "1.3.0"},
                "omp": {"present": True, "owned": True, "template_version": "1.3.0"},
            },
        },
        "hub": {
            "healthy": True, "error": None,
            "capabilities": ["tmux_v1", "multi_agent_v1", "ssh_tty_v1"],
            "sessions": [],
        },
        "agents": {"claude": [], "pi": [], "omp": []},
        "claude": {"processes": []},
    }


class RemoteHintsTests(unittest.TestCase):
    def assert_no_forbidden_advice(self, hints):
        joined = "\n".join(hints)
        for bad in ("new-session", "new-window", "send-keys", "tmux attach", "attach -t", "Trust this folder", "C-u"):
            self.assertNotIn(bad, joined)

    def test_all_agents_registered_ssh_tty_tmux_missing_is_info_only(self):
        facts = base_facts()
        facts["tmux"] = {"binary": None, "available": False, "server_running": False, "panes": []}
        for idx, agent in enumerate(("claude", "pi", "omp"), start=2):
            tty = f"/dev/pts/{idx}"
            facts["hub"]["sessions"].append({
                "agent": agent, "session_short": f"{agent}1234", "location_type": "ssh_tty",
                "location_id": f"{agent}0123456789abcdef", "tty": tty, "generation": 1, "live": True,
            })
            facts["agents"][agent].append({"agent": agent, "pid": 100 + idx, "tty": tty, "in_tmux": False, "ssh_context": True})
        hints = probe.remote_hints(facts)
        codes = hint_codes(hints)
        self.assertIn("ssh_tty_registered", codes)
        self.assertIn("tmux_missing", codes)
        self.assertNotIn("remote_tmux_missing", codes)
        self.assertNotIn("receiver_not_loaded", codes)
        self.assertNotIn("receiver_not_installed", codes)
        self.assertNotIn("hub_offline", codes)
        for h in hints:
            if h.startswith("tmux_missing"):
                self.assertIn("informational", h)
                self.assertIn("plain SSH", h)
        self.assert_no_forbidden_advice(hints)

    def test_receiver_not_loaded_and_not_installed_per_agent(self):
        facts = base_facts()
        facts["agents"]["claude"].append({"agent": "claude", "pid": 11, "tty": "/dev/pts/2", "in_tmux": False, "ssh_context": True})
        facts["agents"]["pi"].append({"agent": "pi", "pid": 12, "tty": "/dev/pts/3", "in_tmux": False, "ssh_context": True})
        facts["agents"]["omp"].append({"agent": "omp", "pid": 13, "tty": "/dev/pts/4", "in_tmux": False, "ssh_context": True})
        facts["s2t"]["receivers"]["pi"] = {"present": False, "owned": False}
        facts["s2t"]["receivers"]["omp"] = {"present": True, "owned": False}
        hints = probe.remote_hints(facts)
        self.assertTrue(any(h.startswith("receiver_not_loaded:claude") for h in hints))
        self.assertTrue(any(h.startswith("receiver_not_installed:pi") for h in hints))
        self.assertTrue(any(h.startswith("receiver_not_installed:omp") for h in hints))
        self.assertFalse(any(h.startswith("receiver_not_loaded:pi") for h in hints))
        self.assert_no_forbidden_advice(hints)

    def test_hub_offline_vs_missing_ssh_tty_capability_vs_tmux_only(self):
        proc = {"agent": "claude", "pid": 21, "tty": "/dev/pts/5", "in_tmux": False, "ssh_context": True}
        offline = base_facts()
        offline["hub"] = {"healthy": False, "error": "URLError", "capabilities": [], "sessions": []}
        offline["agents"]["claude"] = [proc]
        h_off = probe.remote_hints(offline)
        self.assertIn("hub_offline", hint_codes(h_off))
        self.assertNotIn("receiver_not_loaded", hint_codes(h_off))
        self.assertNotIn("hub_ssh_tty_unsupported", hint_codes(h_off))

        old_hub = base_facts()
        old_hub["hub"]["capabilities"] = ["tmux_v1"]
        old_hub["tmux"]["server_running"] = True
        old_hub["tmux"]["panes"] = [{"pane_id": "%1", "pane_tty": "/dev/pts/9"}]
        old_hub["agents"]["claude"] = [proc]
        h_old = probe.remote_hints(old_hub)
        self.assertIn("hub_ssh_tty_unsupported", hint_codes(h_old))
        self.assertNotIn("receiver_not_loaded", hint_codes(h_old))
        self.assertNotIn("hub_capability_gap", hint_codes(h_old))

        no_tmux_cap = base_facts()
        no_tmux_cap["hub"]["capabilities"] = ["ssh_tty_v1"]
        no_tmux_cap["tmux"]["server_running"] = True
        h_cap = probe.remote_hints(no_tmux_cap)
        self.assertIn("hub_capability_gap", hint_codes(h_cap))

    def test_mixed_and_same_tty_distinct_location_ids_and_capability_blocked(self):
        facts = base_facts()
        facts["hub"]["sessions"] = [
            {"agent": "claude", "session_short": "tmux1111", "location_type": "tmux", "tty": "/dev/pts/8", "pane_id": "%3", "generation": 1, "live": True},
            {"agent": "claude", "session_short": "aaaabbbb", "location_type": "ssh_tty", "location_id": "a" * 24, "tty": "/dev/pts/7", "generation": 1, "live": True},
            {"agent": "pi", "session_short": "bbbbcccc", "location_type": "ssh_tty", "location_id": "b" * 24, "tty": "/dev/pts/7", "generation": 2, "live": True},
            {"agent": "omp", "session_short": "ccccdddd", "location_type": "ssh_tty", "location_id": "c" * 24, "tty": "/dev/pts/6", "generation": 1, "live": False},
            {"agent": "claude", "session_short": "dddd1111", "location_type": "tmux", "tty": "/dev/pts/10", "live": True, "capability_reason": "protocol_version_unverified"},
        ]
        hints = probe.remote_hints(facts)
        reg = [h for h in hints if h.startswith("ssh_tty_registered")]
        self.assertEqual(len(reg), 1)
        self.assertIn("a" * 24, reg[0])
        self.assertIn("b" * 24, reg[0])
        self.assertNotIn("c" * 24, reg[0])
        self.assertIn("claude count=1", reg[0])
        self.assertIn("pi count=1", reg[0])
        blocked = [h for h in hints if h.startswith("receiver_capability_blocked")]
        self.assertEqual(len(blocked), 1)
        self.assertIn("protocol_version_unverified", blocked[0])

    def test_tmux_inside_tmux_process_not_flagged_as_plain_ssh(self):
        facts = base_facts()
        facts["tmux"]["server_running"] = True
        facts["tmux"]["panes"] = [{"pane_id": "%1", "pane_tty": "/dev/pts/20"}]
        facts["agents"]["pi"] = [{"agent": "pi", "pid": 30, "tty": "/dev/pts/20", "in_tmux": True, "ssh_context": True}]
        hints = probe.remote_hints(facts)
        self.assertNotIn("receiver_not_loaded", hint_codes(hints))

    def test_empty_facts_clean_hints_and_no_secret_or_create_advice(self):
        hints = probe.remote_hints({})
        self.assertIsInstance(hints, list)
        self.assertNotIn("ssh_tty_registered", hint_codes(hints))
        self.assertNotIn("receiver_not_loaded", hint_codes(hints))
        self.assert_no_forbidden_advice(hints)

    def test_verify_verdict_requires_independent_evidence(self):
        receipt = {"ok": True, "status": "filled", "definite": True}
        v = probe.verify_verdict(receipt, independent=None)
        self.assertFalse(v["verified"])
        self.assertEqual(v["verification_status"], "unverified")
        self.assertTrue(v["receipt_confirmed"])
        self.assertFalse(v["retry"])

        bad_loc = probe.verify_verdict(receipt, independent={
            "kind": "verified_local_ssh_pane", "confirmed": True, "found_marker": True,
            "matched_host": True, "matched_location": False,
        })
        self.assertFalse(bad_loc["verified"])

        good_human = probe.verify_verdict(receipt, independent={"kind": "human_observation", "confirmed": True, "found_marker": True})
        self.assertTrue(good_human["verified"])
        self.assertEqual(good_human["verification_status"], "verified")

        unk = probe.verify_verdict({"status": "unknown", "ok": False}, independent={"kind": "human_observation", "confirmed": True})
        self.assertEqual(unk["verification_status"], "unknown")
        self.assertFalse(unk["verified"])
        self.assertFalse(unk["retry"])

        skipped = probe.verify_verdict({"ok": False, "status": "skipped"}, composer_empty=False)
        self.assertEqual(skipped["verification_status"], "skipped")


class ProcessSafetyTests(unittest.TestCase):
    def test_match_agent_name_exact_boundaries(self):
        self.assertIsNone(probe.match_agent_name("pipewire"))
        self.assertIsNone(probe.match_agent_name("python3"))
        self.assertIsNone(probe.match_agent_name("pi-helper"))
        self.assertEqual(probe.match_agent_name("pi"), "pi")
        self.assertEqual(probe.match_agent_name("pi-coding-agent"), "pi")
        self.assertEqual(probe.match_agent_name("claude"), "claude")
        self.assertEqual(probe.match_agent_name("omp"), "omp")

    def test_subprocess_run_calls_pass_clean_env_and_explicit_tmux_socket(self):
        source = SCRIPT.read_text()
        tree = ast.parse(source)
        for node in ast.walk(tree):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "run":
                kw_names = [k.arg for k in node.keywords if k.arg]
                self.assertIn("env", kw_names, f"subprocess.run without env at line {node.lineno}")

        calls = []

        class FakeProc:
            returncode = 0
            stdout = "2\t1\t/dev/pts/0\tclaude\n"
            stderr = ""

        def fake_run(argv, **kwargs):
            calls.append((argv, kwargs))
            if argv and argv[0] == "ps":
                p = FakeProc()
                p.stdout = "100 1 /dev/pts/0 claude claude\n101 100 /dev/pts/0 ssh ssh -o ProxyCommand=secretcmd -p 2222 user@example\n"
                return p
            if argv and argv[0] == "tmux":
                p = FakeProc()
                p.stdout = "%1\tmain\tw1\t0\tbash\t/home/u\t/dev/pts/0\t100\n"
                return p
            return FakeProc()

        with mock.patch.dict(os.environ, {"TMUX": "/tmp/inherited,123,0", "TMUX_PANE": "%42"}, clear=False):
            with mock.patch.object(probe.subprocess, "run", side_effect=fake_run):
                for sock in (None, "customsock", "/tmp/tmux-test/sock"):
                    args = argparse.Namespace(ssh=None, user=None, tmux_socket=sock)
                    res = probe.local_probe(args)
                    ssh_infos = res["tmux"]["panes"][0]["ssh"]
                    self.assertEqual(len(ssh_infos), 1)
                    argv_s = ssh_infos[0]["ssh_argv"]
                    self.assertNotIn("ProxyCommand", " ".join(argv_s))
                    self.assertNotIn("secretcmd", " ".join(argv_s))
                    self.assertIn("user@example", argv_s)
                    self.assertIn("-p", argv_s)
                def fake_remote_run(argv, **kwargs):
                    calls.append((argv, kwargs))
                    class BytesProc:
                        returncode = 255
                        stdout = b""
                        stderr = b"Host key verification failed."
                    return BytesProc()
                probe.subprocess.run = fake_remote_run
                probe.remote_probe(argparse.Namespace(ssh="Nuc", user=None, connect_timeout=1, timeout=1))

        tmux_calls = [argv for argv, _ in calls if argv and argv[0] == "tmux"]
        self.assertEqual(len(tmux_calls), 3)
        for argv in tmux_calls:
            self.assertTrue("-L" in argv or "-S" in argv, argv)
        for argv, kwargs in calls:
            env = kwargs.get("env")
            self.assertIsNotNone(env)
            self.assertNotIn("TMUX", env)
            self.assertNotIn("TMUX_PANE", env)


class RemotePyExecutionTests(unittest.TestCase):
    def _write_exe(self, path, body):
        path.write_text(body)
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def test_remote_py_isolated_no_secrets_and_signed_status(self):
        control_token = "TEST_CONTROL_TOKEN_DO_NOT_PRINT"
        instance_id = "test-instance-0123456789"
        caps = ["tmux_v1", "multi_agent_v1", "ssh_tty_v1"]

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _send(self, code, obj):
                data = json.dumps(obj).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                from urllib.parse import urlparse, parse_qs
                q = parse_qs(urlparse(self.path).query)
                ch = (q.get("challenge") or [""])[0]
                proof = hmac.new(control_token.encode(), ("s2t-health-v2\n" + ch).encode(), hashlib.sha256).hexdigest()
                self._send(200, {
                    "service": "s2t-claude-receiver", "protocol": 2, "instance_id": instance_id,
                    "challenge": ch, "proof": proof, "backend": "go", "version": "0.5.0",
                    "template_version": "0.5.0", "agent_extension_version": "1.3.0", "capabilities": caps,
                })

            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length)
                nonce = self.headers.get("X-S2T-Nonce", "")
                ts = self.headers.get("X-S2T-Ts", "")
                canonical = "\n".join([
                    "s2t-receiver-v2", "POST", self.path, "control", nonce, ts,
                    hashlib.sha256(raw).hexdigest(),
                ])
                expect = hmac.new(control_token.encode(), canonical.encode(), hashlib.sha256).hexdigest()
                if self.headers.get("X-S2T-Role") != "control" or not hmac.compare_digest(self.headers.get("X-S2T-Mac", ""), expect):
                    self._send(403, {"ok": False})
                    return
                self._send(200, {
                    "ok": True, "capabilities": caps,
                    "sessions": [{
                        "session_id": "aab4fad9-1234-5678-abcd-ef0123456789",
                        "session_secret": "SESSION_SECRET_NEVER_PRINT",
                        "key_id": "KEY_ID_NEVER_PRINT", "pid": 4002,
                        "agent": "claude", "generation": 1, "live": True,
                        "actions": ["fill", "submit"], "capability_reason": None,
                        "location": {"type": "ssh_tty", "tty": "/dev/pts/2", "location_id": "ab12cd34ef56ab12cd34ef56"},
                    }],
                })

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory(prefix="s2t-probe-test-") as tmp:
                tmp_path = Path(tmp)
                home = tmp_path / "home"
                bindir = tmp_path / "bin"
                data_dir = home / ".local" / "share" / "nvim" / "s2t"
                home.mkdir()
                bindir.mkdir()
                data_dir.mkdir(parents=True)

                tmux_log = tmp_path / "tmux-calls.jsonl"
                self._write_exe(bindir / "tmux", f"""#!{sys.executable}
import json, os, sys
with open({json.dumps(str(tmux_log))}, "a") as f:
    f.write(json.dumps({{"argv": sys.argv[1:], "has_tmux": "TMUX" in os.environ, "has_tmux_pane": "TMUX_PANE" in os.environ}}) + "\\n")
if sys.argv[1:] == ["-V"]:
    print("tmux 3.4")
    sys.exit(0)
if "list-panes" in sys.argv:
    print("%1\\tmain\\tw1\\tclaude\\t/home/u\\t/dev/pts/20\\t4010\\t1\\t1\\t1")
    sys.exit(0)
sys.exit(1)
""")

                self._write_exe(bindir / "ps", f"""#!{sys.executable}
import sys
if sys.argv[1:] == ["-eo", "pid=,comm="]:
    for line in [
        "4000 sshd", "4001 zsh", "4002 claude", "4003 pi", "4004 pipewire", "4005 python3",
        "4006 omp-helper", "4007 omp", "4010 sshd", "4011 tmux",
    ]:
        print(line)
    sys.exit(0)
for line in [
    "1 0 ? /sbin/init",
    "4000 1 ? sshd: user [priv]",
    "4001 4000 pts/2 -zsh",
    "4002 4001 pts/2 claude --token CLAUDE_SECRET_ARG",
    "4003 4000 pts/3 pi --api-key PI_SECRET_ARG",
    "4004 1 ? /usr/bin/pipewire",
    "4005 1 ? python3 script.py",
    "4006 1 ? omp-helper",
    "4007 1 pts/20 omp --config OMP_SECRET_ARG",
]:
    print(line)
""")

                state_file = data_dir / "claude-receiver.json"
                state_file.write_text(json.dumps({
                    "port": server.server_port, "url": f"http://127.0.0.1:{server.server_port}",
                    "control_token": control_token, "bootstrap_token": "BOOTSTRAP_SECRET_NEVER_PRINT",
                    "instance_id": instance_id, "protocol": 2,
                }))
                state_file.chmod(0o600)

                pi_ext = home / ".pi" / "agent" / "extensions" / "s2t-receiver"
                pi_ext.mkdir(parents=True)
                (pi_ext / ".s2t-install.json").write_text(json.dumps({
                    "owned_by": "s2t-nvim", "agent": "pi", "template_version": "1.3.0",
                    "agentSecret": "PI_AGENT_SECRET_NEVER_PRINT",
                }))
                (pi_ext / "index.ts").write_text("SECRET_INDEX_TS_CONTENT")
                (pi_ext / "agent-secret-note").write_text("unused")

                claude_dir = home / ".claude" / "plugins"
                claude_dir.mkdir(parents=True)
                (claude_dir / "installed_plugins.json").write_text(json.dumps({
                    "plugins": {"s2t-claude-receiver@s2t": [{"version": "0.5.0", "scope": "user"}]},
                }))
                (home / ".claude" / "settings.json").write_text(json.dumps({
                    "enabledPlugins": {"s2t-claude-receiver@s2t": True},
                    "env": {"API_KEY": "SETTINGS_ENV_SECRET_NEVER_PRINT"},
                }))

                fake_env = {
                    "HOME": str(home),
                    "PATH": str(bindir),
                    "S2T_REMOTE_DATA_DIR": str(data_dir),
                    "TMUX": "/tmp/inherited-tmux-999,123,0",
                    "TMUX_PANE": "%999",
                }
                proc = subprocess.run(
                    [sys.executable, "-I", "-B", "-c", probe.REMOTE_PY],
                    env=fake_env, capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                raw = proc.stdout
                for secret in (
                    control_token, "BOOTSTRAP_SECRET_NEVER_PRINT", "SESSION_SECRET_NEVER_PRINT",
                    "KEY_ID_NEVER_PRINT", "PI_AGENT_SECRET_NEVER_PRINT", "SECRET_INDEX_TS_CONTENT",
                    "SETTINGS_ENV_SECRET_NEVER_PRINT", "CLAUDE_SECRET_ARG", "PI_SECRET_ARG", "OMP_SECRET_ARG",
                ):
                    self.assertNotIn(secret, raw)

                facts = json.loads(raw.strip().splitlines()[-1])
                self.assertTrue(facts["hub"]["healthy"])
                self.assertEqual(facts["hub"]["agent_extension_version"], "1.3.0")
                self.assertEqual(facts["hub"]["instance_id"], instance_id)
                self.assertTrue(facts["hub"]["status_ok"])
                self.assertEqual(len(facts["hub"]["sessions"]), 1)
                s0 = facts["hub"]["sessions"][0]
                self.assertEqual(s0["session_short"], "aab4fad9")
                self.assertEqual(s0["location_type"], "ssh_tty")
                self.assertEqual(s0["tty"], "/dev/pts/2")
                self.assertNotIn("session_secret", s0)
                self.assertNotIn("pid", s0)

                self.assertEqual(len(facts["agents"]["claude"]), 1)
                self.assertEqual(len(facts["agents"]["pi"]), 1)
                self.assertEqual(len(facts["agents"]["omp"]), 1)
                pi_proc = facts["agents"]["pi"][0]
                self.assertTrue(pi_proc["in_tmux"] is False)
                self.assertTrue(pi_proc["ssh_context"] is True)
                omp_proc = facts["agents"]["omp"][0]
                self.assertTrue(omp_proc["in_tmux"] is True)

                self.assertTrue(facts["s2t"]["receivers"]["claude"]["present"])
                self.assertTrue(facts["s2t"]["receivers"]["claude"]["owned"])
                self.assertEqual(facts["s2t"]["receivers"]["claude"]["version"], "0.5.0")
                self.assertTrue(facts["s2t"]["receivers"]["claude"]["plugin_enabled"])
                self.assertTrue(facts["s2t"]["receivers"]["pi"]["present"])
                self.assertTrue(facts["s2t"]["receivers"]["pi"]["owned"])
                self.assertEqual(facts["s2t"]["receivers"]["pi"]["template_version"], "1.3.0")
                self.assertFalse(facts["s2t"]["receivers"]["omp"]["present"])
                self.assertTrue(facts["tmux"]["available"])
                self.assertTrue(facts["tmux"]["server_running"])
                self.assertEqual(facts["tmux"]["socket_args"], ["-L", "default"])

                tmux_calls = [json.loads(l) for l in tmux_log.read_text().splitlines() if l.strip()]
                self.assertTrue(tmux_calls)
                for tc in tmux_calls:
                    self.assertFalse(tc["has_tmux"])
                    self.assertFalse(tc["has_tmux_pane"])
                pane_calls = [tc for tc in tmux_calls if "list-panes" in tc["argv"]]
                self.assertTrue(pane_calls)
                for tc in pane_calls:
                    self.assertTrue("-L" in tc["argv"] or "-S" in tc["argv"])

                hints = probe.remote_hints(facts)
                self.assertIn("ssh_tty_registered", hint_codes(hints))
                self.assertFalse(any(h.startswith("receiver_not_loaded:claude") for h in hints))
                self.assertTrue(any(h.startswith("receiver_not_loaded:pi") for h in hints))
                self.assertFalse(any(h.startswith("receiver_not_loaded:omp") for h in hints))
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
