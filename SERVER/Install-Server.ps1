param(
    [ValidateSet('Install', 'Uninstall')]
    [string]$Action = 'Install',
    [string]$InputRoot = '',
    [string]$OutputRoot = '',
    [string]$ProgramShareRoot = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$SourceRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$SourceScript = Join-Path $SourceRoot 'InectraServer.ps1'
$SourceGcodeModule = Join-Path $SourceRoot 'GcodeAnalysis.psm1'
$SourceExcelBuilder = Join-Path $SourceRoot 'Build-ExcelReport.ps1'
$SourceConfigRoot = Join-Path $SourceRoot 'config'
$TargetRoot = Join-Path $env:LOCALAPPDATA 'InectraProductionServer'
$TargetScript = Join-Path $TargetRoot 'InectraServer.ps1'
$ConfigPath = Join-Path $TargetRoot 'server-config.json'
$PidPath = Join-Path $TargetRoot 'server.pid'
$StartupPath = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\InectraProductionServer.cmd'

function Get-ShareName {
    return ([string][char]0x0443) + ([string][char]0x043F)
}

function Stop-FromPidFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        $processId = [int](Get-Content -LiteralPath $Path -Raw -Encoding ASCII)
        Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 500
    }
    catch {}
}

if ($Action -eq 'Uninstall') {
    Stop-FromPidFile $PidPath
    if (Test-Path -LiteralPath $StartupPath) { Remove-Item -LiteralPath $StartupPath -Force }
    foreach ($file in @($TargetScript, $ConfigPath, $PidPath)) {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
    }
    Write-Host 'Central reports, configuration and collected client data were preserved.'
    exit 0
}

if (-not (Test-Path -LiteralPath $SourceScript)) { throw 'InectraServer.ps1 is missing next to the installer.' }
if (-not (Test-Path -LiteralPath $SourceGcodeModule)) { throw 'GcodeAnalysis.psm1 is missing next to the installer.' }
if (-not (Test-Path -LiteralPath $SourceExcelBuilder)) { throw 'Build-ExcelReport.ps1 is missing next to the installer.' }
$share = Get-ShareName
$inputRoot = $InputRoot
$outputRoot = $OutputRoot
$programRoot = $ProgramShareRoot
if (-not $inputRoot) { $inputRoot = '\\192.168.31.185\' + $share + '\_INECTRA_MONITOR' }
if (-not $outputRoot) { $outputRoot = '\\192.168.31.185\' + $share + '\_INECTRA_ANALYTICS' }
if (-not $programRoot) { $programRoot = '\\192.168.31.185\' + $share }
$centralConfigRoot = Join-Path $outputRoot 'config'

New-Item -ItemType Directory -Path $TargetRoot, $inputRoot, $outputRoot, $centralConfigRoot -Force | Out-Null
Stop-FromPidFile $PidPath
Copy-Item -LiteralPath $SourceScript -Destination $TargetScript -Force
Copy-Item -LiteralPath $SourceGcodeModule -Destination (Join-Path $TargetRoot 'GcodeAnalysis.psm1') -Force
Copy-Item -LiteralPath $SourceExcelBuilder -Destination (Join-Path $TargetRoot 'Build-ExcelReport.ps1') -Force

foreach ($name in @('machines.csv', 'products.csv', 'operations.csv')) {
    $source = Join-Path $SourceConfigRoot $name
    $target = Join-Path $centralConfigRoot $name
    if ($name -eq 'operations.csv' -or -not (Test-Path -LiteralPath $target)) {
        Copy-Item -LiteralPath $source -Destination $target -Force
    }
}

$config = [ordered]@{
    InputRoot = $inputRoot
    OutputRoot = $outputRoot
    ProgramShareRoot = $programRoot
    ScanSeconds = 60
    LookbackDays = 400
    MaxGcodeAnalysisBytes = 26214400
    MaxTelemetryIntervalSeconds = 150
    MachineConfigPath = Join-Path $centralConfigRoot 'machines.csv'
    ProductConfigPath = Join-Path $centralConfigRoot 'products.csv'
    OperationConfigPath = Join-Path $centralConfigRoot 'operations.csv'
}
$config | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8

$startupLines = @(
    '@echo off',
    ('start "" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Run' -f $TargetScript)
)
$startupLines | Set-Content -LiteralPath $StartupPath -Encoding ASCII

& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $TargetScript -Mode Once
if ($LASTEXITCODE -ne 0) { throw ('Initial report build failed with code ' + $LASTEXITCODE) }

$arguments = @(
    '-NoProfile',
    '-ExecutionPolicy', 'Bypass',
    '-WindowStyle', 'Hidden',
    '-File', ('"{0}"' -f $TargetScript),
    '-Mode', 'Run'
) -join ' '
Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden
Start-Sleep -Seconds 2

Write-Host ('Installed: ' + $TargetScript)
Write-Host ('Input: ' + $inputRoot)
Write-Host ('Reports: ' + $outputRoot)
Write-Host ('Dashboard: ' + (Join-Path $outputRoot 'dashboard.html'))
if (Test-Path -LiteralPath $PidPath) {
    Write-Host ('Server PID: ' + (Get-Content -LiteralPath $PidPath -Raw -Encoding ASCII))
}
else {
    Write-Warning 'The server process did not create a PID file yet. Check server.log.'
}
