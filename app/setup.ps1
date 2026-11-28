param(
    [Parameter(Mandatory = $true)][string]$BinDir,
    [string]$Lang = 'en'
)
# Install / update yt-dlp, ffmpeg and deno.
# - Installed via winget  -> winget upgrade (keeps using that copy, no duplicate in bin)
# - In the bin folder     -> self-update (yt-dlp -U / deno upgrade); ffmpeg re-downloaded when the build is >30 days old
# - Installed elsewhere   -> yt-dlp/deno self-update; ffmpeg left alone
# - Not installed         -> downloaded into bin
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

# ---- language ----
$LangDir = Join-Path $PSScriptRoot 'lang'
function Load-Lang([string]$code) {
    $p = Join-Path $LangDir "$code.json"
    if (Test-Path $p) { return (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json) }
    return $null
}
$LangData = Load-Lang $Lang
$LangEn = Load-Lang 'en'
function T([string]$k) {
    $v = $null
    if ($LangData) { $v = $LangData.$k }
    if (-not $v -and $LangEn) { $v = $LangEn.$k }
    if (-not $v) { $v = $k }
    if ($args.Count -gt 0) { $v = $v -f $args }
    return $v
}
function Say($msg) { Write-Output $msg }

if (-not (Test-Path $BinDir)) { New-Item -ItemType Directory -Path $BinDir | Out-Null }
$tmp = Join-Path $env:TEMP ('ytdlp-helper-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null

# Native programs writing to stderr would throw under 'Stop' in PowerShell 5.1, so relax it around them.
function Invoke-Native([string]$exe, [string[]]$argList, [switch]$Quiet) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& $exe @argList 2>&1 | ForEach-Object { "$_" })
    } finally { $ErrorActionPreference = $old }
    if (-not $Quiet) {
        foreach ($line in $out) {
            $t = $line.Trim()
            # skip winget progress bars / spinners
            if ($t -eq '' -or $t -match '^[\-\\\|/]$' -or $t -match '[█▒]') { continue }
            Say ('  ' + $t)
        }
    }
    return $out
}

function Get-Remote([string]$url, [string]$dest) {
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path $curl) {
        & $curl -L --fail -sS --retry 3 -o $dest $url
        if ($LASTEXITCODE -ne 0) { throw (T 'setup_dl_fail' $url) }
    } else {
        Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
    }
}

function Install-FromZip([string]$url, [string[]]$names) {
    $zip = Join-Path $tmp 'pkg.zip'
    $out = Join-Path $tmp ('x' + [Guid]::NewGuid().ToString('N'))
    Get-Remote $url $zip
    Expand-Archive -Path $zip -DestinationPath $out -Force
    foreach ($n in $names) {
        $f = Get-ChildItem -Path $out -Recurse -Filter $n | Select-Object -First 1
        if (-not $f) { throw (T 'setup_zip_missing' $n) }
        Copy-Item $f.FullName (Join-Path $BinDir $n) -Force
    }
    Remove-Item $zip, $out -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- tool table ----
$Tools = @(
    @{ Name = 'yt-dlp'; Exe = 'yt-dlp.exe'; Winget = 'yt-dlp.yt-dlp'; Size = '18 MB' }
    @{ Name = 'ffmpeg'; Exe = 'ffmpeg.exe'; Winget = 'yt-dlp.FFmpeg'; Size = '100 MB' }
    @{ Name = 'deno';   Exe = 'deno.exe';   Winget = 'DenoLand.Deno'; Size = '45 MB' }
)

function Find-Exe($tool) {
    $local = Join-Path $BinDir $tool.Exe
    if (Test-Path $local) { return @{ Path = $local; Source = 'bin' } }
    $c = Get-Command $tool.Exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) {
        $src = if ($c.Source -match '\\WinGet\\') { 'winget' } else { 'path' }
        return @{ Path = $c.Source; Source = $src }
    }
    return @{ Path = $null; Source = 'none' }
}

