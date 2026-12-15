# ==============================================================================
# JokerArena P4 - Escenario de rendimiento 1 (Load Balancer) - pruebas con k6
# Responsable: Jose Alejandro Solano Garces
#
# Mide el Servicio de Ranking detras del balanceador (lb/) con 1, 2 y 3 replicas,
# con y sin cache, y el failover: una replica se detiene en plena carga.
# Todo entra por https://localhost (reverse proxy -> gateway -> balanceador -> replicas).
#
#   powershell -ExecutionPolicy Bypass -File perf/http/run_lb.ps1 -ComposeDir C:\ruta\del\stack
#
# Salida: perf/http/resultados/<fecha>-lb/ (JSON de k6, manifiesto con el comando
# exacto, reparto de peticiones por replica segun el log del balanceador, CSV de
# las corridas de failover). Despues: python perf/http/resumir_lb.py <carpeta>
# ==============================================================================
param(
    [string]$BaseUrl = "https://localhost",
    [string]$ComposeDir = "",
    [string]$ComposeFile = "docker-compose.p4.yml",
    [string[]]$Replicas = @("1", "2", "3"),
    [string[]]$Modos = @("cache", "sin-cache"),
    [int]$Vus = 100,
    [int]$Reps = 3,
    [string]$Duration = "30s",
    [int]$FailoverSeg = 60,
    [int]$KillEnSeg = 20,
    [int]$Pausa = 5
)
$ErrorActionPreference = "Continue"
$Replicas = @($Replicas | ForEach-Object { $_ -split "," } | Where-Object { $_.Trim() } | ForEach-Object { [int]$_.Trim() })
$Modos = @($Modos | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$Perf = $PSScriptRoot
$Repo = (Resolve-Path (Join-Path $Perf "..\..")).Path
if (-not $ComposeDir) { $ComposeDir = $Repo }
$Override = Join-Path $Perf "sin-cache\compose.sin-cache.p4.yml"
$Svc = "jokerarena-leaderboard-stats-ms"
$K6 = (Get-Command k6 -ErrorAction SilentlyContinue).Source
if (-not $K6) { $K6 = "C:\Program Files\k6\k6.exe" }

Add-Type -Namespace Jkr -Name Energia -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);' -ErrorAction SilentlyContinue
[void][Jkr.Energia]::SetThreadExecutionState([uint32]"0x80000001")

$Stamp = Get-Date -Format "yyyyMMdd-HHmm"
$Out = Join-Path $Perf "resultados\$Stamp-lb"
New-Item -ItemType Directory -Force $Out | Out-Null
$Manifest = Join-Path $Out "manifiesto.csv"
"archivo,prueba,modo,replicas,vus,rep,duracion,inicio,fin,ips_dns,reparto,comando" | Out-File -Encoding utf8 $Manifest

