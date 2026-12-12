# Rex config and Codex resume

Source of truth for the [Rex](https://www.superlogical.com/rex/) setup on macOS: the Rex config, plus the wrappers and hooks that let Codex and Antigravity CLI (`agy`) panes come back after a reboot. Claude Code and Copilot CLI resume without help. Background, profile layout and limits are in [`../macos/AI-Profiles.md`](../macos/AI-Profiles.md#rex-terminal-integration).

```bash
bash system/rex/install.sh             # install or update; safe to re-run
bash system/rex/tests/test-install.sh  # offline tests (temp HOME, stub rex/codex)
```

| File | Installed to | Purpose |
|---|---|---|
| `init.lua` | `~/.config/rex/init.lua` (or `$XDG_CONFIG_HOME/rex`) | Resume rules: `codex-last` trusts `codex resume --last` and keeps `CODEX_HOME`; `agy-conversation` trusts `agy --conversation <uuid>` |
| `rex-codex-resume.sh` | `~/.local/lib/` | Reports `codex resume --last` to Rex via the [Program Resume Protocol](https://www.superlogical.com/rex/docs/build/program-resume.md) (OSC 7577) |
| `codex-work` | `~/.local/bin/` | Work Codex (`CODEX_HOME` unset), sources the helper, execs `codex` |
| `codex-personal` | `~/.local/bin/` | Personal Codex (`CODEX_HOME=~/.codex-personal`), same |
| `agy-rex-hook.sh` | `~/.local/lib/`, registered as `rex` in `~/.gemini/config/hooks.json` | `SessionStart`: reports `agy --conversation <id>` and injects Rex's pane context. `PreInvocation` (`report`): re-reports, because SessionStart does not fire for a resumed conversation |

The installer:

1. Copies each file, skipping identical ones and saving a differing target as `<file>.bak-<yyyyMMdd_HHmmss>`.
2. Merges the `rex` entry into `~/.gemini/config/hooks.json` when `agy` is installed, leaving other named hooks alone.
3. Runs `rex config check` (stops on failure) and `rex config reload` (skipped when no server is running, since the server reads `init.lua` at start).
4. Runs `rex skill setup` for the work profile and, when `~/.claude-personal` or `~/.codex-personal` exists, for the personal profile. The skill and hooks follow the installed Rex version, so they are regenerated, not copied.
5. Reports any missing `~/.zshrc` aliases (`alias codex='codex-work'`, `alias codexp='codex-personal'`) instead of editing the file.

Edit files here, not in place: a local change to `init.lua` is backed up and replaced on the next install. Machine state such as `~/.zshrc` and the live `init.lua` is snapshotted separately by [`backup/settings_backup.sh`](../../backup/README.md). The Rex app's own settings (theme, font, open at login) live in `~/Library/Preferences/com.superlogical.rex.plist` and are not covered here.
