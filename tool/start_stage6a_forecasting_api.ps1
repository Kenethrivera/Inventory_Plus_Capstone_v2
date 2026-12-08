param([ValidateRange(1,65535)][int]$Port = 8000)
$ErrorActionPreference = 'Stop'
$workspace = 'C:\inventory_plus_capstone_v2\Inventory_Plus_Release'
$backend = Join-Path $workspace 'forecasting_backend'
$source = 'C:\inventory_plus_capstone_v2\Inventory_Plus_Capstone_v2-integration\forecasting_backend\.env'
if (-not (Test-Path -LiteralPath $source)) { throw 'Archived simulation backend environment file is missing' }
foreach ($line in Get-Content -LiteralPath $source) {
  if ($line -match '^\s*([A-Z][A-Z0-9_]*)=(.*)$') {
    [Environment]::SetEnvironmentVariable($matches[1], $matches[2].Trim('"', "'"), 'Process')
  }
}
if ($env:SUPABASE_URL -ne 'https://skhguhocqjdhtsplncri.supabase.co') {
  throw 'Stage 6A API requires the simulation project'
}
$corsOrigins = @($env:FORECAST_CORS_ORIGINS -split ',' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
foreach ($origin in @('http://127.0.0.1:8780', 'http://localhost:8780')) {
  if ($corsOrigins -notcontains $origin) { $corsOrigins += $origin }
}
$env:FORECAST_CORS_ORIGINS = $corsOrigins -join ','
$env:FORECAST_JOB_MATERIALIZATION_ENABLED = 'false'
$env:FORECAST_WORKER_ENABLED = 'false'
$env:INVENTORY_SIMULATION_BUSINESS_DATE = '2025-09-11'
$env:FORECAST_VERIFIED_ACCURACY_ENABLED = 'true'
$env:FORECAST_ACCURACY_CLASSIFICATION = 'simulation'
$env:FORECAST_UPSTREAM_TIMEOUT_SECONDS = '30'
$env:FORECAST_API_PORT = [string]$Port
$python = Join-Path $backend '.venv3123\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) { throw 'Backend Python environment is missing' }
Push-Location $backend
try { & $python run_api.py } finally { Pop-Location }
