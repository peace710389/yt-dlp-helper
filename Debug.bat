@echo off
rem Same as Start.bat but keeps the console window open to show errors.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0app\YtDlpHelper.ps1"
echo.
echo Exit code: %errorlevel%
pause
