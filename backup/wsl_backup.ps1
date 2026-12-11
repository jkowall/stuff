<#
.SYNOPSIS
    WSL distribution backup with pre-backup cleanup and VHDX compaction

.DESCRIPTION
    For each distro listed in the config:
      1. Purges /tmp (keeps the WSLg /tmp/.X11-unix mount)
      2. Runs fstrim so freed blocks are discarded
      3. Shuts down WSL (asks first if anything is running, unless -Force)
      4. Compacts the VHDX (wsl --manage --compact, falls back to Optimize-VHD)
      5. Exports the stopped distro to tar, compresses with 7-Zip, verifies the archive
      6. Moves the archive to the backup destination and applies retention

    WSL is left stopped. It starts again on next use.

.PARAMETER Force
    Shut down WSL without asking, even if distros are running.

.PARAMETER SkipCompact
    Skip fstrim and VHDX compaction.

.PARAMETER SkipTmpPurge
    Leave /tmp alone.

.NOTES
    Prerequisite: NanaZip (winget install M2Team.NanaZip)
    Config: %USERPROFILE%\Private\Configs\wsl_backup.json

    Restore (to a test name first):
      7z x <Distro>_<timestamp>.7z -oD:\tmp\restore
      wsl --import UbuntuRestoreTest D:\tmp\restoretest D:\tmp\restore\<Distro>_<timestamp>.tar
      wsl -d UbuntuRestoreTest -- ls ~
      wsl --unregister UbuntuRestoreTest
    Replace the real distro: wsl --unregister Ubuntu, then wsl --import Ubuntu D:\wsl\Ubuntu <tar>,
    then wsl --manage Ubuntu --set-default-user <user>.
#>

param(
    [switch]$Force,
    [switch]$SkipCompact,
    [switch]$SkipTmpPurge
)

# Self-elevation logic (Optimize-VHD and compaction need admin). -NoExit keeps the window open to read results.
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Requesting administrator privileges..."
    $ArgList = @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($Key in $PSBoundParameters.Keys) { if ($PSBoundParameters[$Key]) { $ArgList += "-$Key" } }
    Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $ArgList -Verb RunAs
    exit
}

# Load configuration from JSON file
$ConfigPath = Join-Path $env:USERPROFILE "Private\Configs\wsl_backup.json"
if (-not (Test-Path $ConfigPath)) {
    Write-Error "Config file not found: $ConfigPath. Please create it with Distros, BackupDestination, TempWorkingPath, 7ZipPath, and MaxBackups."
    exit 1
}
$ConfigData = Get-Content $ConfigPath -Raw | ConvertFrom-Json

# Configuration
$Distros = @($ConfigData.Distros)
$BackupDestination = $ConfigData.BackupDestination
$TempWorkingPath = $ConfigData.TempWorkingPath
$7ZipPath = $ConfigData.'7ZipPath'
$MaxBackups = if ($ConfigData.MaxBackups) { [int]$ConfigData.MaxBackups } else { 3 }

# wsl.exe writes UTF-16 by default; this makes its output parseable
$env:WSL_UTF8 = "1"

$Timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$CurrentTempDir = Join-Path $TempWorkingPath "WslBackup_Work_$Timestamp"
$LogFile = Join-Path $CurrentTempDir "wsl_backup_log_$Timestamp.txt"
$LockFile = Join-Path $TempWorkingPath "wsl_backup.lock"
$LockAcquired = $false

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $LogEntry = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] $Message"
    Write-Host $LogEntry
    if (Test-Path (Split-Path $LogFile)) {
        Add-Content -Path $LogFile -Value $LogEntry
    }
}

