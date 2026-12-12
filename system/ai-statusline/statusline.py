#!/usr/bin/env python3
"""Cross-platform adaptive status line for Antigravity CLI and Claude Code.

Reads session telemetry JSON from stdin and writes a single ANSI-colored line
to stdout. Standard library only; safe across macOS, Linux, WSL, and Windows.
"""

import base64
import json
import os
from pathlib import Path
import sys
import time

RST = "\033[0m"
DIM = "\033[2m"
BOLD = "\033[1m"
CYAN = "\033[36m"
BLUE_BOLD = "\033[1;34m"
MAGENTA = "\033[35m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
RED_BOLD = "\033[1;31m"
SEP = f"{DIM} │ {RST}"
DOT = f"{DIM} · {RST}"

FALLBACK = f"{CYAN}ai{RST}"


def _num(value):
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (int, float)):
        return float(value)
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def fmt_tokens(n):
    if n >= 1_000_000:
        val = round(n / 1_000_000, 1)
        return f"{int(val)}M" if val.is_integer() else f"{val}M"
    if n >= 1_000:
        return f"{round(n / 1_000)}k"
    return str(round(n))


def fmt_dur(seconds, short=False):
    if seconds is None or seconds < 0:
        return ""
    s = int(seconds)
    if s >= 86400:
        d, rem = divmod(s, 86400)
        h = rem // 3600
        if short or h == 0:
            return f"{d}d"
        return f"{d}d{h}h"
    if s >= 3600:
        h, rem = divmod(s, 3600)
        m = rem // 60
        if short or m == 0:
            return f"{h}h"
        return f"{h}h{m}m"
    if s >= 60:
        return f"{s // 60}m"
    return "<1m"


def fmt_usd(amount):
    return f"${amount:.2f}"


def render_bar(pct, width):
    clamped = max(0.0, min(100.0, pct))
    filled = round(clamped * width / 100.0)
    return ("█" * filled) + ("░" * (width - filled))


def short_bucket(key):
    low = key.lower()
    if low == "five_hour" or low.endswith("5h"):
        return "5h"
    if low == "seven_day" or low.endswith("weekly"):
        return "wk"
    if low.endswith("daily") or low.endswith("24h"):
        return "24h"
    if low.endswith("monthly"):
        return "mo"
    for prefix in ("gemini-", "claude-", "anthropic-", "google-"):
        if low.startswith(prefix):
            return key[len(prefix):]
    return key


def quota_color(pct):
    if pct < 20:
        return RED_BOLD
    if pct < 50:
        return YELLOW
    return GREEN


def detect_profile_label(env):
    explicit = (env.get("AI_STATUSLINE_PROFILE") or "").strip()
    if explicit:
        return explicit
    config_dir = (env.get("CLAUDE_CONFIG_DIR") or "").strip()
    if not config_dir:
        return ""
    base = os.path.basename(config_dir.rstrip("/\\"))
    low = base.lower()
    if low in ("", ".claude", "claude"):
        return ""
    for prefix in (".claude-", "claude-"):
        if low.startswith(prefix):
            return base[len(prefix):]
    return base.lstrip(".")


def detect_terminal_width(data, env):
    width = _num(data.get("terminal_width"))
    if width is not None and width > 0:
        return int(width)
    env_cols = _num(env.get("COLUMNS"))
    if env_cols is not None and env_cols > 0:
        return int(env_cols)
    try:
        import shutil
        return shutil.get_terminal_size((100, 24)).columns
    except Exception:
        return 100


