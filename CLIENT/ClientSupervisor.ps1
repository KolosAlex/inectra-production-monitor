param(
    [ValidateSet('Run', 'Once', 'Status')]
    [string]$Mode = 'Run',
    [string]$ConfigPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$SupervisorVersion = '1.1.0'
$SupervisorScriptPath = $MyInvocation.MyCommand.Path
$InstallRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataRoot = Join-Path $env:LOCALAPPDATA 'InectraProductionClient'
if (-not $ConfigPath) { $ConfigPath = Join-Path $DataRoot 'client-config.json' }

function Get-DefaultCentralRoot {
    $share = ([string][char]0x0423) + ([string][char]0x041F)
    return '\\192.168.31.185\' + $share + '\_INECTRA_MONITOR'
}

function Get-DefaultUpdateRoot {
    return Join-Path (Get-DefaultCentralRoot) '_CLIENT_RELEASE'
}

$Config = [ordered]@{
    CentralRoot = Get-DefaultCentralRoot
    UpdateRoot = Get-DefaultUpdateRoot
    SupervisorSeconds = 30
    UpdateSeconds = 300
    ClientStaleSeconds = 180
    UiObserverStaleSeconds = 90
    SupervisorHeartbeatSeconds = 60
}

if (Test-Path -LiteralPath $ConfigPath) {
    try {
        $storedConfig = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($property in $storedConfig.PSObject.Properties) { $Config[$property.Name] = $property.Value }
    }
    catch {}
}

$Computer = $env:COMPUTERNAME
$SupervisorPidPath = Join-Path $DataRoot 'supervisor.pid'
$ClientPidPath = Join-Path $DataRoot 'client.pid'
$ClientHeartbeatPath = Join-Path $DataRoot 'heartbeat.json'
$UiObserverPidPath = Join-Path $DataRoot 'ui-observer.pid'
$UiObserverHeartbeatPath = Join-Path $DataRoot 'ui-heartbeat.json'
$StatePath = Join-Path $DataRoot 'supervisor-state.json'
$LogPath = Join-Path $DataRoot 'supervisor.log'
$ClientScriptPath = Join-Path $InstallRoot 'InectraClient.ps1'
$CaptureScriptPath = Join-Path $InstallRoot 'Capture-InectraWindow.ps1'
$AllowedReleaseFiles = @(
    'InectraClient.ps1',
    'Capture-InectraWindow.ps1',
    'Check-Client.ps1',
    'ClientSupervisor.ps1'
)
$script:ExitRequested = $false

New-Item -ItemType Directory -Path $DataRoot -Force | Out-Null

function Write-SupervisorLog {
    param([string]$Message)
    try {
        if (Test-Path -LiteralPath $LogPath) {
            $logFile = Get-Item -LiteralPath $LogPath
            if ($logFile.Length -gt 2MB) {
                $temporaryLog = $LogPath + '.trim'
                @(Get-Content -LiteralPath $LogPath -Tail 500) | Set-Content -LiteralPath $temporaryLog -Encoding UTF8
                Copy-Item -LiteralPath $temporaryLog -Destination $LogPath -Force
                Remove-Item -LiteralPath $temporaryLog -Force
            }
        }
        ('{0} {1}' -f ([DateTimeOffset]::Now.ToString('o')), $Message) |
            Add-Content -LiteralPath $LogPath -Encoding UTF8
    }
    catch {}
}

function Save-JsonAtomic {
    param([object]$Value, [string]$Path)
    $temporary = $Path + ('.{0}.tmp' -f $PID)
    $Value | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $temporary -Encoding UTF8
    Copy-Item -LiteralPath $temporary -Destination $Path -Force
    Remove-Item -LiteralPath $temporary -Force
}

function Get-DefaultState {
    return [ordered]@{
        InstalledReleaseVersion = ''
        LastUpdateCheckIso = ''
        LastUpdateResult = ''
        LastCommandId = ''
        LastCommandResult = ''
        LastClientStartIso = ''
        ClientRestartCount = 0
        LastUiObserverStartIso = ''
        UiObserverRestartCount = 0
        LastSupervisorHeartbeatIso = ''
    }
}

function Load-State {
    $result = Get-DefaultState
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $stored = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($property in $stored.PSObject.Properties) { $result[$property.Name] = $property.Value }
        }
        catch { Write-SupervisorLog ('State reset: ' + $_.Exception.Message) }
    }
    return $result
}

