# yt-dlp 下載助手（視窗版）
# 由上一層的 Start.bat 啟動。需要 Windows 10/11 內建的 Windows PowerShell 5.1。

param([switch]$Hide)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# 啟動失敗時跳出訊息（因為主視窗是隱藏主控台啟動的，不然會什麼都看不到）
trap {
    try {
        $rd = Join-Path $PSScriptRoot 'reports'
        if (-not (Test-Path $rd)) { New-Item -ItemType Directory -Path $rd | Out-Null }
        $crash = "yt-dlp 下載助手 啟動錯誤報告`r`n時間：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')`r`nWindows：$([Environment]::OSVersion.VersionString)`r`nPowerShell：$($PSVersionTable.PSVersion)`r`n`r`n錯誤：$($_.Exception.Message)`r`n位置：$($_.InvocationInfo.PositionMessage)`r`n`r`n$($_.ScriptStackTrace)"
        $cp = Join-Path $rd ('crash-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
        Set-Content -Path $cp -Value $crash -Encoding UTF8
        [System.Windows.Forms.Clipboard]::SetText($crash)
    } catch {}
    [void][System.Windows.Forms.MessageBox]::Show("錯誤報告已複製到剪貼簿，可以直接貼給 Claude。`n`n" + "程式發生錯誤：`n`n$($_.Exception.Message)`n`n位置：$($_.InvocationInfo.PositionMessage)`n`n可以改用「Debug.bat」啟動查看詳細訊息。", 'yt-dlp 下載助手', 'OK', 'Error')
    exit 1
}

$AppDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir = Split-Path -Parent $AppDir
$BinDir  = Join-Path $RootDir 'bin'
$SettingsPath = Join-Path $AppDir 'settings.json'

# ---------------------------------------------------------------
# 背景執行外部程式的小幫手（C#）：輸出放進佇列，由介面計時器取出，介面就不會凍結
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

        // 像在命令列按 Ctrl+C 一樣溫和地停止（yt-dlp 會保留 .part，直播會收尾存檔）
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

        // 強制結束（連同 ffmpeg 等子程序）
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
# 設定
# ---------------------------------------------------------------
$DefaultOut = if (Test-Path 'D:\') { 'D:\yt-dlp' } else { Join-Path $env:USERPROFILE 'Downloads\yt-dlp' }
$Settings = [ordered]@{ OutDir = $DefaultOut; Mode = 0; Cookie = 0; OpenWhenDone = $true; AutoRetry = $true }
if (Test-Path $SettingsPath) {
    try {
        $loaded = Get-Content $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in @($Settings.Keys)) { if ($null -ne $loaded.$k) { $Settings[$k] = $loaded.$k } }
    } catch {}
}
function Save-Settings {
    try { ($Settings | ConvertTo-Json) | Set-Content -Path $SettingsPath -Encoding UTF8 } catch {}
}

# ---------------------------------------------------------------
# 下載模式
# ---------------------------------------------------------------
function Fmt-Height($h) { "bv*[height<=$h][ext=mp4]+ba[ext=m4a]/b[height<=$h][ext=mp4]/bv*[height<=$h]+ba/b[height<=$h]" }
$Modes = @(
    @{ Name = '影片｜最高畫質（MP4，不相容時改 MKV）'; F = 'bv*+ba/b';      X = @('--merge-output-format', 'mp4/mkv'); Live = $false }
    @{ Name = '影片｜1080p MP4';                   F = (Fmt-Height 1080); X = @('--merge-output-format', 'mp4'); Live = $false }
    @{ Name = '影片｜720p MP4';                    F = (Fmt-Height 720);  X = @('--merge-output-format', 'mp4'); Live = $false }
    @{ Name = '影片｜480p MP4（省空間）';           F = (Fmt-Height 480);  X = @('--merge-output-format', 'mp4'); Live = $false }
    @{ Name = '音樂｜MP3（最佳音質轉檔）';           F = 'ba/b';            X = @('-x', '--audio-format', 'mp3', '--audio-quality', '0'); Live = $false }
    @{ Name = '音樂｜M4A（原始音質，不轉檔）';       F = 'ba[ext=m4a]/ba';  X = @(); Live = $false }
    @{ Name = '直播｜從最開頭下載（720p）';          F = (Fmt-Height 720);  X = @('--merge-output-format', 'mp4', '--live-from-start', '--wait-for-video', '5'); Live = $true }
    @{ Name = '直播｜從現在開始錄（720p）';          F = (Fmt-Height 720);  X = @('--merge-output-format', 'mp4', '--no-live-from-start', '--wait-for-video', '5'); Live = $true }
)
$CookieChoices = @('不使用', 'firefox', 'chrome', 'edge', 'brave')

# ---------------------------------------------------------------
# 工具路徑：優先用 bin 資料夾，沒有再找系統 PATH
# ---------------------------------------------------------------
function Find-Tool([string]$name) {
    $local = Join-Path $BinDir "$name.exe"
    if (Test-Path $local) { return $local }
    $c = Get-Command "$name.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    return $null
}

# 命令列參數加引號（處理空白、引號與結尾反斜線）
function Q([string]$s) {
    if ($s -notmatch '[\s"]' -and $s -ne '') { return $s }
    $s = $s -replace '(\\*)"', '$1$1\"'
    $s = $s -replace '(\\+)$', '$1$1'
    return '"' + $s + '"'
}

# ---------------------------------------------------------------
# 介面
# ---------------------------------------------------------------
$Accent   = [System.Drawing.Color]::FromArgb(37, 99, 235)
$AccentDk = [System.Drawing.Color]::FromArgb(29, 78, 216)
$Bg       = [System.Drawing.Color]::FromArgb(246, 247, 249)
$Muted    = [System.Drawing.Color]::FromArgb(107, 114, 128)
$UiFont   = New-Object System.Drawing.Font('Microsoft JhengHei UI', 10)
$UiBold   = New-Object System.Drawing.Font('Microsoft JhengHei UI', 10, [System.Drawing.FontStyle]::Bold)
$MonoFont = New-Object System.Drawing.Font('Consolas', 9)

$form = New-Object System.Windows.Forms.Form
$form.Text = 'yt-dlp 下載助手'
$form.Font = $UiFont
$form.BackColor = $Bg
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object System.Drawing.Size(720, 600)
$form.Size = New-Object System.Drawing.Size(860, 720)
$form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$form.AutoScaleMode = 'Dpi'
$form.ShowInTaskbar = $true

# --- 頂部標題列 ---
$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'; $header.Height = 58; $header.BackColor = $Accent
$title = New-Object System.Windows.Forms.Label
$title.Text = 'yt-dlp 下載助手'
$title.ForeColor = 'White'
$title.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 15, [System.Drawing.FontStyle]::Bold)
$title.AutoSize = $true; $title.Location = New-Object System.Drawing.Point(18, 13)
$lblTools = New-Object System.Windows.Forms.Label
$lblTools.ForeColor = [System.Drawing.Color]::FromArgb(219, 234, 254)
$lblTools.AutoSize = $false; $lblTools.TextAlign = 'MiddleRight'
$lblTools.Dock = 'Right'; $lblTools.Width = 420; $lblTools.Padding = New-Object System.Windows.Forms.Padding(0, 0, 18, 0)
$header.Controls.Add($lblTools); $header.Controls.Add($title)

