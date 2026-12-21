# Work and personal AI profiles on macOS

How two Claude setups and two Codex setups (Desktop and CLI for each) run side by side under a work and a personal account on one Mac, and how `ccu` attributes their usage. This page is for both people and AI assistants (Claude Code, Codex).

Account emails, account and org UUIDs, the `ccu` endpoint and every token live only in the Private repository and in each tool's own state. They are never written here.

## Profile map

| Tool | Account | Launcher | State | Transcripts |
|---|---|---|---|---|
| Claude Desktop | work | `~/Applications/Claude Work.app` → `~/.local/bin/claude-app-work` (opens `/Applications/Claude.app`) | `~/Library/Application Support/Claude` | Code tab: `~/.claude/projects`. Cowork: `.../Claude/local-agent-mode-sessions` |
| Claude Desktop | personal | `~/Applications/Claude Personal.app` → `~/.local/bin/claude-app-personal` | `~/Library/Application Support/Claude-Personal` | Code tab: `~/.claude/projects` (shared). Cowork: `.../Claude-Personal/local-agent-mode-sessions` |
| Claude Code CLI | work | `claude` | `~/.claude`, `~/.claude.json` | `~/.claude/projects` |
| Claude Code CLI | personal | `claudep` alias, `~/.local/bin/claude-personal` | `~/.claude-personal` (holds its own `.claude.json`) | `~/.claude-personal/projects` |
| Codex Desktop | work | `~/Applications/Codex Work.app` → `~/.local/bin/codex-app-work` (opens `/Applications/ChatGPT.app`) | `CODEX_HOME=~/.codex`; Electron `.../Codex` | `~/.codex/sessions`, `archived_sessions` |
| Codex Desktop | personal | `~/Applications/Codex Personal.app` → `~/.local/bin/codex-app-personal` | `CODEX_HOME=~/.codex-personal`; Electron `.../Codex-Personal` | `~/.codex-personal/sessions`, `archived_sessions` |
| Codex CLI | work | `codex` alias, `~/.local/bin/codex-work` | `~/.codex` | `~/.codex/sessions` |
| Codex CLI | personal | `codexp` alias, `~/.local/bin/codex-personal` | `~/.codex-personal` | `~/.codex-personal/sessions` |

The defaults are work for both tools: `claude` (`~/.claude`) and `codex` (`~/.codex`). The `p` variants (`claudep`, `codexp`) and the Personal apps are personal. `claudep` also sets `CODEX_HOME=~/.codex-personal`, so the Codex plugin inside it uses the personal Codex.

`~/Library/Application Support/Claude-3p` holds only a `claude_desktop_config.json` and no sessions.

## Isolation mechanisms

| Layer | Mechanism | What it isolates |
|---|---|---|
| Claude Code CLI | `CLAUDE_CONFIG_DIR` | Whole state tree including `.claude.json` (MCP servers, trust, `oauthAccount`). Credentials go to a keychain item named `Claude Code-credentials-<hash>` per config dir. |
| Claude Desktop | Electron `--user-data-dir` | `config.json` holds the encrypted OAuth token cache. The `Claude Safe Storage` keychain item is only the AES key and is shared harmlessly. |
| Codex CLI and Desktop | `CODEX_HOME` | `auth.json`, `config.toml`, MCP, sessions, history |
| Codex Desktop window state | `--user-data-dir` + `CODEX_ELECTRON_USER_DATA_PATH` | Electron state for the second instance |

This is account and state isolation, not a security boundary. Everything runs as the same Unix user and shares TCC grants.

### Launchers

