import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "skills" / "install.py"


def run_cli(*args):
    proc = subprocess.run(
        [sys.executable, str(INSTALL), *args, "--json"],
        capture_output=True, text=True, timeout=30,
    )
    data = json.loads(proc.stdout)
    return proc.returncode, data


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="s2t-skills-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.source_root = self.tmp / "src"
        self.dest1 = self.tmp / "dest1"
        self.dest2 = self.tmp / "dest2"
        self.make_source("demo-skill", version=1)

    def make_source(self, name, version=1):
        d = self.source_root / name
        (d / "scripts").mkdir(parents=True, exist_ok=True)
        (d / "scripts" / "__pycache__").mkdir(parents=True, exist_ok=True)
        (d / "SKILL.md").write_text(
            f"---\nname: {name}\ndescription: Test skill\n  continued line.\n---\n\nv{version}\n",
            encoding="utf-8",
        )
        (d / "scripts" / "run.py").write_text(f"print({version})\n", encoding="utf-8")
        (d / "scripts" / "__pycache__" / "run.pyc").write_bytes(b"cached")
        (d / ".DS_Store").write_bytes(b"metadata")
        return d

    def cli(self, *args):
        return run_cli("--source-root", str(self.source_root), "--dest", str(self.dest1), "--dest", str(self.dest2), *args)

    def test_install_verify_update_and_uninstall(self):
        code, res = self.cli("--skill", "demo-skill", "--dry-run")
        self.assertEqual(code, 0, res)
        self.assertFalse((self.dest1 / "demo-skill").exists())

        code, res = self.cli("--skill", "demo-skill")
        self.assertEqual(code, 0, res)
        for root in (self.dest1, self.dest2):
            target = root / "demo-skill"
            self.assertTrue((target / ".s2t-skill-install.json").is_file())
            self.assertFalse((target / ".DS_Store").exists())
            self.assertFalse((target / "scripts" / "__pycache__").exists())
            self.assertTrue((target / "scripts" / "run.py").stat().st_mode & 0o100)

        code, res = self.cli("--skill", "demo-skill", "--verify-only")
        self.assertEqual(code, 0, res)

        (self.dest1 / "demo-skill" / "SKILL.md").write_text(
            (self.dest1 / "demo-skill" / "SKILL.md").read_text(encoding="utf-8") + "\ntampered\n",
            encoding="utf-8",
        )
        code, res = self.cli("--skill", "demo-skill", "--verify-only")
        self.assertNotEqual(code, 0)
        self.assertTrue(any("hash_mismatch:SKILL.md" in e for i in res["items"] for e in i.get("errors", [])))

        stale = self.dest2 / "demo-skill" / "stale.txt"
        stale.write_text("old", encoding="utf-8")
        self.make_source("demo-skill", version=2)
        code, res = self.cli("--skill", "demo-skill")
        self.assertEqual(code, 0, res)
        self.assertFalse(stale.exists())
        self.assertIn("v2", (self.dest2 / "demo-skill" / "SKILL.md").read_text())

        (self.dest2 / "demo-skill" / "extra-unexpected.txt").write_text("x", encoding="utf-8")
        code, res = self.cli("--skill", "demo-skill", "--verify-only")
        self.assertNotEqual(code, 0)

        code, res = self.cli("--skill", "demo-skill", "--uninstall", "--dry-run")
        self.assertEqual(code, 0, res)
        self.assertTrue((self.dest1 / "demo-skill").exists())

        code, res = self.cli("--skill", "demo-skill", "--uninstall")
        self.assertEqual(code, 0, res)
        self.assertFalse((self.dest1 / "demo-skill").exists())

    def test_refuses_non_owned_overwrite_and_uninstall(self):
        foreign = self.dest1 / "demo-skill"
        foreign.mkdir(parents=True)
        (foreign / "keep.txt").write_text("user data", encoding="utf-8")

        code, res = self.cli("--skill", "demo-skill")
        self.assertNotEqual(code, 0)
        self.assertEqual(res["items"][0]["error"], "refusing_non_owned_target")
        self.assertEqual((foreign / "keep.txt").read_text(), "user data")

        code, res = self.cli("--skill", "demo-skill", "--uninstall")
        self.assertNotEqual(code, 0)
        self.assertTrue((foreign / "keep.txt").exists())

        code, res = self.cli("--skill", "demo-skill", "--force")
        self.assertEqual(code, 0, res)
        self.assertFalse((foreign / "keep.txt").exists())

    def test_refuses_symlink_target_even_with_force(self):
        self.dest1.mkdir(parents=True, exist_ok=True)
        outside = self.tmp / "outside"
        outside.mkdir()
        (self.dest1 / "demo-skill").symlink_to(outside, target_is_directory=True)
        code, res = self.cli("--skill", "demo-skill", "--force")
        self.assertNotEqual(code, 0)
        self.assertEqual(res["items"][0]["error"], "refusing_non_directory_target")
        self.assertEqual(list(outside.iterdir()), [])

    def test_rejects_name_mismatch_and_unknown_skill(self):
        self.make_source("dir-name")
        (self.source_root / "dir-name" / "SKILL.md").write_text(
            "---\nname: other-name\ndescription: x\n---\n", encoding="utf-8"
        )
        code, res = run_cli("--source-root", str(self.source_root), "--dest", str(self.dest1))
        self.assertNotEqual(code, 0)

        shutil.rmtree(self.source_root / "dir-name")
        self.make_source("other-name")
        code, res = run_cli("--source-root", str(self.source_root), "--dest", str(self.dest1), "--skill", "missing")
        self.assertNotEqual(code, 0)
        self.assertEqual(res["error"], "unknown_skill")

    def test_verify_only_rejects_conflicting_flags(self):
        proc = subprocess.run(
            [sys.executable, str(INSTALL), "--verify-only", "--dry-run"],
            capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(proc.returncode, 0)

    def test_explicit_install_positional_argument(self):
        code, res = run_cli("install", "--source-root", str(self.source_root), "--dest", str(self.dest1))
        self.assertEqual(code, 0, res)
        self.assertTrue((self.dest1 / "demo-skill" / ".s2t-skill-install.json").is_file())
        proc = subprocess.run(
            [sys.executable, str(INSTALL), "install", "--uninstall"],
            capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(proc.returncode, 0)


if __name__ == "__main__":
    unittest.main()
