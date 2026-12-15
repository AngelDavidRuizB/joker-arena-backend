# ==============================================================================
# JokerArena P4 - Rodilla (knee) de la curva de carga detras del balanceador
# Responsable: Jose Alejandro Solano Garces
#
# Barrido de usuarios virtuales (10 a 400) sobre el ranking, con 1 y 3 replicas detras
# del balanceador. La rodilla es el nivel desde el cual mas usuarios ya no dan mas
# peticiones por segundo y solo aumentan la latencia.
#
#   powershell -ExecutionPolicy Bypass -File perf/http/run_rodilla.ps1 -ComposeDir C:\ruta\del\stack
#   python perf/http/resumir_lb.py perf/http/resultados/<fecha>-rodilla
# ==============================================================================
param(
    [string]$BaseUrl = "https://localhost",
    [string]$ComposeDir = "",
    [string]$ComposeFile = "docker-compose.p4.yml",
    [string[]]$VusCache = @("10", "50", "100", "200", "400"),
    [string[]]$VusSinCache = @("10", "25", "50", "100"),
    [string[]]$Replicas = @("1", "3"),
    [int]$Reps = 2,
    [string]$Duration = "30s",
    [int]$Pausa = 5
)
$ErrorActionPreference = "Continue"
function ConvertTo-Ints($a) { @($a | ForEach-Object { $_ -split "," } | Where-Object { $_.Trim() } | ForEach-Object { [int]$_.Trim() }) }
$VusCache = ConvertTo-Ints $VusCache; $VusSinCache = ConvertTo-Ints $VusSinCache; $Replicas = ConvertTo-Ints $Replicas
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
$Out = Join-Path $Perf "resultados\$Stamp-rodilla"
New-Item -ItemType Directory -Force $Out | Out-Null
$Manifest = Join-Path $Out "manifiesto.csv"
"archivo,prueba,modo,replicas,vus,rep,duracion,inicio,fin,comando" | Out-File -Encoding utf8 $Manifest
function Write-Paso($msg) { Write-Host ("[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $msg) -ForegroundColor Cyan }
function Set-Escala([string]$Modo, [int]$N) {
    $f = @("-f", $ComposeFile); if ($Modo -eq "sin-cache") { $f += @("-f", $Override) }
    Push-Location $ComposeDir
    try { & docker compose @f up -d --no-deps --wait --scale "$Svc=$N" $Svc 2>&1 | Out-Null } finally { Pop-Location }
    Start-Sleep -Seconds 8
}
function Wait-Cargador {
    while ((Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1).BatteryStatus -eq 1) {
        Write-Warning "El equipo esta en bateria: conecte el cargador"; Start-Sleep -Seconds 10
    }
}

$plan = @()
foreach ($n in $Replicas) { $plan += , @("cache", $n, $VusCache) }
$plan += , @("sin-cache", 1, $VusSinCache)
foreach ($p in $plan) {
    $modo = $p[0]; $n = $p[1]; $niveles = $p[2]
    Write-Paso "Modo $modo con $n replica(s)"
    Set-Escala $modo $n
    foreach ($v in $niveles) {
        for ($r = 1; $r -le $Reps; $r++) {
            Wait-Cargador
            $nombre = "rodilla-$modo-n$n-v$v-r$r"
            $json = Join-Path $Out "$nombre.json"
            $k6Args = @("run", "--quiet", "--summary-export", $json, "-e", "BASE_URL=$BaseUrl", "-e", "VUS=$v", "-e", "DURATION=$Duration", "-e", "MODO=$modo", (Join-Path $Perf "ranking.js"))
            $cmd = ("k6 " + (($k6Args | ForEach-Object { if ($_ -match " ") { "`"$_`"" } else { $_ } }) -join " ")).Replace($Repo + "\", "").Replace("\", "/")
            Write-Paso $nombre
            $ini = Get-Date -Format "HH:mm:ss"
            & $K6 @k6Args 2>&1 | Out-File -Encoding utf8 (Join-Path $Out "$nombre.log")
            $fin = Get-Date -Format "HH:mm:ss"
            "$nombre.json,rodilla,$modo,$n,$v,$r,$Duration,$ini,$fin,`"$($cmd.Replace('"',''''))`"" | Out-File -Append -Encoding utf8 $Manifest
            Start-Sleep -Seconds $Pausa
        }
    }
}
Write-Paso "Restaurando $Svc con cache y 1 replica"
Set-Escala "cache" 1
Write-Paso "Listo. Resultados en $Out"
