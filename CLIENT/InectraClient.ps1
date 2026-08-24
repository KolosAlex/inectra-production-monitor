param(
    [ValidateSet('Run', 'Once', 'Status')]
    [string]$Mode = 'Run',
    [string]$ConfigPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ClientVersion = '2.1.2'
$InstallRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $InstallRoot 'client-config.json' }

function Get-DefaultCentralRoot {
    $share = ([string][char]0x0443) + ([string][char]0x043F)
    return '\\192.168.31.185\' + $share + '\_INECTRA_MONITOR'
}

$Config = [ordered]@{
    CentralRoot = Get-DefaultCentralRoot
    PollSeconds = 10
    TelemetrySeconds = 60
    HeartbeatSeconds = 30
    SyncSeconds = 60
    ControllerEvidenceMaxAgeSeconds = 120
}

if (Test-Path -LiteralPath $ConfigPath) {
    try {
        $storedConfig = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($property in $storedConfig.PSObject.Properties) {
            $Config[$property.Name] = $property.Value
        }
    }
    catch {}
}

$DataRoot = Join-Path $env:LOCALAPPDATA 'InectraProductionClient'
$EventsDir = Join-Path $DataRoot 'events'
$TelemetryDir = Join-Path $DataRoot 'telemetry'
$StatePath = Join-Path $DataRoot 'state.json'
$HeartbeatPath = Join-Path $DataRoot 'heartbeat.json'
$PidPath = Join-Path $DataRoot 'client.pid'
$InternalLogPath = Join-Path $DataRoot 'client.log'
$TaskListPath = Join-Path $env:LOCALAPPDATA 'Inectra CNC Visualizer\tasklist_unsaved.ini'
$ControllerLogPath = Join-Path $env:LOCALAPPDATA 'Inectra CNC Visualizer\Syslog\InectraCNC3.log'
$Computer = $env:COMPUTERNAME

New-Item -ItemType Directory -Path $EventsDir, $TelemetryDir -Force | Out-Null

function Write-InternalLog {
    param([string]$Message)
    try {
        ('{0} {1}' -f ([DateTimeOffset]::Now.ToString('o')), $Message) |
            Add-Content -LiteralPath $InternalLogPath -Encoding UTF8
    }
    catch {}
}

function Save-JsonAtomic {
    param([object]$Value, [string]$Path)
    $temporary = $Path + '.tmp'
    $Value | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temporary -Encoding UTF8
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}

function Repair-Mojibake {
    param([string]$Value)
    if (-not $Value) { return '' }
    if ($Value.IndexOf([char]0x0420) -lt 0 -and $Value.IndexOf([char]0x0421) -lt 0) {
        return $Value
    }
    try {
        $legacy = [Text.Encoding]::GetEncoding(1251)
        $candidate = [Text.Encoding]::UTF8.GetString($legacy.GetBytes($Value))
        if ($candidate.IndexOf([char]0xFFFD) -lt 0 -and $candidate -match '[\p{IsCyrillic}]') {
            return $candidate
        }
    }
    catch {}
    return $Value
}

function Get-IPv4 {
    try {
        $addresses = @(
            [Net.Dns]::GetHostAddresses([Net.Dns]::GetHostName()) |
                Where-Object { $_.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork } |
                ForEach-Object { $_.IPAddressToString }
        )
        $preferred = @($addresses | Where-Object { $_ -like '192.168.1.*' } | Select-Object -First 1)
        if ($preferred.Count -gt 0) { return $preferred[0] }
        if ($addresses.Count -gt 0) { return $addresses[0] }
    }
    catch {}
    return ''
}

$IPv4 = Get-IPv4

function Get-DefaultState {
    return [ordered]@{
        Initialized = $false
        ProcessRunning = $false
        ProgramSignature = ''
        ProgramSessionId = ''
        ProgramStartIso = ''
        MachineName = $Computer
        MachineFolder = ''
        Product = ''
        Program = ''
        Folder = ''
        FullPath = ''
        TaskTicks = 0
        CycleId = ''
        CycleStartIso = ''
        ControllerState = ''
        ControllerObservedIso = ''
        SpindleState = ''
        LogInitialized = $false
        LogOffset = 0
        LogCarry = ''
        LastTelemetryIso = ''
        LastHeartbeatIso = ''
        LastSyncIso = ''
    }
}

