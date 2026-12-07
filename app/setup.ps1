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
Add-Type -AssemblyName System.IO.Compression.FileSystem

. (Join-Path $PSScriptRoot 'common.ps1')
$LangData = Load-Lang $Lang
if (-not $LangData) { $LangData = $LangEn }
function Say($msg) { Write-Output $msg }

[void][IO.Directory]::CreateDirectory($BinDir)
$tmp = [IO.Directory]::CreateDirectory((Join-Path $env:TEMP ('ytdlp-helper-' + [Guid]::NewGuid().ToString('N')))).FullName

# Native programs writing to stderr would throw under 'Stop' in PowerShell 5.1, so relax it around them.
function Invoke-Native([string]$exe, [string[]]$argList, [switch]$Quiet) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = @(& $exe @argList 2>&1 | ForEach-Object { "$_" }) }
    finally { $ErrorActionPreference = $old }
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

# Download to a temp name first, so a broken download never replaces a working file
function Get-Remote([string]$url, [string]$dest) {
    $part = Join-Path $tmp ([Guid]::NewGuid().ToString('N') + '.part')
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path -LiteralPath $curl) {
        & $curl -L --fail -sS --retry 3 -o $part $url
        if ($LASTEXITCODE -ne 0) { throw (T 'setup_dl_fail' $url) }
    } else {
        Invoke-WebRequest -Uri $url -OutFile $part -UseBasicParsing
    }
    Move-Item -LiteralPath $part -Destination $dest -Force
}

# Pull only the needed .exe files out of the zip (much faster than Expand-Archive on ~100 MB)
function Install-FromZip([string]$url, [string[]]$names) {
    $zip = Join-Path $tmp ([Guid]::NewGuid().ToString('N') + '.zip')
    Get-Remote $url $zip
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        foreach ($n in $names) {
            $e = $z.Entries | Where-Object { $_.Name -eq $n } | Select-Object -First 1
            if (-not $e) { throw (T 'setup_zip_missing' $n) }
            $x = Join-Path $tmp $n
            [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $x, $true)
            Move-Item -LiteralPath $x -Destination (Join-Path $BinDir $n) -Force
        }
    } finally { $z.Dispose() }
}

# ---- tool table ----
$FfmpegZip = 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip'
$Tools = @(
    @{ Name = 'yt-dlp'; Winget = 'yt-dlp.yt-dlp'; Size = '18 MB';  VerArg = '--version'; VerRe = '^(\S+)';          Update = '-U'
       Url = 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' }
    @{ Name = 'ffmpeg'; Winget = 'yt-dlp.FFmpeg'; Size = '100 MB'; VerArg = '-version';  VerRe = 'version\s+(\S+)'; Update = $null
       Url = $FfmpegZip; Zip = @('ffmpeg.exe', 'ffprobe.exe') }
    @{ Name = 'deno';   Winget = 'DenoLand.Deno'; Size = '45 MB';  VerArg = '--version'; VerRe = 'deno\s+(\S+)';    Update = 'upgrade'
       Url = 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip'; Zip = @('deno.exe') }
)

# Where a tool comes from: bin / winget / path / none
function Get-Source([string]$path) {
    if (-not $path) { return 'none' }
    if ($path.StartsWith($BinDir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return 'bin' }
    if ($path -match '\\WinGet\\') { return 'winget' }
    return 'path'
}

function Get-Ver($tool, [string]$path) {
    if (-not $path) { return $null }
    try {
        $first = [string](Invoke-Native $path @($tool.VerArg) -Quiet | Select-Object -First 1)
        if ($first -match $tool.VerRe) { return $Matches[1] }
    } catch {}
    return $null
}

$HasWinget = [bool](Get-Command winget.exe -ErrorAction SilentlyContinue)
$results = @()
$failed = 0

foreach ($tool in $Tools) {
    $n = $tool.Name
    try {
        $path = Find-Tool $n $BinDir
        $src = Get-Source $path
        $before = Get-Ver $tool $path
        if ($src -ne 'none') { Say (T 'setup_found' $n (T ('setup_src_' + $src)) $(if ($before) { $before } else { '?' })) }

        if ($src -eq 'none') {
            Say (T 'setup_downloading' $n $tool.Size)
            if ($tool.Zip) { Install-FromZip $tool.Url $tool.Zip } else { Get-Remote $tool.Url (Join-Path $BinDir "$n.exe") }
        } elseif ($src -eq 'winget') {
            if ($HasWinget) {
                Say (T 'setup_winget_upgrade' $n)
                Invoke-Native 'winget.exe' @('upgrade', '--id', $tool.Winget, '-e', '--silent',
                    '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity') | Out-Null
            } else { Say (T 'setup_skip_other' $n) }
        } elseif ($tool.Update) {
            Say (T 'setup_checking' $n)
            Invoke-Native $path @($tool.Update) | Out-Null
        } elseif ($src -eq 'bin') {
            # ffmpeg in bin: compare the build date in its version string with the latest release
            Say (T 'setup_checking' $n)
            if ($before -notmatch '(\d{8})$') { Say (T 'setup_ffmpeg_unknown') }
            else {
                $localDate = [datetime]::ParseExact($Matches[1], 'yyyyMMdd', $null)
                $rel = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/yt-dlp/FFmpeg-Builds/releases/latest' -Headers @{ 'User-Agent' = 'yt-dlp-helper' }
                $latest = ([datetime]$rel.published_at).Date
                $dates = @($localDate.ToString('yyyy-MM-dd'), $latest.ToString('yyyy-MM-dd'))
                if (($latest - $localDate).TotalDays -gt 30) {
                    Say (T 'setup_ffmpeg_old' $dates[0] $dates[1])
                    Install-FromZip $tool.Url $tool.Zip
                } else { Say (T 'setup_ffmpeg_fresh' $dates[0] $dates[1]) }
            }
        } else { Say (T 'setup_skip_other' $n) }

        $path = Find-Tool $n $BinDir
        if (-not $path) { throw (T 'setup_zip_missing' "$n.exe") }
        $now = Get-Ver $tool $path
        if (-not $before)         { $results += (T 'setup_installed' $n $now) }
        elseif ($now -ne $before) { $results += (T 'setup_updated' $n $before $now) }
        else                      { $results += (T 'setup_same' $n $now) }
    } catch {
        $msg = T 'setup_failed' $n $_.Exception.Message
        Say $msg
        $results += $msg
        $failed++
    }
}

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Say (T 'setup_summary')
foreach ($r in $results) { Say ('  ' + $r) }
if ($failed -gt 0) { Say (T 'setup_fail_count' $failed); exit 1 }
Say (T 'setup_all_ok')
exit 0
