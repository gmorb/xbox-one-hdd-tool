@echo off
rem Starts the Xbox One HDD Tool from source. Windows will ask for administrator rights.
cd /d "%~dp0"
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0XboxHddTool.ps1"