function Load-State {
    $result = Get-DefaultState
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $stored = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($property in $stored.PSObject.Properties) {
                $result[$property.Name] = $property.Value
            }
        }
        catch {
            Write-InternalLog ('State reset: ' + $_.Exception.Message)
        }
    }
    return $result
}

function Get-DurationSeconds {
    param([string]$StartIso, [DateTimeOffset]$EndTime = [DateTimeOffset]::Now)
    if (-not $StartIso) { return '' }
    try {
        return [math]::Max(0, [math]::Round(($EndTime - [DateTimeOffset]::Parse($StartIso)).TotalSeconds))
    }
    catch { return '' }
}

function Get-Operation {
    param([string]$Program, [string]$FullPath)
    $text = ($Program + ' ' + $FullPath)
    if ($text -match '(?i)D12') { return 'ROUGHING' }
    if ($text -match '(?i)Q10') { return 'PREFINISH' }
    if ($text -match '(?i)D6') { return 'FINISHING' }
    return 'UNCLASSIFIED'
}

function Get-InectraSnapshot {
    $process = Get-Process -Name 'InectraCNC' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $process) {
        return [pscustomobject][ordered]@{
            ProcessRunning = $false
            Title = ''
            MachineName = $Computer
            MachineFolder = ''
            Product = ''
            Program = ''
            Folder = ''
            FullPath = ''
            Signature = ''
            TaskTicks = 0
            CpuSeconds = 0
            WorkingSetMB = 0
        }
    }

    $title = ''
    $cpuSeconds = 0
    $workingSetMB = 0
    try { $title = [string]$process.MainWindowTitle } catch {}
    try { $cpuSeconds = [math]::Round($process.TotalProcessorTime.TotalSeconds, 3) } catch {}
    try { $workingSetMB = [math]::Round($process.WorkingSet64 / 1MB, 2) } catch {}
    $titleProgram = ($title -replace '\s+-\s+Inectra CNC Visualizer\s*$','').Trim()
    if ($titleProgram -eq 'Inectra CNC Visualizer') { $titleProgram = '' }

    $fullPath = ''
    $taskTicks = 0
    if (Test-Path -LiteralPath $TaskListPath) {
        try {
            $taskFile = Get-Item -LiteralPath $TaskListPath
            $taskTicks = $taskFile.LastWriteTimeUtc.Ticks
            $taskContent = [IO.File]::ReadAllText($TaskListPath, [Text.Encoding]::UTF8)
            $match = [regex]::Match($taskContent, '(?m)^gcodeFile=(.+?)\r?$')
            if ($match.Success) {
                $fullPath = Repair-Mojibake $match.Groups[1].Value.Trim()
            }
        }
        catch {}
    }

    # INECTRA may wrap gcodeFile in quotes or include characters rejected by
    # System.IO.Path. We only need its textual path segments, so avoid Path APIs.
    $normalizedPath = $fullPath.Replace('/','\').Trim().Trim('"')
    $segments = @($normalizedPath -split '\\' | Where-Object { $_ })
    $program = if ($segments.Count -gt 0) { [string]$segments[$segments.Count - 1] } else { $titleProgram }
    $folder = ''
    $machineName = $Computer
    $machineFolder = ''
    $product = ''

    if ($normalizedPath) {
        if ($segments.Count -gt 1) { $folder = [string]$segments[$segments.Count - 2] }
        for ($index = 0; $index -lt ($segments.Count - 1); $index++) {
            if ($segments[$index] -match '^\s*\d+\s+\S+\s+(.+?)\s*$') {
                $machineFolder = $segments[$index]
                $machineName = $matches[1].Trim()
                if (($index + 1) -lt ($segments.Count - 1)) {
                    $product = $segments[$index + 1]
                }
                break
            }
        }
    }

    $signature = if ($normalizedPath) { $normalizedPath.ToLowerInvariant() } else { $titleProgram.ToLowerInvariant() }
    return [pscustomobject][ordered]@{
        ProcessRunning = $true
        Title = $title
        MachineName = $machineName
        MachineFolder = $machineFolder
        Product = $product
        Program = $program
        Folder = $folder
        FullPath = $fullPath
        Signature = $signature
        TaskTicks = $taskTicks
        CpuSeconds = $cpuSeconds
        WorkingSetMB = $workingSetMB
    }
}

$State = Load-State
$script:SyncRequested = $false

