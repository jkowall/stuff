<#
.SYNOPSIS
    SABnzbd configuration backup script

.DESCRIPTION
    Backs up sabnzbd.ini and the admin folder (history, queue, totals, RSS state)
    to a timestamped zip archive, verifies it, and prunes old archives.
    Logs are excluded. SABnzbd keeps running; no admin rights needed.

    The archive contains news-server passwords and the API key in plain text.
    Keep it on local or encrypted storage.

.PARAMETER SourcePath
    SABnzbd data folder. Default: %LOCALAPPDATA%\sabnzbd

.PARAMETER Destination
    Folder for backup archives and the run log. Default: E:\jonah\bak
    Retention only touches sabnzbd_backup_<yyyyMMdd_HHmmss>.zip, so a shared folder is safe.

.PARAMETER Keep
    Number of newest sabnzbd_backup_*.zip archives to keep. Default: 10

.NOTES
    Restore: quit SABnzbd, extract the archive over %LOCALAPPDATA%\sabnzbd, start SABnzbd.
#>
param(
    [string]$SourcePath = (Join-Path $env:LOCALAPPDATA "sabnzbd"),
    [string]$Destination = "E:\jonah\bak",
    [ValidateRange(1, 1000)][int]$Keep = 10
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

$Timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$ArchiveName = "sabnzbd_backup_$Timestamp.zip"
$StagingDir = Join-Path $env:TEMP "SabnzbdBackup_Work_$Timestamp"
$LogFile = Join-Path $Destination "sabnzbd_backup.log"

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $LogEntry = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] $Message"
    Write-Host $LogEntry
    if (Test-Path $Destination) {
        Add-Content -Path $LogFile -Value $LogEntry
    }
}

$ExitCode = 0
try {
    if (!(Test-Path -Path $Destination)) {
        New-Item -ItemType Directory -Path $Destination | Out-Null
    }

    Write-Log "=== SABnzbd Backup Started ==="
    Write-Log "Source: $SourcePath"
    Write-Log "Destination: $Destination"

    $IniPath = Join-Path $SourcePath "sabnzbd.ini"
    $AdminPath = Join-Path $SourcePath "admin"
    if (!(Test-Path -Path $IniPath)) { throw "sabnzbd.ini not found: $IniPath" }
    if (!(Test-Path -Path $AdminPath)) { throw "admin folder not found: $AdminPath" }

    # Stage a copy first so the archive is built from files SABnzbd is not writing to
    New-Item -ItemType Directory -Path $StagingDir | Out-Null
    Copy-Item -Path $IniPath -Destination $StagingDir
    Copy-Item -Path $AdminPath -Destination $StagingDir -Recurse
    $StagedFiles = @(Get-ChildItem -Path $StagingDir -Recurse -File)
    $StagedBytes = ($StagedFiles | Measure-Object -Property Length -Sum).Sum
    Write-Log "Staged $($StagedFiles.Count) files ($([math]::Round($StagedBytes/1KB, 1)) KB)"

    # Write to a .partial name, then rename, so retention never sees a half-written archive
    $FinalArchive = Join-Path $Destination $ArchiveName
    $PartialArchive = "$FinalArchive.partial"
    # Entries are added one by one with "/" separators; Windows PowerShell 5.1's
    # CreateFromDirectory writes "\" separators that break extraction on Linux/macOS
    $Zip = [System.IO.Compression.ZipFile]::Open($PartialArchive, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($File in $StagedFiles) {
            $EntryName = $File.FullName.Substring($StagingDir.Length + 1).Replace('\', '/')
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Zip, $File.FullName, $EntryName, [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
        }
    }
    finally {
        $Zip.Dispose()
    }

    # Verify archive contents
    $Zip = [System.IO.Compression.ZipFile]::OpenRead($PartialArchive)
    try {
        $Entries = @($Zip.Entries | ForEach-Object FullName)
    }
    finally {
        $Zip.Dispose()
    }
    foreach ($Required in @("sabnzbd.ini", "admin/history1.db")) {
        if ($Entries -notcontains $Required) { throw "Archive verification failed: missing $Required" }
    }
    if ($Entries.Count -ne $StagedFiles.Count) {
        throw "Archive verification failed: $($Entries.Count) entries, expected $($StagedFiles.Count)"
    }
    Move-Item -Path $PartialArchive -Destination $FinalArchive
    Write-Log "Archive verified: $ArchiveName ($([math]::Round((Get-Item $FinalArchive).Length/1KB, 1)) KB, $($Entries.Count) files)"

    # Retention: only touches this script's own timestamped archives
    $OldBackups = Get-ChildItem -Path $Destination -Filter "sabnzbd_backup_*.zip" |
        Where-Object { $_.Name -match '^sabnzbd_backup_\d{8}_\d{6}\.zip$' } |
        Sort-Object Name -Descending |
        Select-Object -Skip $Keep
    $OldBackups | ForEach-Object { Remove-Item $_.FullName -Force; Write-Log "Deleted old backup: $($_.Name)" }

    Write-Log "SABnzbd backup completed successfully"
}
catch {
    Write-Log "BACKUP FAILED: $_" -Level "ERROR"
    if ($PartialArchive -and (Test-Path $PartialArchive)) { Remove-Item $PartialArchive -Force -ErrorAction SilentlyContinue }
    $ExitCode = 1
}
finally {
    if (Test-Path $StagingDir) { Remove-Item -Path $StagingDir -Recurse -Force -ErrorAction SilentlyContinue }
}
exit $ExitCode
