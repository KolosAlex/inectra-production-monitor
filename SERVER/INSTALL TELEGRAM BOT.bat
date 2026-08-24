@echo off
setlocal EnableExtensions
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-TelegramBot.ps1" -Action Install
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" (
  echo Telegram bot setup finished.
) else (
  echo Setup failed. Error code: %RC%
)
pause
exit /b %RC%
