@echo off
rem ADS-B Radar Panel launcher.
rem Runs the one-time setup if needed, starts the receiver and opens the panel in your browser.
rem Keep this window open while you use the panel (closing it stops the receiver).
title ADS-B Radar Panel
cd /d "%~dp0"

if not exist "%~dp0dump1090\dump1090.exe" (
  echo First run: installing dump1090...
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1"
  if errorlevel 1 (
    echo.
    echo Setup failed. See the messages above.
    pause
    exit /b 1
  )
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0panel\server.ps1" -OpenBrowser
echo.
pause