def extract_quotas(data, now):
    buckets = []

    quota = data.get("quota")
    if isinstance(quota, dict):
        for key, val in quota.items():
            if not isinstance(val, dict):
                continue
            rem_frac = _num(val.get("remaining_fraction"))
            if rem_frac is None:
                continue
            pct = round(max(0.0, min(100.0, rem_frac * 100.0)))
            secs = _num(val.get("reset_in_seconds"))
            buckets.append((short_bucket(str(key)), pct, secs))

    if not buckets:
        rate_limits = data.get("rate_limits")
        if isinstance(rate_limits, dict):
            for key, val in rate_limits.items():
                if not isinstance(val, dict):
                    continue
                used_pct = _num(val.get("used_percentage"))
                if used_pct is None:
                    continue
                pct = round(max(0.0, min(100.0, 100.0 - used_pct)))
                resets_at = _num(val.get("resets_at"))
                secs = max(0.0, resets_at - now) if resets_at is not None else None
                buckets.append((short_bucket(str(key)), pct, secs))

    buckets.sort(key=lambda item: item[2] if item[2] is not None else 10**12)
    return buckets


def render_statusline(data, env=None, now=None):
    if not isinstance(data, dict):
        return FALLBACK
    env = os.environ if env is None else env
    now = time.time() if now is None else float(now)

    cols = detect_terminal_width(data, env)
    if cols >= 115:
        tier = "wide"
    elif cols >= 85:
        tier = "med"
    elif cols >= 60:
        tier = "narrow"
    else:
        tier = "tiny"

    segments = []

    # 1. Model + non-default profile badge + non-default cycle mode
    if tier != "tiny":
        model_obj = data.get("model") if isinstance(data.get("model"), dict) else {}
        raw_model = str(model_obj.get("display_name") or model_obj.get("id") or "ai")
        model_name = raw_model
        if tier == "narrow":
            for prefix in ("Gemini ", "Claude "):
                if model_name.lower().startswith(prefix.lower()):
                    model_name = model_name[len(prefix):]
                    break

        parts = [f"{CYAN}{BOLD}{model_name}{RST}"]

        profile = detect_profile_label(env)
        if profile:
            parts.append(f"{BLUE_BOLD}[{profile}]{RST}")

        mode = str(data.get("cycle_mode") or "").strip()
        if mode and mode.lower() not in ("default", "normal", "code"):
            parts.append(f"{MAGENTA}[{mode}]{RST}")

        segments.append(" ".join(parts))

    # 2. Context usage bar + percentage (+ token ratio when wide)
    ctx = data.get("context_window") if isinstance(data.get("context_window"), dict) else {}
    ctx_size = _num(ctx.get("context_window_size")) or 0.0
    ctx_pct = _num(ctx.get("used_percentage"))
    if ctx_pct is None:
        if ctx_size > 0:
            tot_in = _num(ctx.get("total_input_tokens")) or 0.0
            tot_out = _num(ctx.get("total_output_tokens")) or 0.0
            ctx_pct = (tot_in + tot_out) * 100.0 / ctx_size
        else:
            ctx_pct = 0.0

    ctx_pct_int = round(max(0.0, min(100.0, ctx_pct)))
    if ctx_pct >= 85:
        ctx_col = RED_BOLD
    elif ctx_pct >= 60:
        ctx_col = YELLOW
    else:
        ctx_col = GREEN

    bar_len = 8 if tier in ("wide", "med") else 6
    ctx_seg = f"{ctx_col}{render_bar(ctx_pct, bar_len)} {ctx_pct_int}%{RST}"
    if tier == "wide" and ctx_size > 0:
        used_tokens = ctx_pct * ctx_size / 100.0
        ctx_seg += f" {DIM}({fmt_tokens(used_tokens)}/{fmt_tokens(ctx_size)}){RST}"
    segments.append(ctx_seg)

    # 3. Prompt cache hit rate (current turn)
    cur = ctx.get("current_usage") if isinstance(ctx.get("current_usage"), dict) else {}
    cur_in = _num(cur.get("input_tokens")) or 0.0
    cur_cread = _num(cur.get("cache_read_input_tokens")) or 0.0
    cur_ccreate = _num(cur.get("cache_creation_input_tokens")) or 0.0
    cur_total = cur_in + cur_cread + cur_ccreate
    if cur_total > 0 and tier != "tiny":
        cpct = round(max(0.0, min(100.0, cur_cread * 100.0 / cur_total)))
        if cpct >= 70:
            ccol = GREEN
        elif cpct >= 30:
            ccol = YELLOW
        else:
            ccol = RED_BOLD
        prefix = "c:" if tier == "narrow" else "cache "
        segments.append(f"{DIM}{prefix}{RST}{ccol}{cpct}%{RST}")

    # 4. Session cost (USD)
    cost = data.get("cost") if isinstance(data.get("cost"), dict) else {}
    total_usd = _num(cost.get("total_usd"))
    if total_usd is None:
        total_usd = _num(cost.get("total_cost_usd"))
    if total_usd is not None:
        tilde = "~" if cost.get("estimated") is True else ""
        cost_seg = f"{tilde}{fmt_usd(total_usd)}"
        sub_usd = _num(cost.get("subagent_usd")) or 0.0
        if tier == "wide" and sub_usd >= 0.01:
            cost_seg += f" {DIM}(sub {fmt_usd(sub_usd)}){RST}"
        segments.append(cost_seg)

    # 5. Quota / rate-limit remaining % + reset countdown
    quotas = extract_quotas(data, now)
    if quotas:
        if tier == "tiny":
            _, pct, _ = min(quotas, key=lambda q: q[1])
            segments.append(f"{quota_color(pct)}{pct}%{RST}")
        elif tier == "narrow":
            label, pct, secs = min(quotas, key=lambda q: q[1])
            dur = fmt_dur(secs, short=True)
            tail = f"{DIM} ({dur}){RST}" if dur else ""
            segments.append(f"{DIM}{label} {RST}{quota_color(pct)}{pct}%{RST}{tail}")
        elif tier == "med":
            rendered = []
            for idx, (label, pct, secs) in enumerate(quotas[:2]):
                dur = fmt_dur(secs) if idx == 0 else ""
                tail = f"{DIM} ({dur}){RST}" if dur else ""
                rendered.append(f"{DIM}{label} {RST}{quota_color(pct)}{pct}%{RST}{tail}")
            segments.append(DOT.join(rendered))
        else:
            rendered = []
            for label, pct, secs in quotas[:2]:
                dur = fmt_dur(secs)
                tail = f"{DIM} ({dur}){RST}" if dur else ""
                rendered.append(f"{DIM}{label} {RST}{quota_color(pct)}{pct}%{RST}{tail}")
            segments.append(DOT.join(rendered))

    return SEP.join(segments) if segments else FALLBACK


