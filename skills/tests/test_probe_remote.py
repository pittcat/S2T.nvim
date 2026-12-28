import importlib.util
from pathlib import Path
import unittest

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


if __name__ == "__main__":
    unittest.main()
