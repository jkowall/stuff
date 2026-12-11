# Backup Scripts

This directory contains the backup tooling for Plex and SABnzbd data.

## Scripts

| Script | Purpose |
|--------|---------|
| `plex_backup.ps1` | Plex backup workflow that stops services and archives data |
| `sabnzbd_backup.ps1` | SABnzbd `sabnzbd.ini` and `admin\` backup to a verified, timestamped zip; SABnzbd keeps running |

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

## Config Files

`plex_backup.ps1` expects a config file in your private config repo:

- `C:\Users\<you>\Private\Configs\plex_backup.json`

`audit`-style dry runs are not applicable here; review the script directly before running it.
