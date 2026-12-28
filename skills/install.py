#!/usr/bin/env python3
"""Install, verify or uninstall S2T.nvim agent skills with ownership markers."""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile

OWNER = "s2t-nvim-skills"
SCHEMA = 1
MARKER = ".s2t-skill-install.json"
IGNORE_NAMES = {".DS_Store", "__pycache__"}
DEFAULT_DESTS = ("~/.agents/skills", "~/.claude/skills")


class InstallError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


def should_ignore(rel_path):
    parts = Path(rel_path).parts
    return any(p in IGNORE_NAMES for p in parts) or any(p.endswith(".pyc") for p in parts)


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def parse_skill_md(text):
    if not text.startswith("---\n") and not text.startswith("---\r\n"):
        raise InstallError("invalid_skill_md", "SKILL.md missing YAML frontmatter")
    lines = text.splitlines()
    end = None
    for i in range(1, len(lines)):
        if lines[i].strip() == "---":
            end = i
            break
    if end is None:
        raise InstallError("invalid_skill_md", "SKILL.md frontmatter not closed")
    fields = {}
    current_key = None
    for line in lines[1:end]:
        m = re.match(r"^([A-Za-z_][A-Za-z0-9_-]*):\s*(.*)$", line)
        if m:
            key, val = m.group(1), m.group(2).strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
                val = val[1:-1]
            fields[key] = val
            current_key = key
        elif current_key and line.startswith((" ", "\t")):
            fields[current_key] = (fields[current_key] + " " + line.strip()).strip()
    name = fields.get("name", "")
    desc = fields.get("description", "")
    if not re.match(r"^[a-z0-9][a-z0-9-]*$", name):
        raise InstallError("invalid_skill_name", f"invalid frontmatter name: {name!r}")
    if not desc:
        raise InstallError("invalid_skill_description", f"empty description for {name}")
    return {"name": name, "description": desc}


def discover_sources(skills_root, selected=None):
    root = Path(skills_root)
    if not root.is_dir():
        raise InstallError("skills_root_missing", str(root))
    found = {}
    for child in sorted(root.iterdir()):
        if not child.is_dir() or child.name.startswith("."):
            continue
        if child.name in ("tests", "__pycache__"):
            continue
        if not (child / "SKILL.md").is_file():
            continue
        meta = parse_skill_md((child / "SKILL.md").read_text(encoding="utf-8"))
        if meta["name"] != child.name:
            raise InstallError(
                "skill_name_mismatch",
                f"directory {child.name} != frontmatter name {meta['name']}",
            )
        found[child.name] = child
    if selected:
        missing = [n for n in selected if n not in found]
        if missing:
            raise InstallError("unknown_skill", ", ".join(missing))
        return {n: found[n] for n in selected}
    return found


def build_manifest(source_dir):
    src = Path(source_dir)
    files = {}
    for path in sorted(src.rglob("*")):
        if path.is_symlink():
            raise InstallError("symlink_in_skill", str(path))
        if not path.is_file():
            continue
        rel = path.relative_to(src).as_posix()
        if should_ignore(rel):
            continue
        data = path.read_bytes()
        if rel.endswith(".py"):
            try:
                compile(data.decode("utf-8"), rel, "exec")
            except (SyntaxError, UnicodeDecodeError) as exc:
                raise InstallError("python_syntax_error", f"{rel}: {exc}")
        files[rel] = {"sha256": sha256_bytes(data), "size": len(data)}
    if "SKILL.md" not in files:
        raise InstallError("missing_skill_md", str(src))
    return files


def read_marker(target_dir):
    marker_path = Path(target_dir) / MARKER
    try:
        data = json.loads(marker_path.read_text(encoding="utf-8"))
    except Exception:
        return None
    if not isinstance(data, dict) or data.get("owned_by") != OWNER or data.get("schema") != SCHEMA:
        return None
    if not isinstance(data.get("files"), dict):
        return None
    return data


def verify_installed(source_dir, target_dir):
    target = Path(target_dir)
    errors = []
    if target.is_symlink() or not target.is_dir():
        return {"ok": False, "target": str(target), "errors": ["target_missing_or_symlink"]}
    meta = None
    if (target / "SKILL.md").is_file():
        try:
            meta = parse_skill_md((target / "SKILL.md").read_text(encoding="utf-8"))
        except (InstallError, UnicodeDecodeError):
            errors.append("invalid_skill_md_frontmatter")
    marker = read_marker(target)
    if marker is None:
        errors.append("ownership_marker_missing_or_invalid")
        return {"ok": False, "target": str(target), "errors": errors}
    if meta is None or meta["name"] != target.name or marker.get("skill") != target.name:
        errors.append("skill_name_mismatch")
    expected = marker["files"]
    actual_paths = set()
    for path in target.rglob("*"):
        if path.is_symlink():
            errors.append(f"unexpected_symlink:{path.relative_to(target).as_posix()}")
            continue
        if path.is_file():
            rel = path.relative_to(target).as_posix()
            if rel == MARKER or should_ignore(rel):
                continue
            actual_paths.add(rel)
    for rel in sorted(set(expected) - actual_paths):
        errors.append(f"missing_file:{rel}")
    for rel in sorted(actual_paths - set(expected)):
        errors.append(f"unexpected_file:{rel}")
    for rel in sorted(set(expected) & actual_paths):
        data = (target / rel).read_bytes()
        if sha256_bytes(data) != expected[rel].get("sha256") or len(data) != expected[rel].get("size"):
            errors.append(f"hash_mismatch:{rel}")
    if source_dir is not None:
        try:
            src_manifest = build_manifest(source_dir)
            if src_manifest != expected:
                errors.append("source_manifest_differs_from_installed")
        except InstallError as exc:
            errors.append(f"source_invalid:{exc.code}")
    return {"ok": not errors, "target": str(target), "skill": target.name, "errors": errors}


