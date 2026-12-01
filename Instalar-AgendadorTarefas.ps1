<#
.SYNOPSIS
    Instala ou remove a tarefa agendada no Windows para execução a cada 5 minutos.
.PARAMETER Uninstall
    Se informado, remove a tarefa agendada existente.
.PARAMETER IntervalMinutes
    Intervalo em minutos entre as execuções (padrão: 5).
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [int]$IntervalMinutes = 5
)

$TaskName = "Sync-Dashboard-Supabase"
$ScriptPath = Join-Path -Path $PSScriptRoot -ChildPath "Sync-DashboardSupabase.ps1"

if ($Uninstall) {
    Write-Host "Removendo tarefa agendada '$TaskName'..." -ForegroundColor Yellow
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Tarefa removida com sucesso!" -ForegroundColor Green
    return
}

if (-not (Test-Path -Path $ScriptPath)) {
    Write-Error "Script principal não encontrado em: $ScriptPath"
    return
}

Write-Host "Criando/Atualizando Tarefa Agendada no Windows: '$TaskName'..." -ForegroundColor Cyan

# 1. Definir a Ação (PowerShell executando o script em background)
$PowerShellExe = (Get-Command powershell.exe).Source
$Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`""
$Action = New-ScheduledTaskAction -Execute $PowerShellExe -Argument $Arguments -WorkingDirectory $PSScriptRoot

# 2. Definir o Gatilho (Trigger a cada 5 minutos, repetição indefinida)
$TimeSpanRepeat = New-TimeSpan -Minutes $IntervalMinutes
$Trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval $TimeSpanRepeat

# 3. Configurações da Tarefa
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

# 4. Registrar a Tarefa
try {
    # Se já existir, remove primeiro
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

    Register-ScheduledTask -TaskName $TaskName `
                           -Action $Action `
                           -Trigger $Trigger `
                           -Settings $Settings `
                           -Description "Sincronização contínua a cada $IntervalMinutes minutos entre API Dashboard Claro e Tabela Supabase" | Out-Null

    Write-Host ""
    Write-Host "=================================================================" -ForegroundColor Green
    Write-Host "  Tarefa agendada '$TaskName' criada com SUCESSO!" -ForegroundColor Green
    Write-Host "  - Frequência: A cada $IntervalMinutes minutos" -ForegroundColor Green
    Write-Host "  - Executável: $ScriptPath" -ForegroundColor Green
    Write-Host "  - Diretório de Trabalho: $PSScriptRoot" -ForegroundColor Green
    Write-Host "=================================================================" -ForegroundColor Green
    Write-Host "Para testar manualmente a execução da tarefa:" -ForegroundColor Cyan
    Write-Host "Start-ScheduledTask -TaskName '$TaskName'" -ForegroundColor White
    Write-Host ""
    Write-Host "Para desinstalar no futuro:" -ForegroundColor Cyan
    Write-Host ".\Instalar-AgendadorTarefas.ps1 -Uninstall" -ForegroundColor White
}
catch {
    Write-Error "Falha ao registrar a tarefa agendada: $($_.Exception.Message)"
}
