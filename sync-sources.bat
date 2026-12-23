@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\sync-from-workspace.ps1"
if errorlevel 1 (
    echo Sync failed.
    exit /b 1
)
echo Done.