def login_label(client, data, env):
    account = data.get("account") or {}
    email = data.get("email") or (account.get("email") if isinstance(account, dict) else None)
    if not email and client == "agy":
        path = Path.home() / ".gemini" / "jetski-standalone-oauth-token"
        try:
            token = json.loads(path.read_text(encoding="utf-8"))["id_token"]
            payload = base64.urlsafe_b64decode(token.split(".")[1] + "===")
            email = json.loads(payload)["email"]
        except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError):
            pass
    if not email and client == "claude":
        directory = env.get("CLAUDE_CONFIG_DIR")
        path = Path(directory) / ".claude.json" if directory else Path.home() / ".claude.json"
        try:
            config = json.loads(path.read_text(encoding="utf-8"))
            email = config.get("oauthAccount", {}).get("emailAddress")
        except (OSError, ValueError, AttributeError):
            pass
    if isinstance(email, str) and email.isprintable() and "@" in email and len(email) <= 254:
        return email
    return "Login unavailable"


def main():
    if hasattr(sys.stdout, "reconfigure"):
        try:
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass
    try:
        raw = sys.stdin.read()
        if not raw.strip():
            sys.stdout.write(FALLBACK + "\n")
            return 0
        data = json.loads(raw)
        prefix = ""
        if len(sys.argv) > 1 and isinstance(data, dict):
            label = login_label(sys.argv[1], data, os.environ)
            prefix = f"{BLUE_BOLD}{label}{RST}{SEP}"
            data["terminal_width"] = max(1, detect_terminal_width(data, os.environ) - len(label) - 3)
        sys.stdout.write(prefix + render_statusline(data) + "\n")
    except Exception:
        sys.stdout.write(FALLBACK + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
