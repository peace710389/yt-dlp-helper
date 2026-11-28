# yt-dlp Downloader (GUI) / yt-dlp 下載助手
# Started by Start.bat in the parent folder. Requires Windows PowerShell 5.1 (built into Windows 10/11).
# UI text lives in app\lang\<code>.json.

param([switch]$Hide)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# Show startup errors in a message box (the console is hidden, so nothing would be visible otherwise)
trap {
    $crash = "yt-dlp helper - startup error`r`nTime: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')`r`nWindows: $([Environment]::OSVersion.VersionString)`r`nPowerShell: $($PSVersionTable.PSVersion)`r`nCulture: $((Get-Culture).Name)`r`n`r`nError: $($_.Exception.Message)`r`nAt: $($_.InvocationInfo.PositionMessage)`r`n`r`n$($_.ScriptStackTrace)"
    try {
        $rd = Join-Path $PSScriptRoot 'reports'
        if (-not (Test-Path $rd)) { New-Item -ItemType Directory -Path $rd | Out-Null }
        Set-Content -Path (Join-Path $rd ('crash-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')) -Value $crash -Encoding UTF8
        [System.Windows.Forms.Clipboard]::SetText($crash)
    } catch {}
    [void][System.Windows.Forms.MessageBox]::Show("The error report has been copied to the clipboard.`n錯誤報告已複製到剪貼簿。`n`n$($_.Exception.Message)`n`n$($_.InvocationInfo.PositionMessage)`n`nRun Debug.bat for details. / 可改用 Debug.bat 查看詳細訊息。", 'yt-dlp helper', 'OK', 'Error')
    exit 1
}

$AppDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir = Split-Path -Parent $AppDir
$BinDir  = Join-Path $RootDir 'bin'
$SettingsPath = Join-Path $AppDir 'settings.json'

