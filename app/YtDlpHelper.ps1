# yt-dlp Downloader (GUI) / yt-dlp 下載助手
# Started by Start.bat or the "yt-dlp helper" shortcut. Requires Windows PowerShell 5.1 (built into Windows 10/11).

param([switch]$Hide)

# Startup timing, shown in the log once the window is up (to find what makes opening slow on a given PC)
$BootSw = [System.Diagnostics.Stopwatch]::StartNew()
$BootPs = try { ([DateTime]::Now - [System.Diagnostics.Process]::GetCurrentProcess().StartTime).TotalSeconds } catch { 0 }
$BootMarks = [ordered]@{}
function Mark([string]$name) { $BootMarks[$name] = $BootSw.Elapsed.TotalSeconds }

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Mark 'winforms'
# Show startup errors in a message box (the console is hidden, so nothing would be visible otherwise)
trap {
    $crash = "yt-dlp helper - startup error`r`nTime: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')`r`nWindows: $([Environment]::OSVersion.VersionString)`r`nPowerShell: $($PSVersionTable.PSVersion)`r`nCulture: $((Get-Culture).Name)`r`n`r`nError: $($_.Exception.Message)`r`nAt: $($_.InvocationInfo.PositionMessage)`r`n`r`n$($_.ScriptStackTrace)"
    try {
        $rd = [IO.Directory]::CreateDirectory((Join-Path $PSScriptRoot 'reports')).FullName
        Set-Content -LiteralPath (Join-Path $rd ('crash-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')) -Value $crash -Encoding UTF8
        [System.Windows.Forms.Clipboard]::SetText($crash)
    } catch {}
    [void][System.Windows.Forms.MessageBox]::Show("The error report has been copied to the clipboard.`n錯誤報告已複製到剪貼簿。`n`n$($_.Exception.Message)`n`n$($_.InvocationInfo.PositionMessage)`n`nRun Debug.bat for details. / 可改用 Debug.bat 查看詳細訊息。", 'yt-dlp helper', 'OK', 'Error')
    exit 1
}

$AppDir       = $PSScriptRoot
$RootDir      = Split-Path -Parent $AppDir
$BinDir       = Join-Path $RootDir 'bin'
$SettingsPath = Join-Path $AppDir 'settings.json'
$ReportDir    = Join-Path $AppDir 'reports'
. (Join-Path $AppDir 'common.ps1')

# ---------------------------------------------------------------
# Background process runner (C#): output goes into a queue that a UI timer drains, so the window never freezes.
# Compiled once and cached in app\cache (compiling on every launch was the slowest part of startup).
# Keep this C# 5 compatible: Windows PowerShell 5.1 compiles it with the old csc.
# ---------------------------------------------------------------
$RunnerSrc = @'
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

        static ProcessStartInfo Info(string exe, string args) {
            ProcessStartInfo psi = new ProcessStartInfo(exe, args);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.StandardOutputEncoding = Encoding.UTF8;
            psi.StandardErrorEncoding = Encoding.UTF8;
            psi.EnvironmentVariables["PYTHONIOENCODING"] = "utf-8";
            psi.EnvironmentVariables["PYTHONUTF8"] = "1";
            return psi;
        }

        // First output line of a short command, run without any window (e.g. "ffmpeg -version")
        public static string FirstLine(string exe, string args) {
            using (Process p = Process.Start(Info(exe, args))) {
                string err = null;
                Thread t = new Thread(delegate() { err = p.StandardError.ReadToEnd(); });
                t.IsBackground = true; t.Start();
                string o = p.StandardOutput.ReadToEnd();
                p.WaitForExit(10000); t.Join(2000);
                string all = (o ?? "") + "\n" + (err ?? "");
                foreach (string ln in all.Split('\n')) { if (ln.Trim().Length > 0) return ln.Trim(); }
                return "";
            }
        }

        public ConcurrentQueue<string> Lines = new ConcurrentQueue<string>();
        public volatile bool Running = false;
        public int ExitCode = -1;
        long lastOutput = DateTime.UtcNow.Ticks;
        Process proc;

        public double IdleSeconds { get { return TimeSpan.FromTicks(DateTime.UtcNow.Ticks - Interlocked.Read(ref lastOutput)).TotalSeconds; } }

        public void Start(string exe, string args, string workDir) {
            if (Running) throw new InvalidOperationException("already running");
            ProcessStartInfo psi = Info(exe, args);
            psi.WorkingDirectory = workDir;
            proc = new Process();
            proc.StartInfo = psi;
            proc.OutputDataReceived += OnData;
            proc.ErrorDataReceived += OnData;
            ExitCode = -1;
            Interlocked.Exchange(ref lastOutput, DateTime.UtcNow.Ticks);
            proc.Start();
            Running = true;
            proc.BeginOutputReadLine();
            proc.BeginErrorReadLine();
            Process p = proc;
            Thread t = new Thread(delegate() {
                p.WaitForExit();   // also waits until all redirected output has been read
                try { ExitCode = p.ExitCode; } catch { ExitCode = -1; }
                Running = false;
            });
            t.IsBackground = true;
            t.Start();
        }

        void OnData(object sender, DataReceivedEventArgs e) {
            if (e.Data != null) { Lines.Enqueue(e.Data); Interlocked.Exchange(ref lastOutput, DateTime.UtcNow.Ticks); }
        }

        // Gentle stop, like pressing Ctrl+C (yt-dlp keeps .part files; live recordings are finalized)
        public bool SendCtrlC() {
            if (proc == null || !Running) return false;
            try {
                FreeConsole();
                if (!AttachConsole((uint)proc.Id)) { AttachConsole(0xFFFFFFFF); return false; }
                SetConsoleCtrlHandler(IntPtr.Zero, true);
                bool ok = GenerateConsoleCtrlEvent(0, 0);
                Thread.Sleep(300);
                FreeConsole();
                AttachConsole(0xFFFFFFFF);   // back to the parent's console (keeps Debug.bat output working)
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
$RunnerCached = $true
if (-not ('YtHelper.Runner' -as [type])) {
    $hash = -join ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($RunnerSrc))[0..5] | ForEach-Object { $_.ToString('x2') })
    $dll = Join-Path $AppDir "cache\runner-$hash.dll"
    try {
        if (-not (Test-Path -LiteralPath $dll)) {
            $RunnerCached = $false
            $cacheDir = [IO.Directory]::CreateDirectory((Split-Path -Parent $dll)).FullName
            Get-ChildItem -LiteralPath $cacheDir -Filter 'runner-*.dll' | Remove-Item -ErrorAction SilentlyContinue
            Add-Type -TypeDefinition $RunnerSrc -OutputAssembly $dll -OutputType Library
        }
        if (-not ('YtHelper.Runner' -as [type])) { Add-Type -LiteralPath $dll }
    } catch {
        $RunnerCached = $false
        Remove-Item -LiteralPath $dll -ErrorAction SilentlyContinue
        if (-not ('YtHelper.Runner' -as [type])) { Add-Type -TypeDefinition $RunnerSrc }
    }
}
Mark 'runner'

