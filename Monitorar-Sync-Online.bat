@echo off
chcp 65001 >nul
title Sincronizacao Online (Headend TX/RX + SGO -> Supabase) - A cada 5 min
color 0A

echo ==============================================================================
echo   SINCRONIZACAO ONLINE: HEADEND TX/RX + SGO -^> SUPABASE
echo ==============================================================================
echo  Projeto Supabase: https://xtobkeseyhslxbcphdmf.supabase.co
echo  Intervalo: A cada 5 minutos
echo  Pressione CTRL+C para encerrar.
echo ==============================================================================
echo.

cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Sync-OnlineSupabase.ps1" -Loop -IntervalMinutes 5

echo.
pause