# --- 主區塊 ---
$tlp = New-Object System.Windows.Forms.TableLayoutPanel
$tlp.Dock = 'Fill'
$tlp.Padding = New-Object System.Windows.Forms.Padding(16, 14, 16, 14)
$tlp.ColumnCount = 3
[void]$tlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
[void]$tlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
[void]$tlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))

function New-Label([string]$text) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $true; $l.Font = $UiBold
    $l.Anchor = 'Left'; $l.Margin = New-Object System.Windows.Forms.Padding(0, 8, 12, 8)
    return $l
}
function New-Btn([string]$text, [bool]$primary = $false) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.AutoSize = $true; $b.FlatStyle = 'Flat'
    $b.Padding = New-Object System.Windows.Forms.Padding(10, 3, 10, 3)
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 4)
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($primary) {
        $b.BackColor = $Accent; $b.ForeColor = 'White'; $b.Font = $UiBold
        $b.FlatAppearance.BorderSize = 0
        $b.FlatAppearance.MouseOverBackColor = $AccentDk
    } else {
        $b.BackColor = 'White'
        $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(209, 213, 219)
    }
    return $b
}

# 列 0：網址
$txtUrl = New-Object System.Windows.Forms.TextBox
$txtUrl.Multiline = $true; $txtUrl.Height = 64; $txtUrl.Dock = 'Fill'
$txtUrl.ScrollBars = 'Vertical'; $txtUrl.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 4)
$btnPaste = New-Btn '貼上'
$tlp.Controls.Add((New-Label '網址'), 0, 0)
$tlp.Controls.Add($txtUrl, 1, 0)
$tlp.Controls.Add($btnPaste, 2, 0)

# 列 1：提示 + 播放清單
$flowHint = New-Object System.Windows.Forms.FlowLayoutPanel
$flowHint.AutoSize = $true; $flowHint.Dock = 'Fill'; $flowHint.WrapContents = $false
$flowHint.Margin = New-Object System.Windows.Forms.Padding(0)
$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Text = '一行一個網址，可一次貼多個。'; $lblHint.ForeColor = $Muted; $lblHint.AutoSize = $true
$lblHint.Margin = New-Object System.Windows.Forms.Padding(0, 4, 16, 4)
$chkPlaylist = New-Object System.Windows.Forms.CheckBox
$chkPlaylist.Text = '下載整串播放清單'; $chkPlaylist.AutoSize = $true; $chkPlaylist.Visible = $false
$chkPlaylist.ForeColor = [System.Drawing.Color]::FromArgb(180, 83, 9)
$flowHint.Controls.Add($lblHint); $flowHint.Controls.Add($chkPlaylist)
$tlp.Controls.Add($flowHint, 1, 1)