try { [void][YtHelper.Runner]::SetProcessDPIAware() } catch {}
if ($Hide) { try { [YtHelper.Runner]::HideConsole() } catch {} }
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------
# Languages and settings
# ---------------------------------------------------------------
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
$LangCodes = @($Languages.Keys)
function Get-DefaultLang {
    $c = (Get-Culture).Name
    if ($c -match '^zh-(TW|HK|MO)|Hant') { return 'zh-TW' }
    if ($c -match '^zh') { return 'zh-CN' }
    foreach ($k in @('ja', 'ko', 'es', 'fr', 'de')) { if ($c -like "$k*") { return $k } }
    return 'en'
}
$script:LangCode = 'en'

$Settings = [ordered]@{ OutDir = ''; Mode = 0; Cookie = 0; OpenWhenDone = $true; AutoRetry = $true; Lang = '' }
try {
    $loaded = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($k in @($Settings.Keys)) { if ($null -ne $loaded.$k -and "$($loaded.$k)" -ne '') { $Settings[$k] = $loaded.$k } }
} catch {}
if (-not $Languages.Contains([string]$Settings.Lang)) { $Settings.Lang = Get-DefaultLang }
# default folder, only worked out when nothing is saved (checking a drive can be slow, e.g. an empty DVD drive)
if (-not $Settings.OutDir) { $Settings.OutDir = if ([IO.Directory]::Exists('D:\')) { 'D:\yt-dlp' } else { Join-Path $env:USERPROFILE 'Downloads\yt-dlp' } }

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
    # added later, kept at the end so modes saved in settings.json (by position) still point to the same choice
    @{ Key = 'live_start_1080'; F = (Fmt-Height 1080); X = @('--merge-output-format', 'mp4', '--live-from-start', '--wait-for-video', '5'); Live = $true }
    @{ Key = 'live_now_1080';   F = (Fmt-Height 1080); X = @('--merge-output-format', 'mp4', '--no-live-from-start', '--wait-for-video', '5'); Live = $true }
)
$CookieBrowsers = @('', 'firefox', 'chrome', 'edge', 'brave')   # index 0 = none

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
$Muted    = [System.Drawing.Color]::FromArgb(107, 114, 128)
$BoldControls = [System.Collections.Generic.List[object]]::new()
function Pad($l, $t, $r, $b) { [System.Windows.Forms.Padding]::new($l, $t, $r, $b) }

$form = [System.Windows.Forms.Form]::new()
$form.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = [System.Drawing.Size]::new(760, 600)
$form.Size = [System.Drawing.Size]::new(900, 720)
$form.AutoScaleDimensions = [System.Drawing.SizeF]::new(96, 96)
$form.AutoScaleMode = 'Dpi'

# --- header ---
$header = [System.Windows.Forms.Panel]::new()
$header.Dock = 'Top'; $header.Height = 58; $header.BackColor = $Accent
$title = [System.Windows.Forms.Label]::new()
$title.ForeColor = 'White'; $title.AutoSize = $true; $title.Location = [System.Drawing.Point]::new(18, 13)
$lblTools = [System.Windows.Forms.Label]::new()
$lblTools.ForeColor = [System.Drawing.Color]::FromArgb(219, 234, 254)
# Segoe UI Symbol contains the check marks, so the text is measured correctly and never wraps
$lblTools.Font = [System.Drawing.Font]::new('Segoe UI Symbol', 10)
$lblTools.AutoSize = $true; $lblTools.TextAlign = 'MiddleRight'; $lblTools.Dock = 'Right'; $lblTools.Padding = Pad 0 0 12 0
$langPanel = [System.Windows.Forms.Panel]::new()
$langPanel.Dock = 'Right'; $langPanel.Width = 150; $langPanel.Padding = Pad 0 16 16 0
$cmbLang = [System.Windows.Forms.ComboBox]::new()
$cmbLang.DropDownStyle = 'DropDownList'; $cmbLang.Dock = 'Top'
foreach ($code in $LangCodes) { [void]$cmbLang.Items.Add($Languages[$code].Name) }
$langPanel.Controls.Add($cmbLang)
$header.Controls.AddRange(@($lblTools, $langPanel, $title))

# --- main area ---
$tlp = [System.Windows.Forms.TableLayoutPanel]::new()
$tlp.Dock = 'Fill'; $tlp.Padding = Pad 16 14 16 14; $tlp.ColumnCount = 3
[void]$tlp.ColumnStyles.Add(([System.Windows.Forms.ColumnStyle]::new('AutoSize')))
[void]$tlp.ColumnStyles.Add(([System.Windows.Forms.ColumnStyle]::new('Percent', 100)))
[void]$tlp.ColumnStyles.Add(([System.Windows.Forms.ColumnStyle]::new('AutoSize')))
# Add a control at (col,row), optionally spanning columns
function Put($ctl, $col, $row, $span = 1) { $tlp.Controls.Add($ctl, $col, $row); if ($span -gt 1) { $tlp.SetColumnSpan($ctl, $span) } }

function New-Label {
    $lb = [System.Windows.Forms.Label]::new()
    $lb.AutoSize = $true; $lb.Anchor = 'Left'; $lb.Margin = Pad 0 8 12 8
    $BoldControls.Add($lb)
    return $lb
}
function New-Btn([bool]$primary = $false) {
    $b = [System.Windows.Forms.Button]::new()
    $b.AutoSize = $true; $b.AutoSizeMode = 'GrowAndShrink'; $b.FlatStyle = 'Flat'
    $b.Padding = Pad 10 3 10 3; $b.Margin = Pad 0 4 8 4
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($primary) {
        $b.BackColor = $Accent; $b.ForeColor = 'White'
        $b.FlatAppearance.BorderSize = 0; $b.FlatAppearance.MouseOverBackColor = $AccentDk
        $BoldControls.Add($b)
    } else {
        $b.BackColor = 'White'; $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(209, 213, 219)
    }
    return $b
}
function New-Flow([bool]$wrap) {
    $f = [System.Windows.Forms.FlowLayoutPanel]::new()
    $f.AutoSize = $true; $f.Dock = 'Fill'; $f.WrapContents = $wrap; $f.Margin = Pad 0 0 0 0
    return $f
}
function New-Check($margin) {
    $c = [System.Windows.Forms.CheckBox]::new()
    $c.AutoSize = $true; $c.Margin = $margin
    return $c
}

# row 0: URL
$lblUrl = New-Label
$txtUrl = [System.Windows.Forms.TextBox]::new()
$txtUrl.Multiline = $true; $txtUrl.Height = 64; $txtUrl.Dock = 'Fill'; $txtUrl.ScrollBars = 'Vertical'; $txtUrl.Margin = Pad 0 4 8 4
$btnPaste = New-Btn
Put $lblUrl 0 0; Put $txtUrl 1 0; Put $btnPaste 2 0

# row 1: hint + playlist
$flowHint = New-Flow $false
$lblHint = [System.Windows.Forms.Label]::new()
$lblHint.ForeColor = $Muted; $lblHint.AutoSize = $true; $lblHint.Margin = Pad 0 4 16 4
$chkPlaylist = New-Check (Pad 3 3 3 3)
$chkPlaylist.Visible = $false; $chkPlaylist.ForeColor = [System.Drawing.Color]::FromArgb(180, 83, 9)
$flowHint.Controls.AddRange(@($lblHint, $chkPlaylist))
Put $flowHint 1 1

# row 2: mode
$lblMode = New-Label
$cmbMode = [System.Windows.Forms.ComboBox]::new()
$cmbMode.DropDownStyle = 'DropDownList'; $cmbMode.Dock = 'Fill'; $cmbMode.Margin = Pad 0 4 8 4
foreach ($m in $Modes) { [void]$cmbMode.Items.Add($m.Key) }
Put $lblMode 0 2; Put $cmbMode 1 2

# row 3: output folder
$lblOut = New-Label
$txtOut = [System.Windows.Forms.TextBox]::new()
$txtOut.Dock = 'Fill'; $txtOut.Margin = Pad 0 6 8 4
$btnBrowse = New-Btn
Put $lblOut 0 3; Put $txtOut 1 3; Put $btnBrowse 2 3

# row 4: cookies + options
$lblCookie = New-Label
$flowOpt = New-Flow $true
$cmbCookie = [System.Windows.Forms.ComboBox]::new()
$cmbCookie.DropDownStyle = 'DropDownList'; $cmbCookie.Width = 130; $cmbCookie.Margin = Pad 0 4 16 4
foreach ($c in $CookieBrowsers) { [void]$cmbCookie.Items.Add($c) }
$chkOpen  = New-Check (Pad 0 6 16 4)
$chkRetry = New-Check (Pad 0 6 16 4)
$flowOpt.Controls.AddRange(@($cmbCookie, $chkOpen, $chkRetry))
$tip = [System.Windows.Forms.ToolTip]::new()
Put $lblCookie 0 4; Put $flowOpt 1 4

# row 5: buttons
$flowBtn = New-Flow $true
$flowBtn.Margin = Pad 0 8 0 4
$btnStart = New-Btn $true
$btnStart.Padding = Pad 22 6 22 6
$btnStop = New-Btn; $btnOpen = New-Btn; $btnUpdate = New-Btn; $btnReport = New-Btn
$btnStop.Enabled = $false
$flowBtn.Controls.AddRange(@($btnStart, $btnStop, $btnOpen, $btnUpdate, $btnReport))
Put $flowBtn 0 5 3

# row 6: progress bar
$bar = [System.Windows.Forms.ProgressBar]::new()
$bar.Dock = 'Fill'; $bar.Height = 18; $bar.Maximum = 1000; $bar.Margin = Pad 0 6 0 2
Put $bar 0 6 3

# row 7: status
$lblStatus = [System.Windows.Forms.Label]::new()
$lblStatus.AutoSize = $true; $lblStatus.Margin = Pad 0 4 0 6
$BoldControls.Add($lblStatus)
Put $lblStatus 0 7 3

# row 8: log
$txtLog = [System.Windows.Forms.TextBox]::new()
$txtLog.Multiline = $true; $txtLog.ReadOnly = $true; $txtLog.ScrollBars = 'Both'; $txtLog.WordWrap = $false
$txtLog.Dock = 'Fill'; $txtLog.Font = [System.Drawing.Font]::new('Consolas', 9)
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(17, 24, 39)
$txtLog.ForeColor = [System.Drawing.Color]::FromArgb(209, 213, 219)
Put $txtLog 0 8 3

for ($i = 0; $i -lt 8; $i++) { [void]$tlp.RowStyles.Add(([System.Windows.Forms.RowStyle]::new('AutoSize'))) }
[void]$tlp.RowStyles.Add(([System.Windows.Forms.RowStyle]::new('Percent', 100)))
$tlp.RowCount = 9
$form.Controls.Add($tlp)
$form.Controls.Add($header)

# ---------------------------------------------------------------
# State and helpers
# ---------------------------------------------------------------
$Runner = [YtHelper.Runner]::new()
$script:Job = $null            # 'download' / 'setup'
$script:UserStopped = $false
$script:LastArgs = $null
$script:LastExe = $null
$script:Retries = 0
$script:InProgress = $false    # was the last line a progress line (for stall detection)
$script:IsLive = $false
$script:ItemInfo = ''
$script:StopAt = $null
$script:PendingRetry = $false
$script:ErrPrefix = ''         # yt-dlp sometimes prints "ERROR: " and the message on the next line
$script:Sw = $null
$script:PrintFile = $null
$script:StatusKey = 'status_ready'   # used to re-translate the idle status line on language change
$script:LastReport = $null
$LogBuf = [System.Text.StringBuilder]::new()
$JobLog = [System.Collections.Generic.List[string]]::new()

function Log([string]$s) { [void]$LogBuf.AppendLine($s); $JobLog.Add($s) }
function Set-Status([string]$text, [string]$key = $null) { $lblStatus.Text = $text; $script:StatusKey = $key }
function Msg([string]$text, [string]$caption = 'yt-dlp helper', [string]$buttons = 'OK', [string]$icon = 'Information') {
    return [System.Windows.Forms.MessageBox]::Show($form, $text, $caption, $buttons, $icon)
}
function Open-Folder([string]$p) { if ($p -and [IO.Directory]::Exists($p)) { Start-Process explorer.exe (Q $p) } }

# Windows notification (bottom-right)
$Notify = [System.Windows.Forms.NotifyIcon]::new()
try { $Notify.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon((Join-Path $PSHOME 'powershell.exe')) } catch { $Notify.Icon = [System.Drawing.SystemIcons]::Information }
$Notify.Visible = $true
$Notify.Add_BalloonTipClicked({ Open-Folder $txtOut.Text.Trim() })
$Notify.Add_DoubleClick({ $form.WindowState = 'Normal'; $form.Activate() })
function Show-Notify([string]$title, [string]$text, [string]$icon = 'Info') {
    if ($text.Length -gt 250) { $text = $text.Substring(0, 247) + '…' }
    try { $Notify.ShowBalloonTip(10000, $title, $text, $icon) } catch {}
}

function Format-Size([double]$b) {
    foreach ($u in @(@('GB', 1GB, 'N2'), @('MB', 1MB, 'N1'), @('KB', 1KB, 'N0'))) {
        if ($b -ge $u[1]) { return ("{0:$($u[2])} $($u[0])" -f ($b / $u[1])) }
    }
    return ('{0:N0} B' -f $b)
}
function Format-Duration([TimeSpan]$t) {
    if ($t.TotalHours -ge 1) { return (T 'dur_hms' ([int][Math]::Floor($t.TotalHours)) $t.Minutes $t.Seconds) }
    if ($t.TotalMinutes -ge 1) { return (T 'dur_ms' $t.Minutes $t.Seconds) }
    return (T 'dur_s' ('{0:N1}' -f $t.TotalSeconds))
}
function Format-Eta([double]$sec) {
    $t = [TimeSpan]::FromSeconds($sec); $h = [int][Math]::Floor($t.TotalHours)
    if ($h -gt 0) { return ('{0}:{1:00}:{2:00}' -f $h, $t.Minutes, $t.Seconds) }
    return ('{0:00}:{1:00}' -f $t.Minutes, $t.Seconds)
}
# yt-dlp prints "NA" for missing values; anything that is not a number becomes $null
function Num([string]$s) {
    $d = 0.0
    if ([double]::TryParse($s, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    return $null
}

# Files yt-dlp actually finished (one path per line, written by --print-to-file)
function Get-DoneFiles {
    $list = @()
    if ($script:PrintFile -and (Test-Path -LiteralPath $script:PrintFile)) {
        $list = @(Get-Content -LiteralPath $script:PrintFile -Encoding UTF8 | Where-Object { $_ } | Select-Object -Unique |
            Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Item -LiteralPath $_ })
    }
    return ,$list
}

function Refresh-Tools {
    $t = @{}
    $parts = foreach ($n in @('yt-dlp', 'ffmpeg', 'deno')) {
        $t[$n] = Find-Tool $n $BinDir
        "$n $(if ($t[$n]) { '✓' } else { '✗' })"
    }
    $lblTools.Text = $parts -join '   '
    return $t
}

function Set-Busy([bool]$busy) {
    foreach ($c in @($btnStart, $btnUpdate, $cmbMode, $txtOut, $btnBrowse, $cmbCookie, $chkPlaylist, $cmbLang)) { $c.Enabled = -not $busy }
    $btnStop.Enabled = $busy
    $txtUrl.ReadOnly = $busy
}

# Every http(s) link in the box; several per line are fine, duplicates are dropped
function Get-Urls { return @($txtUrl.Text -split '\s+' | Where-Object { $_ -match '^https?://\S+$' } | Select-Object -Unique) }

function Update-PlaylistUi {
    $urls = Get-Urls
    $hasList = @($urls | Where-Object { $_ -match '[?&]list=' }).Count -gt 0
    $chkPlaylist.Visible = $hasList
    if (-not $hasList) { $chkPlaylist.Checked = $false }
    $n = $urls.Count
    $lblHint.Text = if ($n -gt 1) { T 'hint_count' $n } elseif ($hasList) { T 'hint_playlist' } else { T 'hint_default' }
}

# Creates the output folder if needed; returns its path, or $null after telling the user what is wrong
function Get-OutDir {
    $out = $txtOut.Text.Trim()
    if (-not $out) { [void](Msg (T 'msg_no_out')); return $null }
    try { [void][IO.Directory]::CreateDirectory($out); return $out }
    catch { [void](Msg (T 'msg_mkdir_fail' $out) 'yt-dlp helper' 'OK' 'Warning'); return $null }
}

# ---------------------------------------------------------------
# Apply language to every control (can be called again at runtime)
# ---------------------------------------------------------------
$TextKeys = @(
    @($lblUrl, 'lbl_url'), @($lblMode, 'lbl_mode'), @($lblOut, 'lbl_out'), @($lblCookie, 'lbl_cookies'),
    @($btnPaste, 'btn_paste'), @($btnBrowse, 'btn_browse'), @($btnStart, 'btn_start'), @($btnStop, 'btn_stop'),
    @($btnOpen, 'btn_open'), @($btnUpdate, 'btn_update'), @($btnReport, 'btn_report'),
    @($chkPlaylist, 'chk_playlist'), @($chkOpen, 'chk_open'), @($chkRetry, 'chk_retry'),
    @($form, 'app_title'), @($title, 'app_title'), @($Notify, 'app_title')
)
function Apply-Language([string]$code) {
    $data = Load-Lang $code
    if (-not $data) { $code = 'en'; $data = $LangEn }
    $script:LangData = $data
    $script:LangCode = $code

    $fam = $Languages[$code].Font
    $form.Font = [System.Drawing.Font]::new($fam, 10)
    $bold = [System.Drawing.Font]::new($fam, 10, [System.Drawing.FontStyle]::Bold)
    foreach ($ctl in $BoldControls) { $ctl.Font = $bold }
    $title.Font = [System.Drawing.Font]::new($fam, 15, [System.Drawing.FontStyle]::Bold)

    foreach ($p in $TextKeys) { $p[0].Text = T $p[1] }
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

function Save-All {
    $Settings.OutDir = $txtOut.Text.Trim()
    $Settings.Mode = $cmbMode.SelectedIndex
    $Settings.Cookie = $cmbCookie.SelectedIndex
    $Settings.OpenWhenDone = $chkOpen.Checked
    $Settings.AutoRetry = $chkRetry.Checked
    $Settings.Lang = $script:LangCode
    try { $Settings | ConvertTo-Json | Set-Content -LiteralPath $SettingsPath -Encoding UTF8 } catch {}
}

# apply saved settings
$txtOut.Text = $Settings.OutDir
$cmbMode.SelectedIndex = [Math]::Min([Math]::Max([int]$Settings.Mode, 0), $Modes.Count - 1)
$cmbCookie.SelectedIndex = [Math]::Min([Math]::Max([int]$Settings.Cookie, 0), $CookieBrowsers.Count - 1)
$chkOpen.Checked = [bool]$Settings.OpenWhenDone
$chkRetry.Checked = [bool]$Settings.AutoRetry
$cmbLang.SelectedIndex = [Array]::IndexOf($LangCodes, [string]$Settings.Lang)
Apply-Language ([string]$Settings.Lang)

# ---------------------------------------------------------------
# Jobs
# ---------------------------------------------------------------
function Start-Runner([string]$exe, [string]$argStr, [string]$dir) {
    Set-Busy $true
    $bar.Style = 'Marquee'
    # if it can't start, the timer sees "not running" and reports it like any other failure
    try { $Runner.Start($exe, $argStr, $dir) } catch { Log ('[UI] ' + $_.Exception.Message) }
}

function Start-Setup {
    $script:Job = 'setup'
    $script:UserStopped = $false
    $JobLog.Clear()
    $script:Sw = [System.Diagnostics.Stopwatch]::StartNew()
    Log (T 'log_setup_header')
    Set-Status (T 'status_setup')
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Runner $ps ('-NoProfile -ExecutionPolicy Bypass -File ' + (Q (Join-Path $AppDir 'setup.ps1')) + ' -BinDir ' + (Q $BinDir) + ' -Lang ' + $script:LangCode) $AppDir
}

function Build-Args($tools, [string]$out) {
    $m = $Modes[$cmbMode.SelectedIndex]
    $a = [System.Collections.Generic.List[string]]::new()
    # machine-readable progress (raw numbers, "NA" when unknown), at most 2 updates per second
    $a.AddRange([string[]]@('--newline', '--progress-delta', '0.5', '--progress-template',
        'download:[P]%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(progress.eta)s|%(progress.fragment_index)s|%(progress.fragment_count)s'))
    # anti-stall: timeouts, retries, moderate concurrency
    $a.AddRange([string[]]@('-N', '4', '--socket-timeout', '20', '--retries', '10', '--fragment-retries', '10',
        '--retry-sleep', 'fragment:exp=1:20', '--extractor-retries', '3'))
    # force UTF-8 output: otherwise yt-dlp may print in the system code page and Chinese titles show up garbled in the log
    $a.AddRange([string[]]@('--encoding', 'utf-8'))
    # Bilibili's backup CDN rejects requests without a Range header (HTTP 567, yt-dlp issue #17847); chunked downloads always send one
    if (@(Get-Urls | Where-Object { $_ -match '(?i)^https?://([^/]+\.)?(bilibili\.com|b23\.tv)/' }).Count -gt 0) {
        $a.AddRange([string[]]@('--http-chunk-size', '10M'))
    }
    $a.AddRange([string[]]@('--windows-filenames', '--no-mtime', '--embed-metadata', '--embed-thumbnail', '--convert-thumbnails', 'jpg'))
    if ($tools['ffmpeg']) { $a.AddRange([string[]]@('--ffmpeg-location', (Split-Path -Parent $tools['ffmpeg']))) }
    if ($tools['deno'])   { $a.AddRange([string[]]@('--js-runtimes', ('deno:' + $tools['deno']))) }
    if ($cmbCookie.SelectedIndex -gt 0) { $a.AddRange([string[]]@('--cookies-from-browser', $CookieBrowsers[$cmbCookie.SelectedIndex])) }
    if ($chkPlaylist.Visible) { $a.Add($(if ($chkPlaylist.Checked) { '--yes-playlist' } else { '--no-playlist' })) }
    $a.AddRange([string[]]@('-P', $out, '-o', '%(playlist_title&{}/|)s%(playlist_index&{:02d} - |)s%(title)s.%(ext)s'))
    $a.AddRange([string[]]@('--print-to-file', 'after_move:filepath', $script:PrintFile))
    $a.AddRange([string[]]@('-f', $m.F))
    $a.AddRange([string[]]$m.X)
    $a.Add('--')
    foreach ($u in (Get-Urls)) { $a.Add($u) }
    return (($a | ForEach-Object { Q $_ }) -join ' ')
}

function Start-Download {
    $tools = Refresh-Tools
    if (-not $tools['yt-dlp']) {
        if ((Msg (T 'msg_no_ytdlp') (T 'title_missing') 'YesNo' 'Question') -eq 'Yes') { Start-Setup }
        return
    }
    if ((Get-Urls).Count -eq 0) { [void](Msg (T 'msg_no_url') (T 'title_no_url')); return }
    $out = Get-OutDir
    if (-not $out) { return }
    if ($chkPlaylist.Visible -and $chkPlaylist.Checked) {
        if ((Msg (T 'msg_playlist_confirm') (T 'title_playlist') 'YesNo' 'Warning') -ne 'Yes') { return }
    }
    $JobLog.Clear()
    if (-not $tools['ffmpeg']) { Log (T 'log_warn_ffmpeg') }
    if (-not $tools['deno'])   { Log (T 'log_warn_deno') }

    $script:PrintFile = Join-Path $env:TEMP ('ytdlp-helper-' + [Guid]::NewGuid().ToString('N') + '.txt')
    $script:LastExe = $tools['yt-dlp']
    $script:LastArgs = Build-Args $tools $out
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
    $script:ErrPrefix = ''
    Set-Status (T 'status_fetching')
    Start-Runner $script:LastExe $script:LastArgs $txtOut.Text.Trim()
}

function Handle-Line([string]$line) {
    $line = $line -replace ([string][char]27 + '\[[0-9;]*m'), ''
    if ($line -match '^(ERROR|WARNING):\s*$') { $script:ErrPrefix = $line.Trim() + ' '; return }
    if ($script:ErrPrefix -and -not $line.StartsWith('[P]')) {
        if ($line.Trim()) { $line = $script:ErrPrefix + $line.Trim(); $script:ErrPrefix = '' } else { return }
    }
    if ($line.StartsWith('[P]')) {
        # downloaded|total|estimate|speed|eta|fragment|fragments
        $p = $line.Substring(3).Split('|')
        $done = Num $p[0]; $total = Num $p[1]
        if (-not ($total -gt 0)) { $total = Num $p[2] }
        if ($total -gt 0 -and $null -ne $done) {
            $pct = [Math]::Min(100.0, $done * 100.0 / $total)
            $bar.Style = 'Continuous'
            $bar.Value = [int]($pct * 10)
            $script:InProgress = ($pct -lt 100)
            $txt = T 'st_downloading' ('{0:N1}%' -f $pct)
        } else {
            $bar.Style = 'Marquee'
            $script:InProgress = $true
            $txt = T 'st_downloading_plain'
            if ($p.Count -gt 5 -and $p[5] -match '^\d+$') {
                $txt += ' ' + (T 'st_fragment' ($p[5] + $(if ($p.Count -gt 6 -and $p[6] -match '^\d+$') { '/' + $p[6] })))
            }
        }
        $size = if ($total -gt 0) { $total } else { $done }
        if ($size -gt 0) { $txt += '   ' + (T 'st_size' (Format-Size $size)) }
        $speed = Num $p[3]
        if ($speed -gt 0) { $txt += '   ' + (T 'st_speed' ((Format-Size $speed) + '/s')) }
        $eta = Num $p[4]
        if ($eta -gt 0) { $txt += '   ' + (T 'st_eta' (Format-Eta $eta)) }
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
$Diagnoses = [ordered]@{
    bot      = 'Sign in to confirm you.?re not a bot'
    age      = 'Sign in to confirm your age|age.restricted|inappropriate for some users'
    private  = 'Private video|members.only|available to this channel.s members|Join this channel'
    gone     = 'Video unavailable|This video has been removed|not available in your country|blocked it in your country'
    live     = 'This live event will begin|Premieres in|live event has ended'
    bili567  = 'HTTP Error 567'
    js       = 'No supported JavaScript runtime|challenge solving failed|nsig extraction failed|Signature extraction failed|jsc.*(fail|error)'
    '403'    = 'HTTP Error 403|Forbidden'
    '429'    = 'HTTP Error 429|Too Many Requests'
    format   = 'Requested format is not available'
    ffmpeg   = 'ffmpeg (is )?not (found|installed)|ffprobe and ffmpeg not found|Postprocessing: .*ffmpeg'
    postproc = 'Postprocessing|Conversion failed|Error opening output file'
    cookies  = 'Could not copy .*cookie database|Failed to decrypt|cookies from browser|could not find .* cookies database|DPAPI'
    disk     = 'Errno 28|No space left'
    locked   = 'WinError 5|WinError 32|Permission denied|being used by another process'
    network  = 'timed out|getaddrinfo failed|Connection reset|WinError 10054|WinError 10060|Remote end closed|Unable to download webpage|Read timed out'
    url      = 'Unsupported URL|is not a valid URL'
}

function Get-ToolVersion([string]$exe, [string]$arg) {
    if (-not $exe) { return (T 'rep_notfound') }
    # run without a window: after a Stop the GUI may have no console, and "& exe" would flash one
    try { return ([YtHelper.Runner]::FirstLine($exe, $arg) + "  [$exe]") } catch { return (T 'rep_readfail') + " [$exe]" }
}

function Report-Failure([string]$kind, $code) {
    $lines = @($JobLog)
    # match only errors/warnings so normal info lines (e.g. "[jsc:deno] Solving...") are not misread as problems
    $allErr = @($lines | Where-Object { $_ -match '^(ERROR|WARNING)|Traceback|Exception|\[UI\]|\[setup-fail\]' })
    $errLines = @($allErr | Select-Object -Last 25)
    $text = $allErr -join "`n"

    $found = @($Diagnoses.Keys | Where-Object { $text -match $Diagnoses[$_] })
    if ($script:Retries -ge 3) { $found += 'stuck' }
    $diagText = if ($found.Count -gt 0) {
        ($found | Select-Object -First 3 | ForEach-Object { '- ' + (T ('diag_' + $_ + '_t')) + ': ' + (T ('diag_' + $_ + '_f')) }) -join "`r`n"
    } elseif ($kind -eq 'manual' -and $errLines.Count -eq 0) { '- ' + (T 'diag_none')
    } else { '- ' + (T 'diag_unknown') }

    Set-Status (T 'status_making_report')
    [System.Windows.Forms.Application]::DoEvents()
    $tools = Refresh-Tools
    $elapsed = if ($script:Sw) { Format-Duration $script:Sw.Elapsed } else { '?' }
    $plText = if (-not $chkPlaylist.Visible) { T 'pl_none' } elseif ($chkPlaylist.Checked) { T 'pl_whole' } else { T 'pl_single' }
    $r = [System.Collections.Generic.List[string]]::new()
    $r.AddRange([string[]]@(
        (T 'rep_header'), (T 'rep_time' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')),
        (T 'rep_meta' (T ('rep_kind_' + $kind)) $code $elapsed $script:Retries), '',
        (T 'rep_diag'), $diagText, '',
        (T 'rep_env'),
        "Windows: $([Environment]::OSVersion.VersionString)   PowerShell: $($PSVersionTable.PSVersion)   UI: $($script:LangCode) / $((Get-Culture).Name)",
        ('yt-dlp: ' + (Get-ToolVersion $tools['yt-dlp'] '--version')),
        ('ffmpeg: ' + (Get-ToolVersion $tools['ffmpeg'] '-version')),
        ('deno: ' + (Get-ToolVersion $tools['deno'] '--version')), '',
        (T 'rep_settings'), (T 'rep_mode' $cmbMode.Text), (T 'rep_cookies_pl' $cmbCookie.Text $plText),
        (T 'rep_out' $txtOut.Text.Trim()), (T 'rep_urls' ((Get-Urls) -join '  '))))
    if ($kind -eq 'download' -and $script:LastArgs) { $r.Add((T 'rep_args' $script:LastArgs)) }
    $r.AddRange([string[]]@('', (T 'rep_errors')))
    if ($errLines.Count -gt 0) { $r.AddRange([string[]]$errLines) } else { $r.Add((T 'rep_no_errors')) }
    $r.AddRange([string[]]@('', (T 'rep_last')))
    $r.AddRange([string[]]@($lines | Select-Object -Last 120))
    $report = ($r -join "`r`n") + "`r`n"

    $path = $null
    try {
        [void][IO.Directory]::CreateDirectory($ReportDir)
        $path = Join-Path $ReportDir ('report-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
        Set-Content -LiteralPath $path -Value $report -Encoding UTF8
        $script:LastReport = $path
        # keep only the latest 20
        Get-ChildItem -LiteralPath $ReportDir -Filter 'report-*.txt' | Sort-Object Name -Descending | Select-Object -Skip 20 | Remove-Item -ErrorAction SilentlyContinue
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
    if ((Msg (T 'msg_fail_body' ($diagText -replace "`r`n", "`n")) (T ('title_report_' + $kind)) 'YesNo' 'Warning') -eq 'Yes' -and $path) {
        Start-Process notepad.exe (Q $path)
    }
}

function Finish-Job {
    $code = $Runner.ExitCode
    $bar.Style = 'Continuous'
    if ($script:Job -eq 'setup') {
        Refresh-Tools | Out-Null
        $bar.Value = 0
        Set-Busy $false
        $script:Job = $null
        if ($script:UserStopped) { Set-Status (T 'status_setup_stopped') 'status_setup_stopped' }
        elseif ($code -eq 0) { Set-Status (T 'status_setup_ok') 'status_setup_ok' }
        else { Set-Status (T 'status_setup_fail'); Report-Failure 'setup' $code }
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
        Set-Status (T $(if ($script:IsLive) { 'status_stopped_live' } else { 'status_stopped' }))
        Log (T 'log_stopped_sum' $summary)
        Show-Notify (T 'notify_stopped_title') $summary 'Warning'
    } elseif ($code -eq 0) {
        $bar.Value = 1000
        Set-Status (T 'status_done' $summary)
        Log (T 'log_done')
        Log ('  ' + $summary)
        foreach ($f in $files) { Log ('  - ' + $f.Name + '   ' + (Format-Size $f.Length)) }
        if ($script:Retries -gt 0) { Log (T 'log_retried' $script:Retries) }
        $body = (@($summary) + @($files | ForEach-Object { $_.Name })) -join "`n"
        Show-Notify (T 'notify_done_title') $body 'Info'
        if ($chkOpen.Checked) { Open-Folder $txtOut.Text.Trim() }
        [System.Media.SystemSounds]::Asterisk.Play()
    } else {
        Set-Status (T 'status_failed' $code)
        $failBody = T 'sum_elapsed' $durText
        if ($n -gt 0) { $failBody = (T 'notify_failed_partial' $n (Format-Size $total)) + $failBody }
        Show-Notify (T 'notify_failed_title') ($failBody + "`n" + (T 'notify_failed_tail')) 'Error'
        [System.Media.SystemSounds]::Hand.Play()
        Report-Failure 'download' $code
    }
    if ($script:PrintFile) { Remove-Item -LiteralPath $script:PrintFile -ErrorAction SilentlyContinue }
}

# Timer: move background output onto the UI every 0.1 s
$timer = [System.Windows.Forms.Timer]::new()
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
            if ($script:StopAt -and $Runner.Running -and [DateTime]::UtcNow -gt $script:StopAt) { $Runner.Kill(); $script:StopAt = $null }
            # stall detection: downloading, but no output for 90 s
            if ($script:Job -eq 'download' -and $Runner.Running -and $script:InProgress -and -not $script:IsLive -and
                -not $script:UserStopped -and -not $script:PendingRetry -and $Runner.IdleSeconds -gt 90) {
                if ($chkRetry.Checked -and $script:Retries -lt 3) {
                    $script:Retries++
                    $script:PendingRetry = $true
                    Log (T 'log_stall')
                    $Runner.Kill()
                } else {
                    Set-Status (T 'status_stall')
                }
            }
            if (-not $Runner.Running -and $Runner.Lines.IsEmpty) { $script:StopAt = $null; Finish-Job }
        }
    } catch {
        Log ('[UI] ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber)
    }
})

# A shortcut next to Start.bat that opens the app with no console window at all
# (conhost --headless runs PowerShell without creating a window; Windows 10 1809+ / 11)
function Update-Shortcut {
    try {
        $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
        if (-not (Test-Path -LiteralPath $conhost)) { return }
        $argStr = '--headless ' + (Q (Join-Path $PSHOME 'powershell.exe')) + ' -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ' + (Q (Join-Path $AppDir 'YtDlpHelper.ps1')) + ' -Hide'
        $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $RootDir 'yt-dlp helper.lnk'))
        if ($lnk.TargetPath -eq $conhost -and $lnk.Arguments -eq $argStr) { return }
        $lnk.TargetPath = $conhost
        $lnk.Arguments = $argStr
        $lnk.WorkingDirectory = $RootDir
        $lnk.IconLocation = (Join-Path $PSHOME 'powershell.exe') + ',0'
        $lnk.Description = T 'app_title'
        $lnk.Save()
    } catch {}
}

# ---------------------------------------------------------------
# Events
# ---------------------------------------------------------------
$txtUrl.Add_TextChanged({ Update-PlaylistUi })
$cmbLang.Add_SelectedIndexChanged({
    $code = $LangCodes[$cmbLang.SelectedIndex]
    if ($code -and $code -ne $script:LangCode) { Apply-Language $code; Save-All }
})
$btnPaste.Add_Click({
    $t = [System.Windows.Forms.Clipboard]::GetText()
    if ($t) { $txtUrl.Text = $t.Trim(); $txtUrl.SelectionStart = $txtUrl.TextLength }
})
$btnBrowse.Add_Click({
    $dlg = [System.Windows.Forms.FolderBrowserDialog]::new()
    $dlg.Description = T 'folder_dialog'
    $cur = $txtOut.Text.Trim()
    if ($cur -and [IO.Directory]::Exists($cur)) { $dlg.SelectedPath = $cur }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtOut.Text = $dlg.SelectedPath; Save-All }
})
$btnOpen.Add_Click({ $p = Get-OutDir; if ($p) { Open-Folder $p } })
$btnStart.Add_Click({ Start-Download })
$btnUpdate.Add_Click({ Start-Setup })
$btnReport.Add_Click({
    if ($script:LastReport -and (Test-Path -LiteralPath $script:LastReport)) {
        try { [System.Windows.Forms.Clipboard]::SetText((Get-Content -LiteralPath $script:LastReport -Raw -Encoding UTF8)) } catch {}
        Start-Process notepad.exe (Q $script:LastReport)
        Set-Status (T 'status_report_copied')
    } elseif ($JobLog.Count -gt 0) {
        Report-Failure 'manual' $Runner.ExitCode
    } else {
        [void](Msg (T 'msg_no_report') (T 'title_report_manual'))
    }
})
$btnStop.Add_Click({
    if (-not $Runner.Running) { return }
    $script:UserStopped = $true
    $script:PendingRetry = $false
    Set-Status (T 'status_stopping')
    if ($Runner.SendCtrlC()) { $script:StopAt = [DateTime]::UtcNow.AddSeconds($(if ($script:IsLive) { 20 } else { 6 })) }
    else { $Runner.Kill() }
})
$form.Add_Shown({
    # bring the window to the front and paint it before doing anything else
    $form.TopMost = $true; $form.Activate(); $form.TopMost = $false
    $form.Refresh()
    Mark 'shown'
    $m = $BootMarks
    Log ('[startup] {0:N2} s = PowerShell {1:N2} + WinForms {2:N2} + runner {3:N2}{4} + UI {5:N2} + show {6:N2}' -f ($BootPs + $m.shown), $BootPs,
        $m.winforms, ($m.runner - $m.winforms), $(if ($RunnerCached) { ' (cached)' } else { ' (compiled)' }), ($m.ui - $m.runner), ($m.shown - $m.ui))
    $tools = Refresh-Tools
    Log (T 'log_welcome')
    $missing = @('yt-dlp', 'ffmpeg', 'deno' | Where-Object { -not $tools[$_] })
    if ($missing.Count -gt 0 -and (Msg (T 'msg_missing' ($missing -join ', ')) (T 'title_first_run') 'YesNo' 'Question') -eq 'Yes') { Start-Setup }
    # if the clipboard already holds a YouTube URL, fill it in
    try {
        $c = [System.Windows.Forms.Clipboard]::GetText()
        if ($c -match '^https?://(www\.|m\.|music\.)?(youtube\.com|youtu\.be)/' -and -not $txtUrl.Text) { $txtUrl.Text = $c.Trim() }
    } catch {}
    $txtUrl.Focus()
    Update-Shortcut
})
$form.Add_FormClosing({
    param($s, $e)
    if ($Runner.Running) {
        if ((Msg (T 'msg_close_confirm') (T 'title_confirm') 'YesNo' 'Warning') -ne 'Yes') { $e.Cancel = $true; return }
        $Runner.Kill()
    }
    $timer.Stop()
    Save-All
    $Notify.Visible = $false
    $Notify.Dispose()
})

$timer.Start()
Mark 'ui'
# Application.Run instead of ShowDialog so the window isn't owned by the hidden console
[System.Windows.Forms.Application]::Run($form)
