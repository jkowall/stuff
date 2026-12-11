<#
.SYNOPSIS
    Plex Media Server Backup Script

.DESCRIPTION
    Backs up Plex data and registry settings to a zstd-compressed .7z archive.

    Flow: preflight checks (config, tools, active sessions, free space) -> stop Plex ->
    robocopy data to a fast temp dir -> export registry -> start compression ->
    restart Plex -> verify archive -> copy to destination as .partial -> verify again ->
    rename -> apply retention.

    Excluded (regenerable or junk): Cache, Crash Reports, Updates, Logs, Diagnostics,
    Codecs, Drivers, Plug-in Support\Caches, video preview thumbnails (Indexes),
    chapter thumbnails (Thumbnails), Plex's own rolling DB copies (*.db-YYYY-MM-DD).

    Use -DryRun to run the preflight checks and see what would be copied without
    stopping Plex or writing anything.

.NOTES
    Prerequisite: NanaZip (winget install M2Team.NanaZip). The archive uses zstd, so
    restoring needs NanaZip or 7-Zip-zstd; stock 7-Zip cannot extract it.
    Config: %USERPROFILE%\Private\Configs\plex_backup.json
    Compatible with Windows PowerShell 5.1 and PowerShell 7.
#>
param(
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# Self-elevation (not needed for a dry run)
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $DryRun -and -not $IsAdmin) {
    Write-Host "Requesting administrator privileges..."
    $HostExe = (Get-Process -Id $PID).Path
    $ElevArgs = "-NoExit -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    Start-Process -FilePath $HostExe -ArgumentList $ElevArgs -Verb RunAs
    exit
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
$ConfigPath = Join-Path $env:USERPROFILE "Private\Configs\plex_backup.json"
if (-not (Test-Path $ConfigPath)) {
    Write-Error "Config file not found: $ConfigPath. Please create it with PlexDataPath, BackupDestination, TempWorkingPath, and 7ZipPath."
    exit 1
}
$ConfigData = Get-Content $ConfigPath -Raw | ConvertFrom-Json

$PlexDataPath      = $ConfigData.PlexDataPath
$BackupDestination = $ConfigData.BackupDestination
$TempWorkingPath   = $ConfigData.TempWorkingPath
$7ZipPath          = $ConfigData.'7ZipPath'

$PmsRoot          = Join-Path $PlexDataPath "Plex Media Server"
$RegKeyUser       = "HKCU\SOFTWARE\Plex, Inc.\Plex Media Server"   # identity, token, all prefs
$RegKeyMachine    = "HKLM\SOFTWARE\Plex, Inc.\Plex Media Server"   # InstallFolder only
$PlexServiceNames = @("PlexService", "PlexUpdateService")         # stop order; restart uses the same order
$PlexProcessNames = @(
    "Plex Media Server", "Plex Media Scanner", "Plex Transcoder", "PlexScriptHost",
    "Plex Tuner Service", "Plex DLNA Server", "Plex Relay", "Plex Commercial Skipper",
    "Plex Media Fingerprinter"
)
# Top-level folders under "Plex Media Server" (excluded by full path)
$ExcludeTopDirs   = @("Cache", "Crash Reports", "Updates", "Logs", "Diagnostics", "Codecs", "Drivers", "Plug-in Support\Caches")
# Folder names excluded at any depth: video preview thumbnails and chapter thumbnails
$ExcludeDirNames  = @("Indexes", "Thumbnails")
# Plex's own rolling DB copies (e.g. com.plexapp.plugins.library.db-2026-12-09) and temp files
$ExcludeFiles     = @("*.db-20??-??-??", "*.tmp*")
$CompressionArgs  = @("-t7z", "-m0=zstd", "-mx=3", "-mmt=on")
$MaxBackups       = 2
$LegacyBackupDir  = Join-Path $BackupDestination "plex"            # old location, removed after first good backup unless it holds KEEP.txt
$PlexApi          = "http://127.0.0.1:32400"

$Timestamp      = Get-Date -Format "yyyyMMdd_HHmmss"
$BackupBaseName = "PlexBackup_$Timestamp"
$CurrentTempDir = Join-Path $TempWorkingPath "PlexBackup_Work_$Timestamp"
$LockFile       = Join-Path $TempWorkingPath "plex_backup.lock"

# State tracked for the finally block
$StoppedServices   = New-Object System.Collections.Generic.List[string]
$ServicesRestarted = $false
$LockAcquired      = $false
$Outcome           = "Running"    # Running | Success | Aborted | Failed | DryRun
$DowntimeTimer     = $null

# ---------------------------------------------------------------------------
# Logging: entries are buffered until a log file exists, so nothing is lost
# ---------------------------------------------------------------------------
$script:LogFile   = $null
$script:LogBuffer = New-Object System.Collections.Generic.List[string]

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $Entry = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] $Message"
    switch ($Level) {
        "ERROR" { Write-Host $Entry -ForegroundColor Red }
        "WARN"  { Write-Host $Entry -ForegroundColor Yellow }
        default { Write-Host $Entry }
    }
    if ($script:LogFile) {
        try { Add-Content -Path $script:LogFile -Value $Entry -ErrorAction Stop } catch { $script:LogBuffer.Add($Entry) }
    } else {
        $script:LogBuffer.Add($Entry)
    }
}