# 列 2：模式
$cmbMode = New-Object System.Windows.Forms.ComboBox
$cmbMode.DropDownStyle = 'DropDownList'; $cmbMode.Dock = 'Fill'
$cmbMode.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 4)
foreach ($m in $Modes) { [void]$cmbMode.Items.Add($m.Name) }
$tlp.Controls.Add((New-Label '模式'), 0, 2)
$tlp.Controls.Add($cmbMode, 1, 2)

# 列 3：存放位置
$txtOut = New-Object System.Windows.Forms.TextBox
$txtOut.Dock = 'Fill'; $txtOut.Margin = New-Object System.Windows.Forms.Padding(0, 6, 8, 4)
$btnBrowse = New-Btn '選擇…'
$tlp.Controls.Add((New-Label '存到'), 0, 3)
$tlp.Controls.Add($txtOut, 1, 3)
$tlp.Controls.Add($btnBrowse, 2, 3)

# 列 4：Cookies + 選項
$flowOpt = New-Object System.Windows.Forms.FlowLayoutPanel
$flowOpt.AutoSize = $true; $flowOpt.Dock = 'Fill'; $flowOpt.WrapContents = $true
$flowOpt.Margin = New-Object System.Windows.Forms.Padding(0)
$cmbCookie = New-Object System.Windows.Forms.ComboBox
$cmbCookie.DropDownStyle = 'DropDownList'; $cmbCookie.Width = 120
$cmbCookie.Margin = New-Object System.Windows.Forms.Padding(0, 4, 16, 4)
foreach ($c in $CookieChoices) { [void]$cmbCookie.Items.Add($c) }
$chkOpen = New-Object System.Windows.Forms.CheckBox
$chkOpen.Text = '完成後開啟資料夾'; $chkOpen.AutoSize = $true; $chkOpen.Margin = New-Object System.Windows.Forms.Padding(0, 6, 16, 4)
$chkRetry = New-Object System.Windows.Forms.CheckBox
$chkRetry.Text = '卡住時自動重試'; $chkRetry.AutoSize = $true; $chkRetry.Margin = New-Object System.Windows.Forms.Padding(0, 6, 16, 4)
$flowOpt.Controls.AddRange(@($cmbCookie, $chkOpen, $chkRetry))
$tip = New-Object System.Windows.Forms.ToolTip
$tip.SetToolTip($cmbCookie, '出現「Sign in to confirm you''re not a bot」時才需要。建議用 Firefox（瀏覽器需已登入 YouTube）。Chrome / Edge 讀取時需先關閉瀏覽器，且常常讀不到。')
$tip.SetToolTip($chkRetry, '下載進度超過 90 秒沒動，就自動中斷並續傳（最多 3 次）。')
$tlp.Controls.Add((New-Label 'Cookies'), 0, 4)
$tlp.Controls.Add($flowOpt, 1, 4)

# 列 5：按鈕
$flowBtn = New-Object System.Windows.Forms.FlowLayoutPanel
$flowBtn.AutoSize = $true; $flowBtn.Dock = 'Fill'; $flowBtn.WrapContents = $false
$flowBtn.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 4)
$btnStart  = New-Btn '開始下載' $true
$btnStart.Padding = New-Object System.Windows.Forms.Padding(22, 6, 22, 6)
$btnStop   = New-Btn '停止'
$btnOpen   = New-Btn '開啟資料夾'
$btnUpdate = New-Btn '安裝／更新元件'
$btnReport = New-Btn '錯誤報告'
$btnStop.Enabled = $false
$flowBtn.Controls.AddRange(@($btnStart, $btnStop, $btnOpen, $btnUpdate, $btnReport))
$tlp.Controls.Add($flowBtn, 0, 5); $tlp.SetColumnSpan($flowBtn, 3)

# 列 6：進度條
$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Dock = 'Fill'; $bar.Height = 18; $bar.Maximum = 1000
$bar.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 2)
$tlp.Controls.Add($bar, 0, 6); $tlp.SetColumnSpan($bar, 3)

# 列 7：狀態文字
$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.AutoSize = $true; $lblStatus.Font = $UiBold; $lblStatus.Text = '準備就緒'
$lblStatus.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 6)
$tlp.Controls.Add($lblStatus, 0, 7); $tlp.SetColumnSpan($lblStatus, 3)

# 列 8：紀錄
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

# 套用設定
$txtOut.Text = $Settings.OutDir
$cmbMode.SelectedIndex = [Math]::Min([Math]::Max([int]$Settings.Mode, 0), $Modes.Count - 1)
$cmbCookie.SelectedIndex = [Math]::Min([Math]::Max([int]$Settings.Cookie, 0), $CookieChoices.Count - 1)
$chkOpen.Checked = [bool]$Settings.OpenWhenDone
$chkRetry.Checked = [bool]$Settings.AutoRetry

# ---------------------------------------------------------------
# 狀態與邏輯
# ---------------------------------------------------------------
$Runner = New-Object YtHelper.Runner
$script:Job = $null            # 'download' / 'setup'
$script:UserStopped = $false
$script:LastArgs = $null
$script:LastExe = $null
$script:Retries = 0
$script:InProgress = $false    # 最近一行是不是下載進度（用來判斷卡住）
$script:IsLive = $false
$script:ItemInfo = ''
$script:LastPct = -1.0
$script:StopAt = $null
$LogBuf = New-Object System.Text.StringBuilder
$script:Sw = $null
$script:PrintFile = $null

