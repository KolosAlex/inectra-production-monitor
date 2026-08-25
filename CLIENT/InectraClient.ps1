param(
    [ValidateSet('Run', 'Once', 'Status', 'UiObserve')]
    [string]$Mode = 'Run',
    [string]$ConfigPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ClientVersion = '2.2.1'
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
    UiTelemetrySeconds = 10
    UiSyncSeconds = 30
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
$UiObserverPidPath = Join-Path $DataRoot 'ui-observer.pid'
$UiHeartbeatPath = Join-Path $DataRoot 'ui-heartbeat.json'
$InternalLogPath = Join-Path $DataRoot 'client.log'
$TaskListPath = Join-Path $env:LOCALAPPDATA 'Inectra CNC Visualizer\tasklist_unsaved.ini'
$ControllerLogPath = Join-Path $env:LOCALAPPDATA 'Inectra CNC Visualizer\Syslog\InectraCNC3.log'
$Computer = $env:COMPUTERNAME

function Get-FixedMachineIdentity {
    switch ($Computer.ToUpperInvariant()) {
        'DESKTOP-H0S7871' { return [pscustomobject]@{ Name='ТИТАН'; Folder='1 СТАНОК ТИТАН' } }
        'DESKTOP-RV5VSN8' { return [pscustomobject]@{ Name='ДРАКОН'; Folder='2 СТАНОК ДРАКОН' } }
        'DESKTOP-H79J8CU' { return [pscustomobject]@{ Name='ХИМЕРА'; Folder='3 СТАНОК ХИМЕРА' } }
        'DESKTOP-V0OIELV' { return [pscustomobject]@{ Name='ОРЕЛ'; Folder='4 СТАНОК ОРЕЛ' } }
        'DESKTOP-LJR4B9J' { return [pscustomobject]@{ Name='ПЕГАС'; Folder='5 СТАНОК ПЕГАС' } }
        default { return $null }
    }
}

New-Item -ItemType Directory -Path $EventsDir, $TelemetryDir -Force | Out-Null

function Write-InternalLog {
    param([string]$Message)
    try {
        ('{0} {1}' -f ([DateTimeOffset]::Now.ToString('o')), $Message) |
            Add-Content -LiteralPath $InternalLogPath -Encoding UTF8
    }
    catch {}
}

try {
    Add-Type -AssemblyName System.Drawing
    if (-not ([System.Management.Automation.PSTypeName]'InectraMonitor.UiNative').Type) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace InectraMonitor {
    [StructLayout(LayoutKind.Sequential)]
    public struct UiRect {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public static class UiNative {
        [DllImport("user32.dll")]
        public static extern bool GetWindowRect(IntPtr hWnd, out UiRect rect);

        [DllImport("user32.dll")]
        public static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdcBlt, uint flags);

        [DllImport("user32.dll")]
        public static extern bool SetProcessDPIAware();
    }
}
'@
    }
    [void][InectraMonitor.UiNative]::SetProcessDPIAware()
}
catch {
    Write-InternalLog ('UI state detector initialization failed: ' + $_.Exception.Message)
}