# ---------------------------------------------------------------
# Background process runner (C#): output goes into a queue that a UI timer drains, so the window never freezes
# ---------------------------------------------------------------
if (-not ('YtHelper.Runner' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace YtHelper {
    public class Runner {
        [DllImport("kernel32.dll")] static extern bool AttachConsole(uint pid);
        [DllImport("kernel32.dll")] static extern bool FreeConsole();
        [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add);
        [DllImport("kernel32.dll")] static extern bool GenerateConsoleCtrlEvent(uint ev, uint group);
        [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
        [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
        public static void HideConsole() {
            IntPtr h = GetConsoleWindow();
            if (h != IntPtr.Zero) ShowWindow(h, 0);
        }

        public ConcurrentQueue<string> Lines = new ConcurrentQueue<string>();
        public volatile bool Running = false;
        public int ExitCode = -1;
        public DateTime LastOutput = DateTime.Now;
        Process proc;

        public void Start(string exe, string args, string workDir) {
            if (Running) throw new InvalidOperationException("already running");
            ProcessStartInfo psi = new ProcessStartInfo(exe, args);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.StandardOutputEncoding = Encoding.UTF8;
            psi.StandardErrorEncoding = Encoding.UTF8;
            psi.WorkingDirectory = workDir;
            psi.EnvironmentVariables["PYTHONIOENCODING"] = "utf-8";
            psi.EnvironmentVariables["PYTHONUTF8"] = "1";
            proc = new Process();
            proc.StartInfo = psi;
            proc.OutputDataReceived += OnData;
            proc.ErrorDataReceived += OnData;
            ExitCode = -1;
            LastOutput = DateTime.Now;
            proc.Start();
            Running = true;
            proc.BeginOutputReadLine();
            proc.BeginErrorReadLine();
            Process p = proc;
            Thread t = new Thread(delegate() {
                p.WaitForExit();
                try { ExitCode = p.ExitCode; } catch { ExitCode = -1; }
                Running = false;
            });
            t.IsBackground = true;
            t.Start();
        }

        void OnData(object sender, DataReceivedEventArgs e) {
            if (e.Data != null) { Lines.Enqueue(e.Data); LastOutput = DateTime.Now; }
        }

        // Gentle stop, like pressing Ctrl+C (yt-dlp keeps .part files; live recordings are finalized)
        public bool SendCtrlC() {
            if (proc == null || !Running) return false;
            try {
                FreeConsole();
                if (!AttachConsole((uint)proc.Id)) return false;
                SetConsoleCtrlHandler(IntPtr.Zero, true);
                bool ok = GenerateConsoleCtrlEvent(0, 0);
                Thread.Sleep(300);
                FreeConsole();
                SetConsoleCtrlHandler(IntPtr.Zero, false);
                return ok;
            } catch { return false; }
        }

        // Force kill (including child processes such as ffmpeg)
        public void Kill() {
            if (proc == null || !Running) return;
            try {
                ProcessStartInfo k = new ProcessStartInfo("taskkill", "/PID " + proc.Id + " /T /F");
                k.CreateNoWindow = true;
                k.UseShellExecute = false;
                Process.Start(k).WaitForExit(5000);
            } catch { }
        }
    }
}
'@
}

try { [void][YtHelper.Runner]::SetProcessDPIAware() } catch {}
if ($Hide) { try { [YtHelper.Runner]::HideConsole() } catch {} }
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------
# Languages
# ---------------------------------------------------------------
$LangDir = Join-Path $AppDir 'lang'
$Languages = [ordered]@{
    'zh-TW' = @{ Name = '繁體中文';  Font = 'Microsoft JhengHei UI' }
    'zh-CN' = @{ Name = '简体中文';  Font = 'Microsoft YaHei UI' }
    'en'    = @{ Name = 'English';   Font = 'Segoe UI' }
    'ja'    = @{ Name = '日本語';    Font = 'Yu Gothic UI' }
    'ko'    = @{ Name = '한국어';    Font = 'Malgun Gothic' }
    'es'    = @{ Name = 'Español';   Font = 'Segoe UI' }
    'fr'    = @{ Name = 'Français';  Font = 'Segoe UI' }
    'de'    = @{ Name = 'Deutsch';   Font = 'Segoe UI' }
}
function Get-DefaultLang {
    $c = (Get-Culture).Name
    if ($c -match '^zh-(TW|HK|MO)|Hant') { return 'zh-TW' }
    if ($c -match '^zh') { return 'zh-CN' }
    foreach ($k in @('ja', 'ko', 'es', 'fr', 'de')) { if ($c -like "$k*") { return $k } }
    return 'en'
}
function Load-LangFile([string]$code) {
    $p = Join-Path $LangDir "$code.json"
    if (Test-Path $p) { return (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json) }
    return $null
}
$LangEn = Load-LangFile 'en'
$LangData = $LangEn
$script:LangCode = 'en'
# T 'key' arg0 arg1 ... -> translated text (falls back to English, then the key itself)
function T([string]$k) {
    $v = $null
    if ($LangData) { $v = $LangData.$k }
    if (-not $v -and $LangEn) { $v = $LangEn.$k }
    if (-not $v) { $v = $k }
    if ($args.Count -gt 0) { $v = $v -f $args }
    return $v
}

# ---------------------------------------------------------------
# Settings
# ---------------------------------------------------------------
$DefaultOut = if (Test-Path 'D:\') { 'D:\yt-dlp' } else { Join-Path $env:USERPROFILE 'Downloads\yt-dlp' }
$Settings = [ordered]@{ OutDir = $DefaultOut; Mode = 0; Cookie = 0; OpenWhenDone = $true; AutoRetry = $true; Lang = '' }
if (Test-Path $SettingsPath) {
    try {
        $loaded = Get-Content $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in @($Settings.Keys)) { if ($null -ne $loaded.$k) { $Settings[$k] = $loaded.$k } }
    } catch {}
}
if (-not $Settings.Lang -or -not $Languages.Contains([string]$Settings.Lang)) { $Settings.Lang = Get-DefaultLang }
function Save-Settings {
    try { ($Settings | ConvertTo-Json) | Set-Content -Path $SettingsPath -Encoding UTF8 } catch {}
}

# ---------------------------------------------------------------
# Download modes (names come from the language file: mode_<Key>)
# ---------------------------------------------------------------
function Fmt-Height($h) { "bv*[height<=$h][ext=mp4]+ba[ext=m4a]/b[height<=$h][ext=mp4]/bv*[height<=$h]+ba/b[height<=$h]" }
$Modes = @(
    @{ Key = 'best';       F = 'bv*+ba/b';        X = @('--merge-output-format', 'mp4/mkv'); Live = $false }
    @{ Key = '1080';       F = (Fmt-Height 1080); X = @('--merge-output-format', 'mp4'); Live = $false }
    @{ Key = '720';        F = (Fmt-Height 720);  X = @('--merge-output-format', 'mp4'); Live = $false }
    @{ Key = '480';        F = (Fmt-Height 480);  X = @('--merge-output-format', 'mp4'); Live = $false }
    @{ Key = 'mp3';        F = 'ba/b';            X = @('-x', '--audio-format', 'mp3', '--audio-quality', '0'); Live = $false }
    @{ Key = 'm4a';        F = 'ba[ext=m4a]/ba';  X = @(); Live = $false }
    @{ Key = 'live_start'; F = (Fmt-Height 720);  X = @('--merge-output-format', 'mp4', '--live-from-start', '--wait-for-video', '5'); Live = $true }
    @{ Key = 'live_now';   F = (Fmt-Height 720);  X = @('--merge-output-format', 'mp4', '--no-live-from-start', '--wait-for-video', '5'); Live = $true }
)
$CookieBrowsers = @('', 'firefox', 'chrome', 'edge', 'brave')   # index 0 = none

# ---------------------------------------------------------------
# Tool paths: bin folder first, then PATH
# ---------------------------------------------------------------
function Find-Tool([string]$name) {
    $local = Join-Path $BinDir "$name.exe"
    if (Test-Path $local) { return $local }
    $c = Get-Command "$name.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    return $null
}

# Quote one command-line argument (spaces, quotes, trailing backslashes)
function Q([string]$s) {
    if ($s -notmatch '[\s"]' -and $s -ne '') { return $s }
    $s = $s -replace '(\\*)"', '$1$1\"'
    $s = $s -replace '(\\+)$', '$1$1'
    return '"' + $s + '"'
}

# ---------------------------------------------------------------
# UI
# ---------------------------------------------------------------
$Accent   = [System.Drawing.Color]::FromArgb(37, 99, 235)
$AccentDk = [System.Drawing.Color]::FromArgb(29, 78, 216)
$Bg       = [System.Drawing.Color]::FromArgb(246, 247, 249)
$Muted    = [System.Drawing.Color]::FromArgb(107, 114, 128)
$MonoFont = New-Object System.Drawing.Font('Consolas', 9)
$BoldControls = New-Object System.Collections.Generic.List[object]

$form = New-Object System.Windows.Forms.Form
$form.BackColor = $Bg
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object System.Drawing.Size(760, 600)
$form.Size = New-Object System.Drawing.Size(900, 720)
$form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$form.AutoScaleMode = 'Dpi'
$form.ShowInTaskbar = $true

# --- header ---
$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'; $header.Height = 58; $header.BackColor = $Accent
$title = New-Object System.Windows.Forms.Label
$title.ForeColor = 'White'
$title.AutoSize = $true; $title.Location = New-Object System.Drawing.Point(18, 13)
$lblTools = New-Object System.Windows.Forms.Label
$lblTools.ForeColor = [System.Drawing.Color]::FromArgb(219, 234, 254)
# Segoe UI Symbol contains the check marks, so the text is measured correctly and never wraps
$lblTools.Font = New-Object System.Drawing.Font('Segoe UI Symbol', 10)
$lblTools.AutoSize = $true; $lblTools.TextAlign = 'MiddleRight'
$lblTools.Dock = 'Right'; $lblTools.Padding = New-Object System.Windows.Forms.Padding(0, 0, 12, 0)
$langPanel = New-Object System.Windows.Forms.Panel
$langPanel.Dock = 'Right'; $langPanel.Width = 150; $langPanel.Padding = New-Object System.Windows.Forms.Padding(0, 16, 16, 0)
$cmbLang = New-Object System.Windows.Forms.ComboBox
$cmbLang.DropDownStyle = 'DropDownList'; $cmbLang.Dock = 'Top'
foreach ($code in $Languages.Keys) { [void]$cmbLang.Items.Add($Languages[$code].Name) }
$langPanel.Controls.Add($cmbLang)
$header.Controls.Add($lblTools); $header.Controls.Add($langPanel); $header.Controls.Add($title)

# --- main area ---
$tlp = New-Object System.Windows.Forms.TableLayoutPanel
$tlp.Dock = 'Fill'
$tlp.Padding = New-Object System.Windows.Forms.Padding(16, 14, 16, 14)
$tlp.ColumnCount = 3
[void]$tlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
[void]$tlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
[void]$tlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))

function New-Label {
    $lb = New-Object System.Windows.Forms.Label
    $lb.AutoSize = $true
    $lb.Anchor = 'Left'; $lb.Margin = New-Object System.Windows.Forms.Padding(0, 8, 12, 8)
    $BoldControls.Add($lb)
    return $lb
}
function New-Btn([bool]$primary = $false) {
    $b = New-Object System.Windows.Forms.Button
    $b.AutoSize = $true; $b.AutoSizeMode = 'GrowAndShrink'; $b.FlatStyle = 'Flat'
    $b.Padding = New-Object System.Windows.Forms.Padding(10, 3, 10, 3)
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 4)
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($primary) {
        $b.BackColor = $Accent; $b.ForeColor = 'White'
        $b.FlatAppearance.BorderSize = 0
        $b.FlatAppearance.MouseOverBackColor = $AccentDk
        $BoldControls.Add($b)
    } else {
        $b.BackColor = 'White'
        $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(209, 213, 219)
    }
    return $b
}

