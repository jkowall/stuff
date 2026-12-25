<#
.SYNOPSIS
    Download audio/video from YouTube, SoundCloud, or Internet Archive.

.EXAMPLE
    .\download.ps1 https://youtu.be/XXXX
    .\download.ps1 https://youtu.be/XXXX -Mode Mp3
    .\download.ps1 https://youtu.be/XXXX -MaxHeight 2160
    .\download.ps1 -RefreshCookies                  # re-export cookies from your browser
    .\download.ps1 -RefreshCookies -Browser chrome
.EXAMPLE
    .\download.ps1 https://archive.org/details/gd1991-04-07.149563.sbd.miller.flac2496
    Internet Archive media goes to Downloads under the item identifier. By default,
    the script prefers public originals and falls back to public derivatives.
    Use -Mode Mp3 or -Mode Video to limit item downloads without converting files.
#>
param (
    [Parameter(Position = 0)]
    [string]$url,

    [ValidateSet('Ask', 'Mp3', 'Video')]
    [string]$Mode = 'Ask',

    # Cap video resolution. 0 = no cap (can be multi-GB 4K).
    [int]$MaxHeight = 1080,

    # Browser to pull cookies from. Firefox is the most reliable on Windows;
    # Chrome/Edge 127+ encrypt cookies in a way yt-dlp often cannot read.
    [ValidateSet('firefox', 'chrome', 'edge', 'brave', 'chromium', 'opera', 'vivaldi')]
    [string]$Browser = 'firefox',

    [switch]$RefreshCookies,

    # Overwrite an existing file without asking
    [switch]$Force,

    # Scan download folders for leftover fragments/partials and offer to delete them
    [switch]$Cleanup
)

# yt-dlp emits UTF-8; without this, titles with characters like the full-width bar get mangled
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'

$music_dir   = "E:\vid\music"
$listen_dir  = "D:\listen"
# Session cookies stay on this PC: the script folder syncs to OneDrive
$stateDir    = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) "media-download"
$cookiesFile = Join-Path $stateDir "cookies.txt"
# yt-dlp rewrites cookies.txt on every run, so the export date needs its own file
$cookiesStamp = Join-Path $stateDir "cookies.exported"
$cookieMaxAgeDays = 14

function Require-Tool([string]$name) {
    if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
        throw "$name not found on PATH."
    }
}