# 系統通知（右下角）
$Notify = New-Object System.Windows.Forms.NotifyIcon
try { $Notify.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon((Join-Path $PSHOME 'powershell.exe')) } catch { $Notify.Icon = [System.Drawing.SystemIcons]::Information }
$Notify.Text = 'yt-dlp 下載助手'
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
    if ($t.TotalHours -ge 1) { return ('{0} 小時 {1} 分 {2} 秒' -f [int][Math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds) }
    if ($t.TotalMinutes -ge 1) { return ('{0} 分 {1} 秒' -f $t.Minutes, $t.Seconds) }
    return ('{0:N1} 秒' -f $t.TotalSeconds)
}

# 讀出這次實際存好的檔案（yt-dlp 每完成一個檔案就寫一行路徑）
function Get-DoneFiles {
    $list = @()
    if ($script:PrintFile -and (Test-Path $script:PrintFile)) {
        $list = @(Get-Content $script:PrintFile -Encoding UTF8 | Where-Object { $_ } | Select-Object -Unique |
            Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Item -LiteralPath $_ })
    }
    return ,$list
}

$JobLog = New-Object System.Collections.Generic.List[string]
$ReportDir = Join-Path $AppDir 'reports'
$script:LastReport = $null
function Log([string]$s) { [void]$LogBuf.AppendLine($s); $JobLog.Add($s) }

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
    $lblHint.Text = if ($n -gt 1) { "共 $n 個網址。" } elseif ($hasList) { '這個網址帶有播放清單：' } else { '一行一個網址，可一次貼多個。' }
}

function Start-Setup {
    $script:Job = 'setup'
    $script:UserStopped = $false
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argStr = '-NoProfile -ExecutionPolicy Bypass -File ' + (Q (Join-Path $AppDir 'setup.ps1')) + ' -BinDir ' + (Q $BinDir)
    $JobLog.Clear()
    $script:Sw = [System.Diagnostics.Stopwatch]::StartNew()
    Log '────────── 安裝／更新元件 ──────────'
    $lblStatus.Text = '正在安裝／更新元件，第一次大約需要 1～3 分鐘…'
    $bar.Style = 'Marquee'
    Set-Busy $true
    $Runner.Start($ps, $argStr, $AppDir)
}

function Build-Args($tools) {
    $m = $Modes[$cmbMode.SelectedIndex]
    $a = New-Object System.Collections.Generic.List[string]
    # 進度改用固定格式輸出，方便介面解析
    $a.AddRange([string[]]@('--newline', '--progress-template',
        'download:[P]%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(progress._total_bytes_str)s%(progress._total_bytes_estimate_str)s|%(progress.fragment_index)s/%(progress.fragment_count)s'))
    # 防卡住：連線逾時、重試、分段併發不要開太多
    $a.AddRange([string[]]@('-N', '4', '--socket-timeout', '20', '--retries', '10', '--fragment-retries', '10',
        '--retry-sleep', 'fragment:exp=1:20', '--extractor-retries', '3'))
    $a.AddRange([string[]]@('--windows-filenames', '--no-mtime', '--embed-metadata', '--embed-thumbnail', '--convert-thumbnails', 'jpg'))
    if ($tools.ffmpeg) { $a.AddRange([string[]]@('--ffmpeg-location', (Split-Path -Parent $tools.ffmpeg))) }
    if ($tools.deno)   { $a.AddRange([string[]]@('--js-runtimes', ('deno:' + $tools.deno))) }
    $cookie = $CookieChoices[$cmbCookie.SelectedIndex]
    if ($cmbCookie.SelectedIndex -gt 0) { $a.AddRange([string[]]@('--cookies-from-browser', $cookie)) }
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
        $r = [System.Windows.Forms.MessageBox]::Show($form, '還沒有 yt-dlp，要現在自動下載嗎？', '缺少元件', 'YesNo', 'Question')
        if ($r -eq 'Yes') { Start-Setup }
        return
    }
    $urls = Get-Urls
    if ($urls.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show($form, '請先貼上 YouTube 網址（http 開頭）。', '沒有網址', 'OK', 'Information')
        return
    }
    $out = $txtOut.Text.Trim()
    if (-not $out) { [void][System.Windows.Forms.MessageBox]::Show($form, '請選擇存放資料夾。'); return }
    try { if (-not (Test-Path $out)) { New-Item -ItemType Directory -Path $out -Force | Out-Null } }
    catch { [void][System.Windows.Forms.MessageBox]::Show($form, "無法建立資料夾：$out"); return }

    if ($chkPlaylist.Visible -and $chkPlaylist.Checked) {
        $r = [System.Windows.Forms.MessageBox]::Show($form, '會下載整串播放清單，可能有幾十到幾百部影片。確定嗎？', '播放清單', 'YesNo', 'Warning')
        if ($r -ne 'Yes') { return }
    }
    if (-not $tools.ffmpeg) { Log '[提醒] 找不到 ffmpeg：合併影音、轉 MP3、嵌入封面都會失敗。可按「安裝／更新元件」。' }
    if (-not $tools.deno)   { Log '[提醒] 找不到 deno：YouTube 可能缺少畫質或下載很慢。可按「安裝／更新元件」。' }

    $JobLog.Clear()
    $script:PrintFile = Join-Path $env:TEMP ('ytdlp-helper-' + [Guid]::NewGuid().ToString('N') + '.txt')
    $script:LastExe = $tools.ytdlp
    $script:LastArgs = Build-Args $tools
    $script:Sw = [System.Diagnostics.Stopwatch]::StartNew()
    $script:Retries = 0
    $script:IsLive = $Modes[$cmbMode.SelectedIndex].Live
    Save-All
    Log ('────────── 開始：' + $Modes[$cmbMode.SelectedIndex].Name + ' ──────────')
    Run-Download
}

