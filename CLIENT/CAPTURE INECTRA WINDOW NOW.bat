@echo off
setlocal EnableExtensions
chcp 65001 >nul
set "STATE_LABEL=%~1"
if not defined STATE_LABEL set "STATE_LABEL=STATE"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Capture-InectraWindow.ps1" -StateLabel "%STATE_LABEL%"
set "RC=%ERRORLEVEL%"
echo.
pause
exit /b %RC%