function Set-LogFile {
    param([string]$Path)
    $script:LogFile = $Path
    if ($script:LogBuffer.Count -gt 0) {
        Add-Content -Path $Path -Value $script:LogBuffer.ToArray()
        $script:LogBuffer.Clear()
    }
}

function Format-Size { param([double]$Bytes) "{0:N1} GB" -f ($Bytes / 1GB) }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Invoke-Native {
    # Runs a native exe without letting stderr output trip $ErrorActionPreference = 'Stop' (PS 5.1)
    param([string]$FilePath, [string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    $out = & $FilePath @Arguments 2>&1 | ForEach-Object { "$_" }
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($out) }
}

function Get-RobocopyArgs {
    param([string]$Destination)
    $a = @($PlexDataPath, $Destination, "/E", "/XJ", "/R:1", "/W:1", "/NDL", "/NFL", "/NJH", "/NP", "/BYTES", "/MT:16")
    $a += "/XD"
    $a += ($ExcludeTopDirs | ForEach-Object { Join-Path $PmsRoot $_ })
    $a += $ExcludeDirNames
    $a += "/XF"
    $a += $ExcludeFiles
    return $a
}

function Get-RobocopySummary {
    # Parses the job summary (requires /BYTES). Returns total files and bytes.
    param([string[]]$Output)
    $result = @{ Files = 0; Bytes = [int64]0 }
    foreach ($line in $Output) {
        if ($line -match '^\s*Files\s*:\s*(\d+)') { $result.Files = [int64]$Matches[1] }
        if ($line -match '^\s*Bytes\s*:\s*(\d+)') { $result.Bytes = [int64]$Matches[1] }
    }
    return $result
}

function Get-FreeBytes {
    param([string]$Path)
    # Works even if the folder does not exist yet (dry run before first use)
    $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Path))
    return (New-Object System.IO.DriveInfo($root)).AvailableFreeSpace
}

function Get-PlexToken {
    try { return (Get-ItemProperty "HKCU:\SOFTWARE\Plex, Inc.\Plex Media Server" -ErrorAction Stop).PlexOnlineToken } catch { return $null }
}

