@echo off
chcp 65001 >nul
title Dashboard Headend TX/RX - COp Rede
color 0B

cd /d "%~dp0"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-HeadendDashboard.ps1"

echo.
pause
