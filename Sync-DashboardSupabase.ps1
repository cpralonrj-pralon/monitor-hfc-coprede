<#
.SYNOPSIS
    Rotina de Sincronização Automatizada entre Endpoint de Dashboard e Supabase.
.DESCRIPTION
    Consulta a API do dashboard periodicamente (ou via Agendador de Tarefas), compara os dados
    recebidos com os dados existentes no Supabase e aplica regras de INSERT, UPDATE e DELETE/ENCERRAMENTO
    com mecanismo estrito de proteção contra exclusão indevida e auditoria em log.
.PARAMETER ConfigFile
    Caminho para o arquivo de configuração JSON (Padrão: config.json no diretório do script).
.PARAMETER Loop
    Se fornecido, mantém o script em execução contínua com intervalo configurado.
.PARAMETER IntervalMinutes
    Intervalo em minutos para execução no modo loop (Padrão: 5).
#>
[CmdletBinding()]
param(
    [string]$ConfigFile,
    [switch]$Loop,
    [int]$IntervalMinutes = 5
)

# Resolução segura do diretório do script e arquivo de configuração
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
if ([string]::IsNullOrWhiteSpace($scriptDir)) { $scriptDir = (Get-Location).Path }

if ([string]::IsNullOrWhiteSpace($ConfigFile)) {
    $ConfigFile = Join-Path -Path $scriptDir -ChildPath "config.json"
}

# Forçar TLS 1.2 e UTF-8
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

#region Funções de Suporte e Logging
function Get-Configuration {
    param([string]$Path)
    if (-not (Test-Path -Path $Path)) {
        throw "Arquivo de configuração não encontrado: $Path"
    }
    try {
        $raw = Get-Content -Path $Path -Raw -Encoding UTF8
        return ($raw | ConvertFrom-Json)
    }
    catch {
        throw "Erro ao carregar/decodificar $($Path): $($_.Exception.Message)"
    }
}

function Write-LogMessage {
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet("INFO", "SUCCESS", "WARN", "ERROR")][string]$Level = "INFO",
        [object]$Config
    )

    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $logLine = "[$timestamp] [$Level] $Message"

    # Log no Console
    if ($Config.Logging.LogToConsole -ne $false) {
        $color = switch ($Level) {
            "SUCCESS" { "Green" }
            "WARN"    { "Yellow" }
            "ERROR"   { "Red" }
            default   { "Cyan" }
        }
        Write-Host $logLine -ForegroundColor $color
    }

    # Log em Arquivo
    try {
        $logDir = $Config.Logging.LogDirectory
        if (-not [System.IO.Path]::IsPathRooted($logDir)) {
            $logDir = Join-Path -Path $scriptDir -ChildPath $logDir
        }
        if (-not (Test-Path -Path $logDir)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }

        $logFile = Join-Path -Path $logDir -ChildPath ("sync_{0}.log" -f (Get-Date).ToString("yyyy-MM-dd"))
        [System.IO.File]::AppendAllText($logFile, "$logLine`r`n", [System.Text.Encoding]::UTF8)
    }
    catch {
        Write-Warning "Falha ao gravar arquivo de log: $($_.Exception.Message)"
    }
}
#endregion

function Get-SupabaseTableColumns {
    param([object]$Config)
    try {
        $baseUrl = $Config.Supabase.Url.TrimEnd('/')
        $table = $Config.Supabase.TableName
        $headers = Get-SupabaseHeaders -Config $Config
        $res = Invoke-RestMethod -Uri "$baseUrl/rest/v1/" -Headers $headers -UserAgent "SupabaseSyncBot/1.0" -TimeoutSec 15
        if ($res.definitions.$table -and $res.definitions.$table.properties) {
            return @($res.definitions.$table.properties.PSObject.Properties.Name)
        }
    } catch {
        # Continua mesmo se não conseguir consultar definições
    }
    return @()
}

