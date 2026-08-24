@echo off
setlocal EnableExtensions
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-Server.ps1" -Action Install
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" (
  echo INECTRA server installed and started.
) else (
  echo Installation failed. Error code: %RC%
)
pause
exit /b %RC%