$script:State = Load-State
$script:InitialClientReconcile = $true

function Get-ProcessFromPidFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $processId = [int](Get-Content -LiteralPath $Path -Raw -Encoding ASCII)
        return Get-Process -Id $processId -ErrorAction Stop
    }
    catch { return $null }
}

function Stop-Client {
    $stoppedIds = New-Object 'System.Collections.Generic.HashSet[int]'
    $process = Get-ProcessFromPidFile $ClientPidPath
    if ($null -ne $process) {
        try {
            Stop-Process -Id $process.Id -Force -ErrorAction Stop
            [void]$stoppedIds.Add([int]$process.Id)
            Write-SupervisorLog ('Client stopped, PID ' + $process.Id)
        }
        catch { Write-SupervisorLog ('Client stop failed: ' + $_.Exception.Message) }
    }

    try {
        foreach ($candidate in @(Get-WmiObject -Class Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction Stop)) {
            $candidateId = [int]$candidate.ProcessId
            $commandLine = [string]$candidate.CommandLine
            if ($candidateId -eq $PID -or -not $commandLine) { continue }
            if ($commandLine.IndexOf($ClientScriptPath, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            if ($stoppedIds.Contains($candidateId)) { continue }
            Stop-Process -Id $candidateId -Force -ErrorAction Stop
            [void]$stoppedIds.Add($candidateId)
            Write-SupervisorLog ('Duplicate client stopped, PID ' + $candidateId)
        }
    }
    catch { Write-SupervisorLog ('Duplicate client scan failed: ' + $_.Exception.Message) }

    if ($stoppedIds.Count -gt 0) { Start-Sleep -Milliseconds 750 }
}

function Start-Client {
    if (-not (Test-Path -LiteralPath $ClientScriptPath)) { throw 'InectraClient.ps1 is missing.' }
    if ($null -ne (Get-ProcessFromPidFile $ClientPidPath)) { return }
    $arguments = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-WindowStyle', 'Hidden',
        '-File', ('"{0}"' -f $ClientScriptPath),
        '-Mode', 'Run'
    ) -join ' '
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden | Out-Null
    $script:State.LastClientStartIso = [DateTimeOffset]::Now.ToString('o')
    Write-SupervisorLog 'Client start requested.'
}

function Stop-UiObserver {
    $process = Get-ProcessFromPidFile $UiObserverPidPath
    if ($null -eq $process) { return }
    try {
        Stop-Process -Id $process.Id -Force -ErrorAction Stop
        Write-SupervisorLog ('UI observer stopped, PID ' + $process.Id)
        Start-Sleep -Milliseconds 500
    }
    catch { Write-SupervisorLog ('UI observer stop failed: ' + $_.Exception.Message) }
}

function Start-UiObserver {
    if (-not (Test-Path -LiteralPath $ClientScriptPath)) { throw 'InectraClient.ps1 is missing.' }
    if ($null -ne (Get-ProcessFromPidFile $UiObserverPidPath)) { return }
    $arguments = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-WindowStyle', 'Hidden',
        '-File', ('"{0}"' -f $ClientScriptPath),
        '-Mode', 'UiObserve'
    ) -join ' '
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden | Out-Null
    $script:State.LastUiObserverStartIso = [DateTimeOffset]::Now.ToString('o')
    $script:State.UiObserverRestartCount = [int]$script:State.UiObserverRestartCount + 1
    Write-SupervisorLog 'UI observer start requested.'
}

function Ensure-UiObserverHealthy {
    $process = Get-ProcessFromPidFile $UiObserverPidPath
    if ($null -eq $process) {
        if ([string]$script:State.LastUiObserverStartIso) {
            try {
                if (([DateTimeOffset]::Now - [DateTimeOffset]::Parse([string]$script:State.LastUiObserverStartIso)).TotalSeconds -lt 10) { return }
            }
            catch {}
        }
        Start-UiObserver
        return
    }

    if (Test-Path -LiteralPath $UiObserverHeartbeatPath) {
        try {
            $heartbeatAge = ([DateTimeOffset]::Now - (Get-Item -LiteralPath $UiObserverHeartbeatPath).LastWriteTime).TotalSeconds
            $processAge = ([DateTimeOffset]::Now - $process.StartTime).TotalSeconds
            if ($processAge -gt [int]$Config.UiObserverStaleSeconds -and $heartbeatAge -gt [int]$Config.UiObserverStaleSeconds) {
                Stop-UiObserver
                Start-UiObserver
            }
        }
        catch { Write-SupervisorLog ('UI observer health check failed: ' + $_.Exception.Message) }
    }
}