function Get-RunningDistros {
    $Output = wsl.exe --list --running --quiet 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }
    return @($Output | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-VhdxPath {
    param([string]$Distro)
    $Entry = Get-ChildItem "HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss" |
        ForEach-Object { Get-ItemProperty $_.PSPath } |
        Where-Object { $_.DistributionName -eq $Distro }
    if (-not $Entry) { return $null }
    $BasePath = $Entry.BasePath -replace '^\\\\\?\\', ''
    $VhdName = if ($Entry.VhdFileName) { $Entry.VhdFileName } else { "ext4.vhdx" }
    return Join-Path $BasePath $VhdName
}

function Format-GB {
    param([double]$Bytes)
    return "$([math]::Round($Bytes / 1GB, 1)) GB"
}

function Stop-Wsl {
    Write-Log "Shutting down WSL..."
    wsl.exe --shutdown
    $Deadline = (Get-Date).AddSeconds(60)
    while ((Get-RunningDistros).Count -gt 0) {
        if ((Get-Date) -gt $Deadline) { throw "WSL did not shut down within 60 seconds" }
        Start-Sleep -Seconds 2
    }
    Write-Log "  WSL stopped."
}

try {
    New-Item -ItemType Directory -Path $CurrentTempDir -Force | Out-Null

    Write-Log "=== WSL Backup Started ==="
    Write-Log "Distros: $($Distros -join ', ')"
    Write-Log "Backup Destination: $BackupDestination"
    Write-Log "Temporary Working Path: $TempWorkingPath"

    # Prerequisite checks
    if (-not (Test-Path -Path $7ZipPath)) {
        throw "NanaZip/7-Zip not found at: $7ZipPath`nInstall via: winget install M2Team.NanaZip"
    }
    $VhdxPaths = @{}
    foreach ($Distro in $Distros) {
        $Vhdx = Get-VhdxPath -Distro $Distro
        if (-not $Vhdx -or -not (Test-Path $Vhdx)) { throw "Distro '$Distro' not registered or VHDX not found ($Vhdx)" }
        $VhdxPaths[$Distro] = $Vhdx
    }

    # Acquire lock to prevent concurrent runs
    if (Test-Path $LockFile) {
        throw "Another backup is already running (lock file exists: $LockFile). If this is stale, delete it manually."
    }
    New-Item -ItemType File -Path $LockFile -Force | Out-Null
    $LockAcquired = $true
    Write-Log "Lock acquired: $LockFile"

    if (-not (Test-Path -Path $BackupDestination)) {
        New-Item -ItemType Directory -Path $BackupDestination | Out-Null
        Write-Log "Created backup destination: $BackupDestination"
    }

    # Busy check: wsl --shutdown kills every running session
    $Running = Get-RunningDistros
    if ($Running.Count -gt 0 -and -not $Force) {
        Write-Host ""
        Write-Host "Running WSL distros: $($Running -join ', ')" -ForegroundColor Yellow
        Write-Host "This backup will run 'wsl --shutdown', which kills every open WSL session (terminals, editors, agents)." -ForegroundColor Yellow
        $Answer = Read-Host "Continue? [y/N]"
        if ($Answer -notmatch '^(y|yes)$') { throw "Cancelled by user before shutdown." }
    }

    foreach ($Distro in $Distros) {
        $Vhdx = $VhdxPaths[$Distro]
        Write-Log "--- $Distro ---"
        $SizeBefore = (Get-Item $Vhdx).Length
        Write-Log "VHDX: $Vhdx ($(Format-GB $SizeBefore) on disk)"

        # Purge /tmp. /tmp/.X11-unix is the WSLg mount and cannot be removed.
        if (-not $SkipTmpPurge) {
            Write-Log "Purging /tmp..."
            $TmpBefore = (wsl.exe -d $Distro -u root -- du -sxh /tmp 2>$null) -split '\s+' | Select-Object -First 1
            wsl.exe -d $Distro -u root -- find /tmp -mindepth 1 -maxdepth 1 ! -name .X11-unix -exec rm -rf --one-file-system '{}' +
            if ($LASTEXITCODE -ne 0) { Write-Log "  Some /tmp entries could not be removed (exit $LASTEXITCODE)" -Level "WARN" }
            $TmpAfter = (wsl.exe -d $Distro -u root -- du -sxh /tmp 2>$null) -split '\s+' | Select-Object -First 1
            Write-Log "  /tmp: $TmpBefore -> $TmpAfter"
        }

        # Free space check against used size (tar plus archive in temp, archive at destination)
        $UsedBytes = [int64]((wsl.exe -d $Distro -u root -- df -B1 --output=used / | Select-Object -Last 1).Trim())
        Write-Log "Filesystem used: $(Format-GB $UsedBytes)"
        $TempFree = (Get-Item $TempWorkingPath).PSDrive.Free
        $DestFree = (Get-Item $BackupDestination).PSDrive.Free
        if ($TempFree -lt ($UsedBytes * 1.5)) { throw "Not enough space in $TempWorkingPath ($(Format-GB $TempFree) free, need about $(Format-GB ($UsedBytes * 1.5)))" }
        if ($DestFree -lt $UsedBytes) { throw "Not enough space in $BackupDestination ($(Format-GB $DestFree) free, need up to $(Format-GB $UsedBytes))" }

        if (-not $SkipCompact) {
            Write-Log "Trimming free blocks (fstrim)..."
            $TrimOutput = wsl.exe -d $Distro -u root -- fstrim -v / 2>&1
            if ($LASTEXITCODE -ne 0) { Write-Log "  fstrim failed: $TrimOutput" -Level "WARN" }
            else { Write-Log "  $TrimOutput" }
        }

        Stop-Wsl

        if (-not $SkipCompact) {
            Write-Log "Compacting VHDX..."
            $CompactOutput = wsl.exe --manage $Distro --compact 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-Log "  wsl --manage --compact failed (exit $LASTEXITCODE): $CompactOutput" -Level "WARN"
                Write-Log "  Falling back to Optimize-VHD..."
                Stop-Wsl
                Optimize-VHD -Path $Vhdx -Mode Full -ErrorAction Stop
            }
            $SizeAfter = (Get-Item $Vhdx).Length
            Write-Log "  VHDX: $(Format-GB $SizeBefore) -> $(Format-GB $SizeAfter) (reclaimed $(Format-GB ($SizeBefore - $SizeAfter)))"
        }

        # Export the stopped distro
        $TarPath = Join-Path $CurrentTempDir "${Distro}_$Timestamp.tar"
        Write-Log "Exporting $Distro to $TarPath..."
        wsl.exe --export $Distro $TarPath --format tar
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $TarPath)) { throw "wsl --export failed (exit $LASTEXITCODE)" }
        Write-Log "  Export complete: $(Format-GB (Get-Item $TarPath).Length)"
        Stop-Wsl

        # Compress and verify
        $ArchivePath = Join-Path $CurrentTempDir "${Distro}_$Timestamp.7z"
        Write-Log "Compressing to $ArchivePath..."
        & $7ZipPath a -t7z -mx=5 -mmt=on -bsp1 $ArchivePath $TarPath
        if ($LASTEXITCODE -ne 0) { throw "7-Zip compression failed with exit code $LASTEXITCODE" }
        Write-Log "  Compression complete: $(Format-GB (Get-Item $ArchivePath).Length)"

        Write-Log "Verifying archive integrity..."
        $TestOutput = & $7ZipPath t $ArchivePath 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Log "7-Zip test output:`n$($TestOutput | Out-String)" -Level "ERROR"
            throw "7-Zip archive integrity check failed"
        }
        Write-Log "  Archive integrity verified."
        Remove-Item -Path $TarPath -Force

        # Move to final destination
        $FinalArchivePath = Join-Path $BackupDestination "${Distro}_$Timestamp.7z"
        Move-Item -Path $ArchivePath -Destination $FinalArchivePath -Force
        Write-Log "  Archive moved to $FinalArchivePath"

        # Retention per distro
        Write-Log "Applying retention policy (keeping $MaxBackups)..."
        Get-ChildItem -Path $BackupDestination -Filter "${Distro}_*.7z" | Sort-Object LastWriteTime -Descending | Select-Object -Skip $MaxBackups |
            ForEach-Object { Remove-Item $_.FullName -Force; Write-Log "  Deleted old backup: $($_.Name)" }
    }

    Write-Log "WSL backup completed successfully!"
}
catch {
    Write-Log "BACKUP FAILED: $_" -Level "ERROR"
    Write-Log "Stack trace: $($_.ScriptStackTrace)" -Level "ERROR"
    throw
}
finally {
    # Keep the log next to the backups, then clean up temp
    if (Test-Path $LogFile) {
        if (Test-Path $BackupDestination) {
            $FinalLogPath = Join-Path $BackupDestination "wsl_backup_log_$Timestamp.txt"
            Move-Item -Path $LogFile -Destination $FinalLogPath -Force
            $LogFile = $FinalLogPath
            Get-ChildItem -Path $BackupDestination -Filter "wsl_backup_log_*.txt" | Sort-Object LastWriteTime -Descending | Select-Object -Skip $MaxBackups |
                ForEach-Object { Remove-Item $_.FullName -Force }
        }
    }
    if (Test-Path $CurrentTempDir) {
        Remove-Item -Path $CurrentTempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($LockAcquired -and (Test-Path $LockFile)) {
        Remove-Item $LockFile -ErrorAction SilentlyContinue
        Write-Log "Lock released."
    }
    Write-Log "Backup script finished. Log: $LogFile"
}
