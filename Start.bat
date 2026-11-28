@echo off
rem yt-dlp helper launcher (GUI). The console window is hidden by the script itself.
start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0app\YtDlpHelper.ps1" -Hide