function Measure-InectraUiButton {
    param([System.Drawing.Bitmap]$Bitmap)

    $unknown = [pscustomobject][ordered]@{ State='UNKNOWN'; Confidence=0.0; MatchingRows=0 }
    if ($null -eq $Bitmap -or $Bitmap.Width -lt 800 -or $Bitmap.Height -lt 500) { return $unknown }

    # The status button is anchored in the upper-right status panel. Search a
    # deliberately wider band so title-bar/DPI differences do not shift it out.
    $x0 = [int]($Bitmap.Width * 0.82)
    $x1 = [int]($Bitmap.Width * 0.94)
    $y0 = [int]($Bitmap.Height * 0.20)
    $y1 = [int]($Bitmap.Height * 0.34)
    $columns = 0
    for ($x = $x0; $x -le $x1; $x += 2) { $columns++ }
    if ($columns -lt 20) { return $unknown }

    $rowThreshold = [int][math]::Ceiling($columns * 0.45)
    $hits = @{ RUN=0; HOLD=0; IDLE=0; ALARM=0 }
    $maximum = @{ RUN=0; HOLD=0; IDLE=0; ALARM=0 }

    for ($y = $y0; $y -le $y1; $y += 2) {
        $counts = @{ RUN=0; HOLD=0; IDLE=0; ALARM=0 }
        for ($x = $x0; $x -le $x1; $x += 2) {
            $color = $Bitmap.GetPixel($x, $y)
            $red = [int]$color.R
            $green = [int]$color.G
            $blue = [int]$color.B

            if ($green -ge 140 -and $green -ge ($red * 1.35) -and $green -ge ($blue * 1.35)) {
                $counts.RUN++
            }
            if ($red -ge 140 -and $green -ge 100 -and $blue -lt 130 -and [math]::Abs($red - $green) -le 130) {
                $counts.HOLD++
            }
            if ($red -ge 140 -and $red -ge ($green * 1.35) -and $red -ge ($blue * 1.35)) {
                $counts.ALARM++
            }
            $brightest = [math]::Max($red, [math]::Max($green, $blue))
            $darkest = [math]::Min($red, [math]::Min($green, $blue))
            if ($red -ge 170 -and $green -ge 170 -and $blue -ge 170 -and ($brightest - $darkest) -le 55) {
                $counts.IDLE++
            }
        }

        foreach ($name in @('RUN','HOLD','IDLE','ALARM')) {
            if ($counts[$name] -gt $maximum[$name]) { $maximum[$name] = $counts[$name] }
            if ($counts[$name] -ge $rowThreshold) { $hits[$name]++ }
        }
    }

    $candidate = $hits.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1
    if ($null -eq $candidate -or [int]$candidate.Value -lt 4) { return $unknown }
    $state = [string]$candidate.Name
    if ([int]$maximum[$state] -lt [int][math]::Ceiling($columns * 0.55)) { return $unknown }

    return [pscustomobject][ordered]@{
        State = $state
        Confidence = [math]::Round(([double]$maximum[$state] / $columns), 3)
        MatchingRows = [int]$candidate.Value
    }
}

