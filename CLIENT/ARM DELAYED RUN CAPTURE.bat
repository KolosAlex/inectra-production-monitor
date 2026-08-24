@echo off
setlocal EnableExtensions
chcp 65001 >nul
start "" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0Capture-InectraWindow.ps1" -StateLabel RUN -DelaySeconds 15
echo Return to INECTRA now and resume the program.
echo The screen will be captured automatically in 15 seconds.
timeout /t 3 /nobreak >nul
exit /b 0