function ConvertTo-SupabaseRecord {
    param(
        [PSCustomObject]$SourceItem,
        [array]$AllowedColumns,
        [string]$IdColumn
    )

    $record = @{}
    $itemId = $null
    foreach ($p in $SourceItem.PSObject.Properties) {
        if ($p.Name -ieq $IdColumn) {
            $itemId = [string]$p.Value
            break
        }
    }
    $record[$IdColumn] = $itemId

    if ($AllowedColumns.Count -gt 0) {
        foreach ($col in $AllowedColumns) {
            if ($col -ieq $IdColumn -or $col -in @("created_at", "updated_at")) { continue }

            if ($col -ieq "dados_completos") {
                $record["dados_completos"] = $SourceItem
            } elseif ($col -ieq "status") {
                if ($SourceItem.status_sgo) {
                    $record["status"] = [string]$SourceItem.status_sgo
                } elseif ($SourceItem.status) {
                    $record["status"] = [string]$SourceItem.status
                } else {
                    $record["status"] = "ATIVO"
                }
            } else {
                foreach ($p in $SourceItem.PSObject.Properties) {
                    if ($p.Name -ieq $col) {
                        $record[$col] = $p.Value
                        break
                    }
                }
            }
        }
    } else {
        $record["dados_completos"] = $SourceItem
        $record["status"] = if ($SourceItem.status_sgo) { [string]$SourceItem.status_sgo } else { "ATIVO" }
    }

    return $record
}
function Get-SupabaseHeaders {
    param([object]$Config)
    $apiKey = $Config.Supabase.ApiKey
    $headers = @{
        "apikey"       = $apiKey
        "Content-Type" = "application/json"
    }
    # Se a chave for JWT tradicional (começa com 'ey...'), envia Authorization Bearer
    if ($apiKey.StartsWith("ey", [System.StringComparison]::OrdinalIgnoreCase)) {
        $headers["Authorization"] = "Bearer $apiKey"
    }
    return $headers
}

function Get-SupabaseRecords {
    param(
        [object]$Config
    )

    $baseUrl = $Config.Supabase.Url.TrimEnd('/')
    $table = $Config.Supabase.TableName
    $headers = Get-SupabaseHeaders -Config $Config

    $allRecords = [System.Collections.Generic.List[object]]::new()
    $pageSize = 1000
    $offset = 0
    $hasMore = $true

    # Paginação PostgREST usando limit e offset
    while ($hasMore) {
        $url = "$baseUrl/rest/v1/$($table)?select=*&limit=$pageSize&offset=$offset"

        $response = Invoke-RestMethod -Uri $url -Method Get -Headers $headers -UserAgent "SupabaseSyncBot/1.0" -TimeoutSec 30
        if ($null -eq $response -or $response.Count -eq 0) {
            $hasMore = $false
        } else {
            foreach ($item in $response) {
                $allRecords.Add($item)
            }
            if ($response.Count -lt $pageSize) {
                $hasMore = $false
            } else {
                $offset += $pageSize
            }
        }
    }

    return $allRecords
}

function Invoke-SupabaseRequest {
    param(
        [object]$Config,
        [string]$Method,
        [string]$PathAndQuery,
        [string]$JsonBody,
        [string]$Prefer = "return=minimal"
    )

    $baseUrl = $Config.Supabase.Url.TrimEnd('/')
    $apiKey = $Config.Supabase.ApiKey
    $url = "$baseUrl/rest/v1/$PathAndQuery"

    $curlExe = (Get-Command "curl.exe" -ErrorAction SilentlyContinue)

    if ($curlExe -and -not [string]::IsNullOrWhiteSpace($JsonBody)) {
        $tempFile = [System.IO.Path]::GetTempFileName()
        try {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $bytes = $utf8NoBom.GetBytes($JsonBody)
            [System.IO.File]::WriteAllBytes($tempFile, $bytes)

            $argsCurl = @(
                "-s", "-w", "%{http_code}",
                "-X", $Method.ToUpper(),
                $url,
                "-H", "apikey: $apiKey",
                "-H", "Content-Type: application/json",
                "-H", "Prefer: $Prefer",
                "-H", "User-Agent: SupabaseSyncBot/1.0",
                "--data-binary", "@$tempFile"
            )

            $httpCode = & $curlExe.Source @argsCurl
            if ($httpCode -notmatch "^2\d\d$") {
                throw "Supabase retornou código HTTP $httpCode na requisição $Method $PathAndQuery"
            }
            return
        }
        finally {
            if (Test-Path $tempFile) { Remove-Item $tempFile -Force }
        }
    } else {
        $headers = Get-SupabaseHeaders -Config $Config
        if ($Prefer) { $headers["Prefer"] = $Prefer }

        $reqArgs = @{
            Uri        = $url
            Method     = $Method
            Headers    = $headers
            UserAgent  = "SupabaseSyncBot/1.0"
            TimeoutSec = 30
        }
        if (-not [string]::IsNullOrWhiteSpace($JsonBody)) {
            $reqArgs["Body"] = $JsonBody
        }
        Invoke-RestMethod @reqArgs | Out-Null
    }
}

