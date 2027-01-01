# Start both booru-bridge (Node.js) and FastAPI gateway locally on Windows
param(
    [switch]$Reload
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $ProjectRoot ".env"

if (Test-Path $EnvFile) {
    Get-Content $EnvFile | ForEach-Object {
        $line = $_.Trim()
        if ($line -and -not $line.StartsWith("#") -and $line.Contains("=")) {
            $idx = $line.IndexOf("=")
            $key = $line.Substring(0, $idx).Trim()
            $val = $line.Substring($idx + 1).Trim()
            [Environment]::SetEnvironmentVariable($key, $val, "Process")
        }
    }
}

$BridgeDir = Join-Path $ProjectRoot "backend\booru-bridge"
$GatewayDir = Join-Path $ProjectRoot "backend\gateway"
$PythonExe = Join-Path $GatewayDir ".venv\Scripts\python.exe"

if (-not (Test-Path $PythonExe)) {
    throw "Python venv not found at $PythonExe. Run setup first."
}

Write-Host "[AnimeAggregator] Starting booru-bridge on http://127.0.0.1:3100 ..." -ForegroundColor Cyan
$bridgeProc = Start-Process -FilePath "node" -ArgumentList "src/server.js" -WorkingDirectory $BridgeDir -PassThru -NoNewWindow

try {
    Start-Sleep -Seconds 1
    $uvicornArgs = @("-m", "uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000")
    if ($Reload) { $uvicornArgs += "--reload" }
    Write-Host "[AnimeAggregator] Starting FastAPI gateway on http://0.0.0.0:8000 ..." -ForegroundColor Green
    Push-Location $GatewayDir
    & $PythonExe @uvicornArgs
}
finally {
    Pop-Location -ErrorAction SilentlyContinue
    if ($bridgeProc -and -not $bridgeProc.HasExited) {
        Write-Host "[AnimeAggregator] Stopping booru-bridge (PID $($bridgeProc.Id))..." -ForegroundColor Yellow
        Stop-Process -Id $bridgeProc.Id -Force -ErrorAction SilentlyContinue
    }
}