def install_one(source_dir, dest_root, force=False, dry_run=False):
    src = Path(source_dir)
    root = Path(dest_root)
    target = root / src.name
    manifest = build_manifest(src)
    if target.exists() or target.is_symlink():
        if target.is_symlink() or not target.is_dir():
            raise InstallError("refusing_non_directory_target", str(target))
        marker = read_marker(target)
        if marker is None and not force:
            raise InstallError("refusing_non_owned_target", str(target))
    result = {"skill": src.name, "target": str(target), "action": "dry_run" if dry_run else "installed"}
    if dry_run:
        result["ok"] = True
        result["file_count"] = len(manifest)
        return result
    root.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(prefix=f".{src.name}-stage-", dir=str(root)))
    backup = None
    try:
        for rel in manifest:
            dst = stage / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src / rel, dst)
            os.chmod(dst, 0o755 if rel.endswith((".py", ".sh")) else 0o644)
        marker = {
            "owned_by": OWNER,
            "schema": SCHEMA,
            "skill": src.name,
            "source_dir": str(src.resolve()),
            "installed_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
            "files": manifest,
        }
        (stage / MARKER).write_text(
            json.dumps(marker, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        if target.exists():
            backup = Path(tempfile.mkdtemp(prefix=f".{src.name}-backup-", dir=str(root))) / src.name
            os.rename(target, backup)
        os.rename(stage, target)
        if backup and backup.parent.exists():
            shutil.rmtree(backup.parent, ignore_errors=True)
    except Exception as exc:
        if not target.exists() and backup is not None and backup.exists():
            os.rename(backup, target)
        if stage.exists():
            shutil.rmtree(stage, ignore_errors=True)
        raise InstallError("install_failed", str(exc))
    check = verify_installed(src, target)
    if not check["ok"]:
        raise InstallError("post_install_verify_failed", json.dumps(check["errors"], ensure_ascii=False))
    result["ok"] = True
    result["file_count"] = len(manifest)
    result["verified"] = True
    return result


def uninstall_one(skill_name, dest_root, dry_run=False):
    target = Path(dest_root) / skill_name
    if not target.exists() and not target.is_symlink():
        return {"skill": skill_name, "target": str(target), "ok": True, "action": "not_installed"}
    if target.is_symlink() or not target.is_dir():
        raise InstallError("refusing_non_directory_target", str(target))
    marker = read_marker(target)
    if marker is None or marker.get("skill") != skill_name:
        raise InstallError("refusing_non_owned_uninstall", str(target))
    if not dry_run:
        shutil.rmtree(target)
    return {"skill": skill_name, "target": str(target), "ok": True, "action": "dry_run" if dry_run else "uninstalled"}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", nargs="?", choices=["install"], help="optional explicit action (default when omitted: install)")
    parser.add_argument("--dest", action="append", default=[], help="skills root dir (repeatable); default: ~/.agents/skills and ~/.claude/skills")
    parser.add_argument("--skill", action="append", default=[], help="skill name to operate on (repeatable); default: all skills in this directory")
    parser.add_argument("--verify-only", action="store_true", help="read-only verification against source manifests and ownership markers")
    parser.add_argument("--uninstall", action="store_true", help="remove only directories carrying this installer's ownership marker")
    parser.add_argument("--force", action="store_true", help="allow replacing a pre-existing non-owned directory (never symlinks)")
    parser.add_argument("--dry-run", action="store_true", help="print planned actions without writing")
    parser.add_argument("--source-root", help="skills source root dir (default: directory containing install.py)")
    parser.add_argument("--json", action="store_true", help="print machine-readable JSON summary")
    args = parser.parse_args(argv)
    if args.verify_only and (args.uninstall or args.dry_run or args.force or args.action):
        parser.error("--verify-only cannot be combined with install, --uninstall, --dry-run or --force")
    if args.action and args.uninstall:
        parser.error("install positional argument cannot be combined with --uninstall")

    here = Path(args.source_root).expanduser().resolve() if args.source_root else Path(__file__).resolve().parent
    dests = [Path(d).expanduser() for d in args.dest] if args.dest else [Path(d).expanduser() for d in DEFAULT_DESTS]
    try:
        sources = discover_sources(here, args.skill or None)
    except InstallError as exc:
        report = {"ok": False, "error": exc.code, "message": exc.message}
        print(json.dumps(report, ensure_ascii=False) if args.json else f"FAIL {exc.code}: {exc.message}")
        return 1

    items = []
    ok = True
    for dest in dests:
        for name, src in sources.items():
            try:
                if args.verify_only:
                    res = verify_installed(src, dest / name)
                    res["action"] = "verify"
                elif args.uninstall:
                    res = uninstall_one(name, dest, dry_run=args.dry_run)
                else:
                    res = install_one(src, dest, force=args.force, dry_run=args.dry_run)
            except InstallError as exc:
                res = {"skill": name, "target": str(dest / name), "ok": False, "error": exc.code, "message": exc.message}
            res["dest_root"] = str(dest)
            ok = ok and bool(res.get("ok"))
            items.append(res)

    summary = {"ok": ok, "items": items}
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    else:
        for item in items:
            if item.get("ok"):
                action = item.get("action", "ok")
                print(f"OK {action} {item['skill']} -> {item['target']}")
            else:
                print(f"FAIL {item['skill']} -> {item.get('target')}: {item.get('error') or item.get('errors')}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
