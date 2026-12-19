# System Scripts

This directory contains system automation and maintenance scripts, organized by platform.

## Directory Structure

- **`macos/`**: macOS-specific shell scripts.
- **`windows/`**: Windows-specific PowerShell scripts.
- **`linux/`**: Linux-specific shell scripts.
- **`ai-statusline/`**: Cross-platform AI CLI status line (`statusline.py`) and multi-profile installer for Antigravity CLI, Claude Code, and Codex CLI (macOS, Linux, Windows, and WSL).
- **[`rex/`](rex/README.md)**: Rex terminal config and Codex resume wrappers (macOS), with an idempotent installer.
- **`bypass-paywalls-updater/`**: Shared Python updater with macOS and Windows installers.
- **[`home-assistant/`](home-assistant/README.md)**: Home Assistant and SPAN Panel setup, energy dashboards, and verification.

## AI CLI Status Line (`ai-statusline/`)

The [AI status line](ai-statusline/README.md) provides a single adaptive terminal status bar (context bar, cache hit rate, session cost, quota remaining/reset, and non-default profile badge) for Antigravity CLI and Claude Code, plus a Codex CLI footer. All three show the local login email when available. Run `python3 system/ai-statusline/install.py` (or `Install-Windows.cmd` on Windows, which also installs into WSL) from any Git or OneDrive checkout.

Run its offline tests with:

```sh
python3 -m unittest discover -v -s system/ai-statusline -p 'test_*.py'
```

## Bypass Paywalls Clean (`bypass-paywalls-updater/`)

The [extension updater](bypass-paywalls-updater/README.md) downloads and validates
the maintainer's ZIP, keeps backups, and updates a local extension folder on
each computer. Use `Install-Windows.cmd` for Windows Task Scheduler or
`python3 install.py` for a macOS LaunchAgent. Source files can sync through
OneDrive; active extension files and scheduler state stay local. Python 3.9+
is required. Chrome must reload the extension or restart to activate updates.

Run its offline tests with:

```sh
cd system/bypass-paywalls-updater
python3 -m unittest discover -v -p 'test_*.py'
```

## macOS Scripts (`system/macos/`)

| Script | Description |
|--------|-------------|
| `audit_apps.sh` | Audits installed GUI applications and identifies their source (Brew, MAS, or Manual). |
| `sync_apps.sh` | Compares an audit file with local state and installs missing managed apps. |
| `Update-AllPackages_Mac.sh` | Weekly updater for Homebrew, Mac App Store (`mas`), Claude Code, MacUpdater, generic npm packages, pipx apps when installed, and rustup. It tracks Codex alpha under `~/.local`, updates Anthropic's native Claude Code installation on its configured channel, and reports how Claude Desktop is updated. |
| `Setup-PackageUpdateTasks_Mac.sh` | Installs/removes the macOS weekly launchd job for updates. A catch-up job checks at login and every 30 minutes (so also after wake) and runs it when the Saturday 1:00 AM slot passed with no run since 12 hours before it (Mac asleep or off; launchd does not reliably fire missed calendar jobs after sleep). The cached copy refreshes itself from OneDrive, else GitHub. |
| `tests/test-package-update-scripts.sh` | Dependency-free offline regression tests for updater status, Claude Code handling, host-scoped log retention, and launchd rendering. |

[`AI-Profiles.md`](macos/AI-Profiles.md) documents how work and personal Claude and Codex instances (Desktop and CLI) run side by side, and how `ccu` attributes and syncs their usage.

For the freshest Claude Code releases, migrate once to Anthropic's native `latest` installation with `claude install latest`. The scheduled updater then runs `~/.local/bin/claude update` and verifies the resulting version. Claude Desktop is separate: direct installations use Anthropic's built-in auto-updater, while a Homebrew-managed `claude` cask is upgraded through Homebrew.

## Windows Scripts (`system/windows/`)

| Script | Description |
|--------|-------------|
| `Update-AllPackages_Win.ps1` | Weekly updater for winget, Windows Store, Chocolatey, generic npm packages, WSL apt/Claude Code, and pip. It tracks Codex alpha and Claude next on Windows independently from the generic npm batch, and separately runs `claude update` as the default WSL user for the native Linux-side Claude Code install. |
| `Update-AllPackages_Win.Core.ps1` | Side-effect-free parser, status, and atomic last-run record helpers used by the updater and tests. |
| `Setup-PackageUpdateTasks.ps1` | Sets up a Windows Task Scheduler task for weekly updates and keeps the scheduled run window visible after completion. |
| `tests/Test-Update-AllPackages_Win.ps1` | Dependency-free offline regression tests for WinGet parsing, status records, and task rendering. |
| `list_apps.ps1` | Lists installed apps from Registry, Store, Winget, Choco, Scoop, and npm. |
| `Update-CloudflareDNS.ps1` | Dynamic DNS updater for Cloudflare. |
| `clean_plex.ps1` | Cleanup utility for Plex Media Server data. |
| `restart_camera_hub.ps1` | Restarts Elgato Camera Hub application. |
| `Toggle-PrompterDisplayAndRestartCameraHub.ps1` | Toggles the Elgato Prompter display and restarts Camera Hub after power-off. |

The Windows updater atomically writes `logs/Update-AllPackages_Win_<machine>_last-run.json` after updates finish and before any configured keep-open delay. Run `Setup-PackageUpdateTasks.ps1 -RenderOnly` to inspect the scheduled-task definition as JSON without elevation or Task Scheduler changes.

## Linux Scripts (`system/linux/`)

| Script | Description |
|--------|-------------|
| `Update-AllPackages_Linux.sh` | Weekly updater for apt, snap, flatpak, npm, Claude Code, pip, and rustup. Self-elevates to root, but runs `claude update` as the invoking (`SUDO_USER`) account so it targets that user's native `~/.local/bin/claude` install instead of root's. |
| `Setup-PackageUpdateTasks_Linux.sh` | Installs/removes the Linux weekly systemd timer (runs after boot if missed; cron fallback without systemd). Runs a root-owned copy in `/usr/local/lib/weekly-package-updates` that refreshes itself from GitHub; logs to `/var/log/package-updates`. Refuses to install on WSL, which the Windows updater covers. |
| `tests/test-package-update-scripts.sh` | Dependency-free offline regression tests for hermetic sourcing, summary notifications, Claude Code update statuses (including the root-vs-invoking-user guard), host-scoped log retention, systemd timer/cron rendering, WSL guard, legacy cleanup, and GitHub self-refresh of the cached updater. |

## Offline Package Updater Tests

These tests do not invoke package managers or modify live scheduler state.

```bash
/bin/bash system/macos/tests/test-package-update-scripts.sh
```

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\system\windows\tests\Test-Update-AllPackages_Win.ps1
```

```bash
bash system/linux/tests/test-package-update-scripts.sh
```