# row 0: URL
$lblUrl = New-Label
$txtUrl = New-Object System.Windows.Forms.TextBox
$txtUrl.Multiline = $true; $txtUrl.Height = 64; $txtUrl.Dock = 'Fill'
$txtUrl.ScrollBars = 'Vertical'; $txtUrl.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 4)
$btnPaste = New-Btn
$tlp.Controls.Add($lblUrl, 0, 0)
$tlp.Controls.Add($txtUrl, 1, 0)
$tlp.Controls.Add($btnPaste, 2, 0)

# row 1: hint + playlist
$flowHint = New-Object System.Windows.Forms.FlowLayoutPanel
$flowHint.AutoSize = $true; $flowHint.Dock = 'Fill'; $flowHint.WrapContents = $false
$flowHint.Margin = New-Object System.Windows.Forms.Padding(0)
$lblHint = New-Object System.Windows.Forms.Label
$lblHint.ForeColor = $Muted; $lblHint.AutoSize = $true
$lblHint.Margin = New-Object System.Windows.Forms.Padding(0, 4, 16, 4)
$chkPlaylist = New-Object System.Windows.Forms.CheckBox
$chkPlaylist.AutoSize = $true; $chkPlaylist.Visible = $false
$chkPlaylist.ForeColor = [System.Drawing.Color]::FromArgb(180, 83, 9)
$flowHint.Controls.Add($lblHint); $flowHint.Controls.Add($chkPlaylist)
$tlp.Controls.Add($flowHint, 1, 1)

# row 2: mode
$lblMode = New-Label
$cmbMode = New-Object System.Windows.Forms.ComboBox
$cmbMode.DropDownStyle = 'DropDownList'; $cmbMode.Dock = 'Fill'
$cmbMode.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 4)
foreach ($m in $Modes) { [void]$cmbMode.Items.Add($m.Key) }
$tlp.Controls.Add($lblMode, 0, 2)
$tlp.Controls.Add($cmbMode, 1, 2)

# row 3: output folder
$lblOut = New-Label
$txtOut = New-Object System.Windows.Forms.TextBox
$txtOut.Dock = 'Fill'; $txtOut.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 4)
$btnBrowse = New-Btn
$tlp.Controls.Add($lblOut, 0, 3)
$tlp.Controls.Add($txtOut, 1, 3)
$tlp.Controls.Add($btnBrowse, 2, 3)

# row 4: cookies + options
$lblCookie = New-Label
$flowOpt = New-Object System.Windows.Forms.FlowLayoutPanel
$flowOpt.AutoSize = $true; $flowOpt.Dock = 'Fill'; $flowOpt.WrapContents = $true
$flowOpt.Margin = New-Object System.Windows.Forms.Padding(0)
$cmbCookie = New-Object System.Windows.Forms.ComboBox
$cmbCookie.DropDownStyle = 'DropDownList'; $cmbCookie.Width = 130
$cmbCookie.Margin = New-Object System.Windows.Forms.Padding(0, 4, 16, 4)
foreach ($c in $CookieBrowsers) { [void]$cmbCookie.Items.Add($c) }
$chkOpen = New-Object System.Windows.Forms.CheckBox
$chkOpen.AutoSize = $true; $chkOpen.Margin = New-Object System.Windows.Forms.Padding(0, 6, 16, 4)
$chkRetry = New-Object System.Windows.Forms.CheckBox
$chkRetry.AutoSize = $true; $chkRetry.Margin = New-Object System.Windows.Forms.Padding(0, 6, 16, 4)
$flowOpt.Controls.AddRange(@($cmbCookie, $chkOpen, $chkRetry))
$tip = New-Object System.Windows.Forms.ToolTip
$tlp.Controls.Add($lblCookie, 0, 4)
$tlp.Controls.Add($flowOpt, 1, 4)

# row 5: buttons
$flowBtn = New-Object System.Windows.Forms.FlowLayoutPanel
$flowBtn.AutoSize = $true; $flowBtn.Dock = 'Fill'; $flowBtn.WrapContents = $true
$flowBtn.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 4)
$btnStart  = New-Btn $true
$btnStart.Padding = New-Object System.Windows.Forms.Padding(22, 6, 22, 6)
$btnStop   = New-Btn
$btnOpen   = New-Btn
$btnUpdate = New-Btn
$btnReport = New-Btn
$btnStop.Enabled = $false
$flowBtn.Controls.AddRange(@($btnStart, $btnStop, $btnOpen, $btnUpdate, $btnReport))
$tlp.Controls.Add($flowBtn, 0, 5); $tlp.SetColumnSpan($flowBtn, 3)

# row 6: progress bar
$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Dock = 'Fill'; $bar.Height = 18; $bar.Maximum = 1000
$bar.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 2)
$tlp.Controls.Add($bar, 0, 6); $tlp.SetColumnSpan($bar, 3)

# row 7: status
$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.AutoSize = $true
$lblStatus.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 6)
$BoldControls.Add($lblStatus)
$tlp.Controls.Add($lblStatus, 0, 7); $tlp.SetColumnSpan($lblStatus, 3)

