#Requires -Version 5.1
# Offline tests for backup/settings_backup.ps1. Uses only a temp folder.

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$Script = Join-Path (Split-Path $PSScriptRoot) "settings_backup.ps1"
$Root = Join-Path ([IO.Path]::GetTempPath()) "SettingsBackupTest_$([guid]::NewGuid().ToString('N'))"
$TestsRun = 0

function Assert-True([bool]$Condition, [string]$Message) {
    $script:TestsRun++
    if (-not $Condition) { throw "FAIL: $Message" }
}

function Invoke-Settings {
    param([hashtable]$Arguments)
    $Output = & $Script -ConfigPath $Config @Arguments 6>$null
    [pscustomobject]@{ Exit = $LASTEXITCODE; Output = @($Output) }
}

function Get-State([string]$Name) {
    $Row = (Invoke-Settings @{ Action = "Diff" }).Output | Where-Object { $_.Name -eq $Name }
    return $Row.State
}

try {
    $Live = Join-Path $Root "live"
    $Snap = Join-Path $Root "snap"
    New-Item -ItemType Directory -Path $Live -Force | Out-Null
    Set-Content -Path (Join-Path $Live "a.json") -Value '{"v":1}'
    Set-Content -Path (Join-Path $Live "b.txt") -Value 'b1'
    $Config = Join-Path $Root "manifest.json"
    @{
        Destination = $Snap
        Items       = @(
            @{ Name = "A"; Path = (Join-Path $Live "a.json") },
            @{ Name = "B"; Path = (Join-Path $Live "b.txt") },
            @{ Name = "Missing"; Path = (Join-Path $Live "nope.cfg") }
        )
    } | ConvertTo-Json -Depth 4 | Set-Content -Path $Config

    Assert-True ((Get-State "A") -eq "SnapshotMissing") "Diff before backup reports SnapshotMissing"
    Assert-True ((Get-State "Missing") -eq "BothMissing") "Diff reports BothMissing for absent item"

    $Run = Invoke-Settings @{ Action = "Backup" }
    Assert-True ($Run.Exit -eq 0) "Backup exits 0 even with a missing item"
    Assert-True ((Get-Content (Join-Path $Snap "A\a.json") -Raw).Trim() -eq '{"v":1}') "Backup copies A"
    Assert-True (Test-Path (Join-Path $Snap "B\b.txt")) "Backup copies B"
    Assert-True (-not (Test-Path (Join-Path $Snap "Missing"))) "Backup skips missing item"
    Assert-True ((Get-State "A") -eq "Same") "Diff after backup reports Same"

    Set-Content -Path (Join-Path $Live "a.json") -Value '{"v":2}'
    Assert-True ((Get-State "A") -eq "Changed") "Diff after live edit reports Changed"

    Invoke-Settings @{ Action = "Restore"; Only = "A"; WhatIf = $true } | Out-Null
    Assert-True ((Get-Content (Join-Path $Live "a.json") -Raw).Trim() -eq '{"v":2}') "Restore -WhatIf leaves live file alone"
    Assert-True (-not (Get-ChildItem $Live -Filter "a.json.pre-restore-*")) "Restore -WhatIf writes no pre-restore file"

    $Run = Invoke-Settings @{ Action = "Restore"; Only = "A" }
    Assert-True ($Run.Exit -eq 0) "Restore exits 0"
    Assert-True ((Get-Content (Join-Path $Live "a.json") -Raw).Trim() -eq '{"v":1}') "Restore puts snapshot back"
    $Saved = @(Get-ChildItem $Live -Filter "a.json.pre-restore-*")
    Assert-True ($Saved.Count -eq 1 -and (Get-Content $Saved[0].FullName -Raw).Trim() -eq '{"v":2}') "Restore saves previous live file"

    Remove-Item (Join-Path $Live "b.txt")
    Assert-True ((Get-State "B") -eq "LiveMissing") "Diff reports LiveMissing"
    Invoke-Settings @{ Action = "Restore"; Only = "B" } | Out-Null
    Assert-True (Test-Path (Join-Path $Live "b.txt")) "Restore recreates a deleted live file"

    $Run = Invoke-Settings @{ Action = "Diff"; Only = "Nope" }
    Assert-True ($Run.Exit -eq 1) "Unknown -Only name exits 1"

    $Run = & $Script -ConfigPath (Join-Path $Root "absent.json") 6>$null
    Assert-True ($LASTEXITCODE -eq 1) "Missing config exits 1"

    # Commit and push: snapshot inside a git repo with a local bare remote
    $ErrorActionPreference = "Continue"
    $Remote = Join-Path $Root "remote.git"
    $Repo = Join-Path $Root "repo"
    git init -q --bare $Remote 2>&1 | Out-Null
    git clone -q $Remote $Repo 2>&1 | Out-Null
    git -C $Repo config commit.gpgsign false
    Set-Content -Path (Join-Path $Repo "other.txt") -Value 'unrelated'
    git -C $Repo add other.txt
    git -C $Repo commit -q -m init 2>&1 | Out-Null
    git -C $Repo push -q -u origin HEAD 2>&1 | Out-Null
    Set-Content -Path (Join-Path $Repo "other.txt") -Value 'unrelated, uncommitted'
    $ErrorActionPreference = "Stop"
    @{
        Destination = (Join-Path $Repo "Settings")
        Items       = @(@{ Name = "A"; Path = (Join-Path $Live "a.json") })
    } | ConvertTo-Json -Depth 4 | Set-Content -Path $Config

    Invoke-Settings @{ Action = "Backup"; NoCommit = $true } | Out-Null
    Assert-True (@(git -C $Repo log --oneline).Count -eq 1) "Backup -NoCommit does not commit"

    $Run = Invoke-Settings @{ Action = "Backup" }
    Assert-True ($Run.Exit -eq 0) "Backup with git exits 0"
    Assert-True (@(git -C $Repo log --oneline).Count -eq 2) "Backup commits the snapshot"
    Assert-True ((git -C $Repo rev-parse HEAD) -eq (git -C $Remote rev-parse HEAD)) "Backup pushes the commit"
    Assert-True ((git -C $Repo status --short) -match 'other\.txt') "Backup leaves unrelated changes uncommitted"
    Assert-True (@(git -C $Repo show --name-only --format= HEAD) -contains 'Settings/A/a.json') "Commit holds only the snapshot"

    $Run = Invoke-Settings @{ Action = "Backup" }
    Assert-True (@(git -C $Repo log --oneline).Count -eq 2) "Unchanged backup makes no commit"

    Write-Host "PASS: $TestsRun assertions"
}
finally {
    if (Test-Path $Root) { Remove-Item $Root -Recurse -Force }
}