function Get-ActivePlexSessions {
    # Returns a list of "user: title (player)" strings, or $null if the API could not be queried.
    $token = Get-PlexToken
    if (-not $token) { return $null }
    try {
        $r = Invoke-RestMethod -Uri "$PlexApi/status/sessions" -Headers @{ 'X-Plex-Token' = $token; 'Accept' = 'application/xml' } -TimeoutSec 5 -UseBasicParsing
    } catch {
        return $null
    }
    $list = New-Object System.Collections.Generic.List[string]
    $mc = $r.MediaContainer
    foreach ($kind in @("Video", "Track", "Photo")) {
        foreach ($item in @($mc.$kind)) {
            if (-not $item) { continue }
            $title = $item.title
            if ($item.grandparentTitle) { $title = "$($item.grandparentTitle) - $title" }
            $list.Add(("{0}: {1} ({2})" -f $item.User.title, $title, $item.Player.title))
        }
    }
    return , $list
}

function Test-PlexResponding {
    param([int]$TimeoutSeconds = 90)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            Invoke-RestMethod -Uri "$PlexApi/identity" -TimeoutSec 5 -UseBasicParsing | Out-Null
            return $true
        } catch {
            Start-Sleep -Seconds 3
        }
    }
    return $false
}

function Test-Archive {
    param([string]$Path)
    $r = Invoke-Native $7ZipPath @("t", "-t7z", $Path)
    if ($r.ExitCode -ne 0) {
        Write-Log "7-Zip test output:`n$($r.Output | Out-String)" -Level "ERROR"
        return $false
    }
    return $true
}