function Update-Cookies {
    # Exports fresh cookies from the browser profile and keeps only YouTube's in cookies.txt.
    Write-Host "Exporting cookies from $Browser (close the browser first if this fails)..."
    [void][IO.Directory]::CreateDirectory($stateDir)
    $tmp = "$cookiesFile.new"
    Remove-Item $tmp -ErrorAction SilentlyContinue
    & yt-dlp.exe --cookies-from-browser $Browser --cookies $tmp --skip-download --no-warnings `
        --playlist-items 0 "https://www.youtube.com/" 2>&1 | Out-Null
    # yt-dlp exports every site's cookies
    $kept = @(if (Test-Path $tmp) { Get-Content $tmp | Where-Object { $_ -match '^(#HttpOnly_)?([^\t]*\.)?youtube\.com\t' } })
    if ($kept) {
        [IO.File]::WriteAllLines($cookiesFile, [string[]](@('# Netscape HTTP Cookie File') + $kept))
        Remove-Item $tmp
        Set-Content $cookiesStamp (Get-Date -Format o)
        Write-Host "Cookies saved to $cookiesFile" -ForegroundColor Green
        return $true
    }
    Remove-Item $tmp -ErrorAction SilentlyContinue
    Write-Warning "Could not export cookies from $Browser. Make sure you are logged in to YouTube there, the browser is closed, and try -Browser firefox."
    return $false
}

function Test-CookiesStale {
    if (-not (Test-Path $cookiesFile) -or -not (Test-Path $cookiesStamp)) { return $true }
    return ((Get-Date) - (Get-Item $cookiesStamp).LastWriteTime).TotalDays -gt $cookieMaxAgeDays
}

# Resilience flags shared by every yt-dlp call
$common = @(
    '--no-playlist',
    '--retries', 'infinite',
    '--fragment-retries', 'infinite',
    '--socket-timeout', '30',
    '--no-mtime'
)

function Invoke-YtDlp([string[]]$ytArgs) {
    $cookieArgs = @()
    if (Test-Path $cookiesFile) { $cookieArgs = @('--cookies', $cookiesFile) }
    # Out-Host keeps yt-dlp output on screen instead of leaking into the return value
    & yt-dlp.exe @cookieArgs @common @ytArgs | Out-Host
    return [int]$LASTEXITCODE
}

function Test-ArchiveFile([string]$path, $file) {
    if ($file.sha1) {
        return (Get-FileHash -LiteralPath $path -Algorithm SHA1 -ErrorAction Stop).Hash -eq $file.sha1
    }
    return $file.size -and (Get-Item -LiteralPath $path -ErrorAction Stop).Length -eq [long]$file.size
}

function Save-InternetArchiveMedia([uri]$itemUri) {
    $ErrorActionPreference = 'Stop'
    if ($itemUri.AbsolutePath -notmatch '^/(details|download)/([a-z0-9][a-z0-9_.-]*)(?:/(.*))?$') {
        throw 'Use an Internet Archive item or file URL under /details/ or /download/.'
    }
    $itemId = $Matches[2]
    $filename = if ($Matches[1] -eq 'download' -and $Matches[3]) {
        [uri]::UnescapeDataString($Matches[3])
    }
    $item = Invoke-RestMethod -Uri "https://archive.org/metadata/$itemId" -TimeoutSec 30
    $publicFiles = $item.files | Where-Object { $_.name -and $_.private -ne 'true' }
    $downloadBase = "https://archive.org/download/$itemId"
    $dataServer = $item.workable_servers | Where-Object { $_ -match '^ia[0-9]+(?:\.[a-z]{2})?\.archive\.org$' } |
        Select-Object -First 1
    if ($dataServer -and $item.dir -match "^/[0-9]+/items/$([regex]::Escape($itemId))$") {
        $downloadBase = "https://$dataServer$($item.dir)"
    }

    if ($filename) {
        $files = @($publicFiles | Where-Object { $_.name -ceq $filename })
    } else {
        $audio = '\.(mp3|flac|shn|wav|aiff?|aifc|m4a|aac|ogg|opus|wma)$'
        $video = '\.(mp4|m4v|webm|mkv|mov|ogv|avi|mpeg|mpg|wmv|m2ts|mxf)$'
        $extension = switch ($Mode) {
            'Mp3' { '\.mp3$' }
            'Video' { $video }
            default { "$audio|$video" }
        }
        # The Archive names the source file in each derivative's original field.
        $files = @($publicFiles | Where-Object { $_.name -match $extension } |
            Group-Object { if ($_.original) { $_.original } else { $_.name } } |
            ForEach-Object {
                $_.Group | Sort-Object -Property @(
                    @{ Expression = { $_.source -ne 'original' } }
                    @{ Expression = { $_.name -notmatch '\.(mp3|mp4)$' } }
                    'name'
                ) | Select-Object -First 1
            } | Sort-Object name)
    }
    if (-not $files) { throw "No matching public files are available for '$itemId'." }

    Require-Tool curl.exe
    $downloads = Get-ItemPropertyValue -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' `
        -Name '{374DE290-123F-4565-9164-39C4925E467B}' -ErrorAction SilentlyContinue
    if (-not $downloads) { $downloads = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads' }
    $folder = Join-Path ([Environment]::ExpandEnvironmentVariables($downloads)) $itemId

    foreach ($file in $files) {
        $parts = $file.name -split '/'
        foreach ($part in @($itemId) + $parts) {
            if (-not $part -or $part.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or
                $part -match '[ .]$|^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') {
                throw "Archive path is incompatible with Windows. Item '$itemId', file '$($file.name)'."
            }
        }
        $target = Join-Path $folder ($parts -join '\')
        $parent = Split-Path -Path $target -Parent
        [void][IO.Directory]::CreateDirectory($parent)
        $overwrite = Test-Path -LiteralPath $target
        if ($overwrite) {
            if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { throw "Expected a file at '$target'." }
            if (Test-ArchiveFile $target $file) {
                Write-Host "Already verified: $($file.name)"
                continue
            }
            # -not (... -match) so that no input at all counts as "no"; -notmatch would overwrite
            if (-not $Force -and -not ((Read-Host "Overwrite '$target'? (y/N)") -match '^(y|yes)$')) { continue }
        }
        $partial = Join-Path $parent "$([guid]::NewGuid().ToString('N')).part"
        try {
            $remotePath = ($parts | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
            Write-Host "Downloading $($file.name)"
            curl.exe -q --fail --location --silent --show-error --connect-timeout 20 --speed-limit 1 --speed-time 30 `
                --retry 2 --retry-all-errors `
                --output $partial "$downloadBase/$remotePath"
            if ($LASTEXITCODE -ne 0) { throw "Download failed for '$($file.name)' (curl exit $LASTEXITCODE)." }
            if (($file.sha1 -or $file.size) -and -not (Test-ArchiveFile $partial $file)) {
                throw "Verification failed for '$($file.name)'."
            }
            Move-Item -LiteralPath $partial -Destination $target -Force:$overwrite
        } finally {
            if (Test-Path -LiteralPath $partial -PathType Leaf) { Remove-Item -LiteralPath $partial }
        }
    }
    Write-Host "Internet Archive destination: $folder"
}

# ---- Cookie refresh only ----
if ($RefreshCookies) {
    Require-Tool yt-dlp.exe
    if (Update-Cookies) { exit 0 } else { exit 1 }
}

# ---- Leftover scan: -Cleanup ----
# name.part, name.ytdl, name.part-Frag12, and ffmpeg's unfinished name.temp.mp4
$partialPattern = '\.(part|ytdl|temp)$|\.part-Frag\d+$|\.temp\.\w+$'

function Get-Leftovers([string]$dir) {
    if (-not (Test-Path $dir)) { return }
    $files = Get-ChildItem -LiteralPath $dir -File -Force
    foreach ($f in $files) {
        if ($f.Name -match $partialPattern) {
            [pscustomobject]@{ File = $f; Kind = 'partial'; Safe = $false }
        } elseif ($f.Name -match '^(?<base>.+)\.f\d+\.\w+$') {
            $base = $Matches['base']
            $hasFinal = $files | Where-Object {
                $_.Length -gt 0 -and $_.BaseName -eq $base -and $_.Extension -match '^\.(mp4|mkv|webm|mp3|m4a)$'
            }
            [pscustomobject]@{ File = $f; Kind = 'fragment'; Safe = [bool]$hasFinal }
        }
    }
}

if ($Cleanup) {
    $items = @($music_dir, $listen_dir | ForEach-Object { Get-Leftovers $_ })
    if (-not $items) { Write-Host "No leftovers found."; exit 0 }
    $items | ForEach-Object {
        $tag = if ($_.Safe) { 'DELETE (merged copy exists)' } elseif ($_.Kind -eq 'partial') { 'DELETE (incomplete download)' } else { 'KEEP   (no merged copy, may be your only file)' }
        Write-Host ("{0,-46} {1,9:N1} MB  {2}" -f $tag, ($_.File.Length / 1MB), $_.File.FullName)
    }
    $del = @($items | Where-Object { $_.Safe -or $_.Kind -eq 'partial' })
    if ($del) {
        $total = ($del | ForEach-Object { $_.File.Length } | Measure-Object -Sum).Sum / 1MB
        $ans = Read-Host ("Delete {0} file(s), {1:N0} MB? (y/N)" -f $del.Count, $total)
        if ($ans -match '^(y|yes)$') { $del | ForEach-Object { Remove-Item -LiteralPath $_.File.FullName -Force }; Write-Host "Deleted." }
    }
    exit 0
}

if (-not $url) {
    Write-Host "Usage: .\download.ps1 <url> [-Mode Mp3|Video] [-MaxHeight 1080] | -RefreshCookies"
    exit 1
}

# ---- Internet Archive ----
$itemUri = $null
if ([uri]::TryCreate($url, [UriKind]::Absolute, [ref]$itemUri) -and
    $itemUri.Scheme -in @('http', 'https') -and $itemUri.Host -in @('archive.org', 'www.archive.org')) {
    try {
        Save-InternetArchiveMedia $itemUri
        exit 0
    } catch {
        Write-Error $_
        exit 1
    }
}

# ---- SoundCloud ----
if ($url -like "*soundcloud.com*") {
    Write-Host "SoundCloud URL detected."
    Require-Tool yt-dlp.exe
    Require-Tool ffmpeg.exe
    # Many tracks are AAC only, where scdl --onlymp3 downloads nothing and still exits 0.
    # Takes the MP3 stream when there is one and converts otherwise.
    $scArgs = @('--format', 'bestaudio[ext=mp3]/bestaudio/best', '--extract-audio', '--audio-format', 'mp3',
        '--audio-quality', '0', '--no-mtime', '-o', "$listen_dir\%(playlist|)s\%(title)s.%(ext)s")
    if ($Force) { $scArgs += '--force-overwrites' }
    yt-dlp.exe @scArgs $url
    exit $LASTEXITCODE
}

# ---- YouTube ----
if ($url -notlike "*youtube.com*" -and $url -notlike "*youtu.be*") {
    Write-Host "Could not determine platform from URL."
    exit 1
}

Write-Host "YouTube URL detected."
Require-Tool yt-dlp.exe
Require-Tool ffmpeg.exe

if ($Mode -eq 'Ask') {
    Write-Host "Select the download type:"
    Write-Host "1. MP3 (audio only)"
    Write-Host "2. Video (default)"
    $choice = Read-Host "Enter your choice (1 or 2, default is 2)"
    $Mode = if ($choice -eq "1") { 'Mp3' } else { 'Video' }
}

if (Test-CookiesStale) {
    Write-Host "cookies.txt is missing or older than $cookieMaxAgeDays days, refreshing..."
    [void](Update-Cookies)
}

if ($Mode -eq 'Mp3') {
    $ytArgs = @(
        '--extract-audio', '--audio-format', 'mp3',
        '--format', 'bestaudio/best',
        '-o', "$listen_dir\%(title)s.%(ext)s", $url
    )
} else {
    $cap = if ($MaxHeight -gt 0) { "[height<=$MaxHeight]" } else { "" }
    $fmt = "bestvideo$cap[ext=mp4]+bestaudio[ext=m4a]/best$cap[ext=mp4]/best$cap"
    $ytArgs = @('--format', $fmt, '-o', "$music_dir\%(title)s.%(ext)s", $url)
}

# ---- Existing file check: compare and ask before overwriting ----
$cookieArgs = @(); if (Test-Path $cookiesFile) { $cookieArgs = @('--cookies', $cookiesFile) }
$info = & yt-dlp.exe @cookieArgs --no-warnings --no-playlist --print '%(filename)s|%(filesize_approx)s|%(duration)s' @ytArgs 2>$null |
    Select-Object -Last 1
if ($info) {
    $parts = $info -split '\|'
    $target = $parts[0]
    if ($Mode -eq 'Mp3') { $target = [IO.Path]::ChangeExtension($target, 'mp3') }
    if (Test-Path -LiteralPath $target) {
        $existing = Get-Item -LiteralPath $target
        $remoteSize = 0L; [void][long]::TryParse($parts[1], [ref]$remoteSize)
        Write-Host ""
        Write-Host "Already exists: $target" -ForegroundColor Yellow
        Write-Host ("  Local : {0:N1} MB, modified {1}" -f ($existing.Length / 1MB), $existing.LastWriteTime)
        if ($Mode -eq 'Video' -and $remoteSize -gt 0) {
            $pct = [math]::Round(100 * $existing.Length / $remoteSize)
            Write-Host ("  Remote: ~{0:N1} MB estimated (local is {1}% of that)" -f ($remoteSize / 1MB), $pct)
        }
        if ($parts[2] -and $parts[2] -ne 'NA') {
            Write-Host ("  Remote duration: {0}" -f [TimeSpan]::FromSeconds([double]$parts[2]).ToString())
        }
        if ($Force) {
            Write-Host "-Force given, overwriting."
        } else {
            $ans = Read-Host "Overwrite? (y/N)"
            if (-not ($ans -match '^(y|yes)$')) { Write-Host "Skipped."; exit 0 }
        }
        $ytArgs = @('--force-overwrites') + $ytArgs
    }
}

$code = Invoke-YtDlp $ytArgs

# One automatic retry with fresh cookies and a fresh yt-dlp if the first attempt failed
if ($code -ne 0) {
    Write-Warning "yt-dlp failed (exit $code). Updating yt-dlp and refreshing cookies, then retrying once."
    & yt-dlp.exe -U 2>&1 | Out-Host
    [void](Update-Cookies)
    $code = Invoke-YtDlp $ytArgs
}

# Remove this title's leftover fragments/partials once the final file is in place
if ($code -eq 0 -and $target -and (Test-Path -LiteralPath $target)) {
    $dir = Split-Path $target
    $base = [IO.Path]::GetFileNameWithoutExtension($target)
    Get-ChildItem -LiteralPath $dir -File -Force | Where-Object {
        $_.Name.StartsWith("$base.") -and ($_.Name -match '\.f\d+\.\w+$' -or $_.Name -match $partialPattern)
    } | ForEach-Object { Write-Host "Cleaning up $($_.Name)"; Remove-Item -LiteralPath $_.FullName -Force }
}

if ($code -ne 0) { Write-Error "Download failed (exit $code)." }
exit $code
