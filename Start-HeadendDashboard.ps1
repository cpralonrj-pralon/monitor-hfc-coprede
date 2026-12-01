<#
.SYNOPSIS
    Servidor local leve + Proxy CORS para visualização em tempo real do Headend TX/RX.
.DESCRIPTION
    Serve a interface web (headend-dashboard.html) em http://localhost:<Porta>/ e faz proxy
    do endpoint http://10.29.5.216/portal/cache/relatorio/headend_tx_rx.json evitando bloqueio CORS,
    com compressão GZIP automática para carregamento ultrarrápido (~4 MB -> ~250 KB).
.PARAMETER Port
    Porta local HTTP (padrão: 8787). Se ocupada, tenta portas subsequentes automaticamente.
.PARAMETER NoBrowser
    Se informado, não abre o navegador automaticamente ao iniciar.
#>
[CmdletBinding()]
param(
    [int]$Port = 8787,
    [switch]$NoBrowser
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = "Stop"

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
if ([string]::IsNullOrWhiteSpace($scriptDir)) { $scriptDir = (Get-Location).Path }

$htmlPath = Join-Path -Path $scriptDir -ChildPath "headend-dashboard.html"
$headendSourceUrl = "http://10.29.5.216/portal/cache/relatorio/headend_tx_rx.json"
$sgoSourceUrl     = "http://10.29.5.216/portal_homolog/controllers/api/realtime_dashboard_data_share.php?token=claro_dashboard_share_2026"

if (-not (Test-Path -Path $htmlPath)) {
    Write-Error "Arquivo da interface não encontrado: $htmlPath"
    exit 1
}

function Compress-GzipBytes {
    param([byte[]]$Data)
    $ms = New-Object System.IO.MemoryStream
    $gz = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionMode]::Compress)
    $gz.Write($Data, 0, $Data.Length)
    $gz.Close()
    $compressed = $ms.ToArray()
    $ms.Dispose()
    return $compressed
}