function Start-PlexServices {
    param([string]$Context)
    foreach ($SvcName in $StoppedServices) {
        Write-Log "  Starting $SvcName ($Context)..."
        try {
            Start-Service -Name $SvcName -ErrorAction Stop
            (Get-Service -Name $SvcName).WaitForStatus('Running', '00:00:30')
            Write-Log "  $SvcName running."
        } catch {
            Write-Log "  FAILED to start $SvcName : $_  -- start it manually!" -Level "ERROR"
        }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
try {
    Write-Log "=== Plex Media Server Backup Started$(if ($DryRun) { ' (DRY RUN)' }) ==="
    Write-Log "Timestamp: $Timestamp"
    Write-Log "Plex data: $PlexDataPath"
    Write-Log "Backup destination: $BackupDestination"
    Write-Log "Temporary working path: $TempWorkingPath"

    # --- Prerequisites ------------------------------------------------------
    if (-not (Test-Path -LiteralPath $PmsRoot)) { throw "Plex data folder not found: $PmsRoot" }
    if (-not (Test-Path -LiteralPath $7ZipPath)) { throw "NanaZip/7-Zip not found at: $7ZipPath`nInstall via: winget install M2Team.NanaZip" }
    if (-not (Test-Path "HKCU:\SOFTWARE\Plex, Inc.\Plex Media Server")) { throw "Plex registry settings not found in HKCU. Is this the account Plex runs as?" }

    # HKCU must belong to the account Plex runs under, or the export captures the wrong settings
    $PlexSvc = Get-CimInstance Win32_Service -Filter "Name='PlexService'" -ErrorAction SilentlyContinue
    if ($PlexSvc -and $PlexSvc.StartName) {
        $SvcUser = ($PlexSvc.StartName -split '\\')[-1]
        if ($SvcUser -ne $env:USERNAME) {
            throw "PlexService runs as '$($PlexSvc.StartName)' but this script runs as '$env:USERNAME'. HKCU would hold the wrong settings."
        }
    }

    foreach ($p in @($TempWorkingPath, $BackupDestination)) {
        if (-not (Test-Path -LiteralPath $p)) {
            if ($DryRun) { Write-Log "Would create: $p" }
            else { New-Item -ItemType Directory -Path $p | Out-Null; Write-Log "Created: $p" }
        }
    }

    # --- Lock ---------------------------------------------------------------
    if (-not $DryRun) {
        if (Test-Path $LockFile) {
            $LockPid = (Get-Content $LockFile -ErrorAction SilentlyContinue | Select-Object -First 1)
            $LockProc = $null
            if ($LockPid -match '^\d+$') { $LockProc = Get-Process -Id ([int]$LockPid) -ErrorAction SilentlyContinue }
            if ($LockProc -and $LockProc.ProcessName -match '^(powershell|pwsh)$') {
                throw "Another backup is already running (PID $LockPid, lock: $LockFile)."
            }
            Write-Log "Removing stale lock (PID '$LockPid' is not running)." -Level "WARN"
        }
        Set-Content -Path $LockFile -Value $PID
        $LockAcquired = $true
        Write-Log "Lock acquired (PID $PID)."

        New-Item -ItemType Directory -Path $CurrentTempDir | Out-Null
        Set-LogFile (Join-Path $CurrentTempDir "$BackupBaseName.log")
        Write-Log "Created temporary working directory: $CurrentTempDir"
    }

    # --- Active sessions ----------------------------------------------------
    $Sessions = Get-ActivePlexSessions
    $Watching = @()
    if ($null -eq $Sessions) {
        Write-Log "Could not query Plex sessions API; falling back to process check." -Level "WARN"
        if (Get-Process -Name "Plex Transcoder" -ErrorAction SilentlyContinue) { $Watching = @("A transcode is running (user unknown)") }
    } else {
        $Watching = @($Sessions)
    }
    if ($Watching.Count -gt 0) {
        Write-Log "Active Plex playback:" -Level "WARN"
        $Watching | ForEach-Object { Write-Log "  $_" -Level "WARN" }
        if (-not $DryRun) {
            $answer = Read-Host "Stopping Plex will interrupt this playback. Stop Plex anyway? [y/N]"
            if ($answer -notmatch '^(y|yes)$') {
                Write-Log "Backup cancelled by user; Plex was not touched."
                $Outcome = "Aborted"
                return
            }
            Write-Log "User chose to continue despite active playback."
        }
    } else {
        Write-Log "No active Plex playback."
    }

    # --- Size and free-space preflight --------------------------------------
    Write-Log "Measuring what will be copied (robocopy /L)..."
    $ListDest = Join-Path $TempWorkingPath "PlexBackup_ListOnly_$Timestamp"
    $List = Invoke-Native "robocopy.exe" (@(Get-RobocopyArgs -Destination $ListDest) + "/L")
    if ($List.ExitCode -ge 8) { throw "robocopy /L failed with exit code $($List.ExitCode)`n$($List.Output | Out-String)" }
    $Plan = Get-RobocopySummary -Output $List.Output
    Write-Log "  Will copy $($Plan.Files) files, $(Format-Size $Plan.Bytes)."
    Write-Log "  Excluding top-level: $($ExcludeTopDirs -join ', ')"
    Write-Log "  Excluding at any depth: $($ExcludeDirNames -join ', ')"
    Write-Log "  Excluding files: $($ExcludeFiles -join ', ')"

    $TempFree = Get-FreeBytes $TempWorkingPath
    $TempNeed = [int64]($Plan.Bytes * 1.6)
    Write-Log "  Temp free: $(Format-Size $TempFree), need ~$(Format-Size $TempNeed)."
    if ($TempFree -lt $TempNeed) { throw "Not enough free space on temp drive." }
    $DestFree = Get-FreeBytes $BackupDestination
    Write-Log "  Destination free: $(Format-Size $DestFree), need up to $(Format-Size $Plan.Bytes)."
    if ($DestFree -lt $Plan.Bytes) { throw "Not enough free space on backup destination." }

    if ($DryRun) {
        $Existing = @(Get-ChildItem -LiteralPath $BackupDestination -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^PlexBackup_\d{8}_\d{6}\.7z$' })
        Write-Log "Existing archives in destination: $($Existing.Count) (keeping $MaxBackups after a real run)."
        if ((Test-Path -LiteralPath $LegacyBackupDir) -and -not (Test-Path -LiteralPath (Join-Path $LegacyBackupDir "KEEP.txt"))) { Write-Log "Legacy folder $LegacyBackupDir would be removed after a successful backup." }
        Write-Log "Dry run complete. Plex was not touched."
        $Outcome = "DryRun"
        return
    }

    # --- Stop Plex ----------------------------------------------------------
    Write-Log "Stopping Plex services..."
    $DowntimeTimer = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($SvcName in $PlexServiceNames) {
        $Service = Get-Service -Name $SvcName -ErrorAction SilentlyContinue
        if ($Service -and $Service.Status -eq 'Running') {
            Write-Log "  Stopping service: $SvcName..."
            $StoppedServices.Add($SvcName)
            Stop-Service -Name $SvcName -Force
            $Service.WaitForStatus('Stopped', '00:01:00')
            Write-Log "  $SvcName stopped."
        }
    }

    # Give PMS time to exit cleanly (it checkpoints its SQLite WAL on shutdown) before forcing
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Process -Name "Plex Media Server" -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
    }
    $Leftover = @(Get-Process -Name $PlexProcessNames -ErrorAction SilentlyContinue)
    if ($Leftover.Count -gt 0) {
        Write-Log "  Force-stopping $($Leftover.Count) remaining Plex processes: $((($Leftover | Select-Object -ExpandProperty ProcessName -Unique) -join ', '))" -Level "WARN"
        $Leftover | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    if (Get-Process -Name $PlexProcessNames -ErrorAction SilentlyContinue) {
        throw "Plex processes are still running after force-stop; refusing to copy a live database."
    }
    Write-Log "  All Plex processes stopped."

    # --- Copy data ----------------------------------------------------------
    Write-Log "Copying Plex data to temp via robocopy..."
    $WorkingDataDir = Join-Path $CurrentTempDir "PlexData"
    $Copy = Invoke-Native "robocopy.exe" (Get-RobocopyArgs -Destination $WorkingDataDir)
    $RobocopyExit = $Copy.ExitCode
    # Robocopy exit codes 0-7 are success (bitmask), 8+ are failures
    if ($RobocopyExit -ge 8) {
        Write-Log "robocopy output:`n$($Copy.Output | Out-String)" -Level "ERROR"
        throw "Robocopy failed with exit code $RobocopyExit"
    }
    $Copied = Get-RobocopySummary -Output $Copy.Output
    Write-Log "  Copied $($Copied.Files) files, $(Format-Size $Copied.Bytes) (robocopy exit $RobocopyExit)."

    # --- Registry -----------------------------------------------------------
    Write-Log "Exporting registry..."
    $RegDir = Join-Path $CurrentTempDir "Registry"
    New-Item -ItemType Directory -Path $RegDir | Out-Null
    $RegUserFile = Join-Path $RegDir "PlexSettings_HKCU.reg"
    $Reg = Invoke-Native "reg.exe" @("export", $RegKeyUser, $RegUserFile, "/y")
    if ($Reg.ExitCode -ne 0) { throw "HKCU registry export failed: $($Reg.Output -join ' ')" }
    if (-not (Select-String -Path $RegUserFile -Pattern 'MachineIdentifier' -Quiet)) { throw "HKCU export is missing MachineIdentifier; refusing to continue." }
    Write-Log "  HKCU settings exported (contains PlexOnlineToken; treat the archive as sensitive)."
    $RegMachineFile = Join-Path $RegDir "PlexInstall_HKLM.reg"
    $Reg = Invoke-Native "reg.exe" @("export", $RegKeyMachine, $RegMachineFile, "/y")
    if ($Reg.ExitCode -eq 0) { Write-Log "  HKLM install key exported." }
    else { Write-Log "  HKLM export skipped: $($Reg.Output -join ' ')" -Level "WARN" }

    # --- Compress (background) and restart Plex -----------------------------
    Write-Log "Compressing (zstd level 3) in background..."
    $DataArchive = Join-Path $CurrentTempDir "$BackupBaseName.7z"
    $job = Start-Job -ScriptBlock {
        param($7z, $archive, $compArgs, $data, $reg)
        $output = & $7z a @compArgs $archive $data $reg 2>&1
        return @{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
    } -ArgumentList $7ZipPath, $DataArchive, $CompressionArgs, $WorkingDataDir, $RegDir

    Write-Log "Restarting Plex services..."
    Start-PlexServices -Context "early restart"
    $ServicesRestarted = $true
    $DowntimeTimer.Stop()
    Write-Log "  Plex downtime: $($DowntimeTimer.Elapsed.ToString('mm\:ss'))"
    if (Test-PlexResponding -TimeoutSeconds 90) { Write-Log "  Plex is responding on $PlexApi." }
    else { Write-Log "  Plex is not responding on $PlexApi after 90s; check it manually." -Level "WARN" }

    $lastReport = Get-Date
    while ($job.State -eq 'Running') {
        Start-Sleep -Seconds 2
        if (((Get-Date) - $lastReport).TotalSeconds -ge 15 -and (Test-Path -LiteralPath $DataArchive)) {
            $sz = (Get-Item -LiteralPath $DataArchive).Length
            Write-Host "  [Compress] $(Format-Size $sz) written"
            $lastReport = Get-Date
        }
    }
    $jobResult = Receive-Job -Job $job
    Remove-Job -Job $job -Force
    if (-not $jobResult -or $jobResult.ExitCode -ne 0) {
        if ($jobResult) { Write-Log "7-Zip output:`n$($jobResult.Output)" -Level "ERROR" }
        throw "7-Zip compression failed (exit code $(if ($jobResult) { $jobResult.ExitCode } else { 'unknown' }))"
    }
    if (-not (Test-Path -LiteralPath $DataArchive)) { throw "7-Zip reported success but the archive was not created." }
    $ArchiveSize = (Get-Item -LiteralPath $DataArchive).Length
    Write-Log "Compression complete: $(Format-Size $ArchiveSize) (from $(Format-Size $Copied.Bytes))."

    Write-Log "Verifying archive in temp..."
    if (-not (Test-Archive $DataArchive)) { throw "Archive integrity check failed in temp." }
    Write-Log "  Archive OK."

    # --- Copy to destination, verify, then rename ---------------------------
    $FinalArchivePath = Join-Path $BackupDestination "$BackupBaseName.7z"
    $PartialPath = "$FinalArchivePath.partial"
    Write-Log "Copying archive to $BackupDestination..."
    Copy-Item -LiteralPath $DataArchive -Destination $PartialPath -Force
    Write-Log "Verifying archive at destination..."
    if (-not (Test-Archive $PartialPath)) { throw "Archive integrity check failed at destination." }
    Rename-Item -LiteralPath $PartialPath -NewName (Split-Path $FinalArchivePath -Leaf)
    Write-Log "  Saved $FinalArchivePath"

    # Move the log next to the archive and keep logging there
    $FinalLogPath = Join-Path $BackupDestination "$BackupBaseName.log"
    Move-Item -LiteralPath $script:LogFile -Destination $FinalLogPath -Force
    $script:LogFile = $FinalLogPath
    $Outcome = "Success"

    # --- Retention ----------------------------------------------------------
    Write-Log "Applying retention (keeping $MaxBackups archives)..."
    $Archives = @(Get-ChildItem -LiteralPath $BackupDestination -File | Where-Object { $_.Name -match '^PlexBackup_\d{8}_\d{6}\.7z$' } | Sort-Object Name -Descending)
    $Keep = @($Archives | Select-Object -First $MaxBackups)
    $KeepStamps = $Keep | ForEach-Object { $_.BaseName }
    foreach ($old in ($Archives | Select-Object -Skip $MaxBackups)) {
        Remove-Item -LiteralPath $old.FullName -Force
        Write-Log "  Deleted old archive: $($old.Name)"
    }
    Get-ChildItem -LiteralPath $BackupDestination -File | Where-Object { $_.Name -match '^PlexBackup_\d{8}_\d{6}\.log$' -and ($KeepStamps -notcontains $_.BaseName) } | ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Force
        Write-Log "  Deleted old log: $($_.Name)"
    }
    Get-ChildItem -LiteralPath $BackupDestination -File | Where-Object {
        ($_.Name -match '^PlexBackup_\d{8}_\d{6}_FAILED\.log$' -and $_.LastWriteTime -lt (Get-Date).AddDays(-30)) -or
        ($_.Name -match '^PlexBackup_\d{8}_\d{6}\.7z\.partial$' -and $_.FullName -ne $PartialPath)
    } | ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Force
        Write-Log "  Deleted stale file: $($_.Name)"
    }

    # --- Legacy folder ------------------------------------------------------
    if (Test-Path -LiteralPath (Join-Path $LegacyBackupDir "KEEP.txt")) {
        Write-Log "  Legacy folder $LegacyBackupDir is marked KEEP.txt; leaving it."
    } elseif (Test-Path -LiteralPath $LegacyBackupDir) {
        $LegacyItems = @(Get-ChildItem -LiteralPath $LegacyBackupDir -Force)
        $Unexpected = @($LegacyItems | Where-Object { $_.PSIsContainer -or ($_.Name -notmatch '^PlexBackup_\d{8}_\d{6}\.7z$' -and $_.Name -notmatch '^backup_log_\d{8}_\d{6}\.txt$') })
        if ($Unexpected.Count -gt 0) {
            Write-Log "  Not removing legacy folder $LegacyBackupDir; it contains unexpected items: $(($Unexpected | Select-Object -ExpandProperty Name) -join ', ')" -Level "WARN"
        } else {
            Remove-Item -LiteralPath $LegacyBackupDir -Recurse -Force
            Write-Log "  Removed legacy folder $LegacyBackupDir ($($LegacyItems.Count) files)."
        }
    }

    Write-Log "Plex backup completed successfully."
}
catch {
    $Outcome = "Failed"
    Write-Log "BACKUP FAILED: $_" -Level "ERROR"
    Write-Log "Stack trace: $($_.ScriptStackTrace)" -Level "ERROR"
}
finally {
    if (-not $ServicesRestarted -and $StoppedServices.Count -gt 0) {
        Write-Log "Restarting Plex services in cleanup..." -Level "WARN"
        Start-PlexServices -Context "cleanup"
        if ($DowntimeTimer) { $DowntimeTimer.Stop(); Write-Log "  Plex downtime: $($DowntimeTimer.Elapsed.ToString('mm\:ss'))" }
    }

    # Clean up any background job left by a failure mid-compression
    Get-Job -ErrorAction SilentlyContinue | Remove-Job -Force -ErrorAction SilentlyContinue

    # Keep the log of a failed run next to the archives
    if ($Outcome -eq "Failed" -and (Test-Path -LiteralPath $BackupDestination)) {
        $FailedLog = Join-Path $BackupDestination "$($BackupBaseName)_FAILED.log"
        try {
            if ($script:LogFile -and (Test-Path -LiteralPath $script:LogFile)) {
                Copy-Item -LiteralPath $script:LogFile -Destination $FailedLog -Force
            } else {
                Set-Content -Path $FailedLog -Value $script:LogBuffer.ToArray()
            }
            $script:LogFile = $FailedLog
            Write-Host "Failure log saved to $FailedLog" -ForegroundColor Yellow
        } catch {
            Write-Host "Could not save failure log: $_" -ForegroundColor Red
        }
    }

    if ($LockAcquired -and (Test-Path -LiteralPath $CurrentTempDir)) {
        if ($script:LogFile -and $script:LogFile.StartsWith($CurrentTempDir)) { $script:LogFile = $null }
        Remove-Item -LiteralPath $CurrentTempDir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $CurrentTempDir) { Write-Log "Could not fully remove temp dir $CurrentTempDir" -Level "WARN" }
        else { Write-Log "Temp working directory removed." }
    }

    if ($LockAcquired) {
        Remove-Item -LiteralPath $LockFile -ErrorAction SilentlyContinue
        Write-Log "Lock released."
    }

    Write-Log "Backup script finished: $Outcome"
}

if ($Outcome -eq "Failed") { exit 1 }
