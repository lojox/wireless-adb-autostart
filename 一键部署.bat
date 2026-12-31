@echo off
chcp 936 >nul
title 无线 ADB 自启模块 - 一键部署（免USB）
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0deploy.ps1"
echo.
pause
