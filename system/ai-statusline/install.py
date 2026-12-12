#!/usr/bin/env python3
"""Install or remove the cross-platform AI CLI status line from this repo.

Configures installed local profiles for:
  - Antigravity CLI (~/.gemini/antigravity-cli/settings.json)
  - Claude Code (~/.claude, ~/.claude-personal, or $CLAUDE_CONFIG_DIR)
  - Codex CLI (~/.codex, ~/.codex-personal, or $CODEX_HOME)

On Windows, also runs this installer inside the default WSL distro (using the
same Stuff checkout) unless --no-wsl is passed.
"""

import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

try:
    import tomllib
except ImportError:  # Python < 3.11
    tomllib = None

HERE = Path(__file__).resolve().parent
SOURCE_SCRIPT = HERE / "statusline.py"
ALL_TARGETS = ("agy", "claude", "codex")

CODEX_STATUS_ITEMS = (
    "model-with-reasoning",
    "context-remaining",
    "five-hour-limit",
    "weekly-limit",
    "git-branch",
)

TABLE_HEADER_RE = re.compile(r"^\s*\[([^\[\]]+)\]\s*(?:#.*)?$")
KEY_ASSIGN_RE = re.compile(r"^\s*([A-Za-z0-9_-]+)\s*=\s*(.*)$")


def runtime_script_path(home=None, platform=None, env=None):
    home = Path.home() if home is None else Path(home)
    return home / ".local" / "share" / "ai-statusline" / "statusline.py"


def _win_short_path(path_str):
    if sys.platform != "win32" or " " not in path_str:
        return path_str
    try:
        import ctypes

        buf = ctypes.create_unicode_buffer(32768)
        length = ctypes.windll.kernel32.GetShortPathNameW(path_str, buf, len(buf))
        if 0 < length < len(buf):
            return buf.value
    except Exception:
        pass
    return path_str


