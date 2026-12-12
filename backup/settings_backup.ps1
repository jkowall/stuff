<#
.SYNOPSIS
    Small-settings backup, diff, and restore

.DESCRIPTION
    Copies the settings files listed in a JSON manifest (Windows Terminal, PowerShell
    profiles, git, ssh config, ...) into a snapshot folder in the Private repo, where
    git keeps the history. Diff compares live files with the snapshot. Restore copies
    the snapshot back, saving each live file it replaces as <file>.pre-restore-<timestamp>.
    No admin rights needed. Nothing is committed: review with git and commit yourself.

.PARAMETER Action
    Backup (default), Diff, or Restore.

.PARAMETER ConfigPath
    Manifest path. Default: ~\Private\Configs\settings_backup.json

.PARAMETER Only
    Limit the run to these item names.

.EXAMPLE
    .\settings_backup.ps1 -Action Diff
    .\settings_backup.ps1 -Action Restore -Only WindowsTerminal -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet("Backup", "Diff", "Restore")][string]$Action = "Backup",
    [string]$ConfigPath = (Join-Path $env:USERPROFILE "Private\Configs\settings_backup.json"),
    [string[]]$Only
)

$ErrorActionPreference = "Stop"

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    Write-Host "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] $Message"
}

function Get-FileHashOrNull([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
    return $null
}

$ExitCode = 0
try {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Config file not found: $ConfigPath" }
    $Config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    if (-not $Config.Destination) { throw "Config is missing Destination" }
    if (-not $Config.Items) { throw "Config has no Items" }

    $Destination = [Environment]::ExpandEnvironmentVariables($Config.Destination)
    $Items = @($Config.Items | ForEach-Object {
        if (-not $_.Name -or -not $_.Path) { throw "Every item needs Name and Path" }
        if ($_.Name -notmatch '^[A-Za-z0-9._-]+$') { throw "Invalid item name: $($_.Name)" }
        $Live = [Environment]::ExpandEnvironmentVariables($_.Path)
        [pscustomobject]@{
            Name     = $_.Name
            Live     = $Live
            Snapshot = Join-Path (Join-Path $Destination $_.Name) (Split-Path $Live -Leaf)
        }
    })
    $Duplicates = @($Items | Group-Object Name | Where-Object Count -gt 1 | ForEach-Object Name)
    if ($Duplicates) { throw "Duplicate item names: $($Duplicates -join ', ')" }
    if ($Only) {
        $Unknown = @($Only | Where-Object { $Items.Name -notcontains $_ })
        if ($Unknown) { throw "Unknown item(s): $($Unknown -join ', ')" }
        $Items = @($Items | Where-Object { $Only -contains $_.Name })
    }

    Write-Log "=== Settings $($Action): $($Items.Count) item(s), snapshot $Destination ==="
    $Timestamp = Get-Date -Format "yyyyMMdd_HHmmss"

    foreach ($Item in $Items) {
        $LiveHash = Get-FileHashOrNull $Item.Live
        $SnapHash = Get-FileHashOrNull $Item.Snapshot

        switch ($Action) {
            "Backup" {
                if (-not $LiveHash) { Write-Log "$($Item.Name): not found, skipped ($($Item.Live))" "WARN"; continue }
                if ($LiveHash -eq $SnapHash) { Write-Log "$($Item.Name): unchanged"; continue }
                if ($PSCmdlet.ShouldProcess($Item.Snapshot, "Copy $($Item.Live)")) {
                    New-Item -ItemType Directory -Path (Split-Path $Item.Snapshot) -Force | Out-Null
                    Copy-Item -LiteralPath $Item.Live -Destination $Item.Snapshot -Force
                    Write-Log "$($Item.Name): saved"
                }
            }
            "Diff" {
                $State = if (-not $LiveHash -and -not $SnapHash) { "BothMissing" }
                         elseif (-not $SnapHash) { "SnapshotMissing" }
                         elseif (-not $LiveHash) { "LiveMissing" }
                         elseif ($LiveHash -eq $SnapHash) { "Same" }
                         else { "Changed" }
                [pscustomobject]@{ Name = $Item.Name; State = $State; Live = $Item.Live }
            }
            "Restore" {
                if (-not $SnapHash) { Write-Log "$($Item.Name): no snapshot, skipped" "WARN"; continue }
                if ($LiveHash -eq $SnapHash) { Write-Log "$($Item.Name): already matches snapshot"; continue }
                if ($PSCmdlet.ShouldProcess($Item.Live, "Restore from $($Item.Snapshot)")) {
                    if ($LiveHash) {
                        $Saved = "$($Item.Live).pre-restore-$Timestamp"
                        Copy-Item -LiteralPath $Item.Live -Destination $Saved
                        Write-Log "$($Item.Name): previous file saved as $Saved"
                    }
                    else {
                        New-Item -ItemType Directory -Path (Split-Path $Item.Live) -Force | Out-Null
                    }
                    Copy-Item -LiteralPath $Item.Snapshot -Destination $Item.Live -Force
                    Write-Log "$($Item.Name): restored"
                }
            }
        }
    }

    if ($Action -eq "Backup" -and (Test-Path -LiteralPath $Destination)) {
        # Windows PowerShell 5.1 turns native stderr into a terminating error under "Stop"
        $ErrorActionPreference = "Continue"
        $Repo = & git -C $Destination rev-parse --show-toplevel 2>$null
        if ($LASTEXITCODE -eq 0 -and $Repo) {
            $Changes = @(& git -C $Destination status --short --untracked-files=all -- .)
            if ($Changes) { Write-Log "Uncommitted snapshot changes in $Repo (review, then commit):"; $Changes | ForEach-Object { Write-Host "  $_" } }
            else { Write-Log "Snapshot matches the last commit" }
        }
    }
}
catch {
    Write-Log "SETTINGS $($Action.ToUpper()) FAILED: $_" "ERROR"
    $ExitCode = 1
}
exit $ExitCode
