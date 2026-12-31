@echo off
chcp 936 >nul
title 重新打包无线 ADB 模块 ZIP
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0build-module.ps1"
echo.
pause