```bash
# ~/.local/bin/claude-app-work and codex-app-work (default state dirs, no env)
exec /usr/bin/open -n -a /Applications/Claude.app      # or /Applications/ChatGPT.app

# ~/.local/bin/claude-app-personal
UDD="$HOME/Library/Application Support/Claude-Personal"
CH="$HOME/.codex-personal"
mkdir -p "$UDD"
exec /usr/bin/open -n --env CODEX_HOME="$CH" -a /Applications/Claude.app --args --user-data-dir="$UDD"

# ~/.local/bin/codex-app-personal
CH="$HOME/.codex-personal"
UDD="$HOME/Library/Application Support/Codex-Personal"
mkdir -p "$CH" "$UDD"
exec /usr/bin/open -n --env CODEX_HOME="$CH" --env CODEX_ELECTRON_USER_DATA_PATH="$UDD" \
  -a /Applications/ChatGPT.app --args --user-data-dir="$UDD"

# ~/.local/bin/claude-personal exports CLAUDE_CONFIG_DIR and CODEX_HOME; codex-personal exports CODEX_HOME
# and codex-work unsets it. The codex wrappers then source ~/.local/lib/rex-codex-resume.sh (see Rex below) and exec the CLI.
# ~/.zshrc
alias claudep='CLAUDE_CONFIG_DIR="$HOME/.claude-personal" CODEX_HOME="$HOME/.codex-personal" claude'
alias codexp='codex-personal'
alias codex='codex-work'
```

`~/Applications/Claude Work.app`, `Claude Personal.app`, `Codex Work.app` and `Codex Personal.app` are minimal bundles whose `Contents/MacOS/launch` execs the matching script (`LSUIElement` set, so only the real app shows in the Dock).

### Behaviors that are easy to get wrong

- **Launch both Desktop profiles through the stubs, never the real app.** Each pair is one binary with one bundle ID (`com.anthropic.claudefordesktop`, and `com.openai.codex` for ChatGPT.app, which OpenAI renamed from Codex.app; its data folder is still `Codex`). Clicking the real app in the Dock, Spotlight or Finder while the other profile runs makes LaunchServices activate the running instance instead of starting one, so the work app seems not to launch and you land in personal. Every launcher uses `open -n`; if that profile is already running, Electron's single-instance lock (per user-data-dir) hands the launch to it. Pin the Work and Personal stubs in the Dock and unpin `Claude.app` and `ChatGPT.app`.
- **Both Desktop instances write Code tab transcripts to `~/.claude/projects`.** Desktop starts its embedded `claude` with `CLAUDE_CODE_ENTRYPOINT=claude-desktop` and an injected `CLAUDE_CODE_OAUTH_TOKEN`, but no `CLAUDE_CONFIG_DIR`. Both instances therefore also run the hooks in `~/.claude/settings.json`, never `~/.claude-personal/settings.json`.
- **Desktop records which account ran each Code tab session** in `claude-code-sessions/<accountUuid>/<orgUuid>/local_<id>.json`, naming the transcript's `cliSessionId`. That record is the only reliable way to split the shared folder by account.
- **Codex called from Claude Code** (Codex plugin, originator `Claude Code`) uses whatever `CODEX_HOME` the Desktop instance passes. The personal launcher sets `~/.codex-personal`; work Desktop falls back to `~/.codex`. This only applies when Claude Personal is started through its launcher.
- **The work profile lives at default paths that the personal tools also scan as project config.** The two CLIs differ:
  - Claude Code loads `CLAUDE.md` and `.claude/CLAUDE.md` from every ancestor of the cwd. Without a guard, a personal session anywhere under `~` picks up the work `~/.claude/CLAUDE.md`. `~/.claude-personal/settings.json` blocks this with `"claudeMdExcludes": ["/Users/jkowall/.claude/CLAUDE.md", "/Users/jkowall/.claude/rules/**"]`; the paths must be absolute. Project settings, permissions and hooks in `~/.claude/settings.json` still apply when the cwd is `~` itself.
  - Codex loads `.codex/` only from the project root (the git root, or the cwd when there is none) down to the cwd. It reads the work `~/.codex/config.toml` and `hooks.json` only when the cwd is `~`, and only for a trusted folder. The personal `config.toml` therefore marks `/Users/jkowall` as `untrusted`: started from `~`, personal Codex asks once and opens restricted (config, hooks and exec policies from `~/.codex` stay off; personal config, user hooks and permissions still apply). With `~` trusted, the work layer broke the personal status line (`Status line unavailable`) once both profiles used the `ai_statusline` MCP provider.
  - Either way, run the personal CLIs from a project or `~/personal`, not from `~`. Moving work off the default paths is not an option: Claude Desktop always uses `~/.claude`, ChatGPT.app falls back to `~/.codex`, and the default Claude credentials keychain item is tied to the default dir.