function Write-Paso($msg) { Write-Host ("[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $msg) -ForegroundColor Cyan }
function Invoke-Compose([string[]]$CArgs) {
    Push-Location $ComposeDir
    try { & docker compose @CArgs 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { Write-Warning "docker compose $($CArgs -join ' ') fallo" } }
    finally { Pop-Location }
}
function Get-Lb { Push-Location $ComposeDir; try { return (& docker compose -f $ComposeFile ps -q jokerarena-lb | Select-Object -First 1) } finally { Pop-Location } }
function Get-Replicas { Push-Location $ComposeDir; try { return @(& docker compose -f $ComposeFile ps -q $Svc) } finally { Pop-Location } }
function Get-IpsDns {
    $lb = Get-Lb
    # getent hosts devuelve solo la primera direccion; ahosts las devuelve todas
    $r = & docker exec $lb sh -c "getent ahosts $Svc | awk '{print `$1}' | sort -u | wc -l" 2>$null
    return ($r | Select-Object -First 1)
}
# Reparto de peticiones por replica: el log del balanceador termina en "-> <ip>:8086 (<estado>)".
function Get-Reparto([string]$Desde) {
    $lb = Get-Lb
    $cuenta = @{}
    & docker logs --since $Desde $lb 2>&1 | ForEach-Object {
        $l = "$_"
        if ($l -like '*leaderboard/top*') {
            $m = [regex]::Match($l, '-> ([0-9.]+):8086')
            if ($m.Success) { $k = $m.Groups[1].Value; if ($cuenta.ContainsKey($k)) { $cuenta[$k]++ } else { $cuenta[$k] = 1 } }
        }
    }
    return (($cuenta.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ";")
}
function Set-Escala([string]$Modo, [int]$N) {
    $f = @("-f", $ComposeFile)
    if ($Modo -eq "sin-cache") { $f += @("-f", $Override) }
    Invoke-Compose ($f + @("up", "-d", "--no-deps", "--wait", "--scale", "$Svc=$N", $Svc))
    Start-Sleep -Seconds 8   # el balanceador vuelve a resolver el DNS cada 5 s (resolve valid=5s)
}
function Wait-Cargador {
    while ((Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1).BatteryStatus -eq 1) {
        Write-Warning "El equipo esta en bateria: conecte el cargador (la corrida espera)"; Start-Sleep -Seconds 10
    }
}

# Certificado local: PowerShell 5.1 no tiene -SkipCertificateCheck
Add-Type @"
using System.Net; using System.Security.Cryptography.X509Certificates;
public class JkrTrustAll2 : ICertificatePolicy { public bool CheckValidationResult(ServicePoint a, X509Certificate b, WebRequest c, int d) { return true; } }
"@ -ErrorAction SilentlyContinue
[System.Net.ServicePointManager]::CertificatePolicy = New-Object JkrTrustAll2
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

# Datos de la maquina
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$os = Get-CimInstance Win32_OperatingSystem
$d = (docker info --format "{{.ServerVersion}}|{{.NCPU}}|{{.MemTotal}}") -split "\|"
@{
    cpu = $cpu.Name.Trim(); nucleos = $cpu.NumberOfCores; hilos = $cpu.NumberOfLogicalProcessors
    ram_gib = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
    so = "$($os.Caption) (build $($os.BuildNumber))"; docker = "Docker Desktop, Engine $($d[0])"
    docker_cpus = $d[1]; docker_mem_gib = [math]::Round([double]$d[2] / 1GB, 1)
    k6 = ((& $K6 version) -join " "); base_url = $BaseUrl; duracion_corrida = $Duration; vus = $Vus
    fecha = (Get-Date -Format "yyyy-MM-dd HH:mm"); compose = $ComposeFile
} | ConvertTo-Json | Out-File -Encoding utf8 (Join-Path $Out "maquina.json")

Write-Paso "Sembrando datos del ranking (1.000 jugadores, 4.000 partidas)"
$neo = (& docker ps --filter "name=jokerarena-neo4j" --format "{{.Names}}" | Select-Object -First 1)
& docker cp (Join-Path $Perf "seed\sembrar_ranking.cypher") "${neo}:/tmp/sembrar_ranking.cypher" 2>&1 | Out-Null
& docker exec $neo sh -c 'cypher-shell -u neo4j -p "${NEO4J_AUTH#neo4j/}" -f /tmp/sembrar_ranking.cypher' 2>&1 | Out-Null

# ---- 1. Capacidad con 1, 2 y 3 replicas -----------------------------------------
foreach ($modo in $Modos) {
    foreach ($n in $Replicas) {
        Write-Paso "Escalando $Svc a $n replica(s), modo $modo"
        Set-Escala $modo $n
        $ips = Get-IpsDns
        for ($r = 1; $r -le $Reps; $r++) {
            Wait-Cargador
            $nombre = "lb-ranking-$modo-n$n-r$r"
            $json = Join-Path $Out "$nombre.json"
            $k6Args = @("run", "--quiet", "--summary-export", $json, "-e", "BASE_URL=$BaseUrl", "-e", "VUS=$Vus", "-e", "DURATION=$Duration", "-e", "MODO=$modo", (Join-Path $Perf "ranking.js"))
            $cmd = ("k6 " + (($k6Args | ForEach-Object { if ($_ -match " ") { "`"$_`"" } else { $_ } }) -join " ")).Replace($Repo + "\", "").Replace("\", "/")
            $desde = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            Write-Paso "$nombre (IPs en el DNS: $ips)"
            $ini = Get-Date -Format "HH:mm:ss"
            & $K6 @k6Args 2>&1 | Out-File -Encoding utf8 (Join-Path $Out "$nombre.log")
            $fin = Get-Date -Format "HH:mm:ss"
            $rep = Get-Reparto $desde
            "$nombre.json,lb-ranking,$modo,$n,$Vus,$r,$Duration,$ini,$fin,$ips,$rep,`"$($cmd.Replace('"',''''))`"" | Out-File -Append -Encoding utf8 $Manifest
            Start-Sleep -Seconds $Pausa
        }
    }
}

# ---- 2. Failover: se detiene una replica en plena carga ---------------------------
foreach ($modo in $Modos) {
    Write-Paso "Failover, modo ${modo}: 3 replicas, se detiene una a los $KillEnSeg s"
    Set-Escala $modo 3
    Wait-Cargador
    $nombre = "lb-failover-$modo-n3"
    $json = Join-Path $Out "$nombre.json"
    $csv = Join-Path $Out "$nombre.csv.gz"
    $k6Args = @("run", "--quiet", "--summary-export", $json, "--out", "csv=$csv", "-e", "BASE_URL=$BaseUrl", "-e", "VUS=$Vus", "-e", "DURATION=${FailoverSeg}s", "-e", "MODO=$modo", (Join-Path $Perf "ranking.js"))
    $cmd = ("k6 " + ($k6Args -join " ")).Replace($Repo + "\", "").Replace("\", "/")
    $desde = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $ini = Get-Date -Format "HH:mm:ss"
    # PowerShell 5.1 no pone comillas a los argumentos de Start-Process: la ruta tiene espacios
    $argStr = ($k6Args | ForEach-Object { if ($_ -match " ") { "`"$_`"" } else { $_ } }) -join " "
    $p = Start-Process -FilePath $K6 -ArgumentList $argStr -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $Out "$nombre.log") -RedirectStandardError (Join-Path $Out "$nombre.err.log")
    Start-Sleep -Seconds $KillEnSeg
    $victima = (Get-Replicas | Select-Object -First 1)
    $tKill = (Get-Date).ToUniversalTime().ToString("o")
    & docker stop -t 0 $victima 2>&1 | Out-Null
    Write-Paso "Replica detenida: $victima ($tKill)"
    $p.WaitForExit()
    $fin = Get-Date -Format "HH:mm:ss"
    $rep = Get-Reparto $desde
    # Respuestas del balanceador con error y reintentos hacia otra replica en el log
    $lb = Get-Lb
    $lineas = @(& docker logs --since $desde $lb 2>&1 | Where-Object { "$_" -like '*leaderboard/top*' })
    $errores = @($lineas | Where-Object { "$_" -match '" 5\d\d ' }).Count
    $reintentos = @($lineas | Where-Object { "$_" -match '\(\d{3}, \d{3}' -or "$_" -match ', [0-9.]+:8086' }).Count
    @{ replica_detenida = $victima; hora_utc = $tKill; segundo = $KillEnSeg; lineas_lb = $lineas.Count; respuestas_5xx_lb = $errores; reintentos_lb = $reintentos } |
        ConvertTo-Json | Out-File -Encoding utf8 (Join-Path $Out "$nombre.evento.json")
    "$nombre.json,lb-failover,$modo,3,$Vus,1,${FailoverSeg}s,$ini,$fin,,$rep,`"$($cmd.Replace('"',''''))`"" | Out-File -Append -Encoding utf8 $Manifest
    Start-Sleep -Seconds $Pausa
}

# Restaurar: ranking con cache y 1 replica (estado canonico del compose)
Write-Paso "Restaurando $Svc con cache y 1 replica"
Invoke-Compose @("-f", $ComposeFile, "up", "-d", "--no-deps", "--wait", "--scale", "$Svc=1", $Svc)
Write-Paso "Listo. Resultados en $Out"