function Run-Download {
    $script:Job = 'download'
    $script:UserStopped = $false
    $script:InProgress = $false
    $script:ItemInfo = ''
    $script:LastPct = -1.0
    $bar.Style = 'Marquee'
    $lblStatus.Text = '正在取得影片資訊…'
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
            $txt = "下載中 $pctStr"
        } else {
            $bar.Style = 'Marquee'
            $script:InProgress = $true
            $txt = '下載中'
            if ($frag -and $frag -notmatch 'NA') { $txt += "（片段 $frag）" }
        }
        if ($size)  { $txt += "　大小 $size" }
        if ($speed -and $speed -notmatch 'Unknown|NA') { $txt += "　速度 $speed" }
        if ($eta -and $eta -notmatch 'Unknown|NA') { $txt += "　剩餘 $eta" }
        if ($script:ItemInfo) { $txt = $script:ItemInfo + '　' + $txt }
        $lblStatus.Text = $txt
        return
    }
    $script:InProgress = $false
    # 嵌入封面時 yt-dlp 會逐一嘗試縮圖，這些訊息沒有參考價值，不顯示
    if ($line -match '^\[info\] .*(Downloading video thumbnail \d+|Video Thumbnail \d+ does not exist)') { return }
    if ($line -match '\[download\] Downloading item (\d+) of (\d+)') { $script:ItemInfo = "第 $($Matches[1])/$($Matches[2]) 部" }
    elseif ($line -match '^\[(Merger|ExtractAudio|VideoConvertor|FixupM3u8|EmbedThumbnail|Metadata)\]') {
        $bar.Style = 'Marquee'; $lblStatus.Text = '下載完畢，正在用 ffmpeg 處理（合併／轉檔／嵌入封面）…'
    }
    elseif ($line -match 'Sign in to confirm') {
        Log '>>> YouTube 要求驗證：請在「Cookies」選 firefox（Firefox 需已登入 YouTube）後再試。'
    }
    elseif ($line -match 'No supported JavaScript runtime|n challenge solving failed|Requested format is not available') {
        Log '>>> 提示：按「安裝／更新元件」把 yt-dlp 和 deno 更新到最新版，通常就能解決。'
    }
    Log $line
}

# ---------------------------------------------------------------
# 失敗診斷與錯誤報告
# ---------------------------------------------------------------
$Diagnoses = @(
    @{ P = 'Sign in to confirm you.?re not a bot';                     T = 'YouTube 判定為機器人';      F = '「Cookies」選 firefox（Firefox 要先登入 YouTube）後再試。' }
    @{ P = 'Sign in to confirm your age|age.restricted|inappropriate for some users'; T = '影片有年齡限制'; F = '「Cookies」選 firefox（用已滿 18 歲的帳號登入）後再試。' }
    @{ P = 'Private video|members.only|available to this channel.s members|Join this channel'; T = '私人或會員限定影片'; F = '需要有權限的帳號：「Cookies」選已登入該帳號的瀏覽器。' }
    @{ P = 'Video unavailable|This video has been removed|not available in your country|blocked it in your country'; T = '影片無法觀看'; F = '影片被刪除、下架或有地區限制，先用瀏覽器確認能不能播放。' }
    @{ P = 'This live event will begin|Premieres in|live event has ended'; T = '直播尚未開始或已結束'; F = '直播還沒開始時程式會等待；已結束的直播請改用「影片」模式下載。' }
    @{ P = 'No supported JavaScript runtime|challenge solving failed|nsig extraction failed|Signature extraction failed|jsc.*(fail|error)'; T = 'YouTube 解碼失敗'; F = '按「安裝／更新元件」更新 yt-dlp 和 deno 到最新版。' }
    @{ P = 'HTTP Error 403|Forbidden';                                  T = '被 YouTube 拒絕連線（403）'; F = '先按「安裝／更新元件」；仍失敗再試「Cookies」選 firefox。' }
    @{ P = 'HTTP Error 429|Too Many Requests';                          T = '請求太頻繁被暫時封鎖（429）'; F = '休息 30 分鐘以上再下載，或改用 firefox cookies。' }
    @{ P = 'Requested format is not available';                        T = '找不到指定的畫質格式';      F = '改用「最高畫質」模式；或先按「安裝／更新元件」。' }
    @{ P = 'ffmpeg (is )?not (found|installed)|ffprobe and ffmpeg not found|Postprocessing: .*ffmpeg'; T = 'ffmpeg 有問題'; F = '按「安裝／更新元件」；若 bin 裡已有 ffmpeg.exe 但仍失敗，刪掉它再按一次。' }
    @{ P = 'Postprocessing|Conversion failed|Error opening output file'; T = '下載完成但後製（合併／轉檔）失敗'; F = '檔名或路徑可能有問題，或 ffmpeg 版本有問題，請回報報告內容。' }
    @{ P = 'Could not copy .*cookie database|Failed to decrypt|cookies from browser|could not find .* cookies database|DPAPI'; T = '讀不到瀏覽器 Cookies'; F = 'Chrome/Edge 常讀不到，改用 firefox；或先完全關閉該瀏覽器再試。' }
    @{ P = 'Errno 28|No space left|磁碟空間';                           T = '硬碟空間不足';              F = '清出空間，或在「存到」改選其他磁碟。' }
    @{ P = 'WinError 5|WinError 32|Permission denied|being used by another process'; T = '檔案被占用或沒有寫入權限'; F = '關掉正在播放該檔案的程式；或換一個存放資料夾。' }
    @{ P = 'timed out|getaddrinfo failed|Connection reset|WinError 10054|WinError 10060|Remote end closed|Unable to download webpage|Read timed out'; T = '網路連線不穩'; F = '確認網路正常後再按開始，會從中斷處續傳。' }
    @{ P = 'Unsupported URL|is not a valid URL';                         T = '網址無法辨識';              F = '確認貼上的是完整網址（https:// 開頭）。' }
)

