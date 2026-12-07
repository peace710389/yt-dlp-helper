@echo off
rem yt-dlp helper launcher (GUI). Starts PowerShell without a console window.
rem The app also creates "yt-dlp helper.lnk" here; double-clicking that shortcut shows no window flash at all.
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "CH=%SystemRoot%\System32\conhost.exe"
if exist "%CH%" goto headless
start "" "%PS%" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0app\YtDlpHelper.ps1" -Hide
goto :eof
:headless
rem conhost --headless runs PowerShell with no console window (Windows 10 1809+ / Windows 11)
start "" "%CH%" --headless "%PS%" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0app\YtDlpHelper.ps1" -Hide
