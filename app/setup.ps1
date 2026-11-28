param(
    [Parameter(Mandatory = $true)][string]$BinDir
)
# 安裝／更新 yt-dlp、ffmpeg、deno 到 bin 資料夾。由主程式呼叫，輸出會顯示在主程式的紀錄區。
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

if (-not (Test-Path $BinDir)) { New-Item -ItemType Directory -Path $BinDir | Out-Null }
$tmp = Join-Path $env:TEMP ('ytdlp-helper-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null

function Say($msg) { Write-Output $msg }

# PowerShell 5.1 在 Stop 模式下，原生程式寫到 stderr 會被當成錯誤丟出，所以呼叫時暫時改成 Continue
function Invoke-Native([string]$exe, [string[]]$argList) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $exe @argList 2>&1 | ForEach-Object { Say ('  ' + $_) } }
    finally { $ErrorActionPreference = $old }
}

function Get-Remote([string]$url, [string]$dest) {
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path $curl) {
        & $curl -L --fail -sS --retry 3 -o $dest $url
        if ($LASTEXITCODE -ne 0) { throw "下載失敗：$url" }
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
        if (-not $f) { throw "壓縮檔裡找不到 $n" }
        Copy-Item $f.FullName (Join-Path $BinDir $n) -Force
    }
    Remove-Item $zip, $out -Recurse -Force -ErrorAction SilentlyContinue
}

$failed = 0

# ---- yt-dlp ----
try {
    $ytdlp = Join-Path $BinDir 'yt-dlp.exe'
    if (Test-Path $ytdlp) {
        Say '[yt-dlp] 檢查更新…'
        Invoke-Native $ytdlp @('-U')
    } else {
        Say '[yt-dlp] 下載中（約 18 MB）…'
        Get-Remote 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' $ytdlp
        Say '[yt-dlp] 完成'
    }
} catch { Say ('[yt-dlp] 失敗：' + $_.Exception.Message); $failed++ }

# ---- ffmpeg（使用 yt-dlp 官方推薦的建置版本）----
try {
    $ff = Join-Path $BinDir 'ffmpeg.exe'
    if (Test-Path $ff) {
        Say '[ffmpeg] 已存在，略過（若要重新下載，刪掉 bin\ffmpeg.exe 再按一次）'
    } else {
        Say '[ffmpeg] 下載中（約 100 MB，請稍候）…'
        Install-FromZip 'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip' @('ffmpeg.exe', 'ffprobe.exe')
        Say '[ffmpeg] 完成'
    }
} catch { Say ('[ffmpeg] 失敗：' + $_.Exception.Message); $failed++ }

# ---- deno（YouTube 解碼需要的 JavaScript 執行環境）----
try {
    $deno = Join-Path $BinDir 'deno.exe'
    if (Test-Path $deno) {
        Say '[deno] 檢查更新…'
        Invoke-Native $deno @('upgrade')
    } else {
        Say '[deno] 下載中（約 45 MB）…'
        Install-FromZip 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip' @('deno.exe')
        Say '[deno] 完成'
    }
} catch { Say ('[deno] 失敗：' + $_.Exception.Message); $failed++ }

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($failed -gt 0) { Say "有 $failed 個元件沒裝好，請看上面的訊息。"; exit 1 }
Say '全部元件就緒。'
exit 0
