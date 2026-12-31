@echo off
chcp 936 >nul
title 无线 ADB - 手机端应急与维护
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0maintenance.ps1"
echo.
pause