function Get-InectraUiState {
    param([System.Diagnostics.Process]$Process)

    $result = [ordered]@{ State='UNKNOWN'; Source='INECTRA_UI_BUTTON'; Confidence=0.0; MatchingRows=0 }
    if ($null -eq $Process -or -not ([System.Management.Automation.PSTypeName]'InectraMonitor.UiNative').Type) {
        return [pscustomobject]$result
    }

    try {
        [IntPtr]$handle = $Process.MainWindowHandle
        if ($handle -eq [IntPtr]::Zero) { return [pscustomobject]$result }
        $rect = New-Object InectraMonitor.UiRect
        if (-not [InectraMonitor.UiNative]::GetWindowRect($handle, [ref]$rect)) { return [pscustomobject]$result }
        $width = $rect.Right - $rect.Left
        $height = $rect.Bottom - $rect.Top
        if ($width -lt 800 -or $height -lt 500) { return [pscustomobject]$result }

        $bitmap = New-Object System.Drawing.Bitmap($width, $height, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        $printed = $false
        $hdc = [IntPtr]::Zero
        try {
            $hdc = $graphics.GetHdc()
            $printed = [InectraMonitor.UiNative]::PrintWindow($handle, $hdc, 2)
        }
        finally {
            if ($hdc -ne [IntPtr]::Zero) { $graphics.ReleaseHdc($hdc) }
            $graphics.Dispose()
        }

        try {
            if ($printed) {
                $measured = Measure-InectraUiButton $bitmap
                if ($measured.State -ne 'UNKNOWN') {
                    $result.State = $measured.State
                    $result.Source = 'INECTRA_UI_BUTTON_PRINTWINDOW'
                    $result.Confidence = $measured.Confidence
                    $result.MatchingRows = $measured.MatchingRows
                    return [pscustomobject]$result
                }
            }
        }
        finally { $bitmap.Dispose() }

        # Screen capture is a safe fallback only while INECTRA is foreground;
        # otherwise an overlapping window could be mistaken for the button.
        if (-not [InectraMonitor.UiNative]::IsIconic($handle) -and [InectraMonitor.UiNative]::GetForegroundWindow() -eq $handle) {
            $screenBitmap = New-Object System.Drawing.Bitmap($width, $height, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
            $screenGraphics = [Drawing.Graphics]::FromImage($screenBitmap)
            try {
                $screenGraphics.CopyFromScreen($rect.Left, $rect.Top, 0, 0, $screenBitmap.Size, [Drawing.CopyPixelOperation]::SourceCopy)
                $measured = Measure-InectraUiButton $screenBitmap
                if ($measured.State -ne 'UNKNOWN') {
                    $result.State = $measured.State
                    $result.Source = 'INECTRA_UI_BUTTON_SCREEN'
                    $result.Confidence = $measured.Confidence
                    $result.MatchingRows = $measured.MatchingRows
                }
            }
            finally {
                $screenGraphics.Dispose()
                $screenBitmap.Dispose()
            }
        }
    }
    catch {
        Write-InternalLog ('UI state detection failed: ' + $_.Exception.Message)
    }
    return [pscustomobject]$result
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
        ObservedStateSource = ''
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
            UiState = 'UNKNOWN'
            UiStateSource = ''
            UiStateConfidence = 0.0
            UiStateMatchingRows = 0
        }
    }

    $title = ''
    $cpuSeconds = 0
    $workingSetMB = 0
    try { $title = [string]$process.MainWindowTitle } catch {}
    try { $cpuSeconds = [math]::Round($process.TotalProcessorTime.TotalSeconds, 3) } catch {}
    try { $workingSetMB = [math]::Round($process.WorkingSet64 / 1MB, 2) } catch {}
    $uiState = Get-InectraUiState $process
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

    # The program path is not a reliable machine identity: operators may load
    # a program from another station's folder. Keep the product/program path,
    # but bind accounting and monitoring to the physical CNC computer.
    $fixedIdentity = Get-FixedMachineIdentity
    if ($null -ne $fixedIdentity) {
        $machineName = [string]$fixedIdentity.Name
        $machineFolder = [string]$fixedIdentity.Folder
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
        UiState = [string]$uiState.State
        UiStateSource = [string]$uiState.Source
        UiStateConfidence = [double]$uiState.Confidence
        UiStateMatchingRows = [int]$uiState.MatchingRows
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
    param(
        [string]$Event,
        [string]$Reason,
        [string]$EventTimeIso,
        [object]$Snapshot,
        [string]$SignalSource = 'INECTRA_CONTROLLER_LOG',
        [string]$Confidence = 'OBSERVED_LOG'
    )
    if (-not [string]$State.CycleId) { return }
    $end = [DateTimeOffset]::Now
    try { $end = [DateTimeOffset]::Parse($EventTimeIso) } catch {}
    $duration = Get-DurationSeconds ([string]$State.CycleStartIso) $end
    Add-ClientEvent -Event $Event -Confidence $Confidence -SignalSource $SignalSource -Reason $Reason -DurationSeconds $duration -Snapshot $Snapshot -EventTimeIso $EventTimeIso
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

    $signalSource = 'INECTRA_CONTROLLER_LOG'
    if ($null -ne $Signal.PSObject.Properties['Source'] -and [string]$Signal.Source) {
        $signalSource = [string]$Signal.Source
    }
    $confidence = if ($signalSource -like 'INECTRA_UI_BUTTON*') { 'OBSERVED_UI' } else { 'OBSERVED_LOG' }
    $reasonPrefix = if ($signalSource -like 'INECTRA_UI_BUTTON*') { 'ui_button' } else { 'controller' }
    $previous = [string]$State.ControllerState
    $current = ([string]$Signal.Value).ToUpperInvariant()
    $State.ControllerState = $current
    $State.ControllerObservedIso = $Signal.TimestampIso
    $State.ObservedStateSource = $signalSource

    if ($current -eq 'RUN') {
        if (-not [string]$State.CycleId) {
            $State.CycleId = [guid]::NewGuid().ToString('N')
            $State.CycleStartIso = $Signal.TimestampIso
            Add-ClientEvent -Event 'CYCLE_STARTED' -Confidence $confidence -SignalSource $signalSource -Reason ($reasonPrefix + '_run') -Snapshot $Snapshot -EventTimeIso $Signal.TimestampIso
        }
        elseif ($previous -like 'HOLD*') {
            Add-ClientEvent -Event 'CYCLE_RESUMED' -Confidence $confidence -SignalSource $signalSource -Reason ($reasonPrefix + '_run_after_hold') -Snapshot $Snapshot -EventTimeIso $Signal.TimestampIso
        }
        return
    }

    if ($current -like 'HOLD*' -and [string]$State.CycleId) {
        if ($previous -notlike 'HOLD*') {
            Add-ClientEvent -Event 'CYCLE_PAUSED' -Confidence $confidence -SignalSource $signalSource -Reason ($reasonPrefix + '_' + $current.ToLowerInvariant()) -Snapshot $Snapshot -EventTimeIso $Signal.TimestampIso
        }
        return
    }

    if ($current -eq 'IDLE') {
        Close-ActiveCycle -Event 'CYCLE_COMPLETED' -Reason ($reasonPrefix + '_idle_after_run') -EventTimeIso $Signal.TimestampIso -Snapshot $Snapshot -SignalSource $signalSource -Confidence $confidence
        return
    }

    if ($current -eq 'ALARM') {
        Close-ActiveCycle -Event 'CYCLE_ABORTED' -Reason ($reasonPrefix + '_alarm') -EventTimeIso $Signal.TimestampIso -Snapshot $Snapshot -SignalSource $signalSource -Confidence $confidence
    }
}

function Get-ObservedState {
    param([object]$Snapshot)
    if (-not $Snapshot.ProcessRunning) { return 'APP_OFF' }
    if ([string]$Snapshot.UiState -in @('RUN','HOLD','IDLE','ALARM')) { return [string]$Snapshot.UiState }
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
        ObservedStateSource = [string]$State.ObservedStateSource
        UiState = [string]$Snapshot.UiState
        UiStateSource = [string]$Snapshot.UiStateSource
        UiStateConfidence = [double]$Snapshot.UiStateConfidence
        UiStateMatchingRows = [int]$Snapshot.UiStateMatchingRows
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
        ObservedState = Get-ObservedState $snapshot
        ObservedStateSource = $State.ObservedStateSource
        UiState = $snapshot.UiState
        UiStateSource = $snapshot.UiStateSource
        UiStateConfidence = $snapshot.UiStateConfidence
        LocalData = $DataRoot
    } | Format-List
}

