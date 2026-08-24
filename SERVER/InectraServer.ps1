param(
    [ValidateSet('Run', 'Once')]
    [string]$Mode = 'Run',
    [string]$ConfigPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ServerVersion = '2.0.0'
$InstallRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $InstallRoot 'server-config.json' }

function Get-ShareName {
    return ([string][char]0x0443) + ([string][char]0x043F)
}

$shareName = Get-ShareName
$Config = [ordered]@{
    InputRoot = '\\192.168.31.185\' + $shareName + '\_INECTRA_MONITOR'
    OutputRoot = '\\192.168.31.185\' + $shareName + '\_INECTRA_ANALYTICS'
    ProgramShareRoot = '\\192.168.31.185\' + $shareName
    ScanSeconds = 60
    LookbackDays = 400
    MaxGcodeAnalysisBytes = 26214400
    MachineConfigPath = Join-Path $InstallRoot 'config\machines.csv'
    ProductConfigPath = Join-Path $InstallRoot 'config\products.csv'
    OperationConfigPath = Join-Path $InstallRoot 'config\operations.csv'
}

if (Test-Path -LiteralPath $ConfigPath) {
    $storedConfig = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($property in $storedConfig.PSObject.Properties) {
        $Config[$property.Name] = $property.Value
    }
}

$OutputRoot = [string]$Config.OutputRoot
$ReportsRoot = Join-Path $OutputRoot 'reports'
$DailyRoot = Join-Path $ReportsRoot 'daily'
$CacheRoot = Join-Path $OutputRoot 'cache\gcode'
$PidPath = Join-Path $InstallRoot 'server.pid'
$LogPath = Join-Path $InstallRoot 'server.log'

New-Item -ItemType Directory -Path $OutputRoot, $ReportsRoot, $DailyRoot, $CacheRoot -Force | Out-Null

function Write-ServerLog {
    param([string]$Message)
    try {
        ('{0} {1}' -f ([DateTimeOffset]::Now.ToString('o')), $Message) |
            Add-Content -LiteralPath $LogPath -Encoding UTF8
    }
    catch {}
}

function Repair-Mojibake {
    param([string]$Value)
    if (-not $Value) { return '' }
    if ($Value.IndexOf([char]0x0420) -lt 0 -and $Value.IndexOf([char]0x0421) -lt 0) { return $Value }
    try {
        $legacy = [Text.Encoding]::GetEncoding(1251)
        $candidate = [Text.Encoding]::UTF8.GetString($legacy.GetBytes($Value))
        if ($candidate.IndexOf([char]0xFFFD) -lt 0 -and $candidate -match '[\p{IsCyrillic}]') { return $candidate }
    }
    catch {}
    return $Value
}