function Get-EventContext {
    param([object]$Snapshot)
    if ($null -ne $Snapshot -and $Snapshot.ProcessRunning) {
        return [ordered]@{
            MachineName = $Snapshot.MachineName
            MachineFolder = $Snapshot.MachineFolder
            Product = $Snapshot.Product
            Program = $Snapshot.Program
            Folder = $Snapshot.Folder
            FullPath = $Snapshot.FullPath
            InectraRunning = $true
            WindowTitle = $Snapshot.Title
        }
    }
    return [ordered]@{
        MachineName = [string]$State.MachineName
        MachineFolder = [string]$State.MachineFolder
        Product = [string]$State.Product
        Program = [string]$State.Program
        Folder = [string]$State.Folder
        FullPath = [string]$State.FullPath
        InectraRunning = [bool]$State.ProcessRunning
        WindowTitle = ''
    }
}

function Add-ClientEvent {
    param(
        [string]$Event,
        [string]$Confidence,
        [string]$SignalSource,
        [string]$Reason,
        [object]$DurationSeconds = '',
        [object]$Snapshot = $null,
        [string]$EventTimeIso = ''
    )

    $now = [DateTimeOffset]::Now
    if ($EventTimeIso) {
        try { $now = [DateTimeOffset]::Parse($EventTimeIso) } catch {}
    }
    $context = Get-EventContext $Snapshot
    $row = [pscustomobject][ordered]@{
        TimestampIso = $now.ToString('o')
        EventId = [guid]::NewGuid().ToString('N')
        Computer = $Computer
        IPv4 = $IPv4
        MachineName = $context.MachineName
        MachineFolder = $context.MachineFolder
        Event = $Event
        ObservedState = [string]$State.ControllerState
        Confidence = $Confidence
        SignalSource = $SignalSource
        Product = $context.Product
        Program = $context.Program
        Operation = Get-Operation $context.Program $context.FullPath
        Folder = $context.Folder
        FullPath = $context.FullPath
        Reason = $Reason
        DurationSeconds = $DurationSeconds
        ProgramSessionId = [string]$State.ProgramSessionId
        CycleId = [string]$State.CycleId
        ControllerState = [string]$State.ControllerState
        SpindleState = [string]$State.SpindleState
        InectraRunning = [bool]$context.InectraRunning
        WindowTitle = $context.WindowTitle
        ClientVersion = $ClientVersion
    }

    $path = Join-Path $EventsDir ('events_{0}_{1}.csv' -f $Computer, $now.ToString('yyyy-MM-dd'))
    if (Test-Path -LiteralPath $path) {
        $row | Export-Csv -LiteralPath $path -Delimiter ';' -NoTypeInformation -Encoding UTF8 -Append
    }
    else {
        $row | Export-Csv -LiteralPath $path -Delimiter ';' -NoTypeInformation -Encoding UTF8
    }
    $script:SyncRequested = $true
}

