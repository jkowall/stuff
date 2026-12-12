"""Exercise profile isolation and login changes without real account files."""

import base64
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import codex_footer
import install
import statusline


def token(email):
    payload = base64.urlsafe_b64encode(json.dumps({"email": email}).encode())
    return "header." + payload.decode().rstrip("=") + ".signature"


class LoginTests(unittest.TestCase):
    def test_codex_provider(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp)
            for name in (".codex", ".codex-personal"):
                directory = home / name
                directory.mkdir()
                config = directory / "config.toml"
                install.patch_codex_config(config)
                runtime = directory / "codex_footer.py"
                self.assertIn(install.PROVIDER, config.read_text())
                self.assertIn(json.dumps(str(runtime)), config.read_text())
                state = {
                    "thread": {"model": {"display_name": "Model", "reasoning_level": "high"},
                               "usage": {"context": {"used_percentage": 12}}},
                    "account": {"rate_limits": [{"primary_limit": {"used_percent": 22},
                                                 "secondary_limit": {"used_percent": 33}}]},
                }
                params = {"uri": codex_footer.URI,
                          "_meta": {"com.openai/codex-statusline-state": state}}
                with subprocess.Popen([sys.executable, "-I", str(runtime)], text=True,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
                    try:
                        def request(method, args):
                            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": method,
                                                         "id": 1, "params": args}) + "\n")
                            proc.stdin.flush()
                            return json.loads(proc.stdout.readline())["result"]

                        self.assertEqual(request("tools/list", {})["tools"], [codex_footer.TOOL])
                        for email in ("first@example.org", "second@example.org", None):
                            auth = {"tokens": {"id_token": token(email) if email else "invalid",
                                               "access_token": "never-render-this"}}
                            (directory / "auth.json").write_text(json.dumps(auth))
                            text = request("resources/read", params)["contents"][0]["text"]
                            self.assertNotIn("never-render-this", text)
                            fields = [item["children"][0] for item in json.loads(text)["children"]]
                            self.assertEqual(fields, [email or "Login unavailable", "Model high",
                                                      "ctx 88% left", "5h 78% left", "week 67% left"])
                    finally:
                        proc.stdin.close()
                install.patch_codex_config(config, uninstall=True)
                self.assertFalse(runtime.exists())
                self.assertNotIn("ai_statusline", config.read_text())

    def test_clients_do_not_mix_logins(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(Path, "home", return_value=Path(temp)):
            home = Path(temp)
            personal = home / ".claude-personal"
            personal.mkdir()
            for directory, email in [(home, "one@example.org"), (personal, "two@example.org")]:
                (directory / ".claude.json").write_text(json.dumps({"oauthAccount": {"emailAddress": email}}))
            env = {"CLAUDE_CONFIG_DIR": str(personal)}
            self.assertEqual(statusline.login_label("claude", {}, {}), "one@example.org")
            self.assertEqual(statusline.login_label("claude", {}, env), "two@example.org")
            self.assertEqual(statusline.login_label("agy", {}, env), "Login unavailable")
            (home / ".gemini").mkdir()
            (home / ".gemini/jetski-standalone-oauth-token").write_text(
                json.dumps({"id_token": token("three@example.org")}))
            self.assertEqual(statusline.login_label("agy", {}, env), "three@example.org")
            self.assertEqual(statusline.login_label("agy", {"email": "bad@x\x1b"}, env), "Login unavailable")
