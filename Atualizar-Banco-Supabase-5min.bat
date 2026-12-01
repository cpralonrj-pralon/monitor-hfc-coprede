@echo off
chcp 65001 >nul
title Atualizacao Automatica Supabase (Headend TX/RX + SGO) - A cada 5 min
color 0A

echo ==============================================================================
echo   ROTINA DE ATUALIZACAO DO BANCO SUPABASE (A CADA 5 MINUTOS)
echo ==============================================================================
echo  Projeto:   https://xtobkeseyhslxbcphdmf.supabase.co
echo  Tabelas:   headend_tx_rx (TX/RX) + sgo_incidentes (SGO) + sync_status
echo  Intervalo: 5 minutos (com contagem regressiva em tempo real)
echo  Logs:      .\logs\sync_online_AAAA-MM-DD.log
echo.
echo  Pressione CTRL+C para encerrar a rotina a qualquer momento.
echo ==============================================================================
echo.

cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Sync-OnlineSupabase.ps1" -Loop -IntervalMinutes 5

echo.
echo Rotina encerrada.
pause
