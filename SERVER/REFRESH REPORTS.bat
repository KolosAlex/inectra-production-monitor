@echo off
setlocal EnableExtensions
chcp 65001 >nul
set "SERVER_SCRIPT=%LOCALAPPDATA%\InectraProductionServer\InectraServer.ps1"
if not exist "%SERVER_SCRIPT%" (
  echo Server is not installed.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SERVER_SCRIPT%" -Mode Once
set "RC=%ERRORLEVEL%"
echo.
echo Reports refreshed. Error code: %RC%
pause
exit /b %RC%

