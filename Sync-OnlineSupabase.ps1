<#
.SYNOPSIS
    Sincronização automatizada (Headend TX/RX + Incidentes SGO) para o Supabase Online.
.DESCRIPTION
    Consulta ambos os endpoints internos da Claro e sincroniza diretamente com as tabelas
    public.headend_tx_rx, public.sgo_incidentes e public.sync_status no Supabase, permitindo
    que a aplicação web online funcione de qualquer lugar fora da rede interna.
.PARAMETER ConfigFile
    Caminho do JSON de configuração (padrão: config_online.json).
.PARAMETER Loop
    Mantém em execução contínua no intervalo configurado.
.PARAMETER IntervalMinutes
    Intervalo em minutos no modo -Loop (padrão: 5).
#>
[CmdletBinding()]
param(
    [string]$ConfigFile,
    [switch]$Loop,
    [int]$IntervalMinutes = 5
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Web

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
if ([string]::IsNullOrWhiteSpace($scriptDir)) { $scriptDir = (Get-Location).Path }
if ([string]::IsNullOrWhiteSpace($ConfigFile)) {
    $ConfigFile = Join-Path -Path $scriptDir -ChildPath "config_online.json"
}

function Get-OnlineConfig {
    param([string]$Path)
    if (-not (Test-Path -Path $Path)) {
        throw "Arquivo de configuração não encontrado: $Path"
    }
    return (Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Write-SyncLog {
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet("INFO","SUCCESS","WARN","ERROR")][string]$Level = "INFO",
        [object]$Config
    )
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "[$ts] [$Level] $Message"

    if ($Config.Logging.LogToConsole -ne $false) {
        $color = switch ($Level) {
            "SUCCESS" { "Green" }
            "WARN"    { "Yellow" }
            "ERROR"   { "Red" }
            default   { "Cyan" }
        }
        Write-Host $line -ForegroundColor $color
    }

    try {
        $logDir = $Config.Logging.LogDirectory
        if (-not [System.IO.Path]::IsPathRooted($logDir)) {
            $logDir = Join-Path -Path $scriptDir -ChildPath $logDir
        }
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        $logFile = Join-Path -Path $logDir -ChildPath ("sync_online_{0}.log" -f (Get-Date).ToString("yyyy-MM-dd"))
        [System.IO.File]::AppendAllText($logFile, "$line`r`n", [System.Text.Encoding]::UTF8)
    } catch {}
}

function Fetch-UpstreamJson {
    param(
        [string]$Url,
        [int]$TimeoutSeconds = 45
    )
    $curlExe = Get-Command "curl.exe" -ErrorAction SilentlyContinue
    if (-not $curlExe) {
        throw "curl.exe não encontrado no sistema."
    }

    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        $proc = Start-Process -FilePath $curlExe.Source `
            -ArgumentList @("-s", "-f", "-m", "$TimeoutSeconds", "-o", "`"$tmp`"", "`"$Url`"") `
            -NoNewWindow -Wait -PassThru

        if ($proc.ExitCode -ne 0) {
            throw "curl.exe falhou (exit $($proc.ExitCode)) ao acessar $Url"
        }

        $raw = [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            throw "Resposta vazia de $Url"
        }
        return ($raw | ConvertFrom-Json -ErrorAction Stop)
    }
    finally {
        if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-SupabaseCurl {
    param(
        [object]$Config,
        [string]$Method,
        [string]$PathAndQuery,
        [string]$JsonBody = $null,
        [string]$Prefer = "return=minimal"
    )
    $curlExe = (Get-Command "curl.exe" -ErrorAction Stop).Source
    $baseUrl = $Config.Supabase.Url.TrimEnd('/')
    $apiKey  = $Config.Supabase.SecretKey
    $url     = "$baseUrl/rest/v1/$PathAndQuery"

    $tmpBody = $null
    $tmpOut  = [System.IO.Path]::GetTempFileName()
    try {
        $argsCurl = @(
            "-s", "-w", "%{http_code}",
            "-o", $tmpOut,
            "-X", $Method.ToUpper(),
            $url,
            "-H", "apikey: $apiKey",
            "-H", "Content-Type: application/json",
            "-H", "User-Agent: SupabaseOnlineSync/1.0"
        )
        if ($Prefer) {
            $argsCurl += @("-H", "Prefer: $Prefer")
        }
        if ($null -ne $JsonBody -and $JsonBody.Length -gt 0) {
            $tmpBody = [System.IO.Path]::GetTempFileName()
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllBytes($tmpBody, $utf8NoBom.GetBytes($JsonBody))
            $argsCurl += @("--data-binary", "@$tmpBody")
        }

        $httpCode = (& $curlExe @argsCurl) -join ""
        $respBody = if (Test-Path $tmpOut) { [System.IO.File]::ReadAllText($tmpOut, [System.Text.Encoding]::UTF8) } else { "" }

        if ($httpCode -notmatch "^2\d\d$") {
            throw "Supabase HTTP $httpCode em $Method $PathAndQuery -> $respBody"
        }
        return $respBody
    }
    finally {
        if ($tmpBody -and (Test-Path $tmpBody)) { Remove-Item $tmpBody -Force -ErrorAction SilentlyContinue }
        if ($tmpOut  -and (Test-Path $tmpOut))  { Remove-Item $tmpOut  -Force -ErrorAction SilentlyContinue }
    }
}

function Get-ExistingKeys {
    param(
        [object]$Config,
        [string]$Table,
        [string]$KeyColumn
    )
    $keys = [System.Collections.Generic.HashSet[string]]::new()
    $pageSize = 1000
    $offset = 0
    $hasMore = $true

    while ($hasMore) {
        $body = Invoke-SupabaseCurl -Config $Config -Method "GET" -PathAndQuery "$($Table)?select=$($KeyColumn)&limit=$pageSize&offset=$offset" -Prefer ""
        if ([string]::IsNullOrWhiteSpace($body) -or $body -eq "[]") {
            $hasMore = $false
        } else {
            $rows = $body | ConvertFrom-Json
            if ($null -eq $rows -or $rows.Count -eq 0) {
                $hasMore = $false
            } else {
                foreach ($r in $rows) {
                    $v = [string]$r.$KeyColumn
                    if (-not [string]::IsNullOrWhiteSpace($v)) { $keys.Add($v) | Out-Null }
                }
                if ($rows.Count -lt $pageSize) { $hasMore = $false }
                else { $offset += $pageSize }
            }
        }
    }
    return $keys
}

function Invoke-BulkUpsert {
    param(
        [object]$Config,
        [string]$Table,
        [array]$Records,
        [int]$BatchSize = 300
    )
    if ($Records.Count -eq 0) { return 0 }
    $total = 0
    for ($i = 0; $i -lt $Records.Count; $i += $BatchSize) {
        $end = [Math]::Min($i + $BatchSize - 1, $Records.Count - 1)
        $batch = @($Records[$i..$end])
        $json = ConvertTo-Json -InputObject $batch -Depth 6 -Compress
        if (-not $json.StartsWith("[")) { $json = "[$json]" }
        $null = Invoke-SupabaseCurl -Config $Config -Method "POST" -PathAndQuery $Table -JsonBody $json -Prefer "resolution=merge-duplicates,return=minimal"
        $total += $batch.Count
    }
    return $total
}

function Invoke-DeleteKeys {
    param(
        [object]$Config,
        [string]$Table,
        [string]$KeyColumn,
        [array]$KeysToRemove
    )
    if ($KeysToRemove.Count -eq 0) { return 0 }
    $removed = 0
    $batchSize = 40
    for ($i = 0; $i -lt $KeysToRemove.Count; $i += $batchSize) {
        $end = [Math]::Min($i + $batchSize - 1, $KeysToRemove.Count - 1)
        $batch = @($KeysToRemove[$i..$end])
        $quoted = $batch | ForEach-Object {
            $escaped = $_.Replace('\', '\\').Replace('"', '\"')
            '"' + $escaped + '"'
        }
        $inExpr = [System.Web.HttpUtility]::UrlEncode("(" + ($quoted -join ",") + ")")
        $null = Invoke-SupabaseCurl -Config $Config -Method "DELETE" -PathAndQuery "$($Table)?$($KeyColumn)=in.$inExpr" -Prefer "return=minimal"
        $removed += $batch.Count
    }
    return $removed
}

function Get-FingerprintFilePath {
    param([object]$Config)
    $logDir = $Config.Logging.LogDirectory
    if (-not [System.IO.Path]::IsPathRooted($logDir)) {
        $logDir = Join-Path -Path $scriptDir -ChildPath $logDir
    }
    if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    return (Join-Path -Path $logDir -ChildPath "sync_fingerprint.json")
}

function Get-FingerprintState {
    param([object]$Config)
    $fpPath = Get-FingerprintFilePath -Config $Config
    if (Test-Path $fpPath) {
        try {
            return (Get-Content -Path $fpPath -Raw -Encoding UTF8 | ConvertFrom-Json)
        } catch {}
    }
    return [PSCustomObject]@{ sgo_hash = ""; sgo_last_change_at = (Get-Date).ToString("o") }
}

function Save-FingerprintState {
    param([object]$Config, [hashtable]$State)
    try {
        $fpPath = Get-FingerprintFilePath -Config $Config
        $json = $State | ConvertTo-Json -Depth 3
        [System.IO.File]::WriteAllText($fpPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

function Get-Sha256Hex {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash  = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Update-SyncStatus {
    param(
        [object]$Config,
        [string]$Fonte,
        [string]$UltimaColeta,
        [int]$TotalRegistros,
        [string]$Status,
        [string]$Mensagem
    )
    try {
        $payload = @( @{
            fonte                = $Fonte
            ultima_coleta        = $UltimaColeta
            ultima_sincronizacao = (Get-Date).ToString("o")
            total_registros      = $TotalRegistros
            status               = $Status
            mensagem             = $Mensagem
        } )
        $json = ConvertTo-Json -InputObject $payload -Depth 4 -Compress
        $null = Invoke-SupabaseCurl -Config $Config -Method "POST" -PathAndQuery $Config.Supabase.StatusTable -JsonBody $json -Prefer "resolution=merge-duplicates,return=minimal"
    } catch {
        Write-SyncLog -Message "Aviso: falha ao gravar sync_status ($Fonte): $($_.Exception.Message)" -Level "WARN" -Config $Config
    }
}

function Sync-HeadendSource {
    param([object]$Config)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $table = $Config.Supabase.HeadendTable
    Write-SyncLog -Message "[HEADEND] Consultando $($Config.Endpoints.HeadendUrl)..." -Level "INFO" -Config $Config

    $raw = $null
    try {
        $raw = Fetch-UpstreamJson -Url $Config.Endpoints.HeadendUrl -TimeoutSeconds $Config.Endpoints.TimeoutSeconds
    }
    catch {
        $msg = "Erro ao consultar Headend: $($_.Exception.Message)"
        Write-SyncLog -Message "[HEADEND] $msg (PROTEÇÃO: nenhuma exclusão realizada)" -Level "ERROR" -Config $Config
        Update-SyncStatus -Config $Config -Fonte "headend_tx_rx" -UltimaColeta "" -TotalRegistros 0 -Status "ERRO" -Mensagem $msg
        return [PSCustomObject]@{ Ok = $false; Received = 0; Upserted = 0; Removed = 0; Error = $msg }
    }

    if (-not ($raw -is [System.Collections.IEnumerable]) -or $raw.Count -eq 0) {
        $msg = "Headend retornou lista vazia/inválida."
        Write-SyncLog -Message "[HEADEND] $msg (PROTEÇÃO: nenhuma exclusão realizada)" -Level "WARN" -Config $Config
        Update-SyncStatus -Config $Config -Fonte "headend_tx_rx" -UltimaColeta "" -TotalRegistros 0 -Status "ERRO" -Mensagem $msg
        return [PSCustomObject]@{ Ok = $false; Received = 0; Upserted = 0; Removed = 0; Error = $msg }
    }

    $nowIso = (Get-Date).ToString("o")
    $records = [System.Collections.Generic.List[hashtable]]::new($raw.Count)
    $sourceKeys = [System.Collections.Generic.HashSet[string]]::new()
    $latestColeta = ""

    foreach ($item in $raw) {
        $key = "$($item.cmts)|$($item.node)|$($item.porta)|$($item.tipo)"
        if ([string]::IsNullOrWhiteSpace($key) -or $key -eq "|||") { continue }
        if (-not $sourceKeys.Add($key)) { continue }

        $dc = [string]$item.data_coleta
        if ($dc -gt $latestColeta) { $latestColeta = $dc }

        $records.Add(@{
            chave_porta       = $key
            id                = if ($null -ne $item.id) { [int64]$item.id } else { $null }
            cod_operadora     = if ($null -ne $item.cod_operadora) { [int]$item.cod_operadora } else { $null }
            estado            = if ($null -ne $item.estado) { [string]$item.estado } else { $null }
            grupo             = if ($null -ne $item.grupo) { [string]$item.grupo } else { $null }
            sigla             = if ($null -ne $item.sigla) { [string]$item.sigla } else { $null }
            cidade            = if ($null -ne $item.cidade) { [string]$item.cidade } else { $null }
            data_coleta       = $dc
            cluster           = if ($null -ne $item.cluster) { [string]$item.cluster } else { $null }
            sigla_grafana     = if ($null -ne $item.sigla_grafana) { [string]$item.sigla_grafana } else { $null }
            cmts              = if ($null -ne $item.cmts) { [string]$item.cmts } else { $null }
            tipo              = if ($null -ne $item.tipo) { [string]$item.tipo } else { $null }
            node              = if ($null -ne $item.node) { [string]$item.node } else { $null }
            porta             = if ($null -ne $item.porta) { [string]$item.porta } else { $null }
            potencia          = if ($null -ne $item.potencia) { [double]$item.potencia } else { $null }
            media_potencia    = if ($null -ne $item.media_potencia) { [double]$item.media_potencia } else { $null }
            status            = if ($null -ne $item.status) { [string]$item.status } else { $null }
            status_potencia   = if ($null -ne $item.status_potencia) { [string]$item.status_potencia } else { $null }
            obs               = if (-not [string]::IsNullOrWhiteSpace($item.OBS)) { [string]$item.OBS } else { $null }
            status_receptores = if ($null -ne $item.STATUS_RECEPTORES) { [string]$item.STATUS_RECEPTORES } else { $null }
            updated_at        = $nowIso
        })
    }

    Write-SyncLog -Message "[HEADEND] Recebidos $($records.Count) registros válidos (coleta: $latestColeta). Enviando UPSERT..." -Level "INFO" -Config $Config

    $upserted = 0
    $removed  = 0
    try {
        $existingKeys = Get-ExistingKeys -Config $Config -Table $table -KeyColumn "chave_porta"
        $batchSize = if ($Config.SyncRules.UpsertBatchSizeHeadend) { [int]$Config.SyncRules.UpsertBatchSizeHeadend } else { 500 }
        $upserted = Invoke-BulkUpsert -Config $Config -Table $table -Records $records.ToArray() -BatchSize $batchSize

        # Identificar chaves obsoletas com trava de segurança
        $toRemove = [System.Collections.Generic.List[string]]::new()
        foreach ($ek in $existingKeys) {
            if (-not $sourceKeys.Contains($ek)) { $toRemove.Add($ek) }
        }

        if ($toRemove.Count -gt 0) {
            $minRec = if ($Config.SyncRules.MinRecordsHeadendToDelete) { [int]$Config.SyncRules.MinRecordsHeadendToDelete } else { 100 }
            $maxPct = if ($Config.SyncRules.MaxAllowedDeletePercentage) { [double]$Config.SyncRules.MaxAllowedDeletePercentage } else { 50 }
            $delPct = if ($existingKeys.Count -gt 0) { ($toRemove.Count / $existingKeys.Count) * 100 } else { 0 }

            if ($records.Count -lt $minRec -or $delPct -gt $maxPct) {
                Write-SyncLog -Message "[HEADEND] PROTEÇÃO: Remoção de $($toRemove.Count) portas ($([Math]::Round($delPct,1))%) bloqueada!" -Level "WARN" -Config $Config
            } else {
                $removed = Invoke-DeleteKeys -Config $Config -Table $table -KeyColumn "chave_porta" -KeysToRemove $toRemove.ToArray()
            }
        }

        $sw.Stop()
        $headAgeMin = 0
        try {
            if ($latestColeta) {
                $dtCol = [datetime]::Parse($latestColeta)
                $headAgeMin = [Math]::Max(0, [Math]::Round(((Get-Date) - $dtCol).TotalMinutes, 1))
            }
        } catch {}

        $headStatus = if ($headAgeMin -ge 15) { "ALERTA_CACHE" } else { "OK" }
        $msg = "idade_coleta=${headAgeMin}min | Sincronizado em $([Math]::Round($sw.Elapsed.TotalSeconds,1))s ($upserted upsert, $removed removidos)"
        if ($headStatus -eq "ALERTA_CACHE") {
            Write-SyncLog -Message "[HEADEND] ALERTA: data_coleta congelada há ${headAgeMin} min ($latestColeta)!" -Level "WARN" -Config $Config
        } else {
            Write-SyncLog -Message "[HEADEND] $msg" -Level "SUCCESS" -Config $Config
        }
        Update-SyncStatus -Config $Config -Fonte "headend_tx_rx" -UltimaColeta $latestColeta -TotalRegistros $records.Count -Status $headStatus -Mensagem $msg
        return [PSCustomObject]@{ Ok = $true; Received = $records.Count; Upserted = $upserted; Removed = $removed; Error = $null }
    }
    catch {
        $msg = "Erro ao gravar Headend no Supabase: $($_.Exception.Message)"
        Write-SyncLog -Message "[HEADEND] $msg" -Level "ERROR" -Config $Config
        Update-SyncStatus -Config $Config -Fonte "headend_tx_rx" -UltimaColeta $latestColeta -TotalRegistros $records.Count -Status "ERRO" -Mensagem $msg
        return [PSCustomObject]@{ Ok = $false; Received = $records.Count; Upserted = $upserted; Removed = $removed; Error = $msg }
    }
}

function Sync-SgoSource {
    param([object]$Config)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $table = $Config.Supabase.SgoTable
    Write-SyncLog -Message "[SGO] Consultando endpoint SGO..." -Level "INFO" -Config $Config

    $raw = $null
    try {
        $raw = Fetch-UpstreamJson -Url $Config.Endpoints.SgoUrl -TimeoutSeconds $Config.Endpoints.TimeoutSeconds
    }
    catch {
        $msg = "Erro ao consultar SGO: $($_.Exception.Message)"
        Write-SyncLog -Message "[SGO] $msg (PROTEÇÃO: nenhuma exclusão realizada)" -Level "ERROR" -Config $Config
        Update-SyncStatus -Config $Config -Fonte "sgo_incidentes" -UltimaColeta "" -TotalRegistros 0 -Status "ERRO" -Mensagem $msg
        return [PSCustomObject]@{ Ok = $false; Received = 0; Upserted = 0; Removed = 0; Error = $msg }
    }

    $rows = if ($raw.tabela) { @($raw.tabela) } elseif ($raw -is [System.Collections.IEnumerable]) { @($raw) } else { @() }
    $sharedAt = if ($raw.shared_at) { [string]$raw.shared_at } else { (Get-Date).ToString("o") }
    $cacheAgeSec = if ($null -ne $raw.cache_age_seconds) { [int]$raw.cache_age_seconds } else { -1 }

    if ($rows.Count -eq 0) {
        $msg = "SGO retornou lista vazia/inválida."
        Write-SyncLog -Message "[SGO] $msg (PROTEÇÃO: nenhuma exclusão realizada)" -Level "WARN" -Config $Config
        Update-SyncStatus -Config $Config -Fonte "sgo_incidentes" -UltimaColeta $sharedAt -TotalRegistros 0 -Status "ERRO" -Mensagem $msg
        return [PSCustomObject]@{ Ok = $false; Received = 0; Upserted = 0; Removed = 0; Error = $msg }
    }

    $nowIso = (Get-Date).ToString("o")
    $records = [System.Collections.Generic.List[hashtable]]::new($rows.Count)
    $sourceKeys = [System.Collections.Generic.HashSet[string]]::new()

    foreach ($item in $rows) {
        $id = [string]$item.id
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        if (-not $sourceKeys.Add($id)) { continue }

        $records.Add(@{
            id                 = $id
            tecnologia         = if ($null -ne $item.tecnologia) { [string]$item.tecnologia } else { $null }
            origem_fibra       = if ($null -ne $item.origem_fibra) { [string]$item.origem_fibra } else { $null }
            cidade             = if ($null -ne $item.cidade) { [string]$item.cidade } else { $null }
            status_sgo         = if ($null -ne $item.status_sgo) { [string]$item.status_sgo } else { $null }
            tipo               = if ($null -ne $item.tipo) { [string]$item.tipo } else { $null }
            topologia          = if ($null -ne $item.topologia) { [string]$item.topologia } else { $null }
            node               = if ($null -ne $item.node) { [string]$item.node } else { $null }
            qtd_nodes          = if ($null -ne $item.qtd_nodes -and "$($item.qtd_nodes)" -match '^\d+$') { [int]$item.qtd_nodes } else { $null }
            tempo_aberto       = if ($null -ne $item.tempo_aberto) { [string]$item.tempo_aberto } else { $null }
            tempo_aberto_horas = if ($null -ne $item.tempo_aberto_horas) { [double]$item.tempo_aberto_horas } else { $null }
            inicio             = if ($null -ne $item.inicio) { [string]$item.inicio } else { $null }
            escal_tkt          = if ($null -ne $item.escal_tkt) { [string]$item.escal_tkt } else { $null }
            log_node           = if ($null -ne $item.log_node) { [string]$item.log_node } else { $null }
            log_reprog         = if ($null -ne $item.log_reprog) { [string]$item.log_reprog } else { $null }
            causas             = if ($null -ne $item.causas) { [string]$item.causas } else { $null }
            ura_esp            = if ($null -ne $item.ura_esp) { [string]$item.ura_esp } else { $null }
            cr                 = if ($null -ne $item.cr) { [string]$item.cr } else { $null }
            cr_1h              = if ($null -ne $item.cr_1h) { [string]$item.cr_1h } else { $null }
            toa                = if ($null -ne $item.toa) { [string]$item.toa } else { $null }
            status_toa         = if ($null -ne $item.status_toa) { [string]$item.status_toa } else { $null }
            escal_task         = if ($null -ne $item.escal_task) { [string]$item.escal_task } else { $null }
            sla                = if ($null -ne $item.sla) { [string]$item.sla } else { $null }
            sla_label          = if ($null -ne $item.sla_label) { [string]$item.sla_label } else { $null }
            organizacao        = if ($null -ne $item.organizacao) { [string]$item.organizacao } else { $null }
            grupo              = if ($null -ne $item.grupo) { [string]$item.grupo } else { $null }
            cat_prod2          = if ($null -ne $item.cat_prod2) { [string]$item.cat_prod2 } else { $null }
            cat_prod3          = if ($null -ne $item.cat_prod3) { [string]$item.cat_prod3 } else { $null }
            sumario            = if ($null -ne $item.sumario) { [string]$item.sumario } else { $null }
            updated_at         = $nowIso
        })
    }

    Write-SyncLog -Message "[SGO] Recebidos $($records.Count) incidentes válidos (shared_at: $sharedAt). Enviando UPSERT..." -Level "INFO" -Config $Config

    $upserted = 0
    $removed  = 0
    try {
        $existingKeys = Get-ExistingKeys -Config $Config -Table $table -KeyColumn "id"
        $batchSize = if ($Config.SyncRules.UpsertBatchSizeSgo) { [int]$Config.SyncRules.UpsertBatchSizeSgo } else { 200 }
        $upserted = Invoke-BulkUpsert -Config $Config -Table $table -Records $records.ToArray() -BatchSize $batchSize

        # Remover incidentes encerrados (que deixaram de existir na fonte) com trava de segurança
        $toRemove = [System.Collections.Generic.List[string]]::new()
        foreach ($ek in $existingKeys) {
            if (-not $sourceKeys.Contains($ek)) { $toRemove.Add($ek) }
        }

        if ($toRemove.Count -gt 0) {
            $minRec = if ($Config.SyncRules.MinRecordsSgoToDelete) { [int]$Config.SyncRules.MinRecordsSgoToDelete } else { 10 }
            $maxPct = if ($Config.SyncRules.MaxAllowedDeletePercentage) { [double]$Config.SyncRules.MaxAllowedDeletePercentage } else { 50 }
            $delPct = if ($existingKeys.Count -gt 0) { ($toRemove.Count / $existingKeys.Count) * 100 } else { 0 }

            if ($records.Count -lt $minRec -or $delPct -gt $maxPct) {
                Write-SyncLog -Message "[SGO] PROTEÇÃO: Remoção de $($toRemove.Count) incidentes ($([Math]::Round($delPct,1))%) bloqueada!" -Level "WARN" -Config $Config
            } else {
                $removed = Invoke-DeleteKeys -Config $Config -Table $table -KeyColumn "id" -KeysToRemove $toRemove.ToArray()
            }
        }

        $sw.Stop()
        # Detectar congelamento real da lista de IDs do SGO (mesmo se cache_age_seconds resetar)
        $sortedIds = ($sourceKeys | Sort-Object) -join ","
        $currHash = Get-Sha256Hex -Text $sortedIds
        $fp = Get-FingerprintState -Config $Config
        $nowDt = Get-Date
        $lastChangeIso = $nowDt.ToString("o")
        $noChangeMin = 0

        if ($fp.sgo_hash -eq $currHash -and -not [string]::IsNullOrWhiteSpace($fp.sgo_last_change_at)) {
            $lastChangeIso = [string]$fp.sgo_last_change_at
            try {
                $dtLc = [datetime]::Parse($lastChangeIso)
                $noChangeMin = [Math]::Max(0, [Math]::Round(($nowDt - $dtLc).TotalMinutes, 1))
            } catch {}
        } else {
            Save-FingerprintState -Config $Config -State @{
                sgo_hash           = $currHash
                sgo_last_change_at = $lastChangeIso
            }
        }

        $isCacheStale = ($cacheAgeSec -ge 900) -or ($noChangeMin -ge 45)
        $sgoStatus = if ($isCacheStale) { "ALERTA_CACHE" } else { "OK" }
        $cacheLabel = if ($cacheAgeSec -ge 0) { "${cacheAgeSec}s" } else { "nd" }
        $msg = "cache_age=${cacheLabel} | sem_mudanca_ids=${noChangeMin}min | Sincronizado em $([Math]::Round($sw.Elapsed.TotalSeconds,1))s ($upserted upsert, $removed removidos)"

        if ($isCacheStale) {
            Write-SyncLog -Message "[SGO] ALERTA DE FONTE CONGELADA: $msg" -Level "WARN" -Config $Config
        } else {
            Write-SyncLog -Message "[SGO] $msg" -Level "SUCCESS" -Config $Config
        }

        Update-SyncStatus -Config $Config -Fonte "sgo_incidentes" -UltimaColeta $sharedAt -TotalRegistros $records.Count -Status $sgoStatus -Mensagem $msg
        return [PSCustomObject]@{ Ok = $true; Received = $records.Count; Upserted = $upserted; Removed = $removed; Error = $null }
    }
    catch {
        $msg = "Erro ao gravar SGO no Supabase: $($_.Exception.Message)"
        Write-SyncLog -Message "[SGO] $msg" -Level "ERROR" -Config $Config
        Update-SyncStatus -Config $Config -Fonte "sgo_incidentes" -UltimaColeta $sharedAt -TotalRegistros $records.Count -Status "ERRO" -Mensagem $msg
        return [PSCustomObject]@{ Ok = $false; Received = $records.Count; Upserted = $upserted; Removed = $removed; Error = $msg }
    }
}

function Invoke-FullOnlineSync {
    param([object]$Config)

    $createdNew = $false
    $mutex = New-Object System.Threading.Mutex($false, "Local\SyncHeadendSgoOnlineMutex", [ref]$createdNew)
    $acquired = $false
    try {
        try {
            $acquired = $mutex.WaitOne(1000)
        } catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }

        if (-not $acquired) {
            Write-SyncLog -Message "Já existe uma sincronização em andamento. Pulando este disparo para evitar concorrência." -Level "WARN" -Config $Config
            return $true
        }

        $start = Get-Date
        Write-SyncLog -Message "======================================================================" -Level "INFO" -Config $Config
        Write-SyncLog -Message "INICIANDO CICLO ONLINE (HEADEND TX/RX + SGO -> SUPABASE)" -Level "INFO" -Config $Config

        $rHead = Sync-HeadendSource -Config $Config
        $rSgo  = Sync-SgoSource -Config $Config

        $elapsed = ((Get-Date) - $start).TotalSeconds.ToString("0.0")
        Write-SyncLog -Message "CICLO CONCLUÍDO em ${elapsed}s | Headend: $($rHead.Upserted) upsert / $($rHead.Removed) rem | SGO: $($rSgo.Upserted) upsert / $($rSgo.Removed) rem" -Level $(if ($rHead.Ok -and $rSgo.Ok) { "SUCCESS" } else { "WARN" }) -Config $Config
        return ($rHead.Ok -and $rSgo.Ok)
    }
    finally {
        if ($acquired) { try { $mutex.ReleaseMutex() } catch {} }
        if ($mutex) { $mutex.Dispose() }
    }
}

# Ponto de Entrada
try {
    $cfg = Get-OnlineConfig -Path $ConfigFile
} catch {
    Write-Error $_
    exit 1
}

if ($Loop) {
    $secs = $IntervalMinutes * 60
    $cycle = 0
    Write-SyncLog -Message "Modo LOOP Online ativado: sincronizando a cada $IntervalMinutes minutos." -Level "INFO" -Config $cfg
    while ($true) {
        $cycle++
        try {
            $null = Invoke-FullOnlineSync -Config $cfg
        } catch {
            Write-SyncLog -Message "Exceção inesperada no ciclo #${cycle}: $($_.Exception.Message)" -Level "ERROR" -Config $cfg
        }

        $nextRun = (Get-Date).AddSeconds($secs)
        Write-SyncLog -Message "Ciclo #$cycle finalizado. Próxima atualização às $($nextRun.ToString('HH:mm:ss')) (aguardando $IntervalMinutes min)..." -Level "INFO" -Config $cfg

        for ($rem = $secs; $rem -gt 0; $rem--) {
            $tsSpan = [TimeSpan]::FromSeconds($rem)
            Write-Host -NoNewline ("`r  [Aguardando] Proxima atualizacao em {0:mm\:ss} (as {1}) - CTRL+C para parar   " -f $tsSpan, $nextRun.ToString('HH:mm:ss')) -ForegroundColor DarkGray
            Start-Sleep -Seconds 1
        }
        Write-Host ""
    }
} else {
    $ok = Invoke-FullOnlineSync -Config $cfg
    if (-not $ok) { exit 1 }
    exit 0
}
