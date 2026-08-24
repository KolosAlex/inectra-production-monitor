@echo off
setlocal EnableExtensions
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-Client.ps1" -Action Uninstall
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" (
  echo INECTRA client removed. Collected central data was preserved.
) else (
  echo Uninstall failed. Error code: %RC%
)
pause
exit /b %RC%

