"""Offline unit tests for system/ai-statusline/statusline.py."""

import json
from pathlib import Path
import re
import subprocess
import sys
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import statusline  # noqa: E402

ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")


def strip_ansi(text):
    return ANSI_RE.sub("", text)


class TestStatuslineRenderer(unittest.TestCase):
    def setUp(self):
        self.agy_payload = {
            "model": {
                "id": "gemini-4-neon",
                "display_name": "Gemini 4 Neon (High)",
                "effort": "high",
            },
            "cycle_mode": "code",
            "context_window": {
                "total_input_tokens": 88244,
                "total_output_tokens": 61074,
                "context_window_size": 1048576,
                "used_percentage": 42.3,
                "current_usage": {
                    "input_tokens": 18000,
                    "output_tokens": 346,
                    "cache_creation_input_tokens": 0,
                    "cache_read_input_tokens": 64000,
                },
            },
            "cost": {
                "total_usd": 0.4213,
                "subagent_usd": 0.08,
                "estimated": False,
            },
            "quota": {
                "gemini-5h": {"remaining_fraction": 0.82, "reset_in_seconds": 8040},
                "gemini-weekly": {"remaining_fraction": 0.9378, "reset_in_seconds": 560580},
            },
            "terminal_width": 130,
        }

    def test_agy_width_tiers(self):
        wide = strip_ansi(statusline.render_statusline(self.agy_payload, env={}))
        self.assertEqual(
            wide,
            "Gemini 4 Neon (High) │ ███░░░░░ 42% (444k/1M) │ cache 78% │ $0.42 (sub $0.08) │ 5h 82% (2h14m) · wk 94% (6d11h)",
        )

        med_data = dict(self.agy_payload, terminal_width=95)
        med = strip_ansi(statusline.render_statusline(med_data, env={}))
        self.assertEqual(
            med,
            "Gemini 4 Neon (High) │ ███░░░░░ 42% │ cache 78% │ $0.42 │ 5h 82% (2h14m) · wk 94%",
        )

        narrow_data = dict(self.agy_payload, terminal_width=72)
        narrow = strip_ansi(statusline.render_statusline(narrow_data, env={}))
        self.assertEqual(narrow, "4 Neon (High) │ ███░░░ 42% │ c:78% │ $0.42 │ 5h 82% (2h)")

        tiny_data = dict(self.agy_payload, terminal_width=50)
        tiny = strip_ansi(statusline.render_statusline(tiny_data, env={}))
        self.assertEqual(tiny, "███░░░ 42% │ $0.42 │ 82%")

    def test_claude_code_schema_and_profile_badge(self):
        now = 1_780_000_000
        claude_payload = {
            "model": {"display_name": "Claude Opus 4.6"},
            "context_window": {
                "context_window_size": 200000,
                "used_percentage": 64.0,
                "current_usage": {
                    "input_tokens": 10000,
                    "cache_read_input_tokens": 90000,
                    "cache_creation_input_tokens": 0,
                },
            },
            "cost": {"total_cost_usd": 1.37},
            "rate_limits": {
                "five_hour": {"used_percentage": 28.0, "resets_at": now + 5400},
                "seven_day": {"used_percentage": 44.0, "resets_at": now + 262800},
            },
        }
        out = statusline.render_statusline(
            claude_payload,
            env={"COLUMNS": "130", "CLAUDE_CONFIG_DIR": "/Users/test/.claude-personal"},
            now=now,
        )
        plain = strip_ansi(out)
        self.assertIn("Claude Opus 4.6 [personal]", plain)
        self.assertIn("64% (128k/200k)", plain)
        self.assertIn("cache 90%", plain)
        self.assertIn("$1.37", plain)
        self.assertIn("5h 72% (1h30m) · wk 56% (3d1h)", plain)
        self.assertIn(statusline.YELLOW, out)

    def test_default_claude_dir_hides_profile_badge(self):
        self.assertEqual(statusline.detect_profile_label({"CLAUDE_CONFIG_DIR": "/home/u/.claude"}), "")
        self.assertEqual(statusline.detect_profile_label({"CLAUDE_CONFIG_DIR": "/home/u/.claude-personal/"}), "personal")
        self.assertEqual(statusline.detect_profile_label({"AI_STATUSLINE_PROFILE": "work"}), "work")

    def test_critical_colors_and_plan_mode(self):
        crit = {
            "model": {"display_name": "Gemini 4 Neon (High)"},
            "cycle_mode": "plan",
            "context_window": {
                "context_window_size": 1048576,
                "used_percentage": 88.4,
                "current_usage": {"input_tokens": 50000, "cache_read_input_tokens": 5000},
            },
            "cost": {"total_usd": 1.249, "estimated": True},
            "quota": {"gemini-5h": {"remaining_fraction": 0.14, "reset_in_seconds": 1920}},
            "terminal_width": 130,
        }
        out = statusline.render_statusline(crit, env={})
        plain = strip_ansi(out)
        self.assertIn("[plan]", plain)
        self.assertIn("~$1.25", plain)
        self.assertIn("cache 9%", plain)
        self.assertIn("5h 14% (32m)", plain)
        self.assertGreaterEqual(out.count(statusline.RED_BOLD), 3)

    def test_turn_zero_and_invalid_inputs_cli(self):
        script = str(HERE / "statusline.py")
        for raw, expected in [
            ("", "ai"),
            ("{not json", "ai"),
            (json.dumps({"model": {"display_name": "Test"}, "terminal_width": 100}), "Test │ ░░░░░░░░ 0%"),
        ]:
            proc = subprocess.run(
                [sys.executable, script],
                input=raw,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0)
            self.assertEqual(strip_ansi(proc.stdout.strip()), expected)


if __name__ == "__main__":
    unittest.main()