function Restart-Client {
    param([string]$Reason)
    Write-SupervisorLog ('Client restart: ' + $Reason)
    Stop-Client
    Start-Client
    $script:State.ClientRestartCount = [int]$script:State.ClientRestartCount + 1
}

function Ensure-ClientHealthy {
    $process = Get-ProcessFromPidFile $ClientPidPath
    if ($null -eq $process) {
        if ([string]$script:State.LastClientStartIso) {
            try {
                if (([DateTimeOffset]::Now - [DateTimeOffset]::Parse([string]$script:State.LastClientStartIso)).TotalSeconds -lt 10) { return }
            }
            catch {}
        }
        Restart-Client 'process_missing'
        return
    }

    if (Test-Path -LiteralPath $ClientHeartbeatPath) {
        try {
            $heartbeatAge = ([DateTimeOffset]::Now - (Get-Item -LiteralPath $ClientHeartbeatPath).LastWriteTime).TotalSeconds
            $processAge = ([DateTimeOffset]::Now - $process.StartTime).TotalSeconds
            if ($processAge -gt [int]$Config.ClientStaleSeconds -and $heartbeatAge -gt [int]$Config.ClientStaleSeconds) {
                Restart-Client ('heartbeat_stale_{0}s' -f [math]::Round($heartbeatAge))
            }
        }
        catch { Write-SupervisorLog ('Health check failed: ' + $_.Exception.Message) }
    }
}

function Test-PowerShellSyntax {
    param([string]$Path)
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if (@($errors).Count -gt 0) { throw ('PowerShell syntax check failed for ' + [IO.Path]::GetFileName($Path)) }
}

