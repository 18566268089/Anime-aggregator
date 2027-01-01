# Build Android Release APK (auto-injects local .env API_TOKEN + LAN/Tailscale IPs via --dart-define)
$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$FlutterDir = Join-Path $ProjectRoot "flutter_app"
$ToolsDir = "$env:LOCALAPPDATA\AndroidTools"
$EnvFile = Join-Path $ProjectRoot ".env"

$env:PATH = "$ToolsDir\flutter\bin;$ToolsDir\git\cmd;$env:PATH"
$env:PUB_HOSTED_URL = "https://pub.flutter-io.cn"
$env:FLUTTER_STORAGE_BASE_URL = "https://storage.flutter-io.cn"

$dartDefines = @()
if (Test-Path $EnvFile) {
    Get-Content $EnvFile | ForEach-Object {
        $line = $_.Trim()
        if ($line -match "^API_TOKEN=(.+)$") {
            $dartDefines += "--dart-define=DEFAULT_API_TOKEN=$($Matches[1].Trim())"
        }
    }
}

$lanIp = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -match "^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)" } | Select-Object -First 1).IPAddress
if ($lanIp) {
    $dartDefines += "--dart-define=DEFAULT_LAN_ENDPOINT=http://${lanIp}:8000"
}

$tsExe = "C:\Program Files\Tailscale\tailscale.exe"
if (Test-Path $tsExe) {
    $tsIp = (& $tsExe ip -4 2>$null | Select-Object -First 1)
    if ($tsIp -and $tsIp.Trim() -match "^100\.") {
        $dartDefines += "--dart-define=DEFAULT_TAILSCALE_ENDPOINT=http://$($tsIp.Trim()):8000"
    }
}

Push-Location $FlutterDir
try {
    flutter pub get
    flutter build apk --release @dartDefines
    Write-Host "`nAPK generated at: $FlutterDir\build\app\outputs\flutter-apk\app-release.apk" -ForegroundColor Green
}
finally {
    Pop-Location
}
