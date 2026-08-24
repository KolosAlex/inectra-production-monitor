$ErrorActionPreference = 'Continue'
$host.UI.RawUI.WindowTitle = 'INECTRA client check'

function Show-Value {
    param([string]$Name, [object]$Value)
    Write-Host ('{0,-24}: {1}' -f $Name, $Value)
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$root = Join-Path $env:LOCALAPPDATA 'InectraProductionClient'
$scriptPath = Join-Path $root 'InectraClient.ps1'
$configPath = Join-Path $root 'client-config.json'
$pidPath = Join-Path $root 'client.pid'
$heartbeatPath = Join-Path $root 'heartbeat.json'
$logPath = Join-Path $root 'client.log'
$taskListPath = Join-Path $env:LOCALAPPDATA 'Inectra CNC Visualizer\tasklist_unsaved.ini'
$controllerLogPath = Join-Path $env:LOCALAPPDATA 'Inectra CNC Visualizer\Syslog\InectraCNC3.log'
$version = 'unknown'

Write-Host '=== INECTRA CLIENT CHECK ===' -ForegroundColor Cyan
Show-Value 'Computer' $env:COMPUTERNAME
Show-Value 'Windows user' $identity.Name
Show-Value 'Elevated/Admin' $isAdmin
Show-Value 'LOCALAPPDATA' $env:LOCALAPPDATA
Show-Value 'Installed script' (Test-Path -LiteralPath $scriptPath)

if (Test-Path -LiteralPath $scriptPath) {
    $versionLine = Select-String -LiteralPath $scriptPath -Pattern "ClientVersion\s*=\s*'([^']+)'" | Select-Object -First 1
    $version = if ($versionLine -and $versionLine.Matches.Count -gt 0) { $versionLine.Matches[0].Groups[1].Value } else { 'unknown' }
    Show-Value 'Client version' $version
}

$clientAlive = $false
if (Test-Path -LiteralPath $pidPath) {
    try {
        $clientPid = [int](Get-Content -LiteralPath $pidPath -Raw -Encoding ASCII)
        $clientProcess = Get-Process -Id $clientPid -ErrorAction Stop
        $clientAlive = $true
        Show-Value 'Client PID' $clientPid
        Show-Value 'Client process' $clientProcess.ProcessName
    }
    catch {
        Show-Value 'Client PID' ('not running: ' + $_.Exception.Message)
    }
}
else {
    Show-Value 'Client PID' 'file is missing'
}

Show-Value 'INECTRA process' ([bool](Get-Process -Name 'InectraCNC' -ErrorAction SilentlyContinue))
Show-Value 'INECTRA task list' (Test-Path -LiteralPath $taskListPath)
Show-Value 'INECTRA controller log' (Test-Path -LiteralPath $controllerLogPath)

$centralRoot = $null
$centralOk = $false
if (Test-Path -LiteralPath $configPath) {
    try {
        $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $centralRoot = [string]$config.CentralRoot
        Show-Value 'Central root' $centralRoot
        try {
            $null = Get-Item -LiteralPath $centralRoot -ErrorAction Stop
            $centralOk = $true
            Show-Value 'Central access' 'OK'
        }
        catch {
            Show-Value 'Central access' ('ERROR: ' + $_.Exception.Message)
        }
    }
    catch {
        Show-Value 'Client config' ('ERROR: ' + $_.Exception.Message)
    }
}
else {
    Show-Value 'Client config' 'file is missing'
}

if (Test-Path -LiteralPath $heartbeatPath) {
    try {
        $heartbeat = Get-Content -LiteralPath $heartbeatPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Show-Value 'Local heartbeat' $heartbeat.TimestampIso
        Show-Value 'Configured machine' $heartbeat.MachineName
    }
    catch {
        Show-Value 'Local heartbeat' ('ERROR: ' + $_.Exception.Message)
    }
}
else {
    Show-Value 'Local heartbeat' 'file is missing'
}

Write-Host ''
Write-Host '=== RESULT ===' -ForegroundColor Cyan
if (-not (Test-Path -LiteralPath $scriptPath)) {
    Write-Host 'Client is not installed for this Windows user.' -ForegroundColor Red
    Write-Host 'Run INSTALL INECTRA CLIENT.bat as the same normal user that runs INECTRA.'
}
elseif (-not $clientAlive) {
    Write-Host 'Client is installed but its process is not running.' -ForegroundColor Red
}
elseif (-not $centralOk) {
    Write-Host 'Client is running, but this Windows user cannot reach the central folder.' -ForegroundColor Red
    Write-Host 'Open the shared UP folder in Explorer, then reinstall without Run as administrator.'
}
elseif (-not (Test-Path -LiteralPath $taskListPath)) {
    Write-Host 'Central folder is reachable, but this looks like the wrong Windows profile for INECTRA.' -ForegroundColor Yellow
    Write-Host 'Reinstall as the same normal user that launches INECTRA.'
}
else {
    Write-Host 'Local client and central access look OK. Wait up to 60 seconds for synchronization.' -ForegroundColor Green
}

Write-Host ''
Write-Host '=== LAST CLIENT LOG LINES ===' -ForegroundColor Cyan
if (Test-Path -LiteralPath $logPath) {
    Get-Content -LiteralPath $logPath -Tail 20
}
else {
    Write-Host 'client.log is missing'
}

if ($centralOk -and $centralRoot) {
    try {
        $machineDir = Join-Path $centralRoot $env:COMPUTERNAME
        New-Item -ItemType Directory -Path $machineDir -Force | Out-Null
        $diagnosticPath = Join-Path $machineDir 'client-diagnostic.txt'
        $diagnostic = New-Object System.Collections.Generic.List[string]
        $diagnostic.Add('INECTRA CLIENT DIAGNOSTIC')
        $diagnostic.Add(('Timestamp: ' + [DateTimeOffset]::Now.ToString('o')))
        $diagnostic.Add(('Computer: ' + $env:COMPUTERNAME))
        $diagnostic.Add(('Windows user: ' + $identity.Name))
        $diagnostic.Add(('Elevated/Admin: ' + $isAdmin))
        $diagnostic.Add(('LOCALAPPDATA: ' + $env:LOCALAPPDATA))
        $diagnostic.Add(('Installed script: ' + $scriptPath))
        $diagnostic.Add(('Installed version: ' + $version))
        if (Test-Path -LiteralPath $scriptPath) {
            $diagnostic.Add(('Installed SHA256: ' + (Get-FileHash -Algorithm SHA256 -LiteralPath $scriptPath).Hash))
        }
        $diagnostic.Add(('Client alive: ' + $clientAlive))
        if (Test-Path -LiteralPath $pidPath) { $diagnostic.Add(('PID file: ' + (Get-Content -LiteralPath $pidPath -Raw -Encoding ASCII))) }
        $diagnostic.Add(('Central root: ' + $centralRoot))
        $diagnostic.Add(('INECTRA task list: ' + (Test-Path -LiteralPath $taskListPath)))
        $diagnostic.Add(('INECTRA controller log: ' + (Test-Path -LiteralPath $controllerLogPath)))
        if (Test-Path -LiteralPath $controllerLogPath) {
            $controllerFile = Get-Item -LiteralPath $controllerLogPath
            $diagnostic.Add(('Controller log length: ' + $controllerFile.Length))
            $diagnostic.Add(('Controller log modified: ' + $controllerFile.LastWriteTime.ToString('o')))
        }
        if (Test-Path -LiteralPath $taskListPath) {
            $gcodeLine = Select-String -LiteralPath $taskListPath -Pattern '(?m)^gcodeFile=.*$' | Select-Object -First 1
            if ($gcodeLine) { $diagnostic.Add(('Task gcode: ' + $gcodeLine.Line)) }
        }
        if (Test-Path -LiteralPath $heartbeatPath) {
            $diagnostic.Add(('Local heartbeat file modified: ' + (Get-Item -LiteralPath $heartbeatPath).LastWriteTime.ToString('o')))
            $diagnostic.Add(('Local heartbeat: ' + (Get-Content -LiteralPath $heartbeatPath -Raw -Encoding UTF8)))
        }
        else { $diagnostic.Add('Local heartbeat: missing') }
        $statePath = Join-Path $root 'state.json'
        if (Test-Path -LiteralPath $statePath) {
            $diagnostic.Add(('Local state file modified: ' + (Get-Item -LiteralPath $statePath).LastWriteTime.ToString('o')))
            $diagnostic.Add(('Local state: ' + (Get-Content -LiteralPath $statePath -Raw -Encoding UTF8)))
        }
        $diagnostic.Add('LAST CLIENT LOG LINES:')
        if (Test-Path -LiteralPath $logPath) {
            foreach ($line in @(Get-Content -LiteralPath $logPath -Tail 80)) { $diagnostic.Add([string]$line) }
        }
        else { $diagnostic.Add('client.log is missing') }
        $diagnostic | Set-Content -LiteralPath $diagnosticPath -Encoding UTF8
        Write-Host ''
        Write-Host ('Diagnostic uploaded: ' + $diagnosticPath) -ForegroundColor Green
    }
    catch {
        Write-Host ('Diagnostic upload failed: ' + $_.Exception.Message) -ForegroundColor Red
    }
}
