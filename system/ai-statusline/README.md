# Cross-Platform AI CLI Status Line

Shared status line renderer and installer for **Antigravity CLI (`agy`)**, **Claude Code (`claude`)**, and **OpenAI Codex CLI (`codex`)** across macOS, Linux, Windows, and WSL.

## What It Installs

| Tool | Mechanism | Config Patched |
|---|---|---|
| **Antigravity CLI** | Custom shell command (`statusline.py`) | `~/.gemini/antigravity-cli/settings.json` |
| **Claude Code** | Custom shell command (`statusline.py`) | `~/.claude/settings.json`, `~/.claude-personal/settings.json` (plus `$CLAUDE_CONFIG_DIR` if set) |
| **Codex CLI** | Local stdio MCP footer with built-in widgets as fallback | `~/.codex/config.toml`, `~/.codex-personal/config.toml` (plus `$CODEX_HOME` if set) |

`statusline.py` uses Python 3 standard library only (~35 ms per invocation on Unix, no `jq` required). Running `install.py` from any Git clone or OneDrive mirror copies `statusline.py` to a local runtime path so OneDrive locks, slow WSL `/mnt/c/` reads, or Microsoft Store Python `AppData\Local` virtualization never affect live TUI rendering:

- **macOS / Linux / WSL / Windows:** `~/.local/share/ai-statusline/statusline.py`

## Account display

Restart each CLI after installing. The first field shows the signed-in email, including in narrow panes. It will be visible in screenshots and terminal recordings.

- Codex runs `codex_footer.py` from each Codex home. The footer reads the email claim from that directory's ChatGPT ID token on each refresh. It also shows the model, reasoning level, remaining context, quota and Git branch when available. API key sessions stored in the profile show `API key`. Custom footers require Codex with `tui_extensions_statusline` enabled.
- Claude Code uses the account in `~/.claude.json` or `$CLAUDE_CONFIG_DIR/.claude.json`.
- Antigravity uses its local standalone ID token. Both command renderers prefer an email supplied in the status payload.

These labels reflect local login metadata. They do not verify authorization or token expiry. Missing or unreadable identity data shows `Login unavailable`. No network lookup is required. Re-run the installer after restoring settings to recreate the local scripts.

## Rendered Output

Adapts automatically to terminal width:

- **Wide (`>= 115` cols):** `Gemini 4 Neon (High) │ ███░░░░░ 42% (444k/1M) │ cache 78% │ $0.42 (sub $0.08) │ 5h 82% (2h14m) · wk 94% (6d11h)`
- **Medium (`85-114` cols):** `Gemini 4 Neon (High) │ ███░░░░░ 42% │ cache 78% │ $0.42 │ 5h 82% (2h14m) · wk 94%`
- **Narrow (`60-84` cols):** `4 Neon (High) │ ███░░░ 42% │ c:78% │ $0.42 │ 5h 82% (2h)`
- **Tiny (`< 60` cols):** `███░░░ 42% │ $0.42 │ 82%`

### Signals & Thresholds

- **Profile badge:** When `CLAUDE_CONFIG_DIR` points to a non-default profile (for example `~/.claude-personal` via `claudep`), displays `[personal]` next to the model name. Override with `AI_STATUSLINE_PROFILE`.
- **Mode badge:** Displays `[plan]` (or other non-default `cycle_mode`) when active in Antigravity CLI.
- **Context bar:** Green `< 60%`, yellow `60-84%`, bold red `>= 85%`.
- **Cache hit rate:** Per-turn `cache_read / (input + cache_read + cache_creation)`. Green `>= 70%`, yellow `30-69%`, bold red `< 30%`. Omitted before turn 1.
- **Cost:** Reads `cost.total_usd` (Antigravity) or `cost.total_cost_usd` (Claude Code).
- **Quota / rate limits:** Normalizes Antigravity `quota` (`remaining_fraction`, `reset_in_seconds`) and Claude Code `rate_limits` (`used_percentage`, `resets_at`). Green `>= 50%`, yellow `20-49%`, bold red `< 20%`.

## Install or Update

Run directly from your `Stuff` checkout (Git clone or OneDrive):

### macOS / Linux / WSL

```bash
# Preview changes first
python3 system/ai-statusline/install.py --dry-run

# Install for all detected tools and profiles
python3 system/ai-statusline/install.py
```

### Windows (and WSL in one step)

Double-click `system\ai-statusline\Install-Windows.cmd` or run from PowerShell:

```powershell
python .\system\ai-statusline\install.py
```

When WSL is installed with a default distro, `install.py` automatically translates its own `Stuff` path with `wslpath` and runs the Linux install inside WSL too (copying `statusline.py` locally inside WSL). Pass `--no-wsl` to skip WSL.

### Options

```bash
# Target a subset of tools
python3 system/ai-statusline/install.py --targets agy,claude

# Remove status line config and local runtime copy (preserves all other settings/hooks)
python3 system/ai-statusline/install.py --uninstall
```

### Safety Guarantees

- Skips tools whose config directory does not exist on that machine.
- Preserves existing hooks (including `ccu.mjs` Stop hooks in `~/.claude/settings.json`) and TOML comments/sections in `config.toml`.
- Creates a one-time `<file>.ai-statusline.bak` backup before first modification and writes atomically.
- Validates generated Codex `config.toml` with Python's `tomllib` before saving (Python 3.11+).

## Offline Tests

```bash
python3 -m unittest discover -v -s system/ai-statusline -p 'test_*.py'
```