function Start-SupervisorReplacement {
    $escapedTarget = $SupervisorScriptPath.Replace("'", "''")
    $childArguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$escapedTarget`" -Mode Run"
    $escapedArguments = $childArguments.Replace("'", "''")
    $restartCode = "Start-Sleep -Seconds 2; Start-Process -FilePath 'powershell.exe' -ArgumentList '$escapedArguments' -WindowStyle Hidden"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($restartCode))
    Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -WindowStyle Hidden -EncodedCommand ' + $encoded) -WindowStyle Hidden | Out-Null
    $script:ExitRequested = $true
}

function Invoke-ReleaseUpdate {
    param([bool]$Force = $false)
    $now = [DateTimeOffset]::Now
    if (-not $Force -and [string]$script:State.LastUpdateCheckIso) {
        try {
            if (($now - [DateTimeOffset]::Parse([string]$script:State.LastUpdateCheckIso)).TotalSeconds -lt [int]$Config.UpdateSeconds) { return }
        }
        catch {}
    }
    $script:State.LastUpdateCheckIso = $now.ToString('o')

    $downloads = New-Object System.Collections.Generic.List[object]
    $applied = New-Object System.Collections.Generic.List[object]
    $restartClient = $false
    $restartUiObserver = $false
    $restartSupervisor = $false
    try {
        $fallbackReleaseRoot = Join-Path ([string]$Config.CentralRoot) '_CLIENT_RELEASE'
        $releaseRoots = @([string]$Config.UpdateRoot, $fallbackReleaseRoot) |
            Where-Object { $_ } |
            Select-Object -Unique
        $releaseRoot = ''
        foreach ($candidateRoot in $releaseRoots) {
            if (Test-Path -LiteralPath (Join-Path $candidateRoot 'client-release.json')) {
                $releaseRoot = $candidateRoot
                break
            }
        }
        if (-not $releaseRoot) {
            throw ('Release manifest was not found. Tried: ' + ($releaseRoots -join '; '))
        }

        $manifestPath = Join-Path $releaseRoot 'client-release.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $releaseVersion = [string]$manifest.ReleaseVersion
        if (-not $releaseVersion) { throw 'ReleaseVersion is missing from client-release.json.' }

        foreach ($file in @($manifest.Files)) {
            $name = [string]$file.Name
            $expectedHash = ([string]$file.Sha256).ToUpperInvariant()
            if ($AllowedReleaseFiles -notcontains $name) { throw ('Release file is not allowed: ' + $name) }
            if ([IO.Path]::GetFileName($name) -ne $name) { throw ('Invalid release file name: ' + $name) }
            if ($expectedHash -notmatch '^[A-F0-9]{64}$') { throw ('Invalid SHA256 for ' + $name) }

            $source = Join-Path $releaseRoot $name
            if (-not (Test-Path -LiteralPath $source)) { throw ('Release file is missing: ' + $name) }
            if ((Get-FileHash -Algorithm SHA256 -LiteralPath $source).Hash.ToUpperInvariant() -ne $expectedHash) {
                throw ('Source hash mismatch: ' + $name)
            }

            $target = Join-Path $InstallRoot $name
            $currentHash = ''
            if (Test-Path -LiteralPath $target) { $currentHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $target).Hash.ToUpperInvariant() }
            if ($currentHash -eq $expectedHash) { continue }

            $temporary = $target + ('.{0}.download' -f $PID)
            Copy-Item -LiteralPath $source -Destination $temporary -Force
            if ((Get-FileHash -Algorithm SHA256 -LiteralPath $temporary).Hash.ToUpperInvariant() -ne $expectedHash) {
                throw ('Downloaded hash mismatch: ' + $name)
            }
            if ($name -like '*.ps1') { Test-PowerShellSyntax $temporary }
            $downloads.Add([pscustomobject]@{ Name=$name; Target=$target; Temporary=$temporary; Backup=($target + '.previous') })
        }

        if ($downloads.Count -gt 0) {
            if (@($downloads | Where-Object { $_.Name -eq 'InectraClient.ps1' }).Count -gt 0) {
                Stop-Client
                Stop-UiObserver
                $restartClient = $true
                $restartUiObserver = $true
            }
            foreach ($item in $downloads) {
                if (Test-Path -LiteralPath $item.Target) { Copy-Item -LiteralPath $item.Target -Destination $item.Backup -Force }
                Copy-Item -LiteralPath $item.Temporary -Destination $item.Target -Force
                $applied.Add($item)
                if ($item.Name -eq 'ClientSupervisor.ps1') { $restartSupervisor = $true }
            }
            Write-SupervisorLog ('Release installed: ' + $releaseVersion + '; files=' + (($downloads | ForEach-Object { $_.Name }) -join ','))
        }
        $script:State.InstalledReleaseVersion = $releaseVersion
        $script:State.LastUpdateResult = 'OK ' + $releaseVersion
        if ([string]$Config.UpdateRoot -ne $releaseRoot) {
            $Config.UpdateRoot = $releaseRoot
            Save-JsonAtomic $Config $ConfigPath
            Write-SupervisorLog ('Update channel repaired: ' + $releaseRoot)
        }
    }
    catch {
        foreach ($item in $applied) {
            try {
                if (Test-Path -LiteralPath $item.Backup) { Copy-Item -LiteralPath $item.Backup -Destination $item.Target -Force }
            }
            catch {}
        }
        $script:State.LastUpdateResult = 'ERROR ' + $_.Exception.Message
        Write-SupervisorLog ('Update failed: ' + $_.Exception.ToString())
    }
    finally {
        foreach ($item in $downloads) {
            try { if (Test-Path -LiteralPath $item.Temporary) { Remove-Item -LiteralPath $item.Temporary -Force } } catch {}
        }
        if ($restartClient) { try { Start-Client } catch { Write-SupervisorLog ('Client restart after update failed: ' + $_.Exception.Message) } }
        if ($restartUiObserver) { try { Start-UiObserver } catch { Write-SupervisorLog ('UI observer restart after update failed: ' + $_.Exception.Message) } }
        Save-JsonAtomic $script:State $StatePath
    }

    if ($restartSupervisor) { Start-SupervisorReplacement }
}

function Write-Diagnostic {
    $machineDir = Join-Path ([string]$Config.CentralRoot) $Computer
    New-Item -ItemType Directory -Path $machineDir -Force | Out-Null
    $clientProcess = Get-ProcessFromPidFile $ClientPidPath
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('INECTRA SUPERVISOR DIAGNOSTIC')
    $lines.Add(('Timestamp: ' + [DateTimeOffset]::Now.ToString('o')))
    $lines.Add(('Computer: ' + $Computer))
    $lines.Add(('Windows user: ' + [Security.Principal.WindowsIdentity]::GetCurrent().Name))
    $lines.Add(('Supervisor version: ' + $SupervisorVersion))
    $lines.Add(('Release version: ' + [string]$script:State.InstalledReleaseVersion))
    $lines.Add(('Client alive: ' + [bool]($null -ne $clientProcess)))
    if ($null -ne $clientProcess) { $lines.Add(('Client PID: ' + $clientProcess.Id)) }
    $lines.Add(('Last update: ' + [string]$script:State.LastUpdateResult))
    $lines.Add('SUPERVISOR LOG:')
    if (Test-Path -LiteralPath $LogPath) { foreach ($line in @(Get-Content -LiteralPath $LogPath -Tail 80)) { $lines.Add([string]$line) } }
    $clientLogPath = Join-Path $DataRoot 'client.log'
    $lines.Add('CLIENT LOG:')
    if (Test-Path -LiteralPath $clientLogPath) { foreach ($line in @(Get-Content -LiteralPath $clientLogPath -Tail 80)) { $lines.Add([string]$line) } }
    $lines | Set-Content -LiteralPath (Join-Path $machineDir 'client-diagnostic.txt') -Encoding UTF8
}

function Start-BackgroundScript {
    param([string]$Path, [string]$ExtraArguments = '')
    if (-not (Test-Path -LiteralPath $Path)) { throw ('Script is missing: ' + $Path) }
    $arguments = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" {1}' -f $Path, $ExtraArguments).Trim()
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden | Out-Null
}

function Process-RemoteCommand {
    $machineDir = Join-Path ([string]$Config.CentralRoot) $Computer
    $commandPath = Join-Path $machineDir 'client-command.json'
    if (-not (Test-Path -LiteralPath $commandPath)) { return }
    $command = $null
    $commandId = ''
    try {
        $command = Get-Content -LiteralPath $commandPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $commandId = [string]$command.Id
        $commandName = ([string]$command.Command).ToUpperInvariant()
        if ($commandId -notmatch '^[A-Za-z0-9-]{8,80}$') { throw 'Invalid command ID.' }
        if ($commandId -eq [string]$script:State.LastCommandId) { return }

        $result = 'OK'
        switch ($commandName) {
            'CAPTURE_SCREEN' { Start-BackgroundScript $CaptureScriptPath '-StateLabel AUTO -NoFocusChange'; break }
            'RESTART_CLIENT' { Restart-Client 'remote_command'; break }
            'DIAGNOSTIC' { Write-Diagnostic; break }
            'UPDATE_NOW' { Invoke-ReleaseUpdate $true; break }
            'REPAIR_UPDATE_CHANNEL' {
                $Config.UpdateRoot = Join-Path ([string]$Config.CentralRoot) '_CLIENT_RELEASE'
                Save-JsonAtomic $Config $ConfigPath
                Invoke-ReleaseUpdate $true
                break
            }
            default { throw ('Command is not allowed: ' + $commandName) }
        }
        $script:State.LastCommandId = $commandId
        $script:State.LastCommandResult = $result + ' ' + $commandName
        Write-SupervisorLog ('Remote command completed: ' + $commandName + ' ' + $commandId)
    }
    catch {
        if ($commandId) { $script:State.LastCommandId = $commandId }
        $script:State.LastCommandResult = 'ERROR ' + $_.Exception.Message
        Write-SupervisorLog ('Remote command failed: ' + $_.Exception.ToString())
    }
    finally {
        try {
            $resultPath = Join-Path $machineDir 'client-command-result.json'
            $resultObject = [ordered]@{
                TimestampIso = [DateTimeOffset]::Now.ToString('o')
                Computer = $Computer
                CommandId = [string]$script:State.LastCommandId
                Result = [string]$script:State.LastCommandResult
                SupervisorVersion = $SupervisorVersion
            }
            Save-JsonAtomic $resultObject $resultPath
            Save-JsonAtomic $script:State $StatePath
        }
        catch { Write-SupervisorLog ('Command result write failed: ' + $_.Exception.Message) }
    }
}

function Write-SupervisorHeartbeat {
    $now = [DateTimeOffset]::Now
    $clientProcess = Get-ProcessFromPidFile $ClientPidPath
    $uiObserverProcess = Get-ProcessFromPidFile $UiObserverPidPath
    $heartbeatAge = -1
    if (Test-Path -LiteralPath $ClientHeartbeatPath) {
        try { $heartbeatAge = [math]::Round(($now - (Get-Item -LiteralPath $ClientHeartbeatPath).LastWriteTime).TotalSeconds) } catch {}
    }
    $value = [ordered]@{
        TimestampIso = $now.ToString('o')
        Computer = $Computer
        SupervisorVersion = $SupervisorVersion
        ReleaseVersion = [string]$script:State.InstalledReleaseVersion
        ClientAlive = [bool]($null -ne $clientProcess)
        UiObserverAlive = [bool]($null -ne $uiObserverProcess)
        UiObserverRestartCount = [int]$script:State.UiObserverRestartCount
        ClientHeartbeatAgeSeconds = $heartbeatAge
        ClientRestartCount = [int]$script:State.ClientRestartCount
        LastUpdateResult = [string]$script:State.LastUpdateResult
        LastCommandId = [string]$script:State.LastCommandId
        LastCommandResult = [string]$script:State.LastCommandResult
    }
    $machineDir = Join-Path ([string]$Config.CentralRoot) $Computer
    New-Item -ItemType Directory -Path $machineDir -Force | Out-Null
    $localPath = Join-Path $DataRoot 'supervisor.json'
    Save-JsonAtomic $value $localPath
    Copy-Item -LiteralPath $localPath -Destination (Join-Path $machineDir 'supervisor.json') -Force
    $script:State.LastSupervisorHeartbeatIso = $now.ToString('o')
}

function Show-Status {
    $clientProcess = Get-ProcessFromPidFile $ClientPidPath
    $uiObserverProcess = Get-ProcessFromPidFile $UiObserverPidPath
    [pscustomobject][ordered]@{
        SupervisorVersion = $SupervisorVersion
        Computer = $Computer
        CentralRoot = $Config.CentralRoot
        UpdateRoot = $Config.UpdateRoot
        ReleaseVersion = $script:State.InstalledReleaseVersion
        ClientAlive = [bool]($null -ne $clientProcess)
        ClientPID = if ($null -ne $clientProcess) { $clientProcess.Id } else { '' }
        UiObserverAlive = [bool]($null -ne $uiObserverProcess)
        UiObserverPID = if ($null -ne $uiObserverProcess) { $uiObserverProcess.Id } else { '' }
        LastUpdateResult = $script:State.LastUpdateResult
        LastCommandResult = $script:State.LastCommandResult
    } | Format-List
}

if ($Mode -eq 'Status') {
    Show-Status
    exit 0
}

$mutex = New-Object Threading.Mutex($false, ('Local\InectraProductionSupervisor-' + $env:USERNAME))
if (-not $mutex.WaitOne(0, $false)) { exit 0 }
$PID | Set-Content -LiteralPath $SupervisorPidPath -Encoding ASCII

try {
    Write-SupervisorLog ('Supervisor started, version ' + $SupervisorVersion)
    while ($true) {
        try {
            Invoke-ReleaseUpdate $false
            if ($script:ExitRequested) { break }
            if ($script:InitialClientReconcile) {
                Restart-Client 'supervisor_start_reconcile'
                $script:InitialClientReconcile = $false
            }
            else {
                Ensure-ClientHealthy
            }
            Ensure-UiObserverHealthy
            Process-RemoteCommand

            $heartbeatDue = $true
            if ([string]$script:State.LastSupervisorHeartbeatIso) {
                try {
                    $heartbeatDue = ([DateTimeOffset]::Now - [DateTimeOffset]::Parse([string]$script:State.LastSupervisorHeartbeatIso)).TotalSeconds -ge [int]$Config.SupervisorHeartbeatSeconds
                }
                catch {}
            }
            if ($heartbeatDue) { Write-SupervisorHeartbeat }
            Save-JsonAtomic $script:State $StatePath
        }
        catch { Write-SupervisorLog ('Supervisor loop error: ' + $_.Exception.ToString()) }

        if ($Mode -eq 'Once' -or $script:ExitRequested) { break }
        Start-Sleep -Seconds ([int]$Config.SupervisorSeconds)
    }
}
finally {
    try {
        if (Test-Path -LiteralPath $SupervisorPidPath) {
            $recordedPid = [int](Get-Content -LiteralPath $SupervisorPidPath -Raw -Encoding ASCII)
            if ($recordedPid -eq $PID) { Remove-Item -LiteralPath $SupervisorPidPath -Force }
        }
    }
    catch {}
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
}