function Get-ToolVersion([string]$exe, [string]$arg) {
    if (-not $exe) { return '（找不到）' }
    try {
        $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $v = (& $exe $arg 2>&1 | Select-Object -First 1) -as [string]
        $ErrorActionPreference = $old
        return "$v  [$exe]"
    } catch { return "（讀取失敗）[$exe]" }
}

function Report-Failure([string]$kind, $code) {
    $lines = @($JobLog)
    $allErr = @($lines | Where-Object { $_ -match '^(ERROR|WARNING)|Traceback|Exception|\[介面錯誤\]|失敗' })
    $errLines = @($allErr | Select-Object -Last 25)
    # 只拿錯誤與警告來比對，避免把正常的資訊行（例如 [jsc:deno] Solving...）誤判成問題
    $text = $allErr -join "`n"

    # 比對已知問題
    $found = @()
    foreach ($d in $Diagnoses) { if ($text -match $d.P) { $found += $d } }
    if ($script:Retries -ge 3) { $found += @{ T = '多次卡住'; F = '自動重試 3 次仍卡住，通常是網路或 YouTube 限速，稍後再試或更新元件。' } }
    $diagText = if ($found.Count -gt 0) {
        ($found | Select-Object -First 3 | ForEach-Object { '・' + $_.T + '：' + $_.F }) -join "`r`n"
    } elseif ($kind -eq 'manual' -and $errLines.Count -eq 0) { '・目前的紀錄中沒有發現錯誤。'
    } else { '・未知錯誤：程式無法判斷原因，請把報告貼給 Claude。' }

    $lblStatus.Text = '正在產生錯誤報告…'
    [System.Windows.Forms.Application]::DoEvents()
    $tools = Refresh-Tools
    $elapsed = if ($script:Sw) { Format-Duration $script:Sw.Elapsed } else { '?' }
    $kindName = @{ download = '下載'; setup = '安裝／更新元件'; manual = '手動產生' }[$kind]
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('===== yt-dlp 下載助手 錯誤報告 =====')
    [void]$sb.AppendLine("時間：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    [void]$sb.AppendLine("類型：$kindName　結束代碼：$code　耗時：$elapsed　自動重試：$($script:Retries) 次")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('【自動診斷】')
    [void]$sb.AppendLine($diagText)
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('【環境】')
    [void]$sb.AppendLine("Windows：$([Environment]::OSVersion.VersionString)　PowerShell：$($PSVersionTable.PSVersion)")
    [void]$sb.AppendLine('yt-dlp：' + (Get-ToolVersion $tools.ytdlp '--version'))
    [void]$sb.AppendLine('ffmpeg：' + (Get-ToolVersion $tools.ffmpeg '-version'))
    [void]$sb.AppendLine('deno：' + (Get-ToolVersion $tools.deno '--version'))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('【設定】')
    [void]$sb.AppendLine("模式：$($Modes[$cmbMode.SelectedIndex].Name)")
    [void]$sb.AppendLine("Cookies：$($CookieChoices[$cmbCookie.SelectedIndex])　播放清單：$(if ($chkPlaylist.Visible) { if ($chkPlaylist.Checked) { '整串' } else { '只下載單部' } } else { '無' })")
    [void]$sb.AppendLine("存到：$($txtOut.Text.Trim())")
    [void]$sb.AppendLine('網址：' + ((Get-Urls) -join '  '))
    if ($kind -eq 'download' -and $script:LastArgs) { [void]$sb.AppendLine('指令參數：' + $script:LastArgs) }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('【錯誤與警告】')
    if ($errLines.Count -gt 0) { foreach ($l in $errLines) { [void]$sb.AppendLine($l) } } else { [void]$sb.AppendLine('（沒有抓到 ERROR / WARNING 行）') }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('【最後 120 行紀錄】')
    foreach ($l in ($lines | Select-Object -Last 120)) { [void]$sb.AppendLine($l) }
    $report = $sb.ToString()

    try {
        if (-not (Test-Path $ReportDir)) { New-Item -ItemType Directory -Path $ReportDir | Out-Null }
        $path = Join-Path $ReportDir ('report-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
        Set-Content -Path $path -Value $report -Encoding UTF8
        $script:LastReport = $path
        # 只保留最近 20 份
        Get-ChildItem $ReportDir -Filter 'report-*.txt' | Sort-Object Name -Descending | Select-Object -Skip 20 | Remove-Item -ErrorAction SilentlyContinue
    } catch { $path = $null }
    try { [System.Windows.Forms.Clipboard]::SetText($report) } catch {}

    Log '────────── 自動診斷 ──────────'
    foreach ($l in ($diagText -split "`r`n")) { Log ('  ' + $l) }
    if ($path) { Log "  錯誤報告已存到：$path（也已複製到剪貼簿）" }
    $lblStatus.Text = if ($kind -eq 'manual') { '錯誤報告已複製到剪貼簿。' } else { '失敗了：' + $(if ($found.Count -gt 0) { $found[0].T } else { '未知錯誤' }) + '。錯誤報告已複製到剪貼簿。' }

    $msg = "診斷結果：`n`n" + ($diagText -replace "`r`n", "`n") + "`n`n錯誤報告已複製到剪貼簿，可以直接貼給 Claude。`n`n要打開報告檔案嗎？"
    $dlgTitle = @{ download = '下載失敗'; setup = '元件安裝失敗'; manual = '錯誤報告' }[$kind]
    $r = [System.Windows.Forms.MessageBox]::Show($form, $msg, $dlgTitle, 'YesNo', 'Warning')
    if ($r -eq 'Yes' -and $path) { Start-Process notepad.exe (Q $path) }
}

function Finish-Job {
    $code = $Runner.ExitCode
    $bar.Style = 'Continuous'
    if ($script:Job -eq 'setup') {
        Refresh-Tools | Out-Null
        $bar.Value = 0
        $lblStatus.Text = if ($code -eq 0) { '元件已就緒，可以開始下載。' } else { '有元件安裝失敗，請看下方紀錄。' }
        Set-Busy $false
        $script:Job = $null
        if ($code -ne 0) { Report-Failure 'setup' $code }
        return
    }
    # 下載：卡住自動重試
    if ($script:PendingRetry) {
        $script:PendingRetry = $false
        Log ("[自動重試] 第 $($script:Retries) 次，從中斷處續傳…")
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
    $summary = "耗時 $(Format-Duration $elapsed)"
    if ($n -gt 0) {
        $summary = "$n 個檔案，共 $(Format-Size $total)，$summary"
        if ($elapsed.TotalSeconds -ge 1) { $summary += "（平均 $(Format-Size ($total / $elapsed.TotalSeconds))/s）" }
    }
    if ($script:UserStopped) {
        $lblStatus.Text = if ($script:IsLive) { '已停止錄製（已下載的部分會保存）。' } else { '已停止。下次用同樣網址開始，會從中斷處續傳。' }
        Log ('[已停止] ' + $summary)
        Show-Notify '下載已停止' $summary 'Warning'
    } elseif ($code -eq 0) {
        $bar.Value = 1000
        $lblStatus.Text = "下載完成 ✓　$summary"
        Log '────────── 完成 ──────────'
        Log ('  ' + $summary)
        foreach ($f in $files) { Log ('  ・' + $f.Name + '　' + (Format-Size $f.Length)) }
        if ($retriesNote = $script:Retries) { Log "  （過程中自動重試 $retriesNote 次）" }
        $names = ($files | ForEach-Object { $_.Name }) -join "`n"
        $body = $summary
        if ($names) { $body += "`n" + $names }
        Show-Notify '下載完成 ✓' $body 'Info'
        if ($chkOpen.Checked) { Start-Process explorer.exe (Q $txtOut.Text.Trim()) }
        [System.Media.SystemSounds]::Asterisk.Play()
    } else {
        $lblStatus.Text = "下載失敗（代碼 $code），請看下方紀錄中的 ERROR 那一行。"
        $failBody = "耗時 $(Format-Duration $elapsed)"
        if ($n -gt 0) { $failBody = "有 $n 個檔案已完成（$(Format-Size $total)），其餘失敗。$failBody" }
        Show-Notify '下載失敗' ($failBody + "`n錯誤報告已複製到剪貼簿。") 'Error'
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
    Save-Settings
}

$script:PendingRetry = $false

# 計時器：每 0.1 秒把背景輸出搬到畫面上
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 100
$timer.Add_Tick({
    try {
        $line = $null; $n = 0
        while ($n -lt 400 -and $Runner.Lines.TryDequeue([ref]$line)) { Handle-Line $line; $n++ }
        if ($LogBuf.Length -gt 0) {
            if ($txtLog.TextLength -gt 300000) { $txtLog.Text = $txtLog.Text.Substring($txtLog.TextLength - 150000) }
            $txtLog.AppendText($LogBuf.ToString())
            [void]$LogBuf.Clear()
        }
        if ($script:Job) {
            # 溫和停止沒反應 → 強制結束
            if ($script:StopAt -and $Runner.Running -and ((Get-Date) -gt $script:StopAt)) { $Runner.Kill(); $script:StopAt = $null }
            # 卡住偵測：正在下載，但超過 90 秒沒有任何輸出
            if ($script:Job -eq 'download' -and $Runner.Running -and $script:InProgress -and -not $script:IsLive -and -not $script:UserStopped -and -not $script:PendingRetry) {
                $idle = ((Get-Date) - $Runner.LastOutput).TotalSeconds
                if ($idle -gt 90) {
                    if ($chkRetry.Checked -and $script:Retries -lt 3) {
                        $script:Retries++
                        $script:PendingRetry = $true
                        Log '[偵測] 下載超過 90 秒沒有進度，判斷為卡住，中斷後續傳。'
                        $Runner.Kill()
                    } else {
                        $lblStatus.Text = '下載似乎卡住了（90 秒沒進度）。可按「停止」再「開始下載」續傳。'
                    }
                }
            }
            if (-not $Runner.Running -and $Runner.Lines.IsEmpty) { $script:StopAt = $null; Finish-Job }
        }
    } catch {
        Log ('[介面錯誤] ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber)
    }
})

# ---------------------------------------------------------------
# 事件
# ---------------------------------------------------------------
$txtUrl.Add_TextChanged({ Update-PlaylistUi })
$btnPaste.Add_Click({
    $t = [System.Windows.Forms.Clipboard]::GetText()
    if ($t) { $txtUrl.Text = $t.Trim(); $txtUrl.SelectionStart = $txtUrl.TextLength }
})
$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '選擇下載後要存放的資料夾'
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
        $lblStatus.Text = '最近一次的錯誤報告已重新複製到剪貼簿。'
    } elseif ($JobLog.Count -gt 0) {
        Report-Failure 'manual' $Runner.ExitCode
    } else {
        [void][System.Windows.Forms.MessageBox]::Show($form, '目前沒有錯誤報告。下載失敗時會自動產生。', '錯誤報告', 'OK', 'Information')
    }
})
$btnStop.Add_Click({
    if (-not $Runner.Running) { return }
    $script:UserStopped = $true
    $script:PendingRetry = $false
    $lblStatus.Text = '正在停止…'
    if ($Runner.SendCtrlC()) {
        $script:StopAt = (Get-Date).AddSeconds($(if ($script:IsLive) { 20 } else { 6 }))
    } else {
        $Runner.Kill()
    }
})
$form.Add_Shown({
    # 確保視窗跑到最前面
    $form.TopMost = $true; $form.Activate(); $form.TopMost = $false
    $tools = Refresh-Tools
    Log '歡迎使用。貼上網址 → 選模式 → 開始下載。'
    $missing = @()
    if (-not $tools.ytdlp)  { $missing += 'yt-dlp' }
    if (-not $tools.ffmpeg) { $missing += 'ffmpeg' }
    if (-not $tools.deno)   { $missing += 'deno' }
    if ($missing.Count -gt 0) {
        $r = [System.Windows.Forms.MessageBox]::Show($form, "缺少：$($missing -join '、')`n`n要自動下載到程式的 bin 資料夾嗎？（全部約 160 MB，只需要一次）", '第一次使用', 'YesNo', 'Question')
        if ($r -eq 'Yes') { Start-Setup }
    }
    # 剪貼簿裡如果剛好是 YouTube 網址，直接帶入
    try {
        $c = [System.Windows.Forms.Clipboard]::GetText()
        if ($c -match '^https?://(www\.|m\.|music\.)?(youtube\.com|youtu\.be)/' -and -not $txtUrl.Text) { $txtUrl.Text = $c.Trim() }
    } catch {}
    $txtUrl.Focus()
})
$form.Add_FormClosing({
    param($s, $e)
    if ($Runner.Running) {
        $r = [System.Windows.Forms.MessageBox]::Show($form, '還在執行中，確定要關閉嗎？（未完成的下載下次可以續傳）', '確認', 'YesNo', 'Warning')
        if ($r -ne 'Yes') { $e.Cancel = $true; return }
        $Runner.Kill()
    }
    Save-All
    $Notify.Visible = $false
    $Notify.Dispose()
})

$timer.Start()
# 用 Application.Run 而不是 ShowDialog，避免視窗被掛在隱藏的主控台底下而看不見
[System.Windows.Forms.Application]::Run($form)
$timer.Stop()
