@echo off
chcp 65001 >nul
title acme.sh Windows Launcher
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0acme-win.ps1"
if errorlevel 1 pause