function Invoke-SupabaseInsert {
    param(
        [object]$Config,
        [array]$Records
    )

    if ($Records.Count -eq 0) { return 0 }
    $table = $Config.Supabase.TableName

    # Inserção em lotes de 100 para evitar payload excessivo
    $batchSize = 100
    $insertedCount = 0

    for ($i = 0; $i -lt $Records.Count; $i += $batchSize) {
        $currentBatch = $Records[$i..([Math]::Min($i + $batchSize - 1, $Records.Count - 1))]
        $jsonBody = $currentBatch | ConvertTo-Json -Depth 10 -Compress

        Invoke-SupabaseRequest -Config $Config -Method "POST" -PathAndQuery $table -JsonBody $jsonBody -Prefer "resolution=merge-duplicates,return=minimal"
        $insertedCount += $currentBatch.Count
    }

    return $insertedCount
}

function Invoke-SupabaseUpdate {
    param(
        [object]$Config,
        [string]$Id,
        [hashtable]$Data
    )

    $table = $Config.Supabase.TableName
    $idCol = $Config.Supabase.IdColumn

    # Adicionar timestamp de atualização se aplicável
    if ($Data.ContainsKey("updated_at") -eq $false) {
        $Data["updated_at"] = (Get-Date).ToString("o")
    }

    $jsonBody = $Data | ConvertTo-Json -Depth 10 -Compress
    $pathAndQuery = "$($table)?$($idCol)=eq.$([System.Web.HttpUtility]::UrlEncode($Id))"

    Invoke-SupabaseRequest -Config $Config -Method "PATCH" -PathAndQuery $pathAndQuery -JsonBody $jsonBody -Prefer "return=minimal"
}

function Invoke-SupabaseDeleteOrSoftDelete {
    param(
        [object]$Config,
        [array]$IdsToRemove
    )

    if ($IdsToRemove.Count -eq 0) { return 0 }

    $table = $Config.Supabase.TableName
    $idCol = $Config.Supabase.IdColumn
    $mode = $Config.SyncRules.DeleteMode.ToUpper()

    $processedCount = 0
    # Processar em lotes de 50
    $batchSize = 50
    for ($i = 0; $i -lt $IdsToRemove.Count; $i += $batchSize) {
        $batch = $IdsToRemove[$i..([Math]::Min($i + $batchSize - 1, $IdsToRemove.Count - 1))]
        $idsJoined = ($batch | ForEach-Object { [System.Web.HttpUtility]::UrlEncode($_) }) -join ","

        if ($mode -eq "HARD") {
            # DELETE físico
            $pathAndQuery = "$($table)?$($idCol)=in.($idsJoined)"
            Invoke-SupabaseRequest -Config $Config -Method "DELETE" -PathAndQuery $pathAndQuery -Prefer "return=minimal"
        } else {
            # SOFT delete (marcar como ENCERRADO)
            $softField = if ($Config.SyncRules.SoftDeleteField) { $Config.SyncRules.SoftDeleteField } else { "status" }
            $softVal = if ($Config.SyncRules.SoftDeleteValue) { $Config.SyncRules.SoftDeleteValue } else { "ENCERRADO" }
            $patchBody = @{
                $softField = $softVal
                "updated_at" = (Get-Date).ToString("o")
            } | ConvertTo-Json -Compress

            $pathAndQuery = "$($table)?$($idCol)=in.($idsJoined)"
            Invoke-SupabaseRequest -Config $Config -Method "PATCH" -PathAndQuery $pathAndQuery -JsonBody $patchBody -Prefer "return=minimal"
        }
        $processedCount += $batch.Count
    }

    return $processedCount
}
#endregion

