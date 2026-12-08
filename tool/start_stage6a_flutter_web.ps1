$ErrorActionPreference = 'Stop'
$workspace = 'C:\inventory_plus_capstone_v2\Inventory_Plus_Release'
$frontendEnv = Join-Path $workspace 'lib\.env'
if (-not (Test-Path -LiteralPath $frontendEnv)) { throw 'Frontend environment file is missing' }
$urlLine = Get-Content -LiteralPath $frontendEnv | Where-Object { $_ -match '^SUPABASE_URL=' } | Select-Object -First 1
if ($urlLine -notmatch '^SUPABASE_URL=https://skhguhocqjdhtsplncri\.supabase\.co\s*$') {
  throw 'Stage 6A Flutter launch requires the simulation project'
}
Push-Location $workspace
try {
  flutter run -d web-server --web-hostname 127.0.0.1 --web-port 8780 `
    --dart-define=FORECAST_API_URL=http://127.0.0.1:8000 `
    --dart-define=FORECAST_VERIFIED_ACCURACY=true `
    --dart-define=FORECAST_COMPLETE_SIMULATION=true `
    --dart-define=INVENTORY_PLUS_SECURE_ACCESS_V1=true `
    --dart-define=INVENTORY_PLUS_SECURE_PRODUCT_ACCESS_V1=true `
    --dart-define=INVENTORY_SIMULATION_BUSINESS_DATE=2025-09-11
} finally { Pop-Location }