def _probe_python_cmd(args):
    try:
        proc = subprocess.run(
            list(args) + ["-c", "import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
        return proc.returncode == 0
    except Exception:
        return False


def resolve_windows_python():
    py_on_path = shutil.which("python")
    if py_on_path and _probe_python_cmd([py_on_path]):
        return "python"
    py_launcher = shutil.which("py")
    if py_launcher and _probe_python_cmd([py_launcher, "-3"]):
        return "py -3"
    return sys.executable or "python"


def _format_win_path(raw_path):
    resolved = _win_short_path(str(raw_path)).replace("\\", "/")
    if " " in resolved:
        return f'"{resolved}"'
    return resolved


def build_command(runtime_path, platform=None, python_exe=None):
    platform = sys.platform if platform is None else platform
    if platform == "win32":
        py = resolve_windows_python() if python_exe is None else python_exe
        if "\\" in py or "/" in py:
            py_cmd = _format_win_path(py)
        else:
            py_cmd = py
        rt_cmd = _format_win_path(runtime_path)
        return f"{py_cmd} {rt_cmd}"
    return f"python3 {shlex.quote(str(runtime_path))}"


def _dedupe_existing(paths):
    seen = set()
    result = []
    for raw in paths:
        if not raw:
            continue
        p = Path(raw).expanduser()
        if not p.is_dir():
            continue
        key = str(p.resolve())
        if key not in seen:
            seen.add(key)
            result.append(p)
    return result


def discover_profiles(home=None, env=None):
    home = Path.home() if home is None else Path(home)
    env = os.environ if env is None else env
    return {
        "agy": _dedupe_existing([home / ".gemini" / "antigravity-cli"]),
        "claude": _dedupe_existing([
            home / ".claude",
            home / ".claude-personal",
            env.get("CLAUDE_CONFIG_DIR"),
        ]),
        "codex": _dedupe_existing([
            home / ".codex",
            home / ".codex-personal",
            env.get("CODEX_HOME"),
        ]),
    }


def _backup_once(path, dry_run=False):
    backup = Path(f"{path}.ai-statusline.bak")
    if path.exists() and not backup.exists():
        if not dry_run:
            shutil.copy2(path, backup)
        return backup
    return None


def _atomic_write_text(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(content)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def patch_json_statusline(settings_path, statusline_obj, uninstall=False, dry_run=False):
    settings_path = Path(settings_path)
    if settings_path.exists():
        raw = settings_path.read_text(encoding="utf-8")
        data = json.loads(raw) if raw.strip() else {}
        if not isinstance(data, dict):
            raise ValueError(f"Expected JSON object in {settings_path}")
    else:
        if uninstall:
            return "unchanged", None
        data = {}

    before = json.dumps(data, sort_keys=True)
    if uninstall:
        data.pop("statusLine", None)
    else:
        data["statusLine"] = statusline_obj
    after = json.dumps(data, sort_keys=True)

    if before == after:
        return "unchanged", None

    backup = _backup_once(settings_path, dry_run=dry_run)
    if not dry_run:
        _atomic_write_text(settings_path, json.dumps(data, indent=2) + "\n")
    return ("removed" if uninstall else "updated"), backup


def _strip_toml_comment(line):
    in_single = False
    in_double = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and in_double:
            escaped = True
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double:
            return line[:idx]
    return line


def _bracket_delta(text):
    in_single = False
    in_double = False
    escaped = False
    delta = 0
    for ch in text:
        if escaped:
            escaped = False
            continue
        if ch == "\\" and in_double:
            escaped = True
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif not in_single and not in_double:
            if ch == "[":
                delta += 1
            elif ch == "]":
                delta -= 1
    return delta


PROVIDER = 'status_line_provider = { server = "ai_statusline", tool = "footer" }'
SERVER = "[mcp_servers.ai_statusline]"
END_SERVER = "# End ai-statusline"


def _format_codex_block():
    items = ",\n".join(f'  "{item}"' for item in CODEX_STATUS_ITEMS)
    return [
        f"status_line = [\n{items},\n]",
        "status_line_use_colors = true",
        PROVIDER,
    ]


def transform_codex_toml(text, *, runtime, uninstall=False):
    if SERVER in text:
        start = text.index(SERVER)
        end = text.find(END_SERVER, start)
        if end == -1 or "\n[" in text[start:end]:
            raise ValueError("Unmanaged ai_statusline server in config")
        text = text[:start].rstrip() + "\n" + text[end + len(END_SERVER):]
        text = text.rstrip() + "\n"

    lines = text.splitlines()
    tui_start = None
    tui_end = len(lines)

    for idx, line in enumerate(lines):
        match = TABLE_HEADER_RE.match(line)
        if not match:
            continue
        section = match.group(1).strip()
        if tui_start is None and section == "tui":
            tui_start = idx
        elif tui_start is not None:
            tui_end = idx
            break

    if tui_start is None:
        if uninstall:
            return text
        block = "\n".join(["[tui]"] + _format_codex_block()) + "\n"
        if not text.strip():
            result = block
        else:
            sep = "\n" if text.endswith("\n") else "\n\n"
            result = text + ("" if text.endswith("\n\n") else sep) + block
    else:
        body = lines[tui_start + 1 : tui_end]
        filtered = []
        i = 0
        while i < len(body):
            line = body[i]
            match = KEY_ASSIGN_RE.match(line)
            if line.strip() == PROVIDER:
                i += 1
                continue
            if match and match.group(1) == "status_line_provider" and not uninstall:
                raise ValueError("Another Codex status line provider is selected")
            if match and match.group(1) in ("status_line", "status_line_use_colors"):
                val_part = _strip_toml_comment(match.group(2))
                depth = _bracket_delta(val_part)
                i += 1
                while depth > 0 and i < len(body):
                    depth += _bracket_delta(_strip_toml_comment(body[i]))
                    i += 1
                continue
            filtered.append(line)
            i += 1

        if not uninstall:
            insert_lines = []
            for entry in _format_codex_block():
                insert_lines.extend(entry.splitlines())
            # Keep trailing blank lines (separating next section) at the bottom.
            trailing_blanks = 0
            while filtered and filtered[-1].strip() == "":
                filtered.pop()
                trailing_blanks += 1
            new_body = filtered + insert_lines + ([""] * trailing_blanks)
        else:
            new_body = filtered

        new_lines = lines[: tui_start + 1] + new_body + lines[tui_end:]
        result = "\n".join(new_lines)
        if result and not result.endswith("\n"):
            result += "\n"

    if not uninstall:
        result = result.rstrip() + "\n\n" + SERVER + "\n"
        result += "command = " + json.dumps(sys.executable, ensure_ascii=False) + "\n"
        result += "args = " + json.dumps(["-I", str(runtime)], ensure_ascii=False) + "\n"
        result += END_SERVER + "\n"
    if tomllib is not None and result.strip():
        tomllib.loads(result)
    return result


def patch_codex_config(config_path, uninstall=False, dry_run=False):
    config_path = Path(config_path)
    if config_path.exists():
        original = config_path.read_text(encoding="utf-8")
    else:
        if uninstall:
            return "unchanged", None
        original = ""

    runtime = config_path.with_name("codex_footer.py").absolute()
    updated = transform_codex_toml(original, uninstall=uninstall, runtime=runtime)
    if SERVER not in original and runtime.exists() and runtime.read_bytes() != (HERE / runtime.name).read_bytes():
        raise ValueError(f"Refusing to overwrite unmanaged footer: {runtime}")
    if not uninstall or SERVER in original:
        install_runtime(HERE / runtime.name, runtime, uninstall=uninstall, dry_run=dry_run)
    if updated == original:
        return "unchanged", None

    backup = _backup_once(config_path, dry_run=dry_run)
    if not dry_run:
        _atomic_write_text(config_path, updated)
    return ("removed" if uninstall else "updated"), backup


def install_runtime(source_path, dest_path, uninstall=False, dry_run=False, platform=None):
    platform = sys.platform if platform is None else platform
    dest_path = Path(dest_path)
    if uninstall:
        if dest_path.exists():
            if not dry_run:
                dest_path.unlink()
            return "removed"
        return "unchanged"

    source_bytes = Path(source_path).read_bytes()
    if dest_path.exists() and dest_path.read_bytes() == source_bytes:
        return "unchanged"

    if not dry_run:
        dest_path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=".statusline.", dir=str(dest_path.parent))
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(source_bytes)
            if platform != "win32":
                os.chmod(tmp_name, 0o755)
            os.replace(tmp_name, dest_path)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    return "installed"


def run_install(
    targets=ALL_TARGETS,
    uninstall=False,
    dry_run=False,
    home=None,
    platform=None,
    env=None,
    python_exe=None,
    source_path=SOURCE_SCRIPT,
    log=print,
):
    platform = sys.platform if platform is None else platform
    env = os.environ if env is None else env
    home = Path.home() if home is None else Path(home)

    prefix = "[dry-run] " if dry_run else ""
    rt_path = runtime_script_path(home=home, platform=platform, env=env)
    profiles = discover_profiles(home=home, env=env)

    if any(t in targets for t in ("agy", "claude")):
        rt_status = install_runtime(
            source_path, rt_path, uninstall=uninstall, dry_run=dry_run, platform=platform
        )
        log(f"{prefix}[runtime] {rt_status}: {rt_path}")

    cmd = build_command(rt_path, platform=platform, python_exe=python_exe)

    summary = {"updated": 0, "removed": 0, "unchanged": 0, "skipped": 0}

    if "agy" in targets:
        agy_dirs = profiles["agy"]
        if not agy_dirs:
            log(f"{prefix}[skip] agy: {home / '.gemini' / 'antigravity-cli'} not found")
            summary["skipped"] += 1
        for d in agy_dirs:
            cfg = d / "settings.json"
            payload = {
                "type": "command",
                "command": cmd + " agy",
                "enabled": True,
                "padding": 0,
                "stack_with_default": False,
            }
            status, backup = patch_json_statusline(
                cfg, payload, uninstall=uninstall, dry_run=dry_run
            )
            summary[status] += 1
            note = f" (backup: {backup.name})" if backup else ""
            log(f"{prefix}[agy] {status}: {cfg}{note}")

    if "claude" in targets:
        claude_dirs = profiles["claude"]
        if not claude_dirs:
            log(f"{prefix}[skip] claude: no ~/.claude profile found")
            summary["skipped"] += 1
        for d in claude_dirs:
            cfg = d / "settings.json"
            payload = {
                "type": "command",
                "command": cmd + " claude",
                "padding": 0,
            }
            status, backup = patch_json_statusline(
                cfg, payload, uninstall=uninstall, dry_run=dry_run
            )
            summary[status] += 1
            note = f" (backup: {backup.name})" if backup else ""
            log(f"{prefix}[claude] {status}: {cfg}{note}")

    if "codex" in targets:
        codex_dirs = profiles["codex"]
        if not codex_dirs:
            log(f"{prefix}[skip] codex: no ~/.codex profile found")
            summary["skipped"] += 1
        for d in codex_dirs:
            cfg = d / "config.toml"
            status, backup = patch_codex_config(cfg, uninstall=uninstall, dry_run=dry_run)
            summary[status] += 1
            note = f" (backup: {backup.name})" if backup else ""
            log(f"{prefix}[codex] {status}: {cfg}{note}")

    return summary


def run_wsl_install(targets, uninstall=False, dry_run=False, script_path=None, log=print):
    wsl = shutil.which("wsl.exe")
    if not wsl:
        return 0
    probe = subprocess.run(
        [wsl, "-e", "true"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if probe.returncode != 0:
        return 0

    win_script = str((Path(__file__).resolve() if script_path is None else Path(script_path)))
    conv = subprocess.run(
        [wsl, "-e", "wslpath", "-u", win_script],
        capture_output=True,
        text=True,
    )
    if conv.returncode != 0 or not conv.stdout.strip():
        detail = conv.stderr.strip()
        suffix = f" ({detail})" if detail else ""
        log(f"[wsl] skipped: could not translate repo path with wslpath{suffix}")
        return 0

    wsl_script = conv.stdout.strip()
    args = [wsl, "-e", "python3", wsl_script, "--no-wsl", "--targets", ",".join(targets)]
    if uninstall:
        args.append("--uninstall")
    if dry_run:
        args.append("--dry-run")

    log("")
    log("=== WSL (default distro) ===")
    if log is print:
        sys.stdout.flush()
    proc = subprocess.run(args)
    if proc.returncode != 0:
        log(f"[wsl] warning: WSL installer exited with code {proc.returncode}")
    return proc.returncode


def parse_targets(raw):
    if not raw or raw.strip().lower() == "all":
        return ALL_TARGETS
    chosen = []
    for part in raw.split(","):
        name = part.strip().lower()
        if not name:
            continue
        if name not in ALL_TARGETS:
            raise argparse.ArgumentTypeError(
                f"Unknown target '{name}'. Choose from: {', '.join(ALL_TARGETS)}, all"
            )
        if name not in chosen:
            chosen.append(name)
    if not chosen:
        raise argparse.ArgumentTypeError("At least one target must be specified.")
    return tuple(chosen)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--targets",
        type=parse_targets,
        default=ALL_TARGETS,
        help="Comma-separated targets: agy,claude,codex or all (default: all)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print planned actions without writing any files",
    )
    parser.add_argument(
        "--uninstall",
        action="store_true",
        help="Remove status line config and local runtime copy",
    )
    parser.add_argument(
        "--no-wsl",
        action="store_true",
        help="On Windows, skip automatic WSL installation",
    )
    args = parser.parse_args(argv)

    run_install(
        targets=args.targets,
        uninstall=args.uninstall,
        dry_run=args.dry_run,
    )

    if sys.platform == "win32" and not args.no_wsl:
        return run_wsl_install(
            targets=args.targets,
            uninstall=args.uninstall,
            dry_run=args.dry_run,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
