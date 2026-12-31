@echo off
chcp 936 >nul
title ???? ADB - ???????????
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall-autostart.ps1"
if /i not "%~1"=="nopause" pause