#region Comparador de Registros
function Compare-RecordDifferences {
    param(
        [PSCustomObject]$SourceItem,
        [PSCustomObject]$DbItem,
        [array]$IgnoredFields
    )

    $diffProperties = @{}
    $hasDiff = $false

    # Campos do item recebido
    $sourceProperties = $SourceItem.PSObject.Properties | Select-Object -ExpandProperty Name

    foreach ($prop in $sourceProperties) {
        if ($IgnoredFields -contains $prop) { continue }

        $valSrc = $SourceItem.$prop
        $valDb = $DbItem.$prop

        # Normalizar strings/nulos para comparação precisa
        $strSrc = if ($null -eq $valSrc) { "" } else { [string]$valSrc }
        $strDb = if ($null -eq $valDb) { "" } else { [string]$valDb }

        if ($strSrc -ne $strDb) {
            $hasDiff = $true
            $diffProperties[$prop] = $valSrc
        }
    }

    if ($hasDiff) {
        return $diffProperties
    }
    return $null
}
#endregion

#region Ciclo Principal de Sincronização
function Invoke-SyncCycle {
    param(
        [object]$Config
    )

    $startTime = Get-Date
    $stats = [PSCustomObject]@{
        ReceivedCount = 0
        InsertedCount = 0
        UpdatedCount  = 0
        RemovedCount  = 0
        Errors        = [System.Collections.Generic.List[string]]::new()
    }

    Write-LogMessage -Message "Iniciando ciclo de sincronização com o endpoint..." -Level "INFO" -Config $Config

    # 1. Consulta ao Endpoint da API com Tratamento Robusto de Falhas (curl.exe nativo ou Invoke-WebRequest)
    $rawResponse = $null
    try {
        $endpointUrl = $Config.Endpoint.Url
        $timeoutSec = if ($Config.Endpoint.TimeoutSeconds) { [int]$Config.Endpoint.TimeoutSeconds } else { 60 }
        
        $content = $null
        $curlExe = (Get-Command "curl.exe" -ErrorAction SilentlyContinue)

        if ($curlExe) {
            $curlArgs = @("-s", "--max-time", "$timeoutSec", "$endpointUrl")
            $content = & $curlExe.Source @curlArgs
        }

        if ([string]::IsNullOrWhiteSpace($content)) {
            $reqArgs = @{
                Uri             = $endpointUrl
                Method          = "Get"
                TimeoutSec      = $timeoutSec
                UseBasicParsing = $true
            }
            if ($Config.Endpoint.Headers) {
                $customHeaders = @{}
                foreach ($prop in $Config.Endpoint.Headers.PSObject.Properties) {
                    if (-not [string]::IsNullOrWhiteSpace($prop.Name)) {
                        $customHeaders[$prop.Name] = [string]$prop.Value
                    }
                }
                if ($customHeaders.Count -gt 0) {
                    $reqArgs["Headers"] = $customHeaders
                }
            }

            $responseObj = Invoke-WebRequest @reqArgs -ErrorAction Stop
            if ($responseObj.StatusCode -ne 200) {
                throw "O endpoint retornou código HTTP $($responseObj.StatusCode) inesperado."
            }
            $content = $responseObj.Content
        }

        if ([string]::IsNullOrWhiteSpace($content)) {
            throw "O endpoint retornou uma resposta em branco/vazia."
        }

        $rawResponse = $content | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $errMsg = "Falha crítica ao consultar o endpoint: $($_.Exception.Message)"
        Write-LogMessage -Message $errMsg -Level "ERROR" -Config $Config
        $stats.Errors.Add($errMsg)

        # Regra de Proteção: Não continuar nem excluir nada se o endpoint falhar
        Write-LogMessage -Message "PROTEÇÃO ATIVA: Nenhuma alteração ou exclusão será realizada no Supabase devido ao erro na consulta." -Level "WARN" -Config $Config
        return $stats
    }

    # 2. Normalizar e Validar Lista de Dados Recebidos
    $receivedItems = @()
    if ($rawResponse.tabela -and ($rawResponse.tabela -is [System.Collections.IEnumerable])) {
        $receivedItems = @($rawResponse.tabela)
    } elseif ($rawResponse -is [System.Collections.IEnumerable] -and -not ($rawResponse -is [string])) {
        $receivedItems = @($rawResponse)
    } elseif ($rawResponse.data -and ($rawResponse.data -is [System.Collections.IEnumerable])) {
        $receivedItems = @($rawResponse.data)
    } elseif ($rawResponse.records -and ($rawResponse.records -is [System.Collections.IEnumerable])) {
        $receivedItems = @($rawResponse.records)
    } elseif ($rawResponse.result -and ($rawResponse.result -is [System.Collections.IEnumerable])) {
        $receivedItems = @($rawResponse.result)
    } else {
        $receivedItems = @($rawResponse)
    }

    $idColumn = $Config.Supabase.IdColumn
    $validSourceList = [System.Collections.Generic.List[object]]::new()
    $sourceIdSet = [System.Collections.Generic.HashSet[string]]::new()

    foreach ($item in $receivedItems) {
        # Identificar dinamicamente o ID (case-insensitive para o idColumn)
        $itemId = $null
        foreach ($prop in $item.PSObject.Properties) {
            if ($prop.Name -ieq $idColumn) {
                $itemId = [string]$prop.Value
                break
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($itemId)) {
            $validSourceList.Add($item)
            $sourceIdSet.Add($itemId) | Out-Null
        }
    }

    $stats.ReceivedCount = $validSourceList.Count
    Write-LogMessage -Message "Quantidade de registros válidos recebidos do endpoint: $($stats.ReceivedCount)" -Level "INFO" -Config $Config

    # 3. Consultar Dados Existentes no Supabase
    $dbRecords = @()
    try {
        $dbRecords = Get-SupabaseRecords -Config $Config
        Write-LogMessage -Message "Quantidade de registros existentes no Supabase: $($dbRecords.Count)" -Level "INFO" -Config $Config
    }
    catch {
        $errMsg = "Falha ao consultar tabela no Supabase: $($_.Exception.Message)"
        Write-LogMessage -Message $errMsg -Level "ERROR" -Config $Config
        $stats.Errors.Add($errMsg)
        return $stats
    }

    # Criar mapa dos registros existentes pelo ID
    $dbMap = @{}
    $softField = if ($Config.SyncRules.SoftDeleteField) { $Config.SyncRules.SoftDeleteField } else { "status" }
    $softVal = if ($Config.SyncRules.SoftDeleteValue) { $Config.SyncRules.SoftDeleteValue } else { "ENCERRADO" }

    foreach ($row in $dbRecords) {
        $rowId = $null
        foreach ($prop in $row.PSObject.Properties) {
            if ($prop.Name -ieq $idColumn) {
                $rowId = [string]$prop.Value
                break
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($rowId)) {
            $dbMap[$rowId] = $row
        }
    }

    # 4. Determinar INSERTs e UPDATEs
    $allowedCols = Get-SupabaseTableColumns -Config $Config
    $toInsert = [System.Collections.Generic.List[object]]::new()
    $toUpdate = [System.Collections.Generic.List[hashtable]]::new()
    $ignoredFields = @($Config.SyncRules.IgnoredFieldsForDiff)

    foreach ($sourceItem in $validSourceList) {
        # Localiza o valor exato do ID
        $sId = $null
        foreach ($prop in $sourceItem.PSObject.Properties) {
            if ($prop.Name -ieq $idColumn) {
                $sId = [string]$prop.Value
                break
            }
        }

        $formattedRecord = ConvertTo-SupabaseRecord -SourceItem $sourceItem -AllowedColumns $allowedCols -IdColumn $idColumn

        if (-not $dbMap.ContainsKey($sId)) {
            # Novo ID -> Inserir
            $toInsert.Add($formattedRecord)
        } else {
            # ID já existente -> Comparar campos
            $dbItem = $dbMap[$sId]
            
            # Se for soft delete e o item estiver marcado como ENCERRADO, precisamos reativar se retornou na API
            $reactivate = $false
            if ($Config.SyncRules.DeleteMode.ToUpper() -ne "HARD" -and $dbItem.$softField -eq $softVal) {
                $reactivate = $true
            }

            # Se a tabela tem dados_completos, compara o objeto fonte com o dados_completos salvo
            $dbSourceCompare = if ($dbItem.dados_completos) { $dbItem.dados_completos } else { $dbItem }
            $detectedDiffs = Compare-RecordDifferences -SourceItem $sourceItem -DbItem $dbSourceCompare -IgnoredFields $ignoredFields

            if ($detectedDiffs -or $reactivate) {
                $diffChanges = @{}
                if ($formattedRecord.ContainsKey("dados_completos")) {
                    $diffChanges["dados_completos"] = $sourceItem
                }
                if ($formattedRecord.ContainsKey("status")) {
                    $diffChanges["status"] = $formattedRecord["status"]
                }
                if ($detectedDiffs) {
                    foreach ($k in $detectedDiffs.Keys) {
                        if ($formattedRecord.ContainsKey($k)) {
                            $diffChanges[$k] = $formattedRecord[$k]
                        }
                    }
                }
                $toUpdate.Add(@{
                    Id = $sId
                    Changes = $diffChanges
                })
            }
        }
    }

    # 5. Determinar IDs que Deixaram de Existir na Fonte (Remoção ou Encerramento)
    $toRemoveIds = [System.Collections.Generic.List[string]]::new()
    foreach ($dbId in $dbMap.Keys) {
        if (-not $sourceIdSet.Contains($dbId)) {
            # Se já estiver ENCERRADO no banco e o modo for SOFT, não precisa reprocessar
            $currentDbItem = $dbMap[$dbId]
            if ($Config.SyncRules.DeleteMode.ToUpper() -ne "HARD" -and $currentDbItem.$softField -eq $softVal) {
                continue
            }
            $toRemoveIds.Add($dbId)
        }
    }

    # 6. Validação de Segurança Contra Exclusão Indevida em Massa
    $allowDelete = $true
    if ($toRemoveIds.Count -gt 0) {
        # Se a fonte retornou zero registros mas havia dados no banco, provável falha silenciosa da API
        if ($stats.ReceivedCount -lt $Config.SyncRules.SafetyMinRecordsToAllowDelete -and $dbMap.Count -gt 0) {
            $allowDelete = $false
            $warnMsg = "PROTEÇÃO: Tentativa de remoção bloqueada! Recebidos $($stats.ReceivedCount) itens, abaixo do mínimo seguro ($($Config.SyncRules.SafetyMinRecordsToAllowDelete))."
            Write-LogMessage -Message $warnMsg -Level "WARN" -Config $Config
            $stats.Errors.Add($warnMsg)
        } else {
            # Verificar porcentagem máxima de exclusão
            $maxPct = if ($Config.SyncRules.MaxAllowedDeletePercentage) { [double]$Config.SyncRules.MaxAllowedDeletePercentage } else { 50 }
            if ($dbMap.Count -gt 0) {
                $delPct = ($toRemoveIds.Count / $dbMap.Count) * 100
                if ($delPct -gt $maxPct) {
                    $allowDelete = $false
                    $warnMsg = "PROTEÇÃO: Exclusão bloqueada! O volume a remover ($($toRemoveIds.Count) registros = $([Math]::Round($delPct, 1))%) excede o limite máximo permitido de ${maxPct}%."
                    Write-LogMessage -Message $warnMsg -Level "WARN" -Config $Config
                    $stats.Errors.Add($warnMsg)
                }
            }
        }
    }

    # 7. Execução dos INSERTs
    if ($toInsert.Count -gt 0) {
        try {
            Write-LogMessage -Message "Inserindo $($toInsert.Count) novos registros no Supabase..." -Level "INFO" -Config $Config
            $inserted = Invoke-SupabaseInsert -Config $Config -Records $toInsert
            $stats.InsertedCount = $inserted
            Write-LogMessage -Message "$inserted novos registros inseridos com sucesso." -Level "SUCCESS" -Config $Config
        }
        catch {
            $errMsg = "Erro ao inserir novos registros: $($_.Exception.Message)"
            Write-LogMessage -Message $errMsg -Level "ERROR" -Config $Config
            $stats.Errors.Add($errMsg)
        }
    } else {
        Write-LogMessage -Message "Nenhum novo ID identificado para inserção." -Level "INFO" -Config $Config
    }

    # 8. Execução dos UPDATEs
    if ($toUpdate.Count -gt 0) {
        Write-LogMessage -Message "Atualizando $($toUpdate.Count) registros alterados no Supabase..." -Level "INFO" -Config $Config
        $successUpdates = 0
        foreach ($upd in $toUpdate) {
            try {
                Invoke-SupabaseUpdate -Config $Config -Id $upd.Id -Data $upd.Changes
                $successUpdates++
            }
            catch {
                $errMsg = "Erro ao atualizar ID $($upd.Id): $($_.Exception.Message)"
                Write-LogMessage -Message $errMsg -Level "ERROR" -Config $Config
                $stats.Errors.Add($errMsg)
            }
        }
        $stats.UpdatedCount = $successUpdates
        Write-LogMessage -Message "$successUpdates registros atualizados com sucesso." -Level "SUCCESS" -Config $Config
    } else {
        Write-LogMessage -Message "Nenhum registro com campos alterados. Nenhum UPDATE necessário." -Level "INFO" -Config $Config
    }

    # 9. Execução das Remoções / Encerramentos (se seguro)
    if ($toRemoveIds.Count -gt 0 -and $allowDelete) {
        $actionDesc = if ($Config.SyncRules.DeleteMode.ToUpper() -eq "HARD") { "Removendo fisicamente" } else { "Marcando como encerrado" }
        Write-LogMessage -Message "$actionDesc $($toRemoveIds.Count) registros que deixaram de existir na fonte..." -Level "INFO" -Config $Config
        try {
            $removed = Invoke-SupabaseDeleteOrSoftDelete -Config $Config -IdsToRemove $toRemoveIds
            $stats.RemovedCount = $removed
            Write-LogMessage -Message "$removed registros processados para remoção/encerramento com sucesso." -Level "SUCCESS" -Config $Config
        }
        catch {
            $errMsg = "Erro ao processar remoção: $($_.Exception.Message)"
            Write-LogMessage -Message $errMsg -Level "ERROR" -Config $Config
            $stats.Errors.Add($errMsg)
        }
    }

    # 10. Resumo Consolidado do Ciclo
    $duration = (Get-Date) - $startTime
    $summary = @"
----------------------------------------------------------------------
RESUMO DA EXECUÇÃO [$($startTime.ToString("yyyy-MM-dd HH:mm:ss"))]
Duração: $($duration.TotalSeconds.ToString("0.00"))s
- Quantidade recebida:   $($stats.ReceivedCount)
- Quantidade inserida:   $($stats.InsertedCount)
- Quantidade atualizada: $($stats.UpdatedCount)
- Quantidade removida:   $($stats.RemovedCount)
- Erros encontrados:     $($stats.Errors.Count) $(if ($stats.Errors.Count -gt 0) { "-> `r`n  " + ($stats.Errors -join "`r`n  ") })
----------------------------------------------------------------------
"@
    Write-LogMessage -Message "`r`n$summary" -Level $(if ($stats.Errors.Count -gt 0) { "WARN" } else { "SUCCESS" }) -Config $Config

    return $stats
}
#endregion

#region Ponto de Entrada
try {
    $cfg = Get-Configuration -Path $ConfigFile
}
catch {
    Write-Error $_
    exit 1
}

Write-LogMessage -Message "Iniciando Rotina Automatizada de Sincronização Supabase..." -Level "INFO" -Config $cfg

if ($Loop) {
    Write-LogMessage -Message "Modo LOOP ativado. Consulta será realizada a cada $IntervalMinutes minutos." -Level "INFO" -Config $cfg
    $loopSeconds = $IntervalMinutes * 60

    while ($true) {
        try {
            $null = Invoke-SyncCycle -Config $cfg
        }
        catch {
            Write-LogMessage -Message "Exceção inesperada no ciclo: $($_.Exception.Message)" -Level "ERROR" -Config $cfg
        }

        Write-LogMessage -Message "Aguardando $IntervalMinutes minutos até a próxima consulta ($loopSeconds s)..." -Level "INFO" -Config $cfg
        Start-Sleep -Seconds $loopSeconds
    }
} else {
    # Execução única (Ideal para Agendador de Tarefas do Windows)
    $result = Invoke-SyncCycle -Config $cfg
    if ($result.Errors.Count -gt 0) {
        exit 1
    }
    exit 0
}
#endregion
