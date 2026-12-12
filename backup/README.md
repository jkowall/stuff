# Backup Scripts

This directory contains the backup tooling for Plex, SABnzbd, WSL distros, and small settings files.

## Scripts

| Script | Purpose |
|--------|---------|
| `plex_backup.ps1` | Stops Plex, copies its data, restarts it, and writes a verified zstd `.7z` archive |
| `sabnzbd_backup.ps1` | SABnzbd `sabnzbd.ini` and `admin\` backup to a verified, timestamped zip; SABnzbd keeps running |
| `wsl_backup.ps1` | WSL distro backup: purge `/tmp`, compact the VHDX, export, 7z, verify, rotate |
| `settings_backup.ps1` | Small settings files (Terminal, PowerShell profiles, git, ssh config, ...) snapshotted into the Private repo, with diff and restore |
| `settings_backup.sh` | macOS twin of `settings_backup.ps1`: same manifest schema, actions, and git behaviour |

## Settings Backup

```powershell
.\settings_backup.ps1                                   # Backup: copy live files into the snapshot
.\settings_backup.ps1 -Action Diff                      # Same / Changed / LiveMissing / SnapshotMissing per item
.\settings_backup.ps1 -Action Restore -Only WindowsTerminal -WhatIf
.\settings_backup.ps1 -Action Restore                   # restore everything that differs
```

- Manifest: `C:\Users\<you>\Private\Configs\settings_backup.json` with `Destination` and `Items` (`Name`, `Path`). Paths may use `%USERPROFILE%`, `%LOCALAPPDATA%` and other environment variables, so one manifest works on any Windows machine.
- Snapshots go to `Private\Settings\windows\<Name>\<file>`. Git in the Private repo is the history. Backup commits only the snapshot folder (your other uncommitted Private changes are left alone) and pushes. If the push is rejected it rebases on the remote and retries once. `-NoCommit` copies without committing. Signing follows the repo's `commit.gpgsign`.
- Restore saves each live file it replaces as `<file>.pre-restore-<yyyyMMdd_HHmmss>` and recreates missing parent folders. Supports `-WhatIf`.
- Current items: Windows Terminal (stable and Preview `settings.json`), PowerShell 7 and Windows PowerShell profiles, `.gitconfig`, global git ignore, `.ssh\config`, `.wslconfig`, `.npmrc`, Claude Code `settings.json`, Codex `config.toml`.
- Not included: SSH and GPG keys, VS Code (Settings Sync), PowerToys (use its built-in Backup & Restore), app-generated files such as `shell-integration_v1.ps1`.
- One-off app exports that cannot be restored by path (mobileconfigs, iStat Menus, FoxyProxy) live in `Private\Settings\exports\`.
- No admin rights. Works in Windows PowerShell 5.1 and pwsh 7. Offline test: `backup\tests\Test-SettingsBackup.ps1`.

### macOS

```bash
backup/settings_backup.sh                               # Backup: copy live files into the snapshot, commit, push
backup/settings_backup.sh diff                          # Same / Changed / LiveMissing / SnapshotMissing / BothMissing
backup/settings_backup.sh restore --only RexConfig --dry-run
backup/settings_backup.sh restore                       # restore everything that differs
```

- Manifest: `~/Private/Configs/settings_backup_mac.json`, same schema as Windows. Paths may use `~`, `$HOME` and other environment variables. Override with `--config`.
- Snapshots go to `~/Private/Settings/macos/<Name>/<file>`. Commit, push, rebase-and-retry, and signing work as on Windows. `--no-commit` copies without committing; `--dry-run` reports what Backup or Restore would do and changes nothing.
- `--only` takes item names, repeated or comma-separated. Restore keeps `.pre-restore-<yyyyMMdd_HHmmss>` copies and the live file's permissions.
- Current items: `.zshrc`, `~/.config/zsh/interactive.zsh`, Starship, `.gitconfig`, global git ignore, `.ssh/config`, Rex `init.lua`, Ghostty config, Claude Code `settings.json` and Codex `config.toml` for both the work and personal profiles (see `system/macos/AI-Profiles.md`).
- Not included: keys, `auth.json`, `.claude.json`, keychain items, session folders, files owned by PersonalBrain, app-synced settings.
- Runs on the macOS system bash 3.2; needs `python3`, `shasum`, `git`. Offline test: `/bin/bash backup/tests/test-settings-backup.sh`.

## SABnzbd Backup

```powershell
.\sabnzbd_backup.ps1                                   # defaults below
.\sabnzbd_backup.ps1 -Destination D:\other -Keep 5
```

- Parameters: `-SourcePath` (default `%LOCALAPPDATA%\sabnzbd`), `-Destination` (default `E:\jonah\bak`; retention only touches this script's timestamped zips, so a shared folder is safe), `-Keep` (default 10). No config file: none of these values are secrets.
- Writes `sabnzbd_backup_<yyyyMMdd_HHmmss>.zip` and appends to `sabnzbd_backup.log` in the destination. Exits 1 on failure.
- Logs are excluded. No admin rights or 7-Zip needed.
- The archive holds news-server passwords and the API key in plain text. Keep it on local or encrypted storage.
- Restore: quit SABnzbd, extract the zip over `%LOCALAPPDATA%\sabnzbd`, start SABnzbd.

## WSL Backup

```powershell
.\wsl_backup.ps1                  # asks before shutting down WSL if anything is running
.\wsl_backup.ps1 -Force           # no prompt
.\wsl_backup.ps1 -SkipTmpPurge -SkipCompact
```

- Config: `C:\Users\<you>\Private\Configs\wsl_backup.json` with `Distros`, `BackupDestination`, `TempWorkingPath`, `7ZipPath`, `MaxBackups`.
- Self-elevates. Per distro it empties `/tmp` (keeps the WSLg `/tmp/.X11-unix` mount), runs `fstrim`, runs `wsl --shutdown`, compacts the VHDX with `wsl --manage <distro> --compact` (falls back to `Optimize-VHD`), exports the stopped distro to tar, compresses with 7-Zip, runs `7z t`, and keeps `MaxBackups` archives.
- `wsl --shutdown` kills every open WSL session, including editors and agents running inside the distro.
- Compaction shrinks the VHDX on the host. It does not shrink the backup, because tar captures files, not free blocks. Purging `/tmp` is what shrinks the backup.
- Writes `<Distro>_<yyyyMMdd_HHmmss>.7z` and `wsl_backup_log_<yyyyMMdd_HHmmss>.txt` to `BackupDestination`.
- Restore test: `7z x <archive> -oD:\tmp\restore`, then `wsl --import UbuntuRestoreTest D:\tmp\restoretest D:\tmp\restore\<file>.tar`, check `wsl -d UbuntuRestoreTest -- ls ~`, then `wsl --unregister UbuntuRestoreTest`.
- Full restore: `wsl --unregister Ubuntu`, `wsl --import Ubuntu D:\wsl\Ubuntu <file>.tar`, then `wsl --manage Ubuntu --set-default-user <user>`.

## Plex Backup

### Config

`plex_backup.ps1` expects a config file in your private config repo:

- `C:\Users\<you>\Private\Configs\plex_backup.json`

Keys: `PlexDataPath` (the folder containing `Plex Media Server`), `BackupDestination`, `TempWorkingPath` (ideally a different SSD from the Plex data), `7ZipPath` (NanaZip's `7z.exe`).

### Usage

```powershell
.\plex_backup.ps1 -DryRun   # checks, active sessions, size and free space; touches nothing, no admin needed
.\plex_backup.ps1           # real run; self-elevates and keeps the window open
.\plex_backup.ps1 -Unattended   # scheduled run; must already be elevated, never prompts
```

If someone is watching Plex, the script lists the sessions and asks before stopping it. Anything other than `y` cancels without touching Plex. With `-Unattended` it skips the backup instead of asking.

Scheduled weekly (Sunday 4:30 AM) by the `Plex Weekly Backup` task, which runs as the PlexService account with highest privileges (S4U logon, so no stored password and no logged-on session needed):

```powershell
$a = New-ScheduledTaskAction -Execute "C:\Program Files\PowerShell\7\pwsh.exe" -Argument '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Users\jkowa\OneDrive\Stuff\backup\plex_backup.ps1" -Unattended'
$t = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 4:30AM
$p = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType S4U -RunLevel Highest
$s = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 3) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName "Plex Weekly Backup" -Action $a -Trigger $t -Principal $p -Settings $s
```

Archives are named `PlexBackup_<yyyyMMdd_HHmmss>.7z` with a matching `.log`. The newest 8 are kept. Failed runs leave `PlexBackup_<ts>_FAILED.log` (pruned after 30 days). Retention only touches files with these exact names, so the destination can be a shared folder.

### What is backed up

- Everything under `Plex Media Server` except: `Cache`, `Crash Reports`, `Updates`, `Logs`, `Diagnostics`, `Codecs`, `Drivers`, `Plug-in Support\Caches`, video preview thumbnails (`Indexes`), chapter thumbnails (`Thumbnails`), and Plex's rolling database copies (`*.db-YYYY-MM-DD`).
- Registry: `HKCU\Software\Plex, Inc.\Plex Media Server` (server identity, `PlexOnlineToken`, all settings) and the HKLM install key. The HKCU export must run as the account PlexService uses; the script checks this.

The archive contains your Plex token. Treat it as sensitive.

### Plex's own database backups

Plex separately writes dated database copies every 3 days to the folder set in Settings > Scheduled Tasks (currently `E:\jonah\bak\plex-db`) and prunes them itself. Do not delete that folder: Plex skips its backup when it is missing. The script recreates it on each run if needed.

### Restore

1. Install Plex Media Server and NanaZip (`winget install M2Team.NanaZip`). Stock 7-Zip cannot extract zstd archives.
2. Stop Plex (PlexService and PlexUpdateService) and make sure no Plex processes are running.
3. Extract the archive. Copy `PlexData\Plex Media Server` to the data location (`LocalAppDataPath` in the registry export, currently `D:\plex\`).
4. As the account that runs Plex, import `Registry\PlexSettings_HKCU.reg`. Import `PlexInstall_HKLM.reg` only if the install path is the same.
5. Start Plex and confirm the server shows up under its original name, already claimed.
6. Video preview and chapter thumbnails are not in the backup. Plex rebuilds them during scheduled maintenance if "Generate video preview thumbnails" and "Generate chapter thumbnails" are enabled. If they don't come back, run "Analyze" on the affected libraries.
