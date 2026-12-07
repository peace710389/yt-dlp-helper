# Shared by YtDlpHelper.ps1 and setup.ps1 (dot-sourced): UI text lives in app\lang\<code>.json
$LangDir = Join-Path $PSScriptRoot 'lang'
function Load-Lang([string]$code) {
    $p = Join-Path $LangDir "$code.json"
    if (Test-Path -LiteralPath $p) { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) }
    return $null
}
$LangEn = Load-Lang 'en'
$LangData = $LangEn

# T 'key' arg0 arg1 ... -> translated text (falls back to English, then to the key itself)
function T([string]$k) {
    $v = $null
    if ($LangData) { $v = $LangData.$k }
    if (-not $v -and $LangEn) { $v = $LangEn.$k }
    if (-not $v) { $v = $k }
    if ($args.Count -gt 0) { $v = $v -f $args }
    return $v
}

# Tool lookup: bin folder first, then PATH
function Find-Tool([string]$name, [string]$binDir) {
    $local = Join-Path $binDir "$name.exe"
    if (Test-Path -LiteralPath $local) { return $local }
    $c = Get-Command "$name.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    return $null
}