- **`~/.agents/skills` is shared by every agent except Claude Code:** both Codex profiles, Copilot CLI, Antigravity CLI (`agy`), OpenCode and Pi. Copilot and `agy` are personal-only, so keep only account-neutral skills there (`rex`, `stop-slop`). Work-only skills go in `~/.claude/skills` (work Claude) and `~/.codex/skills` (work Codex). Check with `copilot skill list`, or `CODEX_HOME=~/.codex-personal codex debug prompt-input hi`. The work skills repo's installer may relink into `~/.agents/skills`; fix that in the work repo, not here.
- **Codex transcripts do not record the account,** only `rate_limits.plan_type` per call (work is `team`, personal is `pro`) and an `originator` (`Codex Desktop`, `codex-tui`, `Claude Code`).

## Rex terminal integration

[Rex](https://www.superlogical.com/rex/) is the terminal multiplexer. Its config is `~/.config/rex/init.lua`, one per macOS user and shared by both accounts. Rex never signs in to Anthropic or OpenAI. Which account an agent uses depends only on the environment the agent starts with: `claudep`/`codexp` for personal, `claude`/`codex` for work. A separate Rex session per account (`Pers`, `Work`) keeps the two apart visually.

The Rex first-run walkthrough only migrates terminal keybindings into `init.lua` (here the Ghostty config had none). Agent integration is a separate step, `rex skill setup`, which installs a `rex` skill and a SessionStart hook that tells the agent its `$REX_BLOCK` pane. Setup writes to whatever `CLAUDE_CONFIG_DIR` and `CODEX_HOME` point to, so run it once per profile:

```bash
rex skill setup                                                                     # work: ~/.claude, ~/.codex
CLAUDE_CONFIG_DIR=~/.claude-personal CODEX_HOME=~/.codex-personal rex skill setup   # personal
CLAUDE_CONFIG_DIR=~/.claude-personal CODEX_HOME=~/.codex-personal rex skill status  # verify, likewise per profile
```

| Profile | Skill | Hook |
|---|---|---|
| Claude work | `~/.claude/skills/rex` | `~/.claude/settings.json` |
| Claude personal | `~/.claude-personal/skills/rex` | `~/.claude-personal/settings.json` |
| Codex work and personal | `~/.agents/skills/rex` (shared) | `~/.codex/hooks.json`, `~/.codex-personal/hooks.json` |

Codex skips a new hook until it is approved with `/hooks` in that profile. Session naming is off in both profiles (`rex skill setup --session-naming=false`), because with several agents in one session (`Pers`, `Work`) each renamed it after its own task, overwriting the label. Keep the same choice in both profiles, or Rex's hook reports the setup as out of date; `install.sh` keeps whatever choice is installed, and the `agy` hook copies the flag from the Claude hook. To turn it back on, run setup per profile with `--session-naming`.

### Resume after reboot

After a reboot or server restart, Rex brings back sessions, tabs, panes and their working directories. It relaunches a pane's program only if that program reported a resume command and a [resume rule](https://www.superlogical.com/rex/docs/customize/resume-rules.md) trusts it. Inspect a pane with `rex block call -b <block> program_resume_records`; the server log (`rex server logs`) shows `resuming saved program` per pane.

| Program | Reporter | Comes back as |
|---|---|---|
| Claude Code (both profiles) | Rex SessionStart hook | `claude --resume <uuid>`, built-in rule keeps `CLAUDE_CONFIG_DIR` |
| Copilot CLI | Copilot itself | `copilot --resume <uuid>` |
| Codex (both profiles) | `~/.local/lib/rex-codex-resume.sh`, sourced by `codex-work` / `codex-personal` | `codex resume --last` in the saved cwd, with `CODEX_HOME` kept |
| Antigravity CLI (`agy`) | `~/.local/lib/agy-rex-hook.sh` on `SessionStart` and `PreInvocation` | `agy --conversation <id>`, the exact conversation |

Codex has no built-in reporter, and its hooks run in the app-server daemon, which is not on the pane's tty, so a hook cannot report. The wrapper therefore sends the [Program Resume Protocol](https://www.superlogical.com/rex/docs/build/program-resume.md) report (OSC 7577, signed with `$OSC7577_TOKEN`) itself, only for the interactive TUI (no args, flags, or `resume`). Rex rejects a report whose pid is not yet running the named program (`program_differs`), so a background helper waits until the wrapper has exec'd into `codex` before reporting. `~/.config/rex/init.lua` trusts it. The files and their installer live in [`system/rex/`](../rex/README.md); edit them there and run `bash system/rex/install.sh`.

```lua
rex.set("resume.trust.codex-last", {
  command = { "codex", "resume", "--last" },
  env = { CODEX_HOME = "keep" },
})
```

Limits: the session id is unknown at launch, so it resumes the most recent session for that cwd and profile. Two Codex panes in one directory both come back as the latest session, and a pane that never sent a prompt resumes an older session. A Codex started directly (not through the wrappers, e.g. a full path or `command codex`) is not resumed.

`agy` runs hooks as its own children, on the pane's tty, so its hook can report the exact `conversationId` and also inject the Rex pane context (`agy` is not one of the agents `rex skill setup` knows; it reads the skill from the shared `~/.agents/skills`). The conversation exists only after the first prompt, and SessionStart does not fire for `--conversation`, hence the `PreInvocation` re-report: an `agy` pane that has not sent a prompt since it started comes back as a shell. Copilot CLI needs nothing: it reports its own session, reads the shared skill, and its `sessionStart` hook cannot add model context anyway. After editing `init.lua`, run `rex config check` and then `rex config reload`; the server does not watch the file.

## Usage tracking with ccu

`ccu` (`~/.claude-usage/ccu.mjs`, Node 20+, 22.15+ for compressed Codex sessions) reads transcripts incrementally and uploads hourly and five-minute token buckets. Transcript text is never uploaded. Its config (`~/.claude-usage/config.json`: endpoint, token, machine name, `accounts` map) is private.

### Attribution

| Source | Account comes from |
|---|---|
| `~/.claude/projects`, entrypoint `cli` | `oauthAccount.emailAddress` in the active `.claude.json`, read at sync time |
| `~/.claude/projects`, entrypoint `claude-desktop` | The Desktop session record's account UUID, mapped to an email `ccu` has learned |
| Cowork | `emailAddress` in the Cowork session record |
| Codex | `email` claim in the `id_token` of `$CODEX_HOME/auth.json`, overridden per call by `plan:<type>` entries in `accounts` |

The `accounts` map labels each email (and `plan:pro`) as `work` or `personal`. Because the CLI and Codex are labeled at read time, a re-login between syncs mislabels that window. Already-uploaded history is never relabeled.

### Coverage

| Trigger | Environment | Covers |
|---|---|---|
| Stop hook in `~/.claude/settings.json` | default | `~/.claude/projects` (CLI + both Desktop instances), every `Claude*` Desktop folder, `~/.codex` |
| Stop hook in `~/.claude-personal/settings.json` | `CLAUDE_CONFIG_DIR=~/.claude-personal`, `CODEX_HOME=~/.codex-personal` | `~/.claude-personal/projects`, `~/.codex-personal` |
| `com.claude-usage.sync` LaunchAgent, every 900 s | default | same as default Stop hook; logs to `~/.claude-usage/sync.log` |
| `com.claude-usage.sync.personal` LaunchAgent, every 900 s | personal env as above | same as personal Stop hook; logs to `~/.claude-usage/sync.personal.log` |

Hook command shape (`--background` returns immediately and syncs in a detached process):

```bash
'/opt/homebrew/opt/node@24/bin/node' "$HOME/.claude-usage/ccu.mjs" sync --background
/usr/bin/env CODEX_HOME="$HOME/.codex-personal" CLAUDE_CONFIG_DIR="$HOME/.claude-personal" \
  '/opt/homebrew/opt/node@24/bin/node' "$HOME/.claude-usage/ccu.mjs" sync --background
```

Codex has no per-turn hook (`notify` in `config.toml` is used by Codex Computer Use), so it relies on the LaunchAgents.

Do not set `CCU_CLAUDE_DESKTOP_DIR` in the personal environment. Both environments share `~/.claude-usage/state.json`, and narrowing the Desktop folders makes each personal run delete the work instance's session records, which the next default run re-reads.

## Verification

```bash
# Which account each profile is signed in to (prints emails only, no tokens)
python3 -c 'import json,os;print(json.load(open(os.path.expanduser("~/.claude.json")))["oauthAccount"]["emailAddress"])'
python3 -c 'import json,os;print(json.load(open(os.path.expanduser("~/.claude-personal/.claude.json")))["oauthAccount"]["emailAddress"])'
for h in ~/.codex ~/.codex-personal; do python3 -c 'import json,sys,base64;t=json.load(open(sys.argv[1]+"/auth.json"))["tokens"]["id_token"].split(".")[1];t+="="*(-len(t)%4);j=json.loads(base64.urlsafe_b64decode(t));print(sys.argv[1],j["email"],j["https://api.openai.com/auth"]["chatgpt_plan_type"])' "$h"; done

# Both Desktop instances and whether their Claude Code children carry CODEX_HOME (names only)
pgrep -fl 'Claude.app/Contents/MacOS/Claude'
for p in $(pgrep -f 'claude-code/.*/claude.app/Contents/MacOS/claude'); do ps eww -o command= -p "$p" | tr ' ' '\n' | grep -oE '^(CLAUDE_CONFIG_DIR|CODEX_HOME)='; done

# ccu, once per environment: accounts and anything waiting to upload
node ~/.claude-usage/ccu.mjs status
CODEX_HOME=~/.codex-personal CLAUDE_CONFIG_DIR=~/.claude-personal node ~/.claude-usage/ccu.mjs status

# Scheduled jobs
launchctl print gui/$(id -u)/com.claude-usage.sync | grep -E 'state|last exit'
launchctl print gui/$(id -u)/com.claude-usage.sync.personal | grep -E 'state|last exit|CODEX_HOME|CLAUDE_CONFIG_DIR'
```

Expected `ccu status`: default shows Claude Code = work, Codex = work; personal shows both = personal; the `desktop:` line maps one account UUID to `work` and one to `personal`.

## Troubleshooting

**`claude` and `claudep` are signed in to the same account.** The isolation is intact (separate `.claude.json` files and separate `Claude Code-credentials` keychain items); one profile simply logged in to the wrong account. `/login` signs in whichever claude.ai account the browser is currently using, so re-logging the work profile while the browser is on the personal account silently makes `claude` personal. Confirm with `ccu status` (both lines read `personal`) or the Verification commands above. Fix: in plain `claude`, run `/logout`, switch the browser to the work claude.ai account (or open the printed login URL in a private window or the matching browser profile), then `/login` and re-check `ccu status`. Until fixed, `ccu` labels work CLI usage as personal, and uploaded history is not relabeled.

**Codex is signed in but every prompt fails with `model_not_found`** (for example `The '<model>' model is not supported when using Codex with a ChatGPT account`). Check `which -a codex`. nvm loads after `~/.local/bin` in `~/.zshrc`, so an old `@openai/codex` left in an nvm Node version runs instead of the alpha that `Update-AllPackages_Mac.sh` keeps in `~/.local`. The updater skips managed packages in other prefixes, so that copy never updates, and the server rejects models that are newer than its client. Remove it with `<nvm node dir>/bin/npm uninstall -g @openai/codex`. The updater now logs a warning for each such copy. `codex login status` does not catch this: it reports the token as valid either way.

**Codex TUI shows `Reconnecting to server…`, then `Automatic reconnect failed`.** The TUI is a client of a per-`CODEX_HOME` app-server daemon (`$CODEX_HOME/app-server-daemon/daemon.pid`, log `daemon.stderr.log`). If that pid is gone, Ctrl+R cannot recover. Copy the draft, quit, and relaunch (`codexp resume` to continue the thread); a new daemon starts automatically. The `codex app-server` processes under the Claude Code Codex plugin's broker are separate and do not serve the TUI.

## Teardown (personal side)

Quit the personal instances first.

```bash
launchctl bootout gui/$(id -u)/com.claude-usage.sync.personal
rm ~/Library/LaunchAgents/com.claude-usage.sync.personal.plist
rm -rf ~/Library/Application\ Support/Claude-Personal ~/Library/Application\ Support/Codex-Personal
rm -rf ~/.claude-personal ~/.codex-personal
rm -rf ~/Applications/Claude\ Personal.app ~/Applications/Codex\ Personal.app
# keep the Work stubs, or replace them with the real apps in the Dock
rm -f ~/.local/bin/{claude,codex}-personal ~/.local/bin/{claude,codex}-app-personal
# remove the claudep and codexp aliases from ~/.zshrc
```
