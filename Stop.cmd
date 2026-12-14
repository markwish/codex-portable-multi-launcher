@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Stop.ps1"
set "exitCode=%ERRORLEVEL%"
echo.
pause
exit /b %exitCode%