function Get-PropertyValue {
    param([object]$Object, [string]$Name, [object]$Default = '')
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Convert-ToDouble {
    param([object]$Value)
    if ($null -eq $Value -or [string]$Value -eq '') { return 0.0 }
    $text = ([string]$Value).Trim().Replace(',', '.')
    $number = 0.0
    if ([double]::TryParse($text, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
        return $number
    }
    return 0.0
}

function Read-Rules {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    return @(Import-Csv -LiteralPath $Path -Delimiter ';' -Encoding UTF8)
}

function Get-MachineRule {
    param([string]$MachineName, [string]$MachineFolder, [string]$Computer)
    $text = Repair-Mojibake (($MachineName + ' ' + $MachineFolder + ' ' + $Computer).Trim())
    foreach ($rule in $script:MachineRules) {
        try { if ($text -match $rule.Pattern) { return $rule } } catch {}
    }
    return [pscustomobject]@{
        Pattern = ''
        MachineName = $(if ($MachineName) { Repair-Mojibake $MachineName } else { $Computer })
        Spindles = 1
        ShiftStart = '00:00'
        ShiftEnd = '24:00'
        WorkDays = '1,2,3,4,5,6,7'
    }
}

function Get-ProductRule {
    param([string]$Product, [string]$FullPath)
    $text = Repair-Mojibake (($Product + ' ' + $FullPath).Trim())
    foreach ($rule in $script:ProductRules) {
        try { if ($text -match $rule.Pattern) { return $rule } } catch {}
    }
    return $null
}

function Get-OperationName {
    param([string]$Program, [string]$FullPath, [string]$Existing)
    $text = Repair-Mojibake (($Program + ' ' + $FullPath).Trim())
    foreach ($rule in $script:OperationRules) {
        try { if ($text -match $rule.Pattern) { return [string]$rule.Operation } } catch {}
    }
    if ($Existing) { return $Existing }
    return 'ADDITIONAL'
}

function Get-PathKey {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Resolve-ProgramPath {
    param([string]$OriginalPath)
    if (-not $OriginalPath) { return '' }
    $normalized = (Repair-Mojibake $OriginalPath).Replace('/', '\')
    if (Test-Path -LiteralPath $normalized) { return $normalized }
    $needle = '\' + (Get-ShareName) + '\'
    $index = $normalized.ToLowerInvariant().IndexOf($needle.ToLowerInvariant())
    if ($index -ge 0) {
        $relative = $normalized.Substring($index + $needle.Length)
        $candidate = Join-Path ([string]$Config.ProgramShareRoot) $relative
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return ''
}

function Read-GcodeHeader {
    param([string]$Path)
    $width = 0.0
    $length = 0.0
    $height = 0.0
    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::GetEncoding(1251), $true)
        try {
            for ($index = 0; $index -lt 40 -and -not $reader.EndOfStream; $index++) {
                $line = $reader.ReadLine()
                $match = [regex]::Match($line, '\(Material Size\)\s*\(X=([\d.]+),\s*Y=([\d.]+),\s*Z=([\d.]+)\)', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if ($match.Success) {
                    $width = Convert-ToDouble $match.Groups[1].Value
                    $length = Convert-ToDouble $match.Groups[2].Value
                    $height = Convert-ToDouble $match.Groups[3].Value
                    break
                }
            }
        }
        finally { $reader.Dispose() }
    }
    finally { $stream.Dispose() }
    return @($width, $length, $height)
}

function Analyze-Gcode {
    param([string]$OriginalPath)
    $resolved = Resolve-ProgramPath $OriginalPath
    if (-not $resolved) { return $null }
    $file = Get-Item -LiteralPath $resolved
    $identity = $resolved.ToLowerInvariant() + '|' + $file.Length + '|' + $file.LastWriteTimeUtc.Ticks
    $cachePath = Join-Path $CacheRoot ((Get-PathKey $identity) + '.json')
    if (Test-Path -LiteralPath $cachePath) {
        try { return (Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {}
    }

    $header = Read-GcodeHeader $resolved
    $result = [ordered]@{
        Path = $resolved
        FileLength = $file.Length
        LastWriteTimeUtc = $file.LastWriteTimeUtc.ToString('o')
        MaterialWidthMm = $header[0]
        MaterialLengthMm = $header[1]
        MaterialHeightMm = $header[2]
        GeometryWidthMm = 0
        GeometryHeightMm = 0
        DetectedZones = 0
        ZoneConfidence = 'LOW'
        UniqueCutY = 0
        AnalyzedAtIso = [DateTimeOffset]::Now.ToString('o')
    }

    if ($file.Length -le [int64]$Config.MaxGcodeAnalysisBytes -and $header[2] -gt 0) {
        $x = 0.0
        $y = 0.0
        $z = 0.0
        $minX = [double]::PositiveInfinity
        $maxX = [double]::NegativeInfinity
        $cutY = New-Object 'System.Collections.Generic.HashSet[double]'
        $axisRegex = New-Object Text.RegularExpressions.Regex('([XYZ])\s*(-?\d+(?:\.\d+)?)', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $stream = New-Object IO.FileStream($resolved, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::GetEncoding(1251), $true)
            try {
                while (-not $reader.EndOfStream) {
                    $line = $reader.ReadLine()
                    $matches = $axisRegex.Matches($line)
                    if ($matches.Count -eq 0) { continue }
                    $xyMove = $false
                    foreach ($match in $matches) {
                        $axis = $match.Groups[1].Value.ToUpperInvariant()
                        $value = Convert-ToDouble $match.Groups[2].Value
                        if ($axis -eq 'X') { $x = $value; $xyMove = $true }
                        elseif ($axis -eq 'Y') { $y = $value; $xyMove = $true }
                        elseif ($axis -eq 'Z') { $z = $value }
                    }
                    if ($xyMove -and $z -le ($header[2] + 2.0)) {
                        if ($x -lt $minX) { $minX = $x }
                        if ($x -gt $maxX) { $maxX = $x }
                        [void]$cutY.Add([math]::Round($y, 1))
                    }
                }
            }
            finally { $reader.Dispose() }
        }
        finally { $stream.Dispose() }

        $ys = @($cutY | Sort-Object)
        $result.UniqueCutY = $ys.Count
        if ($ys.Count -ge 20 -and -not [double]::IsInfinity($minX)) {
            $groups = New-Object System.Collections.Generic.List[object]
            $groupStart = $ys[0]
            $previous = $ys[0]
            $groupCount = 1
            for ($index = 1; $index -lt $ys.Count; $index++) {
                $current = $ys[$index]
                if (($current - $previous) -gt 5.0) {
                    $groups.Add([pscustomobject]@{ Start=$groupStart; End=$previous; Count=$groupCount })
                    $groupStart = $current
                    $groupCount = 1
                }
                else { $groupCount++ }
                $previous = $current
            }
            $groups.Add([pscustomobject]@{ Start=$groupStart; End=$previous; Count=$groupCount })
            $dense = @($groups | Where-Object { $_.Count -ge 50 -and ($_.End - $_.Start) -ge 50 })
            if ($dense.Count -ge 1) {
                $result.DetectedZones = $dense.Count
                $result.GeometryWidthMm = [math]::Round($maxX - $minX, 3)
                $result.GeometryHeightMm = [math]::Round((($dense | ForEach-Object { $_.End - $_.Start } | Measure-Object -Average).Average), 3)
                $result.ZoneConfidence = 'HIGH'
            }
        }
    }

    $result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $cachePath -Encoding UTF8
    return [pscustomobject]$result
}

function Import-ClientEvents {
    $rows = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $cutoff = [DateTimeOffset]::Now.AddDays(-[int]$Config.LookbackDays)
    if (-not (Test-Path -LiteralPath ([string]$Config.InputRoot))) { return $rows }

    foreach ($file in @(Get-ChildItem -LiteralPath ([string]$Config.InputRoot) -Recurse -File -Filter 'events_*.csv' -ErrorAction SilentlyContinue)) {
        try {
            foreach ($row in @(Import-Csv -LiteralPath $file.FullName -Delimiter ';' -Encoding UTF8)) {
                $timestampText = [string](Get-PropertyValue $row 'TimestampIso' '')
                if (-not $timestampText) { $timestampText = [string](Get-PropertyValue $row 'Timestamp' '') }
                $timestamp = [DateTimeOffset]::MinValue
                if (-not [DateTimeOffset]::TryParse($timestampText, [ref]$timestamp)) { continue }
                if ($timestamp -lt $cutoff) { continue }
                $eventId = [string](Get-PropertyValue $row 'EventId' '')
                if (-not $eventId) { $eventId = Get-PathKey ($file.FullName + '|' + $timestampText + '|' + [string](Get-PropertyValue $row 'Event' '') + '|' + [string](Get-PropertyValue $row 'Program' '')) }
                if (-not $seen.Add($eventId)) { continue }

                $eventName = [string](Get-PropertyValue $row 'Event' '')
                if ($eventName -eq 'PROGRAM_OPENED') { $eventName = 'PROGRAM_LOADED' }
                if ($eventName -eq 'PROGRAM_ENDED') { $eventName = 'PROGRAM_CLOSED' }
                $duration = Get-PropertyValue $row 'DurationSeconds' ''
                if ([string]$duration -eq '') { $duration = Get-PropertyValue $row 'EstimatedDurationSeconds' '' }
                $rows.Add([pscustomobject][ordered]@{
                    Timestamp = $timestamp
                    TimestampIso = $timestamp.ToString('o')
                    EventId = $eventId
                    Computer = [string](Get-PropertyValue $row 'Computer' '')
                    MachineName = Repair-Mojibake ([string](Get-PropertyValue $row 'MachineName' ''))
                    MachineFolder = Repair-Mojibake ([string](Get-PropertyValue $row 'MachineFolder' ''))
                    Event = $eventName
                    Confidence = [string](Get-PropertyValue $row 'Confidence' 'ESTIMATED')
                    Product = Repair-Mojibake ([string](Get-PropertyValue $row 'Product' ''))
                    Program = Repair-Mojibake ([string](Get-PropertyValue $row 'Program' ''))
                    Operation = [string](Get-PropertyValue $row 'Operation' '')
                    FullPath = Repair-Mojibake ([string](Get-PropertyValue $row 'FullPath' ''))
                    Reason = [string](Get-PropertyValue $row 'Reason' '')
                    DurationSeconds = Convert-ToDouble $duration
                    ProgramSessionId = [string](Get-PropertyValue $row 'ProgramSessionId' '')
                    CycleId = [string](Get-PropertyValue $row 'CycleId' '')
                })
            }
        }
        catch { Write-ServerLog ('Event import failed ' + $file.FullName + ': ' + $_.Exception.Message) }
    }
    return @($rows | Sort-Object Timestamp)
}

function Build-OperationRecords {
    param([object[]]$Events)
    $records = New-Object System.Collections.Generic.List[object]
    $completedCycles = @($Events | Where-Object { $_.Event -eq 'CYCLE_COMPLETED' -and $_.DurationSeconds -gt 0 })
    $cycleSessions = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($cycle in $completedCycles) {
        if ($cycle.ProgramSessionId) { [void]$cycleSessions.Add($cycle.ProgramSessionId) }
        $records.Add((New-OperationRecord $cycle 'OBSERVED_LOG'))
    }

    foreach ($closed in @($Events | Where-Object { $_.Event -eq 'PROGRAM_CLOSED' -and $_.DurationSeconds -gt 0 })) {
        if ($closed.ProgramSessionId -and $cycleSessions.Contains($closed.ProgramSessionId)) { continue }
        $records.Add((New-OperationRecord $closed 'ESTIMATED'))
    }
    return $records
}

function New-OperationRecord {
    param([object]$Event, [string]$Confidence)
    $machineRule = Get-MachineRule $Event.MachineName $Event.MachineFolder $Event.Computer
    $productRule = Get-ProductRule $Event.Product $Event.FullPath
    $analysis = $null
    $isFinal = $false
    $piecesPerSpindle = 0
    $widthMm = 0.0
    $heightMm = 0.0
    $productName = if ($Event.Product) { $Event.Product } else { '(unknown product)' }
    if ($null -ne $productRule) {
        $productName = [string]$productRule.ProductName
        $piecesPerSpindle = [int](Convert-ToDouble $productRule.PiecesPerSpindle)
        $widthMm = Convert-ToDouble $productRule.WidthMm
        $heightMm = Convert-ToDouble $productRule.HeightMm
        try { $isFinal = [string]$Event.Program -match [string]$productRule.FinalProgramPattern } catch {}
    }

    if ($isFinal -or $piecesPerSpindle -le 0 -or $widthMm -le 0 -or $heightMm -le 0) {
        try { $analysis = Analyze-Gcode $Event.FullPath } catch { Write-ServerLog ('Gcode analysis failed: ' + $_.Exception.Message) }
    }
    if ($piecesPerSpindle -le 0 -and $null -ne $analysis -and $analysis.ZoneConfidence -eq 'HIGH') {
        $piecesPerSpindle = [int]$analysis.DetectedZones
    }
    if ($widthMm -le 0 -and $null -ne $analysis) { $widthMm = Convert-ToDouble $analysis.GeometryWidthMm }
    if ($heightMm -le 0 -and $null -ne $analysis) { $heightMm = Convert-ToDouble $analysis.GeometryHeightMm }

    $spindles = [int](Convert-ToDouble $machineRule.Spindles)
    if ($spindles -lt 1) { $spindles = 1 }
    $batches = if ($isFinal) { 1 } else { 0 }
    $pieces = $batches * $piecesPerSpindle * $spindles
    $finishedArea = $pieces * $widthMm * $heightMm / 1000000.0
    $materialArea = 0.0
    if ($batches -gt 0 -and $null -ne $analysis) {
        $materialArea = (Convert-ToDouble $analysis.MaterialWidthMm) * (Convert-ToDouble $analysis.MaterialLengthMm) * $spindles / 1000000.0
    }
    $end = $Event.Timestamp
    $start = $end.AddSeconds(-[double]$Event.DurationSeconds)
    return [pscustomobject][ordered]@{
        Date = $end.ToString('yyyy-MM-dd')
        Start = $start
        End = $end
        Computer = $Event.Computer
        Machine = [string]$machineRule.MachineName
        Product = $productName
        Program = $Event.Program
        Operation = Get-OperationName $Event.Program $Event.FullPath $Event.Operation
        DurationHours = [double]$Event.DurationSeconds / 3600.0
        Spindles = $spindles
        Batches = $batches
        Pieces = $pieces
        FinishedAreaM2 = $finishedArea
        MaterialAreaM2 = $materialArea
        Confidence = $Confidence
        FullPath = $Event.FullPath
    }
}

function Sum-Property {
    param([object[]]$Rows, [string]$Property)
    if ($null -eq $Rows -or $Rows.Count -eq 0) { return 0.0 }
    $measure = $Rows | Measure-Object -Property $Property -Sum
    if ($null -eq $measure -or $null -eq $measure.Sum) { return 0.0 }
    return [double]$measure.Sum
}

function Build-DailyProduction {
    param([object[]]$Records)
    $output = New-Object System.Collections.Generic.List[object]
    foreach ($group in @($Records | Group-Object { $_.Date + '|' + $_.Machine + '|' + $_.Product })) {
        $rows = @($group.Group)
        $rough = @($rows | Where-Object { $_.Operation -eq 'ROUGHING' })
        $prefinish = @($rows | Where-Object { $_.Operation -eq 'PREFINISH' })
        $finish = @($rows | Where-Object { $_.Operation -eq 'FINISHING' })
        $rework = @($rows | Where-Object { $_.Operation -eq 'REWORK' })
        $additional = @($rows | Where-Object { $_.Operation -eq 'ADDITIONAL' -or $_.Operation -eq 'UNCLASSIFIED' })
        $confidence = if (@($rows | Where-Object { $_.Batches -gt 0 -and $_.Confidence -eq 'OBSERVED_LOG' }).Count -gt 0) { 'OBSERVED_LOG' } else { 'ESTIMATED' }
        $output.Add([pscustomobject][ordered]@{
            Date = $rows[0].Date
            Machine = $rows[0].Machine
            Product = $rows[0].Product
            Spindles = [int](($rows | Measure-Object -Property Spindles -Maximum).Maximum)
            CompletedBatches = [int](Sum-Property $rows 'Batches')
            ProducedPieces = [int](Sum-Property $rows 'Pieces')
            FinishedAreaM2 = [math]::Round((Sum-Property $rows 'FinishedAreaM2'), 3)
            MaterialAreaM2 = [math]::Round((Sum-Property $rows 'MaterialAreaM2'), 3)
            RoughingHours = [math]::Round((Sum-Property $rough 'DurationHours'), 3)
            PrefinishHours = [math]::Round((Sum-Property $prefinish 'DurationHours'), 3)
            FinishingHours = [math]::Round((Sum-Property $finish 'DurationHours'), 3)
            ReworkHours = [math]::Round((Sum-Property $rework 'DurationHours'), 3)
            AdditionalHours = [math]::Round((Sum-Property $additional 'DurationHours'), 3)
            MachineHours = [math]::Round((Sum-Property $rows 'DurationHours'), 3)
            CalendarHours = [math]::Round(((($rows | Measure-Object -Property End -Maximum).Maximum) - (($rows | Measure-Object -Property Start -Minimum).Minimum)).TotalHours, 3)
            PiecesPerMachineHour = if ((Sum-Property $rows 'DurationHours') -gt 0) { [math]::Round((Sum-Property $rows 'Pieces') / (Sum-Property $rows 'DurationHours'), 3) } else { 0 }
            M2PerMachineHour = if ((Sum-Property $rows 'DurationHours') -gt 0) { [math]::Round((Sum-Property $rows 'FinishedAreaM2') / (Sum-Property $rows 'DurationHours'), 3) } else { 0 }
            Confidence = $confidence
        })
    }
    return @($output | Sort-Object Date, Machine, Product)
}

function Import-Telemetry {
    $rows = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $cutoff = [DateTimeOffset]::Now.AddDays(-[int]$Config.LookbackDays)
    if (-not (Test-Path -LiteralPath ([string]$Config.InputRoot))) { return $rows }
    foreach ($file in @(Get-ChildItem -LiteralPath ([string]$Config.InputRoot) -Recurse -File -Filter 'telemetry_*.csv' -ErrorAction SilentlyContinue)) {
        try {
            foreach ($row in @(Import-Csv -LiteralPath $file.FullName -Delimiter ';' -Encoding UTF8)) {
                $timestamp = [DateTimeOffset]::MinValue
                if (-not [DateTimeOffset]::TryParse([string]$row.TimestampIso, [ref]$timestamp)) { continue }
                if ($timestamp -lt $cutoff) { continue }
                $key = [string]$row.Computer + '|' + $timestamp.ToString('yyyy-MM-dd HH:mm')
                if (-not $seen.Add($key)) { continue }
                $machineRule = Get-MachineRule ([string]$row.MachineName) ([string]$row.MachineFolder) ([string]$row.Computer)
                $rows.Add([pscustomobject]@{
                    Timestamp = $timestamp
                    Date = $timestamp.ToString('yyyy-MM-dd')
                    Computer = [string]$row.Computer
                    Machine = [string]$machineRule.MachineName
                    State = [string]$row.ObservedState
                })
            }
        }
        catch { Write-ServerLog ('Telemetry import failed ' + $file.FullName + ': ' + $_.Exception.Message) }
    }
    return $rows
}

function Get-ScheduledMinutes {
    param([datetime]$Date, [object]$Rule)
    $isoDay = if ([int]$Date.DayOfWeek -eq 0) { 7 } else { [int]$Date.DayOfWeek }
    $days = @(([string]$Rule.WorkDays).Split(',') | ForEach-Object { [int]$_.Trim() })
    if ($days -notcontains $isoDay) { return 0 }
    $startText = [string]$Rule.ShiftStart
    $endText = [string]$Rule.ShiftEnd
    $startParts = $startText.Split(':')
    $start = $Date.Date.AddHours([int]$startParts[0]).AddMinutes([int]$startParts[1])
    if ($endText -eq '24:00') { $end = $Date.Date.AddDays(1) }
    else {
        $endParts = $endText.Split(':')
        $end = $Date.Date.AddHours([int]$endParts[0]).AddMinutes([int]$endParts[1])
        if ($end -le $start) { $end = $end.AddDays(1) }
    }
    $now = Get-Date
    if ($start -gt $now) { return 0 }
    if ($end -gt $now) { $end = $now }
    return [math]::Max(0, [math]::Floor(($end - $start).TotalMinutes))
}

function Build-DowntimeDaily {
    param([object[]]$Telemetry)
    $output = New-Object System.Collections.Generic.List[object]
    foreach ($group in @($Telemetry | Group-Object { $_.Date + '|' + $_.Machine + '|' + $_.Computer })) {
        $rows = @($group.Group)
        $rule = Get-MachineRule $rows[0].Machine '' $rows[0].Computer
        $scheduled = Get-ScheduledMinutes ([datetime]::ParseExact($rows[0].Date, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)) $rule
        $running = @($rows | Where-Object { $_.State -eq 'RUN' }).Count
        $paused = @($rows | Where-Object { $_.State -like 'HOLD*' }).Count
        $idle = @($rows | Where-Object { $_.State -eq 'READY' -or $_.State -eq 'IDLE' }).Count
        $unknown = @($rows | Where-Object { $_.State -eq 'PROGRAM_LOADED_UNKNOWN' }).Count
        $appOff = @($rows | Where-Object { $_.State -eq 'APP_OFF' }).Count
        $observed = $rows.Count
        $noSignal = [math]::Max(0, $scheduled - $observed)
        $output.Add([pscustomobject][ordered]@{
            Date = $rows[0].Date
            Machine = $rows[0].Machine
            ScheduledHours = [math]::Round($scheduled / 60.0, 3)
            RunningObservedHours = [math]::Round($running / 60.0, 3)
            PausedHours = [math]::Round($paused / 60.0, 3)
            IdleObservedHours = [math]::Round($idle / 60.0, 3)
            ProgramLoadedUnknownHours = [math]::Round($unknown / 60.0, 3)
            AppOffHours = [math]::Round($appOff / 60.0, 3)
            NoSignalHours = [math]::Round($noSignal / 60.0, 3)
            ConfirmedDowntimeHours = [math]::Round(($idle + $appOff) / 60.0, 3)
            TelemetrySamples = $observed
        })
    }
    return @($output | Sort-Object Date, Machine)
}

function Aggregate-Production {
    param([object[]]$Rows, [ValidateSet('Week','Month','Year')][string]$Period)
    $prepared = foreach ($row in $Rows) {
        $date = [datetime]::ParseExact([string]$row.Date, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        if ($Period -eq 'Week') {
            $offset = (7 + [int]$date.DayOfWeek - 1) % 7
            $key = $date.AddDays(-$offset).ToString('yyyy-MM-dd')
        }
        elseif ($Period -eq 'Month') { $key = $date.ToString('yyyy-MM') }
        else { $key = $date.ToString('yyyy') }
        [pscustomobject]@{ Key=$key; Row=$row }
    }
    $output = New-Object System.Collections.Generic.List[object]
    foreach ($group in @($prepared | Group-Object { $_.Key + '|' + $_.Row.Machine + '|' + $_.Row.Product })) {
        $items = @($group.Group | ForEach-Object { $_.Row })
        $hours = Sum-Property $items 'MachineHours'
        $pieces = Sum-Property $items 'ProducedPieces'
        $area = Sum-Property $items 'FinishedAreaM2'
        $output.Add([pscustomobject][ordered]@{
            Period = $group.Group[0].Key
            Machine = $items[0].Machine
            Product = $items[0].Product
            CompletedBatches = [int](Sum-Property $items 'CompletedBatches')
            ProducedPieces = [int]$pieces
            FinishedAreaM2 = [math]::Round($area, 3)
            MaterialAreaM2 = [math]::Round((Sum-Property $items 'MaterialAreaM2'), 3)
            RoughingHours = [math]::Round((Sum-Property $items 'RoughingHours'), 3)
            PrefinishHours = [math]::Round((Sum-Property $items 'PrefinishHours'), 3)
            FinishingHours = [math]::Round((Sum-Property $items 'FinishingHours'), 3)
            ReworkHours = [math]::Round((Sum-Property $items 'ReworkHours'), 3)
            AdditionalHours = [math]::Round((Sum-Property $items 'AdditionalHours'), 3)
            MachineHours = [math]::Round($hours, 3)
            CalendarHours = [math]::Round((Sum-Property $items 'CalendarHours'), 3)
            PiecesPerMachineHour = if ($hours -gt 0) { [math]::Round($pieces / $hours, 3) } else { 0 }
            M2PerMachineHour = if ($hours -gt 0) { [math]::Round($area / $hours, 3) } else { 0 }
        })
    }
    return @($output | Sort-Object Period, Machine, Product)
}

function Export-CsvSafe {
    param([object[]]$Rows, [string]$Path)
    $temporary = $Path + '.tmp'
    if ($Rows.Count -gt 0) {
        $Rows | Export-Csv -LiteralPath $temporary -Delimiter ';' -NoTypeInformation -Encoding UTF8
    }
    else {
        '' | Set-Content -LiteralPath $temporary -Encoding UTF8
    }
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}

function HtmlEncode {
    param([object]$Value)
    return [Net.WebUtility]::HtmlEncode([string]$Value)
}

function Build-Dashboard {
    param([object[]]$Daily, [object[]]$Downtime)
    $statusRows = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath ([string]$Config.InputRoot)) {
        foreach ($file in @(Get-ChildItem -LiteralPath ([string]$Config.InputRoot) -Recurse -File -Filter 'heartbeat.json' -ErrorAction SilentlyContinue)) {
            try {
                $heartbeat = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                $timestamp = [DateTimeOffset]::Parse([string]$heartbeat.TimestampIso)
                $age = [math]::Round(([DateTimeOffset]::Now - $timestamp).TotalMinutes, 1)
                $online = $age -le 3
                $machine = Get-MachineRule ([string]$heartbeat.MachineName) ([string]$heartbeat.MachineFolder) ([string]$heartbeat.Computer)
                $css = if ($online) { 'ok' } else { 'bad' }
                $statusRows.Add(('<tr><td>{0}</td><td class="{1}">{2}</td><td>{3}</td><td>{4}</td><td>{5}</td><td>{6:N1} min</td></tr>' -f (HtmlEncode $machine.MachineName), $css, $(if ($online) {'ONLINE'} else {'NO SIGNAL'}), (HtmlEncode $heartbeat.ObservedState), (HtmlEncode $heartbeat.Product), (HtmlEncode $heartbeat.Program), $age))
            }
            catch {}
        }
    }

    $productionRows = New-Object System.Collections.Generic.List[string]
    foreach ($row in @($Daily | Sort-Object Date,Machine,Product -Descending | Select-Object -First 100)) {
        $productionRows.Add(('<tr><td>{0}</td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td><td>{5:N3}</td><td>{6:N2}</td><td>{7}</td></tr>' -f (HtmlEncode $row.Date), (HtmlEncode $row.Machine), (HtmlEncode $row.Product), $row.CompletedBatches, $row.ProducedPieces, $row.FinishedAreaM2, $row.MachineHours, (HtmlEncode $row.Confidence)))
    }

    $downtimeRows = New-Object System.Collections.Generic.List[string]
    foreach ($row in @($Downtime | Sort-Object Date,Machine -Descending | Select-Object -First 50)) {
        $downtimeRows.Add(('<tr><td>{0}</td><td>{1}</td><td>{2:N2}</td><td>{3:N2}</td><td>{4:N2}</td><td>{5:N2}</td><td>{6:N2}</td></tr>' -f (HtmlEncode $row.Date), (HtmlEncode $row.Machine), $row.RunningObservedHours, $row.ConfirmedDowntimeHours, $row.ProgramLoadedUnknownHours, $row.AppOffHours, $row.NoSignalHours))
    }

    $html = @'
<!doctype html>
<html><head><meta charset="utf-8"><meta http-equiv="refresh" content="60">
<title>INECTRA Production Monitor</title>
<style>
body{font-family:Segoe UI,Arial,sans-serif;background:#f3f5f7;color:#20252b;margin:24px}h1{margin-bottom:4px}h2{margin-top:28px}small{color:#68717c}table{width:100%;border-collapse:collapse;background:#fff;box-shadow:0 1px 4px #ccd2d8}th,td{padding:9px 10px;border-bottom:1px solid #e6e9ec;text-align:left;font-size:13px}th{background:#263746;color:#fff;position:sticky;top:0}.ok{color:#087f23;font-weight:700}.bad{color:#b42318;font-weight:700}.note{background:#fff4cc;padding:10px 12px;border-left:4px solid #e0a800}</style>
</head><body>
<h1>INECTRA Production Monitor</h1>
<small>Generated: __GENERATED__ | Server __VERSION__</small>
<p class="note">OBSERVED_LOG is based on passive controller log evidence. ESTIMATED is based on program load/change time and requires live validation.</p>
<h2>Current machine status</h2>
<table><thead><tr><th>Machine</th><th>Connection</th><th>State</th><th>Product</th><th>Program</th><th>Heartbeat age</th></tr></thead><tbody>__STATUS__</tbody></table>
<h2>Production</h2>
<table><thead><tr><th>Date</th><th>Machine</th><th>Product</th><th>Batches</th><th>Pieces</th><th>Finished m2</th><th>Machine h</th><th>Confidence</th></tr></thead><tbody>__PRODUCTION__</tbody></table>
<h2>Downtime telemetry</h2>
<table><thead><tr><th>Date</th><th>Machine</th><th>Run observed h</th><th>Confirmed downtime h</th><th>Loaded/unknown h</th><th>App off h</th><th>No signal h</th></tr></thead><tbody>__DOWNTIME__</tbody></table>
</body></html>
'@
    $html = $html.Replace('__GENERATED__', [DateTimeOffset]::Now.ToString('yyyy-MM-dd HH:mm:ss zzz'))
    $html = $html.Replace('__VERSION__', $ServerVersion)
    $html = $html.Replace('__STATUS__', ($statusRows -join [Environment]::NewLine))
    $html = $html.Replace('__PRODUCTION__', ($productionRows -join [Environment]::NewLine))
    $html = $html.Replace('__DOWNTIME__', ($downtimeRows -join [Environment]::NewLine))
    $temporary = Join-Path $OutputRoot 'dashboard.html.tmp'
    $html | Set-Content -LiteralPath $temporary -Encoding UTF8
    Move-Item -LiteralPath $temporary -Destination (Join-Path $OutputRoot 'dashboard.html') -Force
}

function Invoke-ReportBuild {
    $script:MachineRules = Read-Rules ([string]$Config.MachineConfigPath)
    $script:ProductRules = Read-Rules ([string]$Config.ProductConfigPath)
    $script:OperationRules = Read-Rules ([string]$Config.OperationConfigPath)

    $events = @(Import-ClientEvents)
    $records = @(Build-OperationRecords $events)
    $daily = @(Build-DailyProduction $records)
    foreach ($dateGroup in @($daily | Group-Object Date)) {
        Export-CsvSafe @($dateGroup.Group) (Join-Path $DailyRoot ($dateGroup.Name + '.csv'))
    }
    Export-CsvSafe $daily (Join-Path $ReportsRoot 'daily_summary.csv')
    Export-CsvSafe @(Aggregate-Production $daily 'Week') (Join-Path $ReportsRoot 'weekly_summary.csv')
    Export-CsvSafe @(Aggregate-Production $daily 'Month') (Join-Path $ReportsRoot 'monthly_summary.csv')
    Export-CsvSafe @(Aggregate-Production $daily 'Year') (Join-Path $ReportsRoot 'yearly_summary.csv')

    $telemetry = @(Import-Telemetry)
    $downtime = @(Build-DowntimeDaily $telemetry)
    Export-CsvSafe $downtime (Join-Path $ReportsRoot 'downtime_daily.csv')
    Build-Dashboard $daily $downtime

    $status = [ordered]@{
        GeneratedAtIso = [DateTimeOffset]::Now.ToString('o')
        ServerVersion = $ServerVersion
        EventCount = $events.Count
        OperationRecordCount = $records.Count
        DailyRowCount = $daily.Count
        TelemetryCount = $telemetry.Count
        OutputRoot = $OutputRoot
    }
    $status | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $OutputRoot 'server-status.json') -Encoding UTF8
}

$mutex = $null
if ($Mode -eq 'Run') {
    $mutex = New-Object Threading.Mutex($false, 'Local\InectraProductionServer')
    if (-not $mutex.WaitOne(0, $false)) { exit 0 }
    $PID | Set-Content -LiteralPath $PidPath -Encoding ASCII
}

try {
    while ($true) {
        try { Invoke-ReportBuild }
        catch {
            Write-ServerLog ('Build failed: ' + $_.Exception.ToString())
            if ($Mode -eq 'Once') { throw }
        }
        if ($Mode -eq 'Once') { break }
        Start-Sleep -Seconds ([int]$Config.ScanSeconds)
    }
}
finally {
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
}