function Get-Ver($tool, [string]$path) {
    if (-not $path -or -not (Test-Path $path)) { return $null }
    try {
        switch ($tool.Name) {
            'yt-dlp' { $o = Invoke-Native $path @('--version') -Quiet; return ([string]($o | Select-Object -First 1)).Trim() }
            'ffmpeg' { $o = Invoke-Native $path @('-version') -Quiet; if (([string]($o | Select-Object -First 1)) -match 'version\s+(\S+)') { return $Matches[1] } }
            'deno'   { $o = Invoke-Native $path @('--version') -Quiet; if (([string]($o | Select-Object -First 1)) -match 'deno\s+(\S+)') { return $Matches[1] } }
        }
    } catch {}
    return $null
}

$HasWinget = [bool](Get-Command winget.exe -ErrorAction SilentlyContinue)
$results = @()
$failed = 0

foreach ($tool in $Tools) {
    $n = $tool.Name
    try {
        $found = Find-Exe $tool
        $before = Get-Ver $tool $found.Path
        $srcText = T ('setup_src_' + $found.Source)
        $shownVer = if ($before) { $before } else { '?' }
        if ($found.Source -ne 'none') { Say (T 'setup_found' $n $srcText $shownVer) }

        switch ($found.Source) {
            'winget' {
                if ($HasWinget) {
                    Say (T 'setup_winget_upgrade' $n)
                    Invoke-Native 'winget.exe' @('upgrade', '--id', $tool.Winget, '-e', '--silent',
                        '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity') | Out-Null
                } else {
                    Say (T 'setup_skip_other' $n)
                }
            }
            'bin' {
                if ($n -eq 'yt-dlp') { Say (T 'setup_checking' $n); Invoke-Native $found.Path @('-U') | Out-Null }
                elseif ($n -eq 'deno') { Say (T 'setup_checking' $n); Invoke-Native $found.Path @('upgrade') | Out-Null }
                elseif ($n -eq 'ffmpeg') {
                    Say (T 'setup_checking' $n)
                    $localDate = $null
                    if ($before -match '(\d{8})$') { $localDate = [datetime]::ParseExact($Matches[1], 'yyyyMMdd', $null) }
                    if (-not $localDate) { Say (T 'setup_ffmpeg_unknown') }
                    else {
                        $rel = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/yt-dlp/FFmpeg-Builds/releases/latest' -Headers @{ 'User-Agent' = 'yt-dlp-helper' }
                        $latest = ([datetime]$rel.published_at).Date
                        if (($latest - $localDate).TotalDays -gt 30) {
                            Say (T 'setup_ffmpeg_old' $localDate.ToString('yyyy-MM-dd') $latest.ToString('yyyy-MM-dd'))
                            Install-FromZip 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip' @('ffmpeg.exe', 'ffprobe.exe')
                        } else {
                            Say (T 'setup_ffmpeg_fresh' $localDate.ToString('yyyy-MM-dd') $latest.ToString('yyyy-MM-dd'))
                        }
                    }
                }
            }
            'path' {
                if ($n -eq 'yt-dlp') { Say (T 'setup_checking' $n); Invoke-Native $found.Path @('-U') | Out-Null }
                elseif ($n -eq 'deno') { Say (T 'setup_checking' $n); Invoke-Native $found.Path @('upgrade') | Out-Null }
                else { Say (T 'setup_skip_other' $n) }
            }
            'none' {
                Say (T 'setup_downloading' $n $tool.Size)
                switch ($n) {
                    'yt-dlp' { Get-Remote 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' (Join-Path $BinDir 'yt-dlp.exe') }
                    'ffmpeg' { Install-FromZip 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip' @('ffmpeg.exe', 'ffprobe.exe') }
                    'deno'   { Install-FromZip 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip' @('deno.exe') }
                }
            }
        }

        $after = Find-Exe $tool
        if (-not $after.Path) { throw (T 'setup_zip_missing' $tool.Exe) }
        $now = Get-Ver $tool $after.Path
        if (-not $before)         { $results += (T 'setup_installed' $n $now) }
        elseif ($now -ne $before) { $results += (T 'setup_updated' $n $before $now) }
        else                      { $results += (T 'setup_same' $n $now) }
    } catch {
        Say (T 'setup_failed' $n $_.Exception.Message)
        $results += (T 'setup_failed' $n $_.Exception.Message)
        $failed++
    }
}

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Say (T 'setup_summary')
foreach ($r in $results) { Say ('  ' + $r) }
if ($failed -gt 0) { Say (T 'setup_fail_count' $failed); exit 1 }
Say (T 'setup_all_ok')
exit 0
