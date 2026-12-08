param(
  [string]$JobIdsPath = (Join-Path $PSScriptRoot '..\.runtime\stage6a-current-seasonal-remaining-job-ids.txt')
)

$ErrorActionPreference = 'Stop'
$ids = @(Get-Content -LiteralPath $JobIdsPath | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
if ($ids.Count -ne 75 -or @($ids | Select-Object -Unique).Count -ne 75) {
  throw 'Expected exactly 75 distinct Seasonal Experimental job IDs.'
}
foreach ($id in $ids) {
  [void][guid]::Parse($id)
}

for ($index = 0; $index -lt $ids.Count; $index += 25) {
  $batch = @($ids | Select-Object -Skip $index -First 25)
  & (Join-Path $PSScriptRoot 'run_stage6a_bulk_forecasts.ps1') `
    -Mode worker -CycleStart 2025-09-11 -LocationIndex 1 `
    -MaxJobs $batch.Count -JobIdsCsv ($batch -join ',')
  if ($LASTEXITCODE -ne 0) {
    throw "Seasonal worker batch starting at index $index failed."
  }
}
