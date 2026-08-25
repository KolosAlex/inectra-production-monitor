param(
    [Parameter(Mandatory=$true)]
    [string]$SourcePath,
    [string]$Prefix = 'INECTRA_Report'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $SourcePath)) {
    throw ('Report is not available yet: ' + $SourcePath)
}

$snapshotRoot = Join-Path $env:LOCALAPPDATA 'InectraProductionReports\snapshots'
New-Item -ItemType Directory -Path $snapshotRoot -Force | Out-Null
$safePrefix = ($Prefix -replace '[^\p{L}\p{N}_-]', '_').Trim('_')
if (-not $safePrefix) { $safePrefix = 'INECTRA_Report' }
$snapshotPath = Join-Path $snapshotRoot ('{0}_{1}.csv' -f $safePrefix, (Get-Date -Format 'yyyyMMdd_HHmmss'))
Copy-Item -LiteralPath $SourcePath -Destination $snapshotPath -Force
Start-Process -FilePath $snapshotPath
