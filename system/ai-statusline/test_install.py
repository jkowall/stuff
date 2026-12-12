"""Offline unit tests for system/ai-statusline/install.py."""

import json
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import install  # noqa: E402


class TestInstaller(unittest.TestCase):
    def test_multi_profile_install_preserves_hooks_and_uninstalls(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            agy_dir = home / ".gemini" / "antigravity-cli"
            claude_dir = home / ".claude"
            claude_personal = home / ".claude-personal"
            codex_dir = home / ".codex"
            codex_personal = home / ".codex-personal"
            for d in (agy_dir, claude_dir, claude_personal, codex_dir, codex_personal):
                d.mkdir(parents=True)

            # Existing Claude settings with Stop hook that must be preserved.
            (claude_dir / "settings.json").write_text(
                json.dumps({"hooks": {"Stop": [{"command": "ccu.mjs sync"}]}, "theme": "dark"}, indent=2),
                encoding="utf-8",
            )
            # Existing Codex config with existing [tui] section and multiline status_line.
            (codex_dir / "config.toml").write_text(
                'model = "gpt-5"\n\n'
                "[tui]\n"
                "# keep this comment\n"
                "animations = false\n"
                "status_line = [\n"
                '  "model-name",\n'
                "]\n"
                "status_line_use_colors = false\n\n"
                "[mcp_servers.demo]\n"
                'command = "demo"\n',
                encoding="utf-8",
            )
            # Second Codex profile without a [tui] section yet.
            (codex_personal / "config.toml").write_text('model = "gpt-5"\n', encoding="utf-8")

            logs = []
            summary = install.run_install(
                home=home,
                platform="darwin",
                env={},
                log=logs.append,
            )
            self.assertEqual(summary["updated"], 5)
            self.assertEqual(summary["skipped"], 0)

            rt = home / ".local" / "share" / "ai-statusline" / "statusline.py"
            self.assertTrue(rt.exists())
            expected_cmd = f"python3 {shlex.quote(str(rt))}"

            # Antigravity settings updated
            agy_data = json.loads((agy_dir / "settings.json").read_text(encoding="utf-8"))
            self.assertEqual(agy_data["statusLine"]["command"], expected_cmd + " agy")
            self.assertTrue(agy_data["statusLine"]["enabled"])
            self.assertFalse(agy_data["statusLine"]["stack_with_default"])

            # Claude default preserved hooks + created backup
            claude_data = json.loads((claude_dir / "settings.json").read_text(encoding="utf-8"))
            self.assertEqual(claude_data["hooks"]["Stop"][0]["command"], "ccu.mjs sync")
            self.assertEqual(claude_data["statusLine"]["command"], expected_cmd + " claude")
            self.assertTrue((claude_dir / "settings.json.ai-statusline.bak").exists())

            # Claude personal updated
            claude_p_data = json.loads((claude_personal / "settings.json").read_text(encoding="utf-8"))
            self.assertEqual(claude_p_data["statusLine"]["command"], expected_cmd + " claude")

            # Codex default preserved comment, animations, and [mcp_servers.demo]
            codex_text = (codex_dir / "config.toml").read_text(encoding="utf-8")
            self.assertIn("# keep this comment", codex_text)
            self.assertIn("animations = false", codex_text)
            self.assertIn('"five-hour-limit"', codex_text)
            self.assertIn("status_line_use_colors = true", codex_text)
            self.assertNotIn('"model-name"', codex_text)
            self.assertIn("[mcp_servers.demo]", codex_text)

            # Codex personal got appended [tui]
            codex_p_text = (codex_personal / "config.toml").read_text(encoding="utf-8")
            self.assertIn("[tui]", codex_p_text)
            self.assertIn('"weekly-limit"', codex_p_text)

            # Second run is completely idempotent
            summary2 = install.run_install(home=home, platform="darwin", env={}, log=lambda _: None)
            self.assertEqual(summary2["updated"], 0)
            self.assertEqual(summary2["unchanged"], 5)

            # Uninstall removes statusLine keys and runtime script while keeping other config intact
            summary_rm = install.run_install(
                home=home, platform="darwin", env={}, uninstall=True, log=lambda _: None
            )
            self.assertEqual(summary_rm["removed"], 5)
            self.assertFalse(rt.exists())
            claude_after = json.loads((claude_dir / "settings.json").read_text(encoding="utf-8"))
            self.assertNotIn("statusLine", claude_after)
            self.assertEqual(claude_after["hooks"]["Stop"][0]["command"], "ccu.mjs sync")
            codex_after = (codex_dir / "config.toml").read_text(encoding="utf-8")
            self.assertIn("animations = false", codex_after)
            self.assertNotIn("status_line =", codex_after)
            self.assertNotIn("status_line_use_colors", codex_after)

    def test_dry_run_makes_no_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            claude_dir = home / ".claude"
            claude_dir.mkdir(parents=True)
            cfg = claude_dir / "settings.json"
            cfg.write_text('{"theme": "dark"}\n', encoding="utf-8")

            summary = install.run_install(
                targets=("claude",),
                home=home,
                platform="linux",
                env={},
                dry_run=True,
                log=lambda _: None,
            )
            self.assertEqual(summary["updated"], 1)
            self.assertEqual(cfg.read_text(encoding="utf-8"), '{"theme": "dark"}\n')
            self.assertFalse((home / ".local" / "share" / "ai-statusline" / "statusline.py").exists())
            self.assertFalse((claude_dir / "settings.json.ai-statusline.bak").exists())

    def test_windows_paths_and_command_format(self):
        rt = install.runtime_script_path(
            home=Path("C:/Users/demo"),
            platform="win32",
            env={"LOCALAPPDATA": "C:/Users/demo/AppData/Local"},
        )
        self.assertEqual(rt, Path("C:/Users/demo/.local/share/ai-statusline/statusline.py"))

        cmd_bare = install.build_command(rt, platform="win32", python_exe="python")
        self.assertEqual(cmd_bare, "python C:/Users/demo/.local/share/ai-statusline/statusline.py")
        self.assertNotIn('"', cmd_bare)
        self.assertNotIn("\\", cmd_bare)

        cmd_py_launcher = install.build_command(rt, platform="win32", python_exe="py -3")
        self.assertEqual(cmd_py_launcher, "py -3 C:/Users/demo/.local/share/ai-statusline/statusline.py")

        cmd_explicit = install.build_command(
            rt, platform="win32", python_exe=r"C:\Python312\python.exe"
        )
        self.assertEqual(
            cmd_explicit,
            "C:/Python312/python.exe C:/Users/demo/.local/share/ai-statusline/statusline.py",
        )

        spaced_rt = Path("C:/Users/Demo User/.local/share/ai-statusline/statusline.py")
        with mock.patch.object(install, "_win_short_path", side_effect=lambda s: s):
            cmd_spaced = install.build_command(spaced_rt, platform="win32", python_exe="python")
        self.assertEqual(
            cmd_spaced,
            'python "C:/Users/Demo User/.local/share/ai-statusline/statusline.py"',
        )

    def test_resolve_windows_python_prefers_working_python_then_py_launcher(self):
        with mock.patch.object(install.shutil, "which", side_effect=lambda name: f"C:/bin/{name}.exe"), \
             mock.patch.object(install, "_probe_python_cmd", side_effect=[True]):
            self.assertEqual(install.resolve_windows_python(), "python")

        with mock.patch.object(install.shutil, "which", side_effect=lambda name: f"C:/bin/{name}.exe"), \
             mock.patch.object(install, "_probe_python_cmd", side_effect=[False, True]):
            self.assertEqual(install.resolve_windows_python(), "py -3")

        with mock.patch.object(install.shutil, "which", return_value=None):
            self.assertEqual(install.resolve_windows_python(), install.sys.executable)

    def test_wsl_installer_forwards_flags_from_stuff_repo(self):
        calls = []

        def fake_run(cmd, **kwargs):
            calls.append(cmd)
            if cmd[1:] == ["-e", "true"]:
                return subprocess.CompletedProcess(cmd, 0)
            if cmd[1:4] == ["-e", "wslpath", "-u"]:
                return subprocess.CompletedProcess(cmd, 0, stdout="/mnt/c/Stuff/system/ai-statusline/install.py\n")
            return subprocess.CompletedProcess(cmd, 0)

        with mock.patch.object(install.shutil, "which", return_value="wsl.exe"), \
             mock.patch.object(install.subprocess, "run", side_effect=fake_run):
            rc = install.run_wsl_install(
                targets=("claude", "codex"),
                uninstall=False,
                dry_run=True,
                script_path=Path(r"C:\Stuff\system\ai-statusline\install.py"),
                log=lambda _: None,
            )
        self.assertEqual(rc, 0)
        self.assertEqual(
            calls[1],
            ["wsl.exe", "-e", "wslpath", "-u", r"C:\Stuff\system\ai-statusline\install.py"],
        )
        self.assertEqual(
            calls[-1],
            [
                "wsl.exe",
                "-e",
                "python3",
                "/mnt/c/Stuff/system/ai-statusline/install.py",
                "--no-wsl",
                "--targets",
                "claude,codex",
                "--dry-run",
            ],
        )


if __name__ == "__main__":
    unittest.main()
