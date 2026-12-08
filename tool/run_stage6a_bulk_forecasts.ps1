param(
  [ValidateSet('blend','lightgbm','mean28','seasonal_experimental','worker')]
  [string]$Mode,
  [int]$MaxJobs = 25,
  [string]$ProductId = '',
  [ValidateSet(1,2)][int]$LocationIndex = 1,
  [ValidateSet('2025-08-14','2025-09-11')][string]$CycleStart = '2025-08-14',
  [string]$JobId = '',
  [string]$JobIdsCsv = ''
)

$ErrorActionPreference = 'Stop'
$workspace = 'C:\inventory_plus_capstone_v2\Inventory_Plus_Release'
$backend = Join-Path $workspace 'forecasting_backend'
$source = 'C:\inventory_plus_capstone_v2\Inventory_Plus_Capstone_v2-integration\forecasting_backend\.env'
if (-not (Test-Path -LiteralPath $source)) { throw 'Simulation backend environment file is missing' }
foreach ($line in Get-Content -LiteralPath $source) {
  if ($line -match '^\s*([A-Z][A-Z0-9_]*)=(.*)$') {
    [Environment]::SetEnvironmentVariable($matches[1], $matches[2].Trim('"', "'"), 'Process')
  }
}
if ($env:SUPABASE_URL -ne 'https://skhguhocqjdhtsplncri.supabase.co') {
  throw 'Forecast bulk run requires the archived simulation project'
}
if ($CycleStart -eq '2025-09-11' -and $LocationIndex -ne 1) {
  throw 'The September 11 current cycle is restricted to Location 1'
}
$env:INVENTORY_SIMULATION_BUSINESS_DATE = if ($CycleStart -eq '2025-09-11') { '2025-09-11' } else { '2025-08-13' }
$locationId = if ($LocationIndex -eq 2) { 'e87bda87-9bb0-5ee5-829e-a5e4d3ae9102' } else { '5720f8c6-63e4-4422-924c-f12e096dcebb' }
$stateFile = if ($CycleStart -eq '2025-09-11') { ".runtime/stage6a-current-location-1-$Mode.json" } elseif ($LocationIndex -eq 2) { ".runtime/stage6a-bulk-location-2-$Mode.json" } else { ".runtime/stage6a-bulk-$Mode.json" }
$env:FORECAST_MAINTENANCE_LOCATIONS = $locationId
$python = Join-Path $backend '.venv3123\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) { throw 'Backend Python environment is missing' }
Push-Location $backend
try {
  if ($Mode -eq 'worker') {
    if ($MaxJobs -lt 1 -or $MaxJobs -gt 25) { throw 'Worker batch must contain 1 to 25 jobs' }
    if ($JobId -and $JobIdsCsv) { throw 'Use JobId or JobIdsCsv, not both' }
    $exactJobIds = @()
    if ($JobId) { $exactJobIds = @($JobId) }
    if ($JobIdsCsv) { $exactJobIds = @($JobIdsCsv.Split(',') | Where-Object { $_ }) }
    if ($exactJobIds.Count -gt $MaxJobs) { throw 'Exact job batch exceeds MaxJobs' }
    if ($CycleStart -eq '2025-09-11' -and $exactJobIds.Count -eq 0) { throw 'Current-cycle workers require exact Location 1 job IDs' }
    if ($exactJobIds.Count -gt 0) {
      $env:FORECAST_WORKER_ENABLED = 'true'
      $env:FORECAST_WORKER_LOG_LEVEL = 'WARNING'
      foreach ($exactJobId in $exactJobIds) {
        try { [void][guid]::Parse($exactJobId) } catch { throw 'Every JobId must be a UUID' }
        & $python run_forecast_worker.py --job-id $exactJobId --once
        if ($LASTEXITCODE -ne 0) { throw "Forecast worker failed for job $exactJobId" }
      }
    } else {
      & $python run_forecast_worker.py --concurrency 2 --max-jobs $MaxJobs
    }
  } else {
    $prepareArgs = @('run_forecast_maintenance.py','--location-id',$locationId,
      '--model',$Mode,'--max-products','10','--max-pages','11','--enqueue',
      '--state-file',$stateFile,'--report-json-stdout')
    if ($ProductId) { $prepareArgs += @('--product-id',$ProductId) }
    & $python @prepareArgs
  }
  if ($LASTEXITCODE -ne 0) { throw "Forecast $Mode process failed" }
} finally {
  Pop-Location
}
