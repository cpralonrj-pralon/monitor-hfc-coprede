<#
.SYNOPSIS
    Instala ou remove a tarefa agendada no Windows para sincronizar Headend TX/RX + SGO com o Supabase Online a cada 5 min.
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [int]$IntervalMinutes = 5
)

$TaskName = "Sync-Headend-SGO-Online"
$ScriptPath = Join-Path -Path $PSScriptRoot -ChildPath "Sync-OnlineSupabase.ps1"

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Tarefa '$TaskName' removida com sucesso!" -ForegroundColor Green
    return
}

if (-not (Test-Path -Path $ScriptPath)) {
    Write-Error "Script não encontrado: $ScriptPath"
    return
}

$PowerShellExe = (Get-Command powershell.exe).Source
$Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`""
$Action = New-ScheduledTaskAction -Execute $PowerShellExe -Argument $Arguments -WorkingDirectory $PSScriptRoot
$Trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
Register-ScheduledTask -TaskName $TaskName `
    -Action $Action `
    -Trigger $Trigger `
    -Settings $Settings `
    -Description "Sincroniza Headend TX/RX e Incidentes SGO para o Supabase Online a cada $IntervalMinutes minutos" | Out-Null

Write-Host "Tarefa '$TaskName' registrada com sucesso (a cada $IntervalMinutes min)!" -ForegroundColor Green
