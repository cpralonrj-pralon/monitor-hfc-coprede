@echo off
chcp 65001 >nul
title Monitor de Sincronização: Endpoint Claro -> Supabase (A cada 5 min)
color 0B

echo ==============================================================================
echo       MONITORAMENTO EM TEMPO REAL: ENDPOINT CLARO -^> SUPABASE
echo ==============================================================================
echo  Intervalo de Consulta: A cada 5 minutos
echo  Endpoint: http://10.29.5.216//portal_homolog/...
echo  Destino:  Supabase (https://ztrulrginuvqhniipkma.supabase.co)
echo.
echo  Pressione CTRL+C para pausar/encerrar a monitoracao a qualquer momento.
echo ==============================================================================
echo.

cd /d "%~dp0"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Sync-DashboardSupabase.ps1" -Loop -IntervalMinutes 5

echo.
echo Monitoramento finalizado.
pause
