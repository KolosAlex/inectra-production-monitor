param(
    [ValidateSet('Install', 'Uninstall')]
    [string]$Action = 'Install',
    [string]$CentralRoot = '',
    [string]$UpdateRoot = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$SourceRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$SourceScript = Join-Path $SourceRoot 'InectraClient.ps1'
$SourceSupervisor = Join-Path $SourceRoot 'ClientSupervisor.ps1'
$SourceCapture = Join-Path $SourceRoot 'Capture-InectraWindow.ps1'
$SourceCheck = Join-Path $SourceRoot 'Check-Client.ps1'
$TargetRoot = Join-Path $env:LOCALAPPDATA 'InectraProductionClient'
$TargetScript = Join-Path $TargetRoot 'InectraClient.ps1'
$TargetSupervisor = Join-Path $TargetRoot 'ClientSupervisor.ps1'
$TargetCapture = Join-Path $TargetRoot 'Capture-InectraWindow.ps1'
$TargetCheck = Join-Path $TargetRoot 'Check-Client.ps1'
$ConfigPath = Join-Path $TargetRoot 'client-config.json'
$PidPath = Join-Path $TargetRoot 'client.pid'
$SupervisorPidPath = Join-Path $TargetRoot 'supervisor.pid'
$StartupPath = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\InectraProductionClient.cmd'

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

function Disable-OldMonitor {
    $oldRoot = Join-Path $env:LOCALAPPDATA 'InectraMonitor'
    Stop-FromPidFile (Join-Path $oldRoot 'monitor.pid')
    $oldStartup = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\InectraMonitor-start.cmd'
    if (Test-Path -LiteralPath $oldStartup) {
        Remove-Item -LiteralPath $oldStartup -Force
    }
}

if ($Action -eq 'Uninstall') {
    Stop-FromPidFile $SupervisorPidPath
    Stop-FromPidFile $PidPath
    if (Test-Path -LiteralPath $StartupPath) { Remove-Item -LiteralPath $StartupPath -Force }
    foreach ($file in @($TargetScript, $TargetSupervisor, $TargetCapture, $TargetCheck, $ConfigPath, $PidPath, $SupervisorPidPath)) {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
    }
    Write-Host ('Local history remains in: ' + $TargetRoot)
    exit 0
}

foreach ($requiredSource in @($SourceScript, $SourceSupervisor, $SourceCapture, $SourceCheck)) {
    if (-not (Test-Path -LiteralPath $requiredSource)) {
        throw ([IO.Path]::GetFileName($requiredSource) + ' is missing next to the installer.')
    }
}

New-Item -ItemType Directory -Path $TargetRoot -Force | Out-Null
Stop-FromPidFile $SupervisorPidPath
Stop-FromPidFile $PidPath
Disable-OldMonitor
Copy-Item -LiteralPath $SourceScript -Destination $TargetScript -Force
Copy-Item -LiteralPath $SourceSupervisor -Destination $TargetSupervisor -Force
Copy-Item -LiteralPath $SourceCapture -Destination $TargetCapture -Force
Copy-Item -LiteralPath $SourceCheck -Destination $TargetCheck -Force

$share = ([string][char]0x0423) + ([string][char]0x041F)
$defaultCentralRoot = '\\192.168.31.185\' + $share + '\_INECTRA_MONITOR'
$defaultUpdateRoot = Join-Path $defaultCentralRoot '_CLIENT_RELEASE'
$config = [ordered]@{
    CentralRoot = $defaultCentralRoot
    UpdateRoot = $defaultUpdateRoot
    PollSeconds = 10
    TelemetrySeconds = 60
    HeartbeatSeconds = 30
    SyncSeconds = 60
    ControllerEvidenceMaxAgeSeconds = 120
    SupervisorSeconds = 30
    UpdateSeconds = 300
    ClientStaleSeconds = 180
    SupervisorHeartbeatSeconds = 60
}
if (Test-Path -LiteralPath $ConfigPath) {
    try {
        $storedConfig = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($property in $storedConfig.PSObject.Properties) { $config[$property.Name] = $property.Value }
    }
    catch {}
}
if ($CentralRoot) { $config.CentralRoot = $CentralRoot }
$config.UpdateRoot = if ($UpdateRoot) { $UpdateRoot } else { $defaultUpdateRoot }
$config | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8

$startupLines = @(
    '@echo off',
    ('start "" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Run' -f $TargetSupervisor)
)
New-Item -ItemType Directory -Path (Split-Path -Parent $StartupPath) -Force | Out-Null
$startupLines | Set-Content -LiteralPath $StartupPath -Encoding ASCII

$arguments = @(
    '-NoProfile',
    '-ExecutionPolicy', 'Bypass',
    '-WindowStyle', 'Hidden',
    '-File', ('"{0}"' -f $TargetSupervisor),
    '-Mode', 'Run'
) -join ' '
Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden
Start-Sleep -Seconds 2

Write-Host ('Installed client: ' + $TargetScript)
Write-Host ('Installed supervisor: ' + $TargetSupervisor)
Write-Host ('Local data: ' + $TargetRoot)
Write-Host ('Startup: ' + $StartupPath)
if (Test-Path -LiteralPath $SupervisorPidPath) {
    Write-Host ('Supervisor PID: ' + (Get-Content -LiteralPath $SupervisorPidPath -Raw -Encoding ASCII))
}
else {
    Write-Warning 'The supervisor did not create a PID file yet. Check supervisor.log.'
}
if (Test-Path -LiteralPath $PidPath) {
    Write-Host ('Client PID: ' + (Get-Content -LiteralPath $PidPath -Raw -Encoding ASCII))
}