function Read-NewControllerSignals {
    $signals = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $ControllerLogPath)) { return $signals }

    try {
        $file = Get-Item -LiteralPath $ControllerLogPath
        $snapshotLength = [int64]$file.Length
        if (-not [bool]$State.LogInitialized) {
            $State.LogOffset = $snapshotLength
            $State.LogCarry = ''
            $State.LogInitialized = $true
            return $signals
        }
        if ([int64]$State.LogOffset -gt $snapshotLength) {
            $State.LogOffset = 0
            $State.LogCarry = ''
        }
        $available = $snapshotLength - [int64]$State.LogOffset
        if ($available -le 0) { return $signals }

        # Read only the bytes that existed when this iteration started.  A live
        # controller log can grow continuously and must never keep the client in
        # an unbounded EndOfStream loop.
        $maximumChunk = 1MB
        $bytesToRead = [int][math]::Min($available, $maximumChunk)
        $buffer = New-Object byte[] $bytesToRead
        $totalRead = 0

        $stream = New-Object IO.FileStream(
            $ControllerLogPath,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            [IO.FileShare]::ReadWrite
        )
        try {
            [void]$stream.Seek([int64]$State.LogOffset, [IO.SeekOrigin]::Begin)
            while ($totalRead -lt $bytesToRead) {
                $read = $stream.Read($buffer, $totalRead, $bytesToRead - $totalRead)
                if ($read -le 0) { break }
                $totalRead += $read
            }
        }
        finally { $stream.Dispose() }

        if ($totalRead -le 0) { return $signals }
        $State.LogOffset = [int64]$State.LogOffset + $totalRead
        $text = [string]$State.LogCarry + [Text.Encoding]::UTF8.GetString($buffer, 0, $totalRead)
        $lines = @([regex]::Split($text, '\r?\n'))
        $lineLimit = $lines.Count
        if (-not $text.EndsWith("`n")) {
            $State.LogCarry = $lines[$lines.Count - 1]
            $lineLimit--
        }
        else {
            $State.LogCarry = ''
        }

        for ($lineIndex = 0; $lineIndex -lt $lineLimit; $lineIndex++) {
            $line = $lines[$lineIndex]
            $lineTime = [DateTimeOffset]::Now.ToString('o')
            $timeMatch = [regex]::Match($line, '\((\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)?)\)')
            if ($timeMatch.Success) {
                try { $lineTime = ([DateTimeOffset]::Parse($timeMatch.Groups[1].Value)).ToString('o') } catch {}
            }

            $statusMatch = [regex]::Match($line, '<(Run|Idle|Hold(?::\d+)?|Alarm|Jog|Home|Check|Door|Sleep)\|', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($statusMatch.Success) {
                $signals.Add([pscustomobject]@{ Kind='STATUS'; Value=$statusMatch.Groups[1].Value.ToUpperInvariant(); TimestampIso=$lineTime })
            }

            $modalMatch = [regex]::Match($line, '\[GC:[^\]]*\b(M3|M4|M5)\b', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($modalMatch.Success) {
                $signals.Add([pscustomobject]@{ Kind='SPINDLE'; Value=$modalMatch.Groups[1].Value.ToUpperInvariant(); TimestampIso=$lineTime })
            }
        }
    }
    catch {
        Write-InternalLog ('Controller log read failed: ' + $_.Exception.Message)
    }
    return $signals
}

function Close-ActiveCycle {
    param([string]$Event, [string]$Reason, [string]$EventTimeIso, [object]$Snapshot)
    if (-not [string]$State.CycleId) { return }
    $end = [DateTimeOffset]::Now
    try { $end = [DateTimeOffset]::Parse($EventTimeIso) } catch {}
    $duration = Get-DurationSeconds ([string]$State.CycleStartIso) $end
    Add-ClientEvent -Event $Event -Confidence 'OBSERVED_LOG' -SignalSource 'INECTRA_CONTROLLER_LOG' -Reason $Reason -DurationSeconds $duration -Snapshot $Snapshot -EventTimeIso $EventTimeIso
    $State.CycleId = ''
    $State.CycleStartIso = ''
}

function Handle-ControllerSignal {
    param([object]$Signal, [object]$Snapshot)
    if ($Signal.Kind -eq 'SPINDLE') {
        if ([string]$State.SpindleState -ne [string]$Signal.Value) {
            $State.SpindleState = $Signal.Value
            Add-ClientEvent -Event 'SPINDLE_STATE_OBSERVED' -Confidence 'OBSERVED_LOG' -SignalSource 'INECTRA_CONTROLLER_LOG' -Reason $Signal.Value -Snapshot $Snapshot -EventTimeIso $Signal.TimestampIso
        }
        return
    }

    $previous = [string]$State.ControllerState
    $current = [string]$Signal.Value
    $State.ControllerState = $current
    $State.ControllerObservedIso = $Signal.TimestampIso

    if ($current -eq 'RUN') {
        if (-not [string]$State.CycleId) {
            $State.CycleId = [guid]::NewGuid().ToString('N')
            $State.CycleStartIso = $Signal.TimestampIso
            Add-ClientEvent -Event 'CYCLE_STARTED' -Confidence 'OBSERVED_LOG' -SignalSource 'INECTRA_CONTROLLER_LOG' -Reason 'controller_run' -Snapshot $Snapshot -EventTimeIso $Signal.TimestampIso
        }
        elseif ($previous -like 'HOLD*') {
            Add-ClientEvent -Event 'CYCLE_RESUMED' -Confidence 'OBSERVED_LOG' -SignalSource 'INECTRA_CONTROLLER_LOG' -Reason 'controller_run_after_hold' -Snapshot $Snapshot -EventTimeIso $Signal.TimestampIso
        }
        return
    }

    if ($current -like 'HOLD*' -and [string]$State.CycleId) {
        Add-ClientEvent -Event 'CYCLE_PAUSED' -Confidence 'OBSERVED_LOG' -SignalSource 'INECTRA_CONTROLLER_LOG' -Reason $current -Snapshot $Snapshot -EventTimeIso $Signal.TimestampIso
        return
    }

    if ($current -eq 'IDLE') {
        Close-ActiveCycle -Event 'CYCLE_COMPLETED' -Reason 'controller_idle_after_run' -EventTimeIso $Signal.TimestampIso -Snapshot $Snapshot
        return
    }

    if ($current -eq 'ALARM') {
        Close-ActiveCycle -Event 'CYCLE_ABORTED' -Reason 'controller_alarm' -EventTimeIso $Signal.TimestampIso -Snapshot $Snapshot
    }
}

function Get-ObservedState {
    param([object]$Snapshot)
    if (-not $Snapshot.ProcessRunning) { return 'APP_OFF' }
    $fresh = $false
    if ([string]$State.ControllerObservedIso) {
        try {
            $age = ([DateTimeOffset]::Now - [DateTimeOffset]::Parse([string]$State.ControllerObservedIso)).TotalSeconds
            $fresh = $age -le [int]$Config.ControllerEvidenceMaxAgeSeconds
        }
        catch {}
    }
    if ($fresh -and [string]$State.ControllerState) { return [string]$State.ControllerState }
    if ($Snapshot.FullPath) { return 'PROGRAM_LOADED_UNKNOWN' }
    return 'READY'
}

function Write-Telemetry {
    param([object]$Snapshot)
    $now = [DateTimeOffset]::Now
    $controllerAge = ''
    if ([string]$State.ControllerObservedIso) {
        try { $controllerAge = [math]::Round(($now - [DateTimeOffset]::Parse([string]$State.ControllerObservedIso)).TotalSeconds) } catch {}
    }
    $logLength = 0
    try { $logLength = (Get-Item -LiteralPath $ControllerLogPath).Length } catch {}
    $row = [pscustomobject][ordered]@{
        TimestampIso = $now.ToString('o')
        Computer = $Computer
        IPv4 = $IPv4
        MachineName = $Snapshot.MachineName
        MachineFolder = $Snapshot.MachineFolder
        InectraRunning = [bool]$Snapshot.ProcessRunning
        ObservedState = Get-ObservedState $Snapshot
        ControllerState = [string]$State.ControllerState
        ControllerEvidenceAgeSeconds = $controllerAge
        SpindleState = [string]$State.SpindleState
        Product = $Snapshot.Product
        Program = $Snapshot.Program
        Operation = Get-Operation $Snapshot.Program $Snapshot.FullPath
        FullPath = $Snapshot.FullPath
        ProcessCpuSeconds = $Snapshot.CpuSeconds
        WorkingSetMB = $Snapshot.WorkingSetMB
        ControllerLogLength = $logLength
        ClientVersion = $ClientVersion
    }
    $path = Join-Path $TelemetryDir ('telemetry_{0}_{1}.csv' -f $Computer, $now.ToString('yyyy-MM-dd'))
    if (Test-Path -LiteralPath $path) {
        $row | Export-Csv -LiteralPath $path -Delimiter ';' -NoTypeInformation -Encoding UTF8 -Append
    }
    else {
        $row | Export-Csv -LiteralPath $path -Delimiter ';' -NoTypeInformation -Encoding UTF8
    }
}

function Write-Heartbeat {
    param([object]$Snapshot)
    $heartbeat = [ordered]@{
        TimestampIso = [DateTimeOffset]::Now.ToString('o')
        Computer = $Computer
        IPv4 = $IPv4
        MachineName = $Snapshot.MachineName
        MachineFolder = $Snapshot.MachineFolder
        InectraRunning = [bool]$Snapshot.ProcessRunning
        ObservedState = Get-ObservedState $Snapshot
        ControllerState = [string]$State.ControllerState
        ControllerObservedIso = [string]$State.ControllerObservedIso
        SpindleState = [string]$State.SpindleState
        Product = $Snapshot.Product
        Program = $Snapshot.Program
        FullPath = $Snapshot.FullPath
        ClientVersion = $ClientVersion
    }
    Save-JsonAtomic $heartbeat $HeartbeatPath
}

function Sync-FileAtomic {
    param([string]$LocalPath, [string]$RemotePath)
    $remoteLength = -1
    try { $remoteLength = (Get-Item -LiteralPath $RemotePath -ErrorAction Stop).Length } catch {}
    $localLength = (Get-Item -LiteralPath $LocalPath).Length
    if ($remoteLength -eq $localLength -and ([IO.Path]::GetFileName($LocalPath) -ne 'heartbeat.json')) { return }
    $temporary = $RemotePath + ('.{0}.tmp' -f $PID)
    Copy-Item -LiteralPath $LocalPath -Destination $temporary -Force -ErrorAction Stop
    Move-Item -LiteralPath $temporary -Destination $RemotePath -Force -ErrorAction Stop
}

function Sync-Buffer {
    try {
        $machineDir = Join-Path ([string]$Config.CentralRoot) $Computer
        New-Item -ItemType Directory -Path $machineDir -Force -ErrorAction Stop | Out-Null
        foreach ($file in @(Get-ChildItem -LiteralPath $EventsDir, $TelemetryDir -File -Filter '*.csv' -ErrorAction SilentlyContinue)) {
            Sync-FileAtomic $file.FullName (Join-Path $machineDir $file.Name)
        }
        if (Test-Path -LiteralPath $HeartbeatPath) {
            Sync-FileAtomic $HeartbeatPath (Join-Path $machineDir 'heartbeat.json')
        }
        Save-JsonAtomic $State $StatePath
        Sync-FileAtomic $StatePath (Join-Path $machineDir 'state.json')
        $State.LastSyncIso = [DateTimeOffset]::Now.ToString('o')
        $script:SyncRequested = $false
    }
    catch {
        Write-InternalLog ('Sync failed: ' + $_.Exception.Message)
    }
}

function Close-Program {
    param([string]$Reason, [object]$Snapshot)
    if (-not [string]$State.ProgramSignature) { return }
    if ([string]$State.CycleId) {
        Close-ActiveCycle -Event 'CYCLE_INTERRUPTED' -Reason $Reason -EventTimeIso ([DateTimeOffset]::Now.ToString('o')) -Snapshot $Snapshot
    }
    $duration = Get-DurationSeconds ([string]$State.ProgramStartIso)
    Add-ClientEvent -Event 'PROGRAM_CLOSED' -Confidence 'ESTIMATED' -SignalSource 'TASKLIST_FILE' -Reason $Reason -DurationSeconds $duration -Snapshot $null
}

function Open-Program {
    param([object]$Snapshot, [string]$Reason)
    $State.ProgramSignature = $Snapshot.Signature
    $State.ProgramSessionId = [guid]::NewGuid().ToString('N')
    $State.ProgramStartIso = [DateTimeOffset]::Now.ToString('o')
    $State.MachineName = $Snapshot.MachineName
    $State.MachineFolder = $Snapshot.MachineFolder
    $State.Product = $Snapshot.Product
    $State.Program = $Snapshot.Program
    $State.Folder = $Snapshot.Folder
    $State.FullPath = $Snapshot.FullPath
    $State.TaskTicks = $Snapshot.TaskTicks
    Add-ClientEvent -Event 'PROGRAM_LOADED' -Confidence 'OBSERVED' -SignalSource 'TASKLIST_FILE' -Reason $Reason -Snapshot $Snapshot
}

function Process-Snapshot {
    param([object]$Snapshot)
    if ($Snapshot.ProcessRunning -and -not [bool]$State.ProcessRunning) {
        $State.ProcessRunning = $true
        Add-ClientEvent -Event 'VISUALIZER_STARTED' -Confidence 'OBSERVED' -SignalSource 'WINDOWS_PROCESS' -Reason 'process_detected' -Snapshot $Snapshot
    }

    if (-not $Snapshot.ProcessRunning -and [bool]$State.ProcessRunning) {
        Close-Program -Reason 'visualizer_stopped' -Snapshot $null
        Add-ClientEvent -Event 'VISUALIZER_STOPPED' -Confidence 'OBSERVED' -SignalSource 'WINDOWS_PROCESS' -Reason 'process_missing' -Snapshot $null
        $State.ProcessRunning = $false
        $State.ProgramSignature = ''
        $State.ProgramSessionId = ''
        $State.ProgramStartIso = ''
        $State.Program = ''
        $State.Product = ''
        $State.Folder = ''
        $State.FullPath = ''
        $State.TaskTicks = 0
        return
    }

    if (-not $Snapshot.ProcessRunning) { return }
    $changed = [string]$Snapshot.Signature -ne [string]$State.ProgramSignature
    $reopened = (
        [string]$Snapshot.Signature -and
        [string]$Snapshot.Signature -eq [string]$State.ProgramSignature -and
        [int64]$State.TaskTicks -gt 0 -and
        [int64]$Snapshot.TaskTicks -ne [int64]$State.TaskTicks
    )
    if ($changed -or $reopened) {
        if ([string]$State.ProgramSignature) {
            $closeReason = if ($reopened) { 'same_program_reopened' } else { 'next_program' }
            Close-Program -Reason $closeReason -Snapshot $null
        }
        if ([string]$Snapshot.Signature) {
            $openReason = if ($reopened) { 'tasklist_updated' } elseif (-not [bool]$State.Initialized) { 'collector_started' } else { 'path_changed' }
            Open-Program -Snapshot $Snapshot -Reason $openReason
        }
        else {
            $State.ProgramSignature = ''
            $State.ProgramSessionId = ''
            $State.ProgramStartIso = ''
        }
    }
    elseif ([int64]$Snapshot.TaskTicks -ne [int64]$State.TaskTicks) {
        $State.TaskTicks = $Snapshot.TaskTicks
    }
}

function Show-Status {
    $snapshot = Get-InectraSnapshot
    [pscustomobject][ordered]@{
        ClientVersion = $ClientVersion
        Computer = $Computer
        IPv4 = $IPv4
        CentralRoot = $Config.CentralRoot
        InectraRunning = $snapshot.ProcessRunning
        MachineName = $snapshot.MachineName
        Product = $snapshot.Product
        Program = $snapshot.Program
        ControllerState = $State.ControllerState
        ControllerObservedIso = $State.ControllerObservedIso
        LocalData = $DataRoot
    } | Format-List
}

if ($Mode -eq 'Status') {
    Show-Status
    exit 0
}

$mutex = $null
if ($Mode -eq 'Run') {
    $mutex = New-Object Threading.Mutex($false, ('Local\InectraProductionClient-' + $env:USERNAME))
    if (-not $mutex.WaitOne(0, $false)) { exit 0 }
    $PID | Set-Content -LiteralPath $PidPath -Encoding ASCII
}

try {
    Add-ClientEvent -Event 'COLLECTOR_STARTED' -Confidence 'OBSERVED' -SignalSource 'CLIENT' -Reason $ClientVersion -Snapshot $null
    while ($true) {
        try {
            $snapshot = Get-InectraSnapshot
            Process-Snapshot $snapshot
            foreach ($signal in @(Read-NewControllerSignals)) {
                Handle-ControllerSignal $signal $snapshot
            }

            $now = [DateTimeOffset]::Now
            $telemetryDue = $true
            if ([string]$State.LastTelemetryIso) {
                try { $telemetryDue = ($now - [DateTimeOffset]::Parse([string]$State.LastTelemetryIso)).TotalSeconds -ge [int]$Config.TelemetrySeconds } catch {}
            }
            if ($telemetryDue) {
                Write-Telemetry $snapshot
                $State.LastTelemetryIso = $now.ToString('o')
                $script:SyncRequested = $true
            }

            $heartbeatDue = $true
            if ([string]$State.LastHeartbeatIso) {
                try { $heartbeatDue = ($now - [DateTimeOffset]::Parse([string]$State.LastHeartbeatIso)).TotalSeconds -ge [int]$Config.HeartbeatSeconds } catch {}
            }
            if ($heartbeatDue) {
                Write-Heartbeat $snapshot
                $State.LastHeartbeatIso = $now.ToString('o')
                $script:SyncRequested = $true
            }

            $syncDue = $true
            if ([string]$State.LastSyncIso) {
                try { $syncDue = ($now - [DateTimeOffset]::Parse([string]$State.LastSyncIso)).TotalSeconds -ge [int]$Config.SyncSeconds } catch {}
            }

            $State.Initialized = $true
            Save-JsonAtomic $State $StatePath
            if ($script:SyncRequested -or $syncDue) { Sync-Buffer }
        }
        catch {
            Write-InternalLog ('Loop error: ' + $_.Exception.ToString())
            if ($Mode -eq 'Once') { throw }
        }

        if ($Mode -eq 'Once') { break }
        Start-Sleep -Seconds ([int]$Config.PollSeconds)
    }
}
finally {
    try { Save-JsonAtomic $State $StatePath } catch {}
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
}