# row 8: log
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true; $txtLog.ReadOnly = $true; $txtLog.ScrollBars = 'Both'; $txtLog.WordWrap = $false
$txtLog.Dock = 'Fill'; $txtLog.Font = $MonoFont
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$txtLog.ForeColor = [System.Drawing.Color]::FromArgb(209, 213, 219)
$tlp.Controls.Add($txtLog, 0, 8); $tlp.SetColumnSpan($txtLog, 3)

for ($i = 0; $i -lt 8; $i++) { [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize'))) }
[void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
$tlp.RowCount = 9

$form.Controls.Add($tlp)
$form.Controls.Add($header)

# ---------------------------------------------------------------
# State
# ---------------------------------------------------------------
$Runner = New-Object YtHelper.Runner
$script:Job = $null            # 'download' / 'setup'
$script:UserStopped = $false
$script:LastArgs = $null
$script:LastExe = $null
$script:Retries = 0
$script:InProgress = $false    # was the last line a progress line (for stall detection)
$script:IsLive = $false
$script:ItemInfo = ''
$script:LastPct = -1.0
$script:StopAt = $null
$script:PendingRetry = $false
$script:Sw = $null
$script:PrintFile = $null
$script:StatusKey = 'status_ready'   # used to re-translate the idle status line on language change
$LogBuf = New-Object System.Text.StringBuilder
$JobLog = New-Object System.Collections.Generic.List[string]
$ReportDir = Join-Path $AppDir 'reports'
$script:LastReport = $null

function Log([string]$s) { [void]$LogBuf.AppendLine($s); $JobLog.Add($s) }
function Set-Status([string]$text, [string]$key = $null) { $lblStatus.Text = $text; $script:StatusKey = $key }

# Windows notification (bottom-right)
$Notify = New-Object System.Windows.Forms.NotifyIcon
try { $Notify.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon((Join-Path $PSHOME 'powershell.exe')) } catch { $Notify.Icon = [System.Drawing.SystemIcons]::Information }
$Notify.Visible = $true
$Notify.Add_BalloonTipClicked({ $p = $txtOut.Text.Trim(); if (Test-Path $p) { Start-Process explorer.exe (Q $p) } })
$Notify.Add_DoubleClick({ $form.WindowState = 'Normal'; $form.Activate() })

function Show-Notify([string]$title, [string]$text, [string]$icon = 'Info') {
    if ($text.Length -gt 250) { $text = $text.Substring(0, 247) + '…' }
    try { $Notify.ShowBalloonTip(10000, $title, $text, $icon) } catch {}
}

function Format-Size([double]$b) {
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
    return ('{0:N0} B' -f $b)
}

function Format-Duration([TimeSpan]$t) {
    if ($t.TotalHours -ge 1) { return (T 'dur_hms' ([int][Math]::Floor($t.TotalHours)) $t.Minutes $t.Seconds) }
    if ($t.TotalMinutes -ge 1) { return (T 'dur_ms' $t.Minutes $t.Seconds) }
    return (T 'dur_s' ('{0:N1}' -f $t.TotalSeconds))
}

# Files yt-dlp actually finished (one path per line, written by --print-to-file)
function Get-DoneFiles {
    $list = @()
    if ($script:PrintFile -and (Test-Path $script:PrintFile)) {
        $list = @(Get-Content $script:PrintFile -Encoding UTF8 | Where-Object { $_ } | Select-Object -Unique |
            Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Item -LiteralPath $_ })
    }
    return ,$list
}

function Refresh-Tools {
    $y = Find-Tool 'yt-dlp'; $f = Find-Tool 'ffmpeg'; $d = Find-Tool 'deno'
    $mark = { param($ok) if ($ok) { '✓' } else { '✗' } }
    $lblTools.Text = "yt-dlp $(& $mark $y)   ffmpeg $(& $mark $f)   deno $(& $mark $d)"
    return @{ ytdlp = $y; ffmpeg = $f; deno = $d }
}

function Set-Busy([bool]$busy) {
    $btnStart.Enabled = -not $busy
    $btnUpdate.Enabled = -not $busy
    $btnStop.Enabled = $busy
    $cmbMode.Enabled = -not $busy
    $txtOut.Enabled = -not $busy
    $btnBrowse.Enabled = -not $busy
    $cmbCookie.Enabled = -not $busy
    $chkPlaylist.Enabled = -not $busy
    $cmbLang.Enabled = -not $busy
    $txtUrl.ReadOnly = $busy
}

function Get-Urls {
    return @($txtUrl.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^https?://' })
}

function Update-PlaylistUi {
    $urls = Get-Urls
    $hasList = @($urls | Where-Object { $_ -match '[?&]list=' }).Count -gt 0
    $chkPlaylist.Visible = $hasList
    if (-not $hasList) { $chkPlaylist.Checked = $false }
    $n = $urls.Count
    $lblHint.Text = if ($n -gt 1) { T 'hint_count' $n } elseif ($hasList) { T 'hint_playlist' } else { T 'hint_default' }
}

# ---------------------------------------------------------------
# Apply language to every control (can be called again at runtime)
# ---------------------------------------------------------------
function Apply-Language([string]$code) {
    $data = Load-LangFile $code
    if (-not $data) { $code = 'en'; $data = $LangEn }
    $script:LangData = $data
    $script:LangCode = $code

    $fam = $Languages[$code].Font
    $form.Font = New-Object System.Drawing.Font($fam, 10)
    $bold = New-Object System.Drawing.Font($fam, 10, [System.Drawing.FontStyle]::Bold)
    foreach ($ctl in $BoldControls) { $ctl.Font = $bold }
    $title.Font = New-Object System.Drawing.Font($fam, 15, [System.Drawing.FontStyle]::Bold)

    $form.Text = T 'app_title'
    $title.Text = T 'app_title'
    $Notify.Text = T 'app_title'
    $lblUrl.Text = T 'lbl_url'
    $lblMode.Text = T 'lbl_mode'
    $lblOut.Text = T 'lbl_out'
    $lblCookie.Text = T 'lbl_cookies'
    $btnPaste.Text = T 'btn_paste'
    $btnBrowse.Text = T 'btn_browse'
    $btnStart.Text = T 'btn_start'
    $btnStop.Text = T 'btn_stop'
    $btnOpen.Text = T 'btn_open'
    $btnUpdate.Text = T 'btn_update'
    $btnReport.Text = T 'btn_report'
    $chkPlaylist.Text = T 'chk_playlist'
    $chkOpen.Text = T 'chk_open'
    $chkRetry.Text = T 'chk_retry'
    $tip.SetToolTip($cmbCookie, (T 'tip_cookie'))
    $tip.SetToolTip($chkRetry, (T 'tip_retry'))
    $tip.SetToolTip($cmbLang, 'Language')

    $mi = $cmbMode.SelectedIndex
    for ($i = 0; $i -lt $Modes.Count; $i++) { $cmbMode.Items[$i] = T ('mode_' + $Modes[$i].Key) }
    if ($mi -ge 0) { $cmbMode.SelectedIndex = $mi }
    $ci = $cmbCookie.SelectedIndex
    $cmbCookie.Items[0] = T 'cookie_none'
    if ($ci -ge 0) { $cmbCookie.SelectedIndex = $ci }

    Update-PlaylistUi
    if ($script:StatusKey) { $lblStatus.Text = T $script:StatusKey }
}

# apply saved settings
$txtOut.Text = $Settings.OutDir
$cmbMode.SelectedIndex = [Math]::Min([Math]::Max([int]$Settings.Mode, 0), $Modes.Count - 1)
$cmbCookie.SelectedIndex = [Math]::Min([Math]::Max([int]$Settings.Cookie, 0), $CookieBrowsers.Count - 1)
$chkOpen.Checked = [bool]$Settings.OpenWhenDone
$chkRetry.Checked = [bool]$Settings.AutoRetry
$langCodes = @($Languages.Keys)
$cmbLang.SelectedIndex = [Array]::IndexOf($langCodes, [string]$Settings.Lang)
Apply-Language ([string]$Settings.Lang)

# ---------------------------------------------------------------
# Jobs
# ---------------------------------------------------------------
function Start-Setup {
    $script:Job = 'setup'
    $script:UserStopped = $false
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argStr = '-NoProfile -ExecutionPolicy Bypass -File ' + (Q (Join-Path $AppDir 'setup.ps1')) + ' -BinDir ' + (Q $BinDir) + ' -Lang ' + $script:LangCode
    $JobLog.Clear()
    $script:Sw = [System.Diagnostics.Stopwatch]::StartNew()
    Log (T 'log_setup_header')
    Set-Status (T 'status_setup')
    $bar.Style = 'Marquee'
    Set-Busy $true
    $Runner.Start($ps, $argStr, $AppDir)
}

function Build-Args($tools) {
    $m = $Modes[$cmbMode.SelectedIndex]
    $a = New-Object System.Collections.Generic.List[string]
    # fixed-format progress lines for the UI to parse
    $a.AddRange([string[]]@('--newline', '--progress-template',
        'download:[P]%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(progress._total_bytes_str)s%(progress._total_bytes_estimate_str)s|%(progress.fragment_index)s/%(progress.fragment_count)s'))
    # anti-stall: timeouts, retries, moderate concurrency
    $a.AddRange([string[]]@('-N', '4', '--socket-timeout', '20', '--retries', '10', '--fragment-retries', '10',
        '--retry-sleep', 'fragment:exp=1:20', '--extractor-retries', '3'))
    $a.AddRange([string[]]@('--windows-filenames', '--no-mtime', '--embed-metadata', '--embed-thumbnail', '--convert-thumbnails', 'jpg'))
    if ($tools.ffmpeg) { $a.AddRange([string[]]@('--ffmpeg-location', (Split-Path -Parent $tools.ffmpeg))) }
    if ($tools.deno)   { $a.AddRange([string[]]@('--js-runtimes', ('deno:' + $tools.deno))) }
    if ($cmbCookie.SelectedIndex -gt 0) { $a.AddRange([string[]]@('--cookies-from-browser', $CookieBrowsers[$cmbCookie.SelectedIndex])) }
    if ($chkPlaylist.Visible) { $a.Add($(if ($chkPlaylist.Checked) { '--yes-playlist' } else { '--no-playlist' })) }
    $a.AddRange([string[]]@('-P', $txtOut.Text.Trim(), '-o', '%(playlist_title&{}/|)s%(playlist_index&{:02d} - |)s%(title)s.%(ext)s'))
    $a.AddRange([string[]]@('--print-to-file', 'after_move:filepath', $script:PrintFile))
    $a.AddRange([string[]]@('-f', $m.F))
    $a.AddRange([string[]]$m.X)
    $a.Add('--')
    foreach ($u in (Get-Urls)) { $a.Add($u) }
    return (($a | ForEach-Object { Q $_ }) -join ' ')
}

function Start-Download {
    $tools = Refresh-Tools
    if (-not $tools.ytdlp) {
        $r = [System.Windows.Forms.MessageBox]::Show($form, (T 'msg_no_ytdlp'), (T 'title_missing'), 'YesNo', 'Question')
        if ($r -eq 'Yes') { Start-Setup }
        return
    }
    $urls = Get-Urls
    if ($urls.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show($form, (T 'msg_no_url'), (T 'title_no_url'), 'OK', 'Information')
        return
    }
    $out = $txtOut.Text.Trim()
    if (-not $out) { [void][System.Windows.Forms.MessageBox]::Show($form, (T 'msg_no_out')); return }
    try { if (-not (Test-Path $out)) { New-Item -ItemType Directory -Path $out -Force | Out-Null } }
    catch { [void][System.Windows.Forms.MessageBox]::Show($form, (T 'msg_mkdir_fail' $out)); return }

    if ($chkPlaylist.Visible -and $chkPlaylist.Checked) {
        $r = [System.Windows.Forms.MessageBox]::Show($form, (T 'msg_playlist_confirm'), (T 'title_playlist'), 'YesNo', 'Warning')
        if ($r -ne 'Yes') { return }
    }
    $JobLog.Clear()
    if (-not $tools.ffmpeg) { Log (T 'log_warn_ffmpeg') }
    if (-not $tools.deno)   { Log (T 'log_warn_deno') }

    $script:PrintFile = Join-Path $env:TEMP ('ytdlp-helper-' + [Guid]::NewGuid().ToString('N') + '.txt')
    $script:LastExe = $tools.ytdlp
    $script:LastArgs = Build-Args $tools
    $script:Sw = [System.Diagnostics.Stopwatch]::StartNew()
    $script:Retries = 0
    $script:IsLive = $Modes[$cmbMode.SelectedIndex].Live
    Save-All
    Log (T 'log_start' $cmbMode.Text)
    Run-Download
}

function Run-Download {
    $script:Job = 'download'
    $script:UserStopped = $false
    $script:InProgress = $false
    $script:ItemInfo = ''
    $script:LastPct = -1.0
    $bar.Style = 'Marquee'
    Set-Status (T 'status_fetching')
    Set-Busy $true
    $Runner.Start($script:LastExe, $script:LastArgs, $txtOut.Text.Trim())
}

function Handle-Line([string]$line) {
    $line = $line -replace ([string][char]27 + '\[[0-9;]*m'), ''
    if ($line.StartsWith('[P]')) {
        $p = $line.Substring(3).Split('|')
        $pctStr = $p[0].Trim()
        $speed = if ($p.Count -gt 1) { $p[1].Trim() } else { '' }
        $eta   = if ($p.Count -gt 2) { $p[2].Trim() } else { '' }
        $size  = if ($p.Count -gt 3) { ($p[3] -replace 'NA', '').Trim() } else { '' }
        $frag  = if ($p.Count -gt 4) { $p[4].Trim() } else { '' }
        $pct = 0.0
        if ([double]::TryParse(($pctStr -replace '%', ''), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$pct)) {
            $bar.Style = 'Continuous'
            $bar.Value = [int][Math]::Min(1000, [Math]::Max(0, $pct * 10))
            $script:InProgress = ($pct -lt 100)
            $script:LastPct = $pct
            $txt = T 'st_downloading' $pctStr
        } else {
            $bar.Style = 'Marquee'
            $script:InProgress = $true
            $txt = T 'st_downloading_plain'
            if ($frag -and $frag -notmatch 'NA') { $txt += ' ' + (T 'st_fragment' $frag) }
        }
        if ($size)  { $txt += '   ' + (T 'st_size' $size) }
        if ($speed -and $speed -notmatch 'Unknown|NA') { $txt += '   ' + (T 'st_speed' $speed) }
        if ($eta -and $eta -notmatch 'Unknown|NA') { $txt += '   ' + (T 'st_eta' $eta) }
        if ($script:ItemInfo) { $txt = $script:ItemInfo + '   ' + $txt }
        Set-Status $txt
        return
    }
    $script:InProgress = $false
    # yt-dlp tries thumbnails one by one when embedding; these lines are noise
    if ($line -match '^\[info\] .*(Downloading video thumbnail \d+|Video Thumbnail \d+ does not exist)') { return }
    if ($line -match '\[download\] Downloading item (\d+) of (\d+)') { $script:ItemInfo = T 'st_item' $Matches[1] $Matches[2] }
    elseif ($line -match '^\[(Merger|ExtractAudio|VideoConvertor|FixupM3u8|EmbedThumbnail|Metadata)\]') {
        $bar.Style = 'Marquee'; Set-Status (T 'st_postproc')
    }
    elseif ($line -match 'Sign in to confirm') { Log (T 'hint_signin') }
    elseif ($line -match 'No supported JavaScript runtime|n challenge solving failed|Requested format is not available') { Log (T 'hint_update') }
    Log $line
}

# ---------------------------------------------------------------
# Failure diagnosis and error report
# ---------------------------------------------------------------
$Diagnoses = @(
    @{ K = 'bot';      P = 'Sign in to confirm you.?re not a bot' }
    @{ K = 'age';      P = 'Sign in to confirm your age|age.restricted|inappropriate for some users' }
    @{ K = 'private';  P = 'Private video|members.only|available to this channel.s members|Join this channel' }
    @{ K = 'gone';     P = 'Video unavailable|This video has been removed|not available in your country|blocked it in your country' }
    @{ K = 'live';     P = 'This live event will begin|Premieres in|live event has ended' }
    @{ K = 'js';       P = 'No supported JavaScript runtime|challenge solving failed|nsig extraction failed|Signature extraction failed|jsc.*(fail|error)' }
    @{ K = '403';      P = 'HTTP Error 403|Forbidden' }
    @{ K = '429';      P = 'HTTP Error 429|Too Many Requests' }
    @{ K = 'format';   P = 'Requested format is not available' }
    @{ K = 'ffmpeg';   P = 'ffmpeg (is )?not (found|installed)|ffprobe and ffmpeg not found|Postprocessing: .*ffmpeg' }
    @{ K = 'postproc'; P = 'Postprocessing|Conversion failed|Error opening output file' }
    @{ K = 'cookies';  P = 'Could not copy .*cookie database|Failed to decrypt|cookies from browser|could not find .* cookies database|DPAPI' }
    @{ K = 'disk';     P = 'Errno 28|No space left' }
    @{ K = 'locked';   P = 'WinError 5|WinError 32|Permission denied|being used by another process' }
    @{ K = 'network';  P = 'timed out|getaddrinfo failed|Connection reset|WinError 10054|WinError 10060|Remote end closed|Unable to download webpage|Read timed out' }
    @{ K = 'url';      P = 'Unsupported URL|is not a valid URL' }
)

function Get-ToolVersion([string]$exe, [string]$arg) {
    if (-not $exe) { return (T 'rep_notfound') }
    try {
        $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $v = (& $exe $arg 2>&1 | Select-Object -First 1) -as [string]
        $ErrorActionPreference = $old
        return "$v  [$exe]"
    } catch { return (T 'rep_readfail') + " [$exe]" }
}

function Report-Failure([string]$kind, $code) {
    $lines = @($JobLog)
    $allErr = @($lines | Where-Object { $_ -match '^(ERROR|WARNING)|Traceback|Exception|\[UI\]|\[setup-fail\]' })
    $errLines = @($allErr | Select-Object -Last 25)
    # match only errors/warnings so normal info lines (e.g. "[jsc:deno] Solving...") are not misread as problems
    $text = $allErr -join "`n"

    $found = @()
    foreach ($d in $Diagnoses) { if ($text -match $d.P) { $found += $d.K } }
    if ($script:Retries -ge 3) { $found += 'stuck' }
    $diagText = if ($found.Count -gt 0) {
        ($found | Select-Object -First 3 | ForEach-Object { '- ' + (T ('diag_' + $_ + '_t')) + ': ' + (T ('diag_' + $_ + '_f')) }) -join "`r`n"
    } elseif ($kind -eq 'manual' -and $errLines.Count -eq 0) { '- ' + (T 'diag_none')
    } else { '- ' + (T 'diag_unknown') }

    Set-Status (T 'status_making_report')
    [System.Windows.Forms.Application]::DoEvents()
    $tools = Refresh-Tools
    $elapsed = if ($script:Sw) { Format-Duration $script:Sw.Elapsed } else { '?' }
    $plText = if ($chkPlaylist.Visible) { if ($chkPlaylist.Checked) { T 'pl_whole' } else { T 'pl_single' } } else { T 'pl_none' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine((T 'rep_header'))
    [void]$sb.AppendLine((T 'rep_time' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
    [void]$sb.AppendLine((T 'rep_meta' (T ('rep_kind_' + $kind)) $code $elapsed $script:Retries))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine((T 'rep_diag'))
    [void]$sb.AppendLine($diagText)
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine((T 'rep_env'))
    [void]$sb.AppendLine("Windows: $([Environment]::OSVersion.VersionString)   PowerShell: $($PSVersionTable.PSVersion)   UI: $($script:LangCode) / $((Get-Culture).Name)")
    [void]$sb.AppendLine('yt-dlp: ' + (Get-ToolVersion $tools.ytdlp '--version'))
    [void]$sb.AppendLine('ffmpeg: ' + (Get-ToolVersion $tools.ffmpeg '-version'))
    [void]$sb.AppendLine('deno: ' + (Get-ToolVersion $tools.deno '--version'))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine((T 'rep_settings'))
    [void]$sb.AppendLine((T 'rep_mode' $cmbMode.Text))
    [void]$sb.AppendLine((T 'rep_cookies_pl' $cmbCookie.Text $plText))
    [void]$sb.AppendLine((T 'rep_out' $txtOut.Text.Trim()))
    [void]$sb.AppendLine((T 'rep_urls' ((Get-Urls) -join '  ')))
    if ($kind -eq 'download' -and $script:LastArgs) { [void]$sb.AppendLine((T 'rep_args' $script:LastArgs)) }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine((T 'rep_errors'))
    if ($errLines.Count -gt 0) { foreach ($ln in $errLines) { [void]$sb.AppendLine($ln) } } else { [void]$sb.AppendLine((T 'rep_no_errors')) }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine((T 'rep_last'))
    foreach ($ln in ($lines | Select-Object -Last 120)) { [void]$sb.AppendLine($ln) }
    $report = $sb.ToString()

    $path = $null
    try {
        if (-not (Test-Path $ReportDir)) { New-Item -ItemType Directory -Path $ReportDir | Out-Null }
        $path = Join-Path $ReportDir ('report-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
        Set-Content -Path $path -Value $report -Encoding UTF8
        $script:LastReport = $path
        # keep only the latest 20
        Get-ChildItem $ReportDir -Filter 'report-*.txt' | Sort-Object Name -Descending | Select-Object -Skip 20 | Remove-Item -ErrorAction SilentlyContinue
    } catch { $path = $null }
    try { [System.Windows.Forms.Clipboard]::SetText($report) } catch {}

    Log (T 'log_diag_header')
    foreach ($ln in ($diagText -split "`r`n")) { Log ('  ' + $ln) }
    if ($path) { Log (T 'log_report_saved' $path) }
    if ($kind -eq 'manual') { Set-Status (T 'status_report_manual') }
    else {
        $first = if ($found.Count -gt 0) { T ('diag_' + $found[0] + '_t') } else { T 'diag_unknown_short' }
        Set-Status (T 'status_fail_diag' $first)
    }

    $msg = T 'msg_fail_body' ($diagText -replace "`r`n", "`n")
    $r = [System.Windows.Forms.MessageBox]::Show($form, $msg, (T ('title_report_' + $kind)), 'YesNo', 'Warning')
    if ($r -eq 'Yes' -and $path) { Start-Process notepad.exe (Q $path) }
}

function Finish-Job {
    $code = $Runner.ExitCode
    $bar.Style = 'Continuous'
    if ($script:Job -eq 'setup') {
        Refresh-Tools | Out-Null
        $bar.Value = 0
        if ($code -eq 0) { Set-Status (T 'status_setup_ok') 'status_setup_ok' } else { Set-Status (T 'status_setup_fail') }
        Set-Busy $false
        $script:Job = $null
        if ($code -ne 0) { Report-Failure 'setup' $code }
        return
    }
    # download: stall auto-retry
    if ($script:PendingRetry) {
        $script:PendingRetry = $false
        Log (T 'log_auto_retry' $script:Retries)
        Run-Download
        return
    }
    Set-Busy $false
    $script:Job = $null
    if ($script:Sw) { $script:Sw.Stop() }
    $elapsed = if ($script:Sw) { $script:Sw.Elapsed } else { [TimeSpan]::Zero }
    $files = Get-DoneFiles
    $total = 0.0; foreach ($f in $files) { $total += $f.Length }
    $n = $files.Count
    $durText = Format-Duration $elapsed
    $summary = T 'sum_elapsed' $durText
    if ($n -gt 0) {
        $summary = T 'sum_files' $n (Format-Size $total) $durText
        if ($elapsed.TotalSeconds -ge 1) { $summary += (T 'sum_avg' (Format-Size ($total / $elapsed.TotalSeconds))) }
    }
    if ($script:UserStopped) {
        if ($script:IsLive) { Set-Status (T 'status_stopped_live') } else { Set-Status (T 'status_stopped') }
        Log (T 'log_stopped_sum' $summary)
        Show-Notify (T 'notify_stopped_title') $summary 'Warning'
    } elseif ($code -eq 0) {
        $bar.Value = 1000
        Set-Status (T 'status_done' $summary)
        Log (T 'log_done')
        Log ('  ' + $summary)
        foreach ($f in $files) { Log ('  - ' + $f.Name + '   ' + (Format-Size $f.Length)) }
        if ($script:Retries -gt 0) { Log (T 'log_retried' $script:Retries) }
        $names = ($files | ForEach-Object { $_.Name }) -join "`n"
        $body = $summary
        if ($names) { $body += "`n" + $names }
        Show-Notify (T 'notify_done_title') $body 'Info'
        if ($chkOpen.Checked) { Start-Process explorer.exe (Q $txtOut.Text.Trim()) }
        [System.Media.SystemSounds]::Asterisk.Play()
    } else {
        Set-Status (T 'status_failed' $code)
        $failBody = T 'sum_elapsed' $durText
        if ($n -gt 0) { $failBody = (T 'notify_failed_partial' $n (Format-Size $total)) + $failBody }
        Show-Notify (T 'notify_failed_title') ($failBody + "`n" + (T 'notify_failed_tail')) 'Error'
        [System.Media.SystemSounds]::Hand.Play()
        Report-Failure 'download' $code
    }
    if ($script:PrintFile) { Remove-Item $script:PrintFile -ErrorAction SilentlyContinue }
}

function Save-All {
    $Settings.OutDir = $txtOut.Text.Trim()
    $Settings.Mode = $cmbMode.SelectedIndex
    $Settings.Cookie = $cmbCookie.SelectedIndex
    $Settings.OpenWhenDone = $chkOpen.Checked
    $Settings.AutoRetry = $chkRetry.Checked
    $Settings.Lang = $script:LangCode
    Save-Settings
}

# Timer: move background output onto the UI every 0.1 s
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 100
$timer.Add_Tick({
    try {
        $line = $null; $n = 0
        while ($n -lt 400 -and $Runner.Lines.TryDequeue([ref]$line)) {
            if ($script:Job -eq 'setup') { if ($line -match '✗') { Log ('[setup-fail] ' + $line) } else { Log $line } }
            else { Handle-Line $line }
            $n++
        }
        if ($LogBuf.Length -gt 0) {
            if ($txtLog.TextLength -gt 300000) { $txtLog.Text = $txtLog.Text.Substring($txtLog.TextLength - 150000) }
            $txtLog.AppendText($LogBuf.ToString())
            [void]$LogBuf.Clear()
        }
        if ($script:Job) {
            # graceful stop didn't work -> force
            if ($script:StopAt -and $Runner.Running -and ((Get-Date) -gt $script:StopAt)) { $Runner.Kill(); $script:StopAt = $null }
            # stall detection: downloading, but no output for 90 s
            if ($script:Job -eq 'download' -and $Runner.Running -and $script:InProgress -and -not $script:IsLive -and -not $script:UserStopped -and -not $script:PendingRetry) {
                $idle = ((Get-Date) - $Runner.LastOutput).TotalSeconds
                if ($idle -gt 90) {
                    if ($chkRetry.Checked -and $script:Retries -lt 3) {
                        $script:Retries++
                        $script:PendingRetry = $true
                        Log (T 'log_stall')
                        $Runner.Kill()
                    } else {
                        Set-Status (T 'status_stall')
                    }
                }
            }
            if (-not $Runner.Running -and $Runner.Lines.IsEmpty) { $script:StopAt = $null; Finish-Job }
        }
    } catch {
        Log ('[UI] ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber)
    }
})

# ---------------------------------------------------------------
# Events
# ---------------------------------------------------------------
$txtUrl.Add_TextChanged({ Update-PlaylistUi })
$cmbLang.Add_SelectedIndexChanged({
    $code = $langCodes[$cmbLang.SelectedIndex]
    if ($code -and $code -ne $script:LangCode) { Apply-Language $code; Save-All }
})
$btnPaste.Add_Click({
    $t = [System.Windows.Forms.Clipboard]::GetText()
    if ($t) { $txtUrl.Text = $t.Trim(); $txtUrl.SelectionStart = $txtUrl.TextLength }
})
$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = T 'folder_dialog'
    if (Test-Path $txtOut.Text) { $dlg.SelectedPath = $txtOut.Text }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtOut.Text = $dlg.SelectedPath; Save-All }
})
$btnOpen.Add_Click({
    $p = $txtOut.Text.Trim()
    if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
    Start-Process explorer.exe (Q $p)
})
$btnStart.Add_Click({ Start-Download })
$btnUpdate.Add_Click({ Start-Setup })
$btnReport.Add_Click({
    if ($script:LastReport -and (Test-Path $script:LastReport)) {
        [System.Windows.Forms.Clipboard]::SetText((Get-Content $script:LastReport -Raw -Encoding UTF8))
        Start-Process notepad.exe (Q $script:LastReport)
        Set-Status (T 'status_report_copied')
    } elseif ($JobLog.Count -gt 0) {
        Report-Failure 'manual' $Runner.ExitCode
    } else {
        [void][System.Windows.Forms.MessageBox]::Show($form, (T 'msg_no_report'), (T 'title_report_manual'), 'OK', 'Information')
    }
})
$btnStop.Add_Click({
    if (-not $Runner.Running) { return }
    $script:UserStopped = $true
    $script:PendingRetry = $false
    Set-Status (T 'status_stopping')
    if ($Runner.SendCtrlC()) {
        $script:StopAt = (Get-Date).AddSeconds($(if ($script:IsLive) { 20 } else { 6 }))
    } else {
        $Runner.Kill()
    }
})
$form.Add_Shown({
    # bring the window to the front
    $form.TopMost = $true; $form.Activate(); $form.TopMost = $false
    $tools = Refresh-Tools
    Log (T 'log_welcome')
    $missing = @()
    if (-not $tools.ytdlp)  { $missing += 'yt-dlp' }
    if (-not $tools.ffmpeg) { $missing += 'ffmpeg' }
    if (-not $tools.deno)   { $missing += 'deno' }
    if ($missing.Count -gt 0) {
        $r = [System.Windows.Forms.MessageBox]::Show($form, (T 'msg_missing' ($missing -join ', ')), (T 'title_first_run'), 'YesNo', 'Question')
        if ($r -eq 'Yes') { Start-Setup }
    }
    # if the clipboard already holds a YouTube URL, fill it in
    try {
        $c = [System.Windows.Forms.Clipboard]::GetText()
        if ($c -match '^https?://(www\.|m\.|music\.)?(youtube\.com|youtu\.be)/' -and -not $txtUrl.Text) { $txtUrl.Text = $c.Trim() }
    } catch {}
    $txtUrl.Focus()
})
$form.Add_FormClosing({
    param($s, $e)
    if ($Runner.Running) {
        $r = [System.Windows.Forms.MessageBox]::Show($form, (T 'msg_close_confirm'), (T 'title_confirm'), 'YesNo', 'Warning')
        if ($r -ne 'Yes') { $e.Cancel = $true; return }
        $Runner.Kill()
    }
    Save-All
    $Notify.Visible = $false
    $Notify.Dispose()
})

$timer.Start()
# Application.Run instead of ShowDialog so the window isn't owned by the hidden console
[System.Windows.Forms.Application]::Run($form)
$timer.Stop()