function Get-UpstreamJsonBytes {
    param([string]$Url)

    $curlExe = Get-Command "curl.exe" -ErrorAction SilentlyContinue
    if ($curlExe) {
        $tmpFile = [System.IO.Path]::GetTempFileName()
        try {
            $proc = Start-Process -FilePath $curlExe.Source `
                -ArgumentList @("-s", "-f", "-m", "30", "-o", "`"$tmpFile`"", "`"$Url`"") `
                -NoNewWindow -Wait -PassThru

            if ($proc.ExitCode -ne 0) {
                throw "curl.exe retornou código de saída $($proc.ExitCode) ao consultar $Url"
            }

            $bytes = [System.IO.File]::ReadAllBytes($tmpFile)
            if ($bytes.Length -eq 0) {
                throw "O endpoint retornou resposta vazia."
            }
            return $bytes
        }
        finally {
            if (Test-Path $tmpFile) { Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue }
        }
    } else {
        $wc = New-Object System.Net.WebClient
        try {
            return $wc.DownloadData($Url)
        }
        finally {
            $wc.Dispose()
        }
    }
}

function Send-HttpResponse {
    param(
        [System.Net.HttpListenerRequest]$Request,
        [System.Net.HttpListenerResponse]$Response,
        [int]$StatusCode,
        [string]$ContentType,
        [byte[]]$BodyBytes
    )

    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType
    $Response.Headers["Access-Control-Allow-Origin"] = "*"
    $Response.Headers["Cache-Control"] = "no-store, no-cache, must-revalidate"

    $acceptEncoding = $Request.Headers["Accept-Encoding"]
    if ($BodyBytes.Length -gt 2048 -and $acceptEncoding -and $acceptEncoding.Contains("gzip")) {
        $outBytes = Compress-GzipBytes -Data $BodyBytes
        $Response.Headers["Content-Encoding"] = "gzip"
    } else {
        $outBytes = $BodyBytes
    }

    $Response.ContentLength64 = $outBytes.Length
    $Response.OutputStream.Write($outBytes, 0, $outBytes.Length)
    $Response.OutputStream.Close()
}

# Inicializar HttpListener buscando porta disponível
$listener = $null
$boundPort = $Port
for ($attempt = 0; $attempt -lt 10; $attempt++) {
    $tryPort = $Port + $attempt
    $tempListener = New-Object System.Net.HttpListener
    $tempListener.Prefixes.Add("http://localhost:$tryPort/")
    try {
        $tempListener.Start()
        $listener = $tempListener
        $boundPort = $tryPort
        break
    }
    catch {
        $tempListener.Close()
    }
}

if (-not $listener) {
    Write-Error "Não foi possível iniciar o servidor HTTP nas portas $Port..$($Port + 9)."
    exit 1
}

$dashboardUrl = "http://localhost:$boundPort/"
Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "  DASHBOARD HEADEND TX/RX + CORRELACAO SGO - SERVIDOR LOCAL INICIADO" -ForegroundColor Green
Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "  URL do Painel:  $dashboardUrl" -ForegroundColor White
Write-Host "  Fonte Headend:  $headendSourceUrl" -ForegroundColor Gray
Write-Host "  Fonte SGO:      $sgoSourceUrl" -ForegroundColor Gray
Write-Host "  Pressione CTRL+C nesta janela para encerrar o servidor." -ForegroundColor Yellow
Write-Host "==============================================================================" -ForegroundColor Cyan

if (-not $NoBrowser) {
    Start-Process $dashboardUrl
}

function Invoke-JsonProxyRoute {
    param(
        [System.Net.HttpListenerRequest]$Request,
        [System.Net.HttpListenerResponse]$Response,
        [string]$RouteName,
        [string]$TargetUrl,
        [string]$Timestamp
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $jsonBytes = Get-UpstreamJsonBytes -Url $TargetUrl
        $sw.Stop()
        $Response.Headers["X-Source-Url"] = $TargetUrl
        $Response.Headers["X-Fetch-Ms"] = [string]$sw.ElapsedMilliseconds
        Send-HttpResponse -Request $Request -Response $Response -StatusCode 200 -ContentType "application/json; charset=utf-8" -BodyBytes $jsonBytes
        $mb = [Math]::Round($jsonBytes.Length / 1MB, 2)
        Write-Host "[$Timestamp] GET $RouteName -> 200 OK ($mb MB em $($sw.ElapsedMilliseconds)ms)" -ForegroundColor Green
    }
    catch {
        $sw.Stop()
        $errObj = @{
            error     = $true
            message   = $_.Exception.Message
            source    = $TargetUrl
            timestamp = (Get-Date).ToString("o")
        } | ConvertTo-Json -Compress
        $errBytes = [System.Text.Encoding]::UTF8.GetBytes($errObj)
        Send-HttpResponse -Request $Request -Response $Response -StatusCode 502 -ContentType "application/json; charset=utf-8" -BodyBytes $errBytes
        Write-Host "[$Timestamp] GET $RouteName -> 502 ERRO: $($_.Exception.Message)" -ForegroundColor Red
    }
}

try {
    while ($listener.IsListening) {
        $contextTask = $listener.GetContextAsync()
        while (-not $contextTask.AsyncWaitHandle.WaitOne(200)) { }
        $context = $contextTask.GetAwaiter().GetResult()
        $request = $context.Request
        $response = $context.Response
        $path = $request.Url.AbsolutePath.ToLowerInvariant()
        $ts = (Get-Date).ToString("HH:mm:ss")

        try {
            if ($path -eq "/" -or $path -eq "/index.html" -or $path -eq "/headend-dashboard.html") {
                $htmlBytes = [System.IO.File]::ReadAllBytes($htmlPath)
                Send-HttpResponse -Request $request -Response $response -StatusCode 200 -ContentType "text/html; charset=utf-8" -BodyBytes $htmlBytes
                Write-Host "[$ts] GET $path -> 200 OK (Dashboard HTML)" -ForegroundColor DarkGray
            }
            elseif ($path -eq "/api/headend_tx_rx.json") {
                Invoke-JsonProxyRoute -Request $request -Response $response -RouteName $path -TargetUrl $headendSourceUrl -Timestamp $ts
            }
            elseif ($path -eq "/api/sgo_dashboard.json") {
                Invoke-JsonProxyRoute -Request $request -Response $response -RouteName $path -TargetUrl $sgoSourceUrl -Timestamp $ts
            }
            elseif ($path -eq "/api/health") {
                $okBytes = [System.Text.Encoding]::UTF8.GetBytes('{"status":"ok"}')
                Send-HttpResponse -Request $request -Response $response -StatusCode 200 -ContentType "application/json; charset=utf-8" -BodyBytes $okBytes
            }
            else {
                $nfBytes = [System.Text.Encoding]::UTF8.GetBytes("Not Found")
                Send-HttpResponse -Request $request -Response $response -StatusCode 404 -ContentType "text/plain; charset=utf-8" -BodyBytes $nfBytes
            }
        }
        catch {
            Write-Host "[$ts] Erro ao processar requisição $path : $($_.Exception.Message)" -ForegroundColor Red
            try { $response.Abort() } catch {}
        }
    }
}
finally {
    if ($listener) {
        $listener.Stop()
        $listener.Close()
    }
    Write-Host "Servidor encerrado." -ForegroundColor Yellow
}