function Sync-UiObserverFile {
    param([string]$LocalPath, [string]$RemotePath)
    if (-not (Test-Path -LiteralPath $LocalPath)) { return }
    $temporary = $RemotePath + ('.ui.{0}.tmp' -f $PID)
    Copy-Item -LiteralPath $LocalPath -Destination $temporary -Force -ErrorAction Stop
    Move-Item -LiteralPath $temporary -Destination $RemotePath -Force -ErrorAction Stop
}

function Invoke-UiObserver {
    $mutex = New-Object Threading.Mutex($false, ('Local\InectraProductionUiObserver-' + $env:USERNAME))
    if (-not $mutex.WaitOne(0, $false)) { return }
    $PID | Set-Content -LiteralPath $UiObserverPidPath -Encoding ASCII
    $lastTelemetry = [DateTimeOffset]::MinValue
    $lastSync = [DateTimeOffset]::MinValue
    try {
        while ($true) {
            try {
                $snapshot = Get-InectraSnapshot
                $now = [DateTimeOffset]::Now
                $observedState = if (-not $snapshot.ProcessRunning) { 'APP_OFF' } else { [string]$snapshot.UiState }
                $heartbeat = [ordered]@{
                    TimestampIso = $now.ToString('o')
                    Computer = $Computer
                    IPv4 = $IPv4
                    MachineName = $snapshot.MachineName
                    MachineFolder = $snapshot.MachineFolder
                    InectraRunning = [bool]$snapshot.ProcessRunning
                    ObservedState = $observedState
                    ObservedStateSource = [string]$snapshot.UiStateSource
                    UiState = [string]$snapshot.UiState
                    UiStateSource = [string]$snapshot.UiStateSource
                    UiStateConfidence = [double]$snapshot.UiStateConfidence
                    UiStateMatchingRows = [int]$snapshot.UiStateMatchingRows
                    Product = $snapshot.Product
                    Program = $snapshot.Program
                    FullPath = $snapshot.FullPath
                    ClientVersion = $ClientVersion
                }
                Save-JsonAtomic $heartbeat $UiHeartbeatPath

                $telemetryDue = ($now - $lastTelemetry).TotalSeconds -ge [int]$Config.UiTelemetrySeconds
                $uiStateKnown = [string]$snapshot.UiState -in @('RUN','HOLD','IDLE','ALARM')
                if ($telemetryDue -and ($uiStateKnown -or -not $snapshot.ProcessRunning)) {
                    $row = [pscustomobject][ordered]@{
                        TimestampIso = $now.ToString('o')
                        Computer = $Computer
                        IPv4 = $IPv4
                        MachineName = $snapshot.MachineName
                        MachineFolder = $snapshot.MachineFolder
                        InectraRunning = [bool]$snapshot.ProcessRunning
                        ObservedState = $observedState
                        ControllerState = $observedState
                        ControllerEvidenceAgeSeconds = 0
                        SpindleState = ''
                        Product = $snapshot.Product
                        Program = $snapshot.Program
                        Operation = Get-Operation $snapshot.Program $snapshot.FullPath
                        FullPath = $snapshot.FullPath
                        ProcessCpuSeconds = $snapshot.CpuSeconds
                        WorkingSetMB = $snapshot.WorkingSetMB
                        ControllerLogLength = 0
                        ClientVersion = $ClientVersion
                    }
                    $telemetryPath = Join-Path $TelemetryDir ('ui_telemetry_{0}_{1}.csv' -f $Computer, $now.ToString('yyyy-MM-dd'))
                    if (Test-Path -LiteralPath $telemetryPath) {
                        $row | Export-Csv -LiteralPath $telemetryPath -Delimiter ';' -NoTypeInformation -Encoding UTF8 -Append
                    }
                    else {
                        $row | Export-Csv -LiteralPath $telemetryPath -Delimiter ';' -NoTypeInformation -Encoding UTF8
                    }
                    $lastTelemetry = $now
                }

                if (($now - $lastSync).TotalSeconds -ge [int]$Config.UiSyncSeconds) {
                    $machineDir = Join-Path ([string]$Config.CentralRoot) $Computer
                    New-Item -ItemType Directory -Path $machineDir -Force -ErrorAction Stop | Out-Null
                    Sync-UiObserverFile $UiHeartbeatPath (Join-Path $machineDir 'ui-heartbeat.json')
                    foreach ($file in @(Get-ChildItem -LiteralPath $TelemetryDir -File -Filter 'ui_telemetry_*.csv' -ErrorAction SilentlyContinue)) {
                        Sync-UiObserverFile $file.FullName (Join-Path $machineDir $file.Name)
                    }
                    $lastSync = $now
                }
            }
            catch { Write-InternalLog ('UI observer loop error: ' + $_.Exception.ToString()) }
            Start-Sleep -Seconds ([int]$Config.PollSeconds)
        }
    }
    finally {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
}

if ($Mode -eq 'UiObserve') {
    Invoke-UiObserver
    exit 0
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
            if ([string]$snapshot.UiState -in @('RUN','HOLD','IDLE','ALARM')) {
                Handle-ControllerSignal ([pscustomobject]@{
                    Kind = 'STATE'
                    Value = [string]$snapshot.UiState
                    TimestampIso = [DateTimeOffset]::Now.ToString('o')
                    Source = [string]$snapshot.UiStateSource
                }) $snapshot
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
