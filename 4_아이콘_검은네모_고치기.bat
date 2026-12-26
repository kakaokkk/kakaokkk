@echo off
if not exist "%~dp0setup.ps1" (
  echo setup.ps1 not found. Please extract the whole ZIP file first.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1" -Mode FixIcons
