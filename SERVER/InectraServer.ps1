param(
    [ValidateSet('Run', 'Once')]
    [string]$Mode = 'Run',
    [string]$ConfigPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ServerVersion = '2.4.1'
$InstallRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $InstallRoot 'server-config.json' }
$GcodeModulePath = Join-Path $InstallRoot 'GcodeAnalysis.psm1'
if (-not (Test-Path -LiteralPath $GcodeModulePath)) { throw 'GcodeAnalysis.psm1 is missing next to InectraServer.ps1.' }
Import-Module $GcodeModulePath -Force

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
    MaxTelemetryIntervalSeconds = 150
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
$script:ProjectAnalysisCache = @{}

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

function Convert-ToBool {
    param([object]$Value)
    return ([string]$Value).Trim() -match '^(?i:true|1|yes|да)$'
}

function Get-CleanLabel {
    param([string]$Value)
    if (-not $Value) { return 'Не определено' }
    $clean = (Repair-Mojibake $Value).Trim()
    $clean = $clean -replace '^[\s=_-]+', ''
    $clean = $clean -replace '[\s=_-]+$', ''
    $clean = $clean -replace '_+', ' '
    $clean = $clean -replace '\s{2,}', ' '
    if (-not $clean) { return 'Не определено' }
    return $clean
}

function Get-CleanProgramName {
    param([string]$Value)
    $clean = Get-CleanLabel $Value
    $clean = $clean -replace '(?i)\.TAP$', ''
    return $clean
}

function Get-RussianOperationName {
    param([string]$Operation)
    switch ($Operation.ToUpperInvariant()) {
        'ROUGHING' { return 'Черновая' }
        'PREFINISH' { return 'Предчистовая' }
        'FINISHING' { return 'Чистовая' }
        'DOWELS' { return 'Шканты' }
        'REVERSAL' { return 'Переворот / обратная сторона' }
        'HINGES' { return 'Петли' }
        'V_CUT' { return 'V90' }
        'ENGRAVING' { return 'Гравировка' }
        'PREPARATION' { return 'Подготовка и крепёж' }
        'EDGE' { return 'Фаска и обрезка' }
        'REWORK' { return 'Доработка' }
        default { return 'Прочая операция' }
    }
}

function Read-Rules {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    return @(Import-Csv -LiteralPath $Path -Delimiter ';' -Encoding UTF8)
}

function Get-MachineRule {
    param([string]$MachineName, [string]$MachineFolder, [string]$Computer)
    $fixedName = switch ($Computer.Trim().ToUpperInvariant()) {
        'DESKTOP-H0S7871' { 'Титан'; break }
        'DESKTOP-RV5VSN8' { 'Дракон'; break }
        'DESKTOP-H79J8CU' { 'Химера'; break }
        'DESKTOP-V0OIELV' { 'Орёл'; break }
        'DESKTOP-LJR4B9J' { 'Пегас'; break }
        default { '' }
    }
    if ($fixedName) {
        foreach ($rule in $script:MachineRules) {
            if ((Repair-Mojibake ([string]$rule.MachineName)).ToUpperInvariant() -eq $fixedName.ToUpperInvariant()) {
                return $rule
            }
        }
    }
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
    $normalized = (Repair-Mojibake $OriginalPath).Trim().Trim([char]0xFEFF).Trim('"').Replace('/', '\')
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
    return Get-InectraGcodeAnalysis -Path $resolved -CacheRoot $CacheRoot -MaxBytes ([int64]$Config.MaxGcodeAnalysisBytes)
}

function Get-ProjectRoot {
    param([string]$ResolvedPath)
    if (-not $ResolvedPath) { return '' }
    $directory = Split-Path -Parent $ResolvedPath
    $leaf = Split-Path -Leaf $directory
    if ($leaf -match '(?i)^(ZAD|ЗАД|BACK|ОБРАТ|ОБРАТКА|ПЕРЕВОРОТ|ТЫЛ|ИЗНАНКА)') {
        $directory = Split-Path -Parent $directory
    }
    return $directory
}

function Get-RoughingScore {
    param([IO.FileInfo]$File)
    $text = Repair-Mojibake $File.BaseName
    $score = 0
    if ($text -match '(?i)ЧЕРНОВ|ROUGH') { $score += 200 }
    if ($text -match '(?i)(?:^|[^0-9])(D|L)?\s*12(?:\s*ММ)?(?:[^0-9]|$)') { $score += 60 }
    elseif ($text -match '(?i)(?:^|[^0-9])(D|L)?\s*8(?:\s*ММ)?(?:[^0-9]|$)') { $score += 35 }
    if ($text -match '^\D*1(?:\D|$)') { $score += 10 }
    if ($text -match '(?i)ЧИСТОВ|FINISH|ДОРАБОТ|ШКАНТ|ПЕТЛ|ФАСОН|ФАСК|V\s*90|ОБРАТ|ПЕРЕВОРОТ') { $score -= 120 }
    return $score
}

function Get-ProjectAnalysis {
    param([string]$OriginalPath)
    $resolved = Resolve-ProgramPath $OriginalPath
    if (-not $resolved) { return $null }
    $root = Get-ProjectRoot $resolved
    if (-not $root) { return $null }
    $key = $root.ToUpperInvariant()
    if ($script:ProjectAnalysisCache.ContainsKey($key)) { return $script:ProjectAnalysisCache[$key] }

    $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -match '(?i)^\.(tap|nc|gcode|cnc)$' } |
        Select-Object -First 250)
    if ($files.Count -eq 0) { $files = @(Get-Item -LiteralPath $resolved) }
    $ranked = @($files | ForEach-Object {
        [pscustomobject]@{ File = $_; Score = Get-RoughingScore $_ }
    } | Sort-Object @{Expression='Score';Descending=$true}, @{Expression={$_.File.Name};Ascending=$true})
    $roughCandidate = $ranked[0].File
    $hasRoughing = [bool]($roughCandidate.BaseName -match '(?i)ЧЕРНОВ|ROUGH')
    if (-not $hasRoughing) { $roughCandidate = Get-Item -LiteralPath $resolved }
    $analysis = Analyze-Gcode $roughCandidate.FullName
    if ($null -eq $analysis) { return $null }
    $folderQuantityMatch = [regex]::Match((Split-Path -Leaf $root), '(?i)(\d+)\s*ШТ')
    if ([int](Convert-ToDouble $analysis.FilenamePieces) -le 0 -and $folderQuantityMatch.Success) {
        $folderQuantity = [int]$folderQuantityMatch.Groups[1].Value
        $analysis.DetectedZones = $folderQuantity
        $analysis.ZoneConfidence = 'HIGH'
        $folderBasis = 'в имени папки проекта: ' + $folderQuantity + ' шт'
        $analysis.AnalysisBasis = $(if ($analysis.AnalysisBasis) { [string]$analysis.AnalysisBasis + '; ' + $folderBasis } else { $folderBasis })
    }

    $operationOrder = @{ ROUGHING=10; PREFINISH=20; FINISHING=30; REWORK=40; DOWELS=50; REVERSAL=60; V_CUT=70; HINGES=80; ENGRAVING=90; EDGE=100; PREPARATION=110; ADDITIONAL=120; UNCLASSIFIED=120 }
    $operationCodes = New-Object System.Collections.Generic.List[string]
    foreach ($file in $files) {
        $operationCode = Get-OperationName $file.Name $file.FullName ''
        if (-not $operationCodes.Contains($operationCode)) { $operationCodes.Add($operationCode) }
    }
    $orderedOperationCodes = @($operationCodes | Sort-Object { if ($operationOrder.ContainsKey($_)) { $operationOrder[$_] } else { 999 } })
    $operations = @($orderedOperationCodes | ForEach-Object { Get-RussianOperationName $_ })
    $completionCandidates = @($orderedOperationCodes | Where-Object { $_ -notin @('PREPARATION','ADDITIONAL','UNCLASSIFIED') })
    $completionOperation = if ($completionCandidates.Count -gt 0) {
        [string]$completionCandidates[-1]
    }
    elseif ($hasRoughing) { 'ROUGHING' }
    else { 'FINISHING' }
    $result = [pscustomobject][ordered]@{
        ProjectRoot = $root
        ProjectName = Get-CleanLabel (Split-Path -Leaf $root)
        RoughingProgram = $roughCandidate.Name
        HasRoughing = $hasRoughing
        DirectFinishingAnomaly = (-not $hasRoughing)
        OperationChain = $operations -join ' → '
        CompletionOperation = $completionOperation
        Analysis = $analysis
    }
    $script:ProjectAnalysisCache[$key] = $result
    return $result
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
    $operation = Get-OperationName $Event.Program $Event.FullPath $Event.Operation
    $analysis = $null
    $project = $null
    $piecesPerSpindle = 0
    $widthMm = 0.0
    $lengthMm = 0.0
    $productHeightMm = 0.0
    $productName = if ($Event.Product) { Get-CleanLabel $Event.Product } else { 'Не определено' }

    try {
        $project = Get-ProjectAnalysis $Event.FullPath
        if ($null -ne $project) {
            $analysis = $project.Analysis
            if (-not $Event.Product -or $productName -eq 'Не определено') { $productName = $project.ProjectName }
            $piecesPerSpindle = [int](Convert-ToDouble $analysis.DetectedZones)
            $widthMm = Convert-ToDouble $analysis.GeometryWidthMm
            $lengthMm = Convert-ToDouble $analysis.GeometryHeightMm
            $productHeightMm = Convert-ToDouble $analysis.ProductHeightMm
        }
    }
    catch { Write-ServerLog ('Gcode project analysis failed: ' + $_.Exception.Message) }

    if ($null -ne $productRule) {
        $productName = [string]$productRule.ProductName
        $configuredPieces = [int](Convert-ToDouble $productRule.PiecesPerSpindle)
        $configuredWidth = Convert-ToDouble $productRule.WidthMm
        $configuredLength = Convert-ToDouble $productRule.HeightMm
        if ($configuredPieces -gt 0) { $piecesPerSpindle = $configuredPieces }
        if ($configuredWidth -gt 0) { $widthMm = $configuredWidth }
        if ($configuredLength -gt 0) { $lengthMm = $configuredLength }
    }

    $spindles = [int](Convert-ToDouble $machineRule.Spindles)
    if ($spindles -lt 1) { $spindles = 1 }
    # All files in a project inherit quantity and geometry from the roughing
    # program, but finished output is credited only when the project's last
    # manufacturing operation completes (normally edge/fasonka).
    $completionOperation = if ($null -ne $project -and [string]$project.CompletionOperation) { [string]$project.CompletionOperation } else { 'ROUGHING' }
    $batches = if ($operation -eq $completionOperation) { 1 } else { 0 }
    $pieces = $batches * $piecesPerSpindle * $spindles
    $pieceArea = $widthMm * $lengthMm / 1000000.0
    $pieceVolume = $widthMm * $lengthMm * $productHeightMm / 1000000000.0
    $finishedArea = $pieces * $pieceArea
    $finishedVolume = $pieces * $pieceVolume
    $materialArea = 0.0
    $materialVolume = 0.0
    if ($batches -gt 0 -and $null -ne $analysis) {
        $materialArea = (Convert-ToDouble $analysis.MaterialWidthMm) * (Convert-ToDouble $analysis.MaterialLengthMm) * $spindles / 1000000.0
        $materialVolume = (Convert-ToDouble $analysis.MaterialWidthMm) * (Convert-ToDouble $analysis.MaterialLengthMm) * (Convert-ToDouble $analysis.MaterialHeightMm) * $spindles / 1000000000.0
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
        Operation = $operation
        DurationHours = [double]$Event.DurationSeconds / 3600.0
        Spindles = $spindles
        PiecesPerSpindle = $piecesPerSpindle
        Batches = $batches
        Pieces = $pieces
        ProductWidthMm = [math]::Round($widthMm, 3)
        ProductLengthMm = [math]::Round($lengthMm, 3)
        ProductHeightMm = [math]::Round($productHeightMm, 3)
        PieceAreaM2 = [math]::Round($pieceArea, 6)
        PieceVolumeM3 = [math]::Round($pieceVolume, 8)
        FinishedAreaM2 = $finishedArea
        FinishedVolumeM3 = $finishedVolume
        MaterialAreaM2 = $materialArea
        MaterialVolumeM3 = $materialVolume
        MaterialWidthMm = $(if ($null -ne $analysis) { Convert-ToDouble $analysis.MaterialWidthMm } else { 0.0 })
        MaterialLengthMm = $(if ($null -ne $analysis) { Convert-ToDouble $analysis.MaterialLengthMm } else { 0.0 })
        MaterialHeightMm = $(if ($null -ne $analysis) { Convert-ToDouble $analysis.MaterialHeightMm } else { 0.0 })
        ToolDiameterMm = $(if ($null -ne $analysis) { Convert-ToDouble $analysis.ToolDiameterMm } else { 0.0 })
        ToolDescription = $(if ($null -ne $analysis) { [string]$analysis.ToolDescription } else { '' })
        FirstPassZ = $(if ($null -ne $analysis) { Convert-ToDouble $analysis.FirstPassZ } else { 0.0 })
        MinCutZ = $(if ($null -ne $analysis) { Convert-ToDouble $analysis.MinCutZ } else { 0.0 })
        AnalysisConfidence = $(if ($null -ne $analysis) { [string]$analysis.ZoneConfidence } else { 'NONE' })
        AnalysisBasis = $(if ($null -ne $analysis) { [string]$analysis.AnalysisBasis } else { '' })
        ProjectRoot = $(if ($null -ne $project) { [string]$project.ProjectRoot } else { '' })
        RoughingProgram = $(if ($null -ne $project) { [string]$project.RoughingProgram } else { '' })
        OperationChain = $(if ($null -ne $project) { [string]$project.OperationChain } else { '' })
        DirectFinishingAnomaly = $(if ($null -ne $project) { [bool]$project.DirectFinishingAnomaly } else { $false })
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
            PiecesPerSpindle = [int](($rows | Measure-Object -Property PiecesPerSpindle -Maximum).Maximum)
            CompletedBatches = [int](Sum-Property $rows 'Batches')
            ProducedPieces = [int](Sum-Property $rows 'Pieces')
            ProductWidthMm = [math]::Round([double](($rows | Measure-Object -Property ProductWidthMm -Maximum).Maximum), 3)
            ProductLengthMm = [math]::Round([double](($rows | Measure-Object -Property ProductLengthMm -Maximum).Maximum), 3)
            ProductHeightMm = [math]::Round([double](($rows | Measure-Object -Property ProductHeightMm -Maximum).Maximum), 3)
            PieceAreaM2 = [math]::Round([double](($rows | Measure-Object -Property PieceAreaM2 -Maximum).Maximum), 6)
            PieceVolumeM3 = [math]::Round([double](($rows | Measure-Object -Property PieceVolumeM3 -Maximum).Maximum), 8)
            FinishedAreaM2 = [math]::Round((Sum-Property $rows 'FinishedAreaM2'), 3)
            FinishedVolumeM3 = [math]::Round((Sum-Property $rows 'FinishedVolumeM3'), 5)
            MaterialAreaM2 = [math]::Round((Sum-Property $rows 'MaterialAreaM2'), 3)
            MaterialVolumeM3 = [math]::Round((Sum-Property $rows 'MaterialVolumeM3'), 5)
            MaterialWidthMm = [math]::Round([double](($rows | Measure-Object -Property MaterialWidthMm -Maximum).Maximum), 3)
            MaterialLengthMm = [math]::Round([double](($rows | Measure-Object -Property MaterialLengthMm -Maximum).Maximum), 3)
            MaterialHeightMm = [math]::Round([double](($rows | Measure-Object -Property MaterialHeightMm -Maximum).Maximum), 3)
            ToolDiameterMm = [math]::Round([double](($rows | Measure-Object -Property ToolDiameterMm -Maximum).Maximum), 3)
            ToolDescription = [string]($rows | Where-Object { $_.ToolDescription } | Select-Object -First 1 -ExpandProperty ToolDescription)
            RoughingProgram = [string]($rows | Where-Object { $_.RoughingProgram } | Select-Object -First 1 -ExpandProperty RoughingProgram)
            OperationChain = [string]($rows | Where-Object { $_.OperationChain } | Select-Object -First 1 -ExpandProperty OperationChain)
            DirectFinishingAnomaly = @($rows | Where-Object { $_.DirectFinishingAnomaly }).Count -gt 0
            AnalysisConfidence = [string]($rows | Where-Object { $_.AnalysisConfidence -and $_.AnalysisConfidence -ne 'NONE' } | Select-Object -First 1 -ExpandProperty AnalysisConfidence)
            AnalysisBasis = [string]($rows | Where-Object { $_.AnalysisBasis } | Select-Object -First 1 -ExpandProperty AnalysisBasis)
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
    foreach ($file in @(Get-ChildItem -LiteralPath ([string]$Config.InputRoot) -Recurse -File -Filter '*telemetry_*.csv' -ErrorAction SilentlyContinue)) {
        try {
            $isUiTelemetry = $file.Name -like 'ui_telemetry_*.csv'
            foreach ($row in @(Import-Csv -LiteralPath $file.FullName -Delimiter ';' -Encoding UTF8)) {
                $timestamp = [DateTimeOffset]::MinValue
                if (-not [DateTimeOffset]::TryParse([string]$row.TimestampIso, [ref]$timestamp)) { continue }
                if ($timestamp -lt $cutoff) { continue }
                $sourcePriority = if ($isUiTelemetry) { 2 } else { 1 }
                $key = [string]$row.Computer + '|' + $timestamp.UtcDateTime.Ticks + '|' + $sourcePriority
                if (-not $seen.Add($key)) { continue }
                $machineRule = Get-MachineRule ([string]$row.MachineName) ([string]$row.MachineFolder) ([string]$row.Computer)
                $rawProduct = Repair-Mojibake ([string](Get-PropertyValue $row 'Product' ''))
                $program = Repair-Mojibake ([string](Get-PropertyValue $row 'Program' ''))
                $fullPath = Repair-Mojibake ([string](Get-PropertyValue $row 'FullPath' ''))
                $productRule = Get-ProductRule $rawProduct $fullPath
                $product = if ($null -ne $productRule) { [string]$productRule.ProductName } else { Get-CleanLabel $rawProduct }
                $rows.Add([pscustomobject]@{
                    Timestamp = $timestamp
                    Date = $timestamp.ToString('yyyy-MM-dd')
                    Computer = [string]$row.Computer
                    Machine = [string]$machineRule.MachineName
                    Spindles = [int](Convert-ToDouble $machineRule.Spindles)
                    State = [string](Get-PropertyValue $row 'ObservedState' '')
                    ControllerState = [string](Get-PropertyValue $row 'ControllerState' '')
                    ControllerEvidenceAgeSeconds = Convert-ToDouble (Get-PropertyValue $row 'ControllerEvidenceAgeSeconds' '')
                    SpindleState = [string](Get-PropertyValue $row 'SpindleState' '')
                    InectraRunning = Convert-ToBool (Get-PropertyValue $row 'InectraRunning' $false)
                    Product = $product
                    ProductConfigured = [bool]($null -ne $productRule)
                    Program = $program
                    Operation = Get-OperationName $program $fullPath ([string](Get-PropertyValue $row 'Operation' ''))
                    FullPath = $fullPath
                    TelemetrySource = $(if ($isUiTelemetry) { 'INECTRA_UI_BUTTON' } else { 'LEGACY_CLIENT' })
                    SourcePriority = $sourcePriority
                })
            }
        }
        catch { Write-ServerLog ('Telemetry import failed ' + $file.FullName + ': ' + $_.Exception.Message) }
    }
    # Prefer the UI-button stream whenever it is fresh. The legacy controller
    # stream remains a fallback before UI collection starts or after a gap.
    $merged = New-Object System.Collections.Generic.List[object]
    $uiFreshSeconds = [double]$Config.MaxTelemetryIntervalSeconds
    if ($uiFreshSeconds -le 0) { $uiFreshSeconds = 150 }
    foreach ($computerGroup in @($rows | Group-Object Computer)) {
        $lastUiTimestamp = [DateTimeOffset]::MinValue
        $ordered = @($computerGroup.Group | Sort-Object @{Expression='Timestamp';Ascending=$true}, @{Expression='SourcePriority';Descending=$true})
        foreach ($item in $ordered) {
            if ([int]$item.SourcePriority -ge 2) {
                $merged.Add($item)
                $lastUiTimestamp = $item.Timestamp
                continue
            }
            if ($lastUiTimestamp -eq [DateTimeOffset]::MinValue -or ($item.Timestamp - $lastUiTimestamp).TotalSeconds -gt $uiFreshSeconds) {
                $merged.Add($item)
            }
        }
    }
    return @($merged.ToArray())
}

function Build-TelemetryIntervals {
    param([object[]]$Telemetry)
    $output = New-Object System.Collections.Generic.List[object]
    $maxGap = [double]$Config.MaxTelemetryIntervalSeconds
    if ($maxGap -le 0) { $maxGap = 150 }

    foreach ($computerGroup in @($Telemetry | Group-Object Computer)) {
        $rows = @($computerGroup.Group | Sort-Object Timestamp)
        $lastKey = ''
        $lastTimestamp = [DateTimeOffset]::MinValue
        for ($index = 0; $index -lt ($rows.Count - 1); $index++) {
            $current = $rows[$index]
            $next = $rows[$index + 1]
            $programKey = ([string]$current.Product + '|' + [string]$current.Program).ToUpperInvariant()
            $sessionStart = $programKey -ne $lastKey
            if ($lastTimestamp -ne [DateTimeOffset]::MinValue -and ($current.Timestamp - $lastTimestamp).TotalSeconds -gt $maxGap) {
                $sessionStart = $true
            }
            $lastKey = $programKey
            $lastTimestamp = $current.Timestamp

            $seconds = ($next.Timestamp - $current.Timestamp).TotalSeconds
            if ($seconds -le 0 -or $seconds -gt $maxGap) { continue }
            if (-not [bool]$current.InectraRunning -or -not [string]$current.Program) { continue }

            # ObservedState becomes RUN only while controller evidence is fresh.
            # A stale ControllerState=RUN is deliberately not counted as work.
            $state = ([string]$current.State).ToUpperInvariant()
            $activeSeconds = if ($state -eq 'RUN') { $seconds } else { 0.0 }
            $pausedSeconds = if ($state -like 'HOLD*') { $seconds } else { 0.0 }
            $idleSeconds = if ($state -in @('IDLE', 'READY', 'STOP', 'STOPPED', 'DOOR', 'SLEEP')) { $seconds } else { 0.0 }
            $alarmSeconds = if ($state -eq 'ALARM') { $seconds } else { 0.0 }
            $appOffSeconds = if ($state -eq 'APP_OFF') { $seconds } else { 0.0 }
            # Downtime is counted only from an explicit stop state. A loaded
            # program with stale/no controller signal remains unconfirmed.
            $confirmedDowntime = if (
                $state -like 'HOLD*' -or
                $state -in @('IDLE', 'READY', 'ALARM', 'STOP', 'STOPPED', 'DOOR', 'SLEEP', 'APP_OFF')
            ) { $seconds } else { 0.0 }
            $unconfirmedSeconds = [math]::Max(0, $seconds - $activeSeconds - $confirmedDowntime)
            $output.Add([pscustomobject]@{
                Date = [string]$current.Date
                Timestamp = $current.Timestamp
                Computer = [string]$current.Computer
                Machine = [string]$current.Machine
                Spindles = [int]$current.Spindles
                Product = Get-CleanLabel ([string]$current.Product)
                ProductConfigured = [bool]$current.ProductConfigured
                Program = Get-CleanProgramName ([string]$current.Program)
                Operation = [string]$current.Operation
                LoadedSeconds = [double]$seconds
                ActiveSeconds = [double]$activeSeconds
                PausedSeconds = [double]$pausedSeconds
                IdleSeconds = [double]$idleSeconds
                AlarmSeconds = [double]$alarmSeconds
                AppOffSeconds = [double]$appOffSeconds
                ConfirmedDowntimeSeconds = [double]$confirmedDowntime
                UnconfirmedSeconds = [double]$unconfirmedSeconds
                SessionStarts = $(if ($sessionStart) { 1 } else { 0 })
            })
        }
    }
    return @($output.ToArray())
}

function Get-NullableHours {
    param([double]$Seconds)
    if ($Seconds -le 0) { return $null }
    return [math]::Round($Seconds / 3600.0, 3)
}

function Get-RussianWeekday {
    param([string]$DateText)
    try {
        $date = [datetime]::ParseExact($DateText, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        $culture = [Globalization.CultureInfo]::GetCultureInfo('ru-RU')
        return $culture.DateTimeFormat.GetDayName($date.DayOfWeek)
    }
    catch { return '' }
}

function Format-RussianDuration {
    param([double]$Seconds)
    if ($Seconds -le 0) { return '' }
    if ($Seconds -lt 3600) { return ('{0} мин' -f [math]::Max(1, [math]::Round($Seconds / 60.0))) }
    $culture = [Globalization.CultureInfo]::GetCultureInfo('ru-RU')
    return ([math]::Round($Seconds / 3600.0, 2).ToString('0.##', $culture) + ' ч')
}

function Build-RussianProgramStats {
    param([object[]]$Intervals)
    $output = New-Object System.Collections.Generic.List[object]
    foreach ($group in @($Intervals | Group-Object { $_.Date + '|' + $_.Machine + '|' + $_.Product + '|' + $_.Operation + '|' + $_.Program })) {
        $rows = @($group.Group)
        $loaded = Sum-Property $rows 'LoadedSeconds'
        $active = Sum-Property $rows 'ActiveSeconds'
        $paused = Sum-Property $rows 'PausedSeconds'
        $idle = Sum-Property $rows 'IdleSeconds'
        $alarm = Sum-Property $rows 'AlarmSeconds'
        $appOff = Sum-Property $rows 'AppOffSeconds'
        $downtime = Sum-Property $rows 'ConfirmedDowntimeSeconds'
        # Derive the unknown bucket as the balance so the three states stay
        # mutually exclusive even while telemetry files are being appended.
        $unconfirmed = [math]::Max(0, $loaded - $active - $downtime)
        $output.Add([pscustomobject][ordered]@{
            'Дата' = $rows[0].Date
            'День недели' = Get-RussianWeekday $rows[0].Date
            'Станок' = $rows[0].Machine
            'Изделие' = $rows[0].Product
            'Операция' = Get-RussianOperationName ([string]$rows[0].Operation)
            'УП / подпрограмма' = $rows[0].Program
            'Запусков УП' = [int](Sum-Property $rows 'SessionStarts')
            'Работа' = Format-RussianDuration $active
            'Простой всего' = Format-RussianDuration $downtime
            'Пауза (жёлтая)' = Format-RussianDuration $paused
            'Ожидание (белая)' = Format-RussianDuration $idle
            'Авария (красная)' = Format-RussianDuration $alarm
            'Инектра выключена' = Format-RussianDuration $appOff
            'УП была загружена' = Format-RussianDuration $loaded
            'Нет подтверждения сигнала' = Format-RussianDuration $unconfirmed
            'Работа, ч (число)' = Get-NullableHours $active
            'Простой, ч (число)' = Get-NullableHours $downtime
            'Статус сигнала' = $(
                if ($active -gt 0 -and $downtime -gt 0) { 'RUN и простой подтверждены контроллером' }
                elseif ($active -gt 0) { 'RUN подтверждён контроллером' }
                elseif ($downtime -gt 0 -and $unconfirmed -le 0) { 'Простой подтверждён контроллером' }
                elseif ($downtime -gt 0) { 'Простой подтверждён частично; есть время без сигнала' }
                else { 'Нет подтверждённого сигнала RUN или простоя' }
            )
        })
    }
    return @($output | Sort-Object @{Expression='Дата';Descending=$true},'Станок','Изделие','Операция','УП / подпрограмма')
}

function Build-RussianDailyStats {
    param([object[]]$Intervals, [object[]]$TechnicalDaily)
    $technical = @{}
    foreach ($row in $TechnicalDaily) {
        $key = [string]$row.Date + '|' + [string]$row.Machine + '|' + (Get-CleanLabel ([string]$row.Product))
        $technical[$key.ToUpperInvariant()] = $row
    }

    $output = New-Object System.Collections.Generic.List[object]
    foreach ($group in @($Intervals | Group-Object { $_.Date + '|' + $_.Machine + '|' + $_.Product })) {
        $rows = @($group.Group)
        $loaded = Sum-Property $rows 'LoadedSeconds'
        $active = Sum-Property $rows 'ActiveSeconds'
        $paused = Sum-Property $rows 'PausedSeconds'
        $idle = Sum-Property $rows 'IdleSeconds'
        $alarm = Sum-Property $rows 'AlarmSeconds'
        $appOff = Sum-Property $rows 'AppOffSeconds'
        $downtime = Sum-Property $rows 'ConfirmedDowntimeSeconds'
        # Derive the unknown bucket as the balance so every report row obeys:
        # loaded = active + confirmed downtime + no confirmed signal.
        $unconfirmed = [math]::Max(0, $loaded - $active - $downtime)
        $configured = @($rows | Where-Object { [bool]$_.ProductConfigured }).Count -gt 0
        $key = ($rows[0].Date + '|' + $rows[0].Machine + '|' + $rows[0].Product).ToUpperInvariant()
        $technicalRow = if ($technical.ContainsKey($key)) { $technical[$key] } else { $null }

        $breakdown = New-Object System.Collections.Generic.List[string]
        foreach ($operationGroup in @($rows | Group-Object Operation)) {
            $operationSeconds = Sum-Property @($operationGroup.Group) 'ActiveSeconds'
            if ($operationSeconds -gt 0) {
                $breakdown.Add(('{0}: {1}' -f (Get-RussianOperationName ([string]$operationGroup.Name)), (Format-RussianDuration $operationSeconds)))
            }
        }

        $commentParts = New-Object System.Collections.Generic.List[string]
        if (-not $configured -and $null -eq $technicalRow) { $commentParts.Add('Черновая УП ещё не найдена или не проанализирована') }
        if ($downtime -gt 0) { $commentParts.Add('Простой подтверждён состоянием контроллера') }
        if ($unconfirmed -gt 300) { $commentParts.Add('Нет свежего сигнала: время не отнесено ни к работе, ни к простою') }

        $pieces = $null
        $batches = $null
        $area = $null
        $piecesPerHour = $null
        if ($null -ne $technicalRow) {
            $batches = [int]$technicalRow.CompletedBatches
            $pieces = [int]$technicalRow.ProducedPieces
            $area = [double](Convert-ToDouble $technicalRow.FinishedAreaM2)
            if ($active -gt 0) { $piecesPerHour = [math]::Round($pieces / ($active / 3600.0), 2) }
        }

        $output.Add([pscustomobject][ordered]@{
            'Дата' = $rows[0].Date
            'День недели' = Get-RussianWeekday $rows[0].Date
            'Станок' = $rows[0].Machine
            'Изделие' = $rows[0].Product
            'Подпрограмм, шт' = @($rows.Program | Sort-Object -Unique).Count
            'Запусков УП' = [int](Sum-Property $rows 'SessionStarts')
            'Работа' = Format-RussianDuration $active
            'Простой всего' = Format-RussianDuration $downtime
            'Пауза (жёлтая)' = Format-RussianDuration $paused
            'Ожидание (белая)' = Format-RussianDuration $idle
            'Авария (красная)' = Format-RussianDuration $alarm
            'Инектра выключена' = Format-RussianDuration $appOff
            'УП была загружена' = Format-RussianDuration $loaded
            'Нет подтверждения сигнала' = Format-RussianDuration $unconfirmed
            'Работа, ч (число)' = Get-NullableHours $active
            'Простой, ч (число)' = Get-NullableHours $downtime
            'Разбивка подтверждённого времени' = $(if ($breakdown.Count -gt 0) { $breakdown -join '; ' } else { '' })
            'Партии' = $batches
            'Шпинделей' = $(if ($null -ne $technicalRow) { [int](Get-PropertyValue $technicalRow 'Spindles' 0) } else { $null })
            'Изделий на шпиндель' = $(if ($null -ne $technicalRow) { [int](Get-PropertyValue $technicalRow 'PiecesPerSpindle' 0) } else { $null })
            'Изделия, шт' = $pieces
            'Ширина изделия, мм' = $(if ($null -ne $technicalRow) { Convert-ToDouble (Get-PropertyValue $technicalRow 'ProductWidthMm' 0) } else { $null })
            'Длина изделия, мм' = $(if ($null -ne $technicalRow) { Convert-ToDouble (Get-PropertyValue $technicalRow 'ProductLengthMm' 0) } else { $null })
            'Высота изделия, мм' = $(if ($null -ne $technicalRow) { Convert-ToDouble (Get-PropertyValue $technicalRow 'ProductHeightMm' 0) } else { $null })
            'Площадь одного изделия, м2' = $(if ($null -ne $technicalRow) { Convert-ToDouble (Get-PropertyValue $technicalRow 'PieceAreaM2' 0) } else { $null })
            'Объём одного изделия, м3' = $(if ($null -ne $technicalRow) { Convert-ToDouble (Get-PropertyValue $technicalRow 'PieceVolumeM3' 0) } else { $null })
            'Готовая площадь, м2' = $area
            'Готовый объём, м3' = $(if ($null -ne $technicalRow) { Convert-ToDouble (Get-PropertyValue $technicalRow 'FinishedVolumeM3' 0) } else { $null })
            'Заготовка Ш×Д×В, мм' = $(if ($null -ne $technicalRow) { '{0}×{1}×{2}' -f (Get-PropertyValue $technicalRow 'MaterialWidthMm' 0), (Get-PropertyValue $technicalRow 'MaterialLengthMm' 0), (Get-PropertyValue $technicalRow 'MaterialHeightMm' 0) } else { '' })
            'Черновая фреза, мм' = $(if ($null -ne $technicalRow) { Convert-ToDouble (Get-PropertyValue $technicalRow 'ToolDiameterMm' 0) } else { $null })
            'Черновая УП' = $(if ($null -ne $technicalRow) { [string](Get-PropertyValue $technicalRow 'RoughingProgram' '') } else { '' })
            'Цепочка операций' = $(if ($null -ne $technicalRow) { [string](Get-PropertyValue $technicalRow 'OperationChain' '') } else { '' })
            'Аномалия: без черновой' = $(if ($null -ne $technicalRow -and [bool](Get-PropertyValue $technicalRow 'DirectFinishingAnomaly' $false)) { 'ДА' } else { '' })
            'Достоверность анализа УП' = $(if ($null -ne $technicalRow) { [string](Get-PropertyValue $technicalRow 'AnalysisConfidence' '') } else { '' })
            'Основание анализа УП' = $(if ($null -ne $technicalRow) { [string](Get-PropertyValue $technicalRow 'AnalysisBasis' '') } else { '' })
            'Производительность, шт/ч' = $piecesPerHour
            'Достоверность' = $(
                if ($active -gt 0 -and $downtime -gt 0) { 'Работа и простой подтверждены' }
                elseif ($active -gt 0) { 'Работа подтверждена контроллером' }
                elseif ($downtime -gt 0 -and $unconfirmed -le 0) { 'Простой подтверждён контроллером' }
                elseif ($downtime -gt 0) { 'Простой подтверждён частично' }
                else { 'Нет подтверждённого RUN или простоя' }
            )
            'Комментарий' = $commentParts -join '; '
        })
    }
    return @($output | Sort-Object @{Expression='Дата';Descending=$true},'Станок','Изделие')
}

function Build-RussianBriefReport {
    param([object[]]$Rows)
    return @($Rows | Where-Object {
        (Convert-ToDouble (Get-PropertyValue $_ 'Работа, ч (число)' 0)) -gt 0 -or
        (Convert-ToDouble (Get-PropertyValue $_ 'Простой, ч (число)' 0)) -gt 0 -or
        (Convert-ToDouble (Get-PropertyValue $_ 'Изделия, шт' 0)) -gt 0
    } | ForEach-Object {
        [pscustomobject][ordered]@{
            'Дата' = $_.'Дата'
            'День недели' = $_.'День недели'
            'Станок' = $_.'Станок'
            'Изделие' = $_.'Изделие'
            'Общее время изготовления' = $_.'Работа'
            'Простой' = $_.'Простой всего'
            'Количество, шт' = $(if ((Convert-ToDouble $_.'Изделия, шт') -gt 0) { [int](Convert-ToDouble $_.'Изделия, шт') } else { $null })
        }
    } | Sort-Object @{Expression='Дата';Descending=$true},'Станок','Изделие')
}

function Build-RussianProductProgramSummary {
    param([object[]]$Rows)
    return @($Rows | Where-Object {
        (Convert-ToDouble (Get-PropertyValue $_ 'Работа, ч (число)' 0)) -gt 0 -or
        (Convert-ToDouble (Get-PropertyValue $_ 'Простой, ч (число)' 0)) -gt 0 -or
        (Convert-ToDouble (Get-PropertyValue $_ 'Изделия, шт' 0)) -gt 0
    } | ForEach-Object {
        [pscustomobject][ordered]@{
            'Дата' = $_.'Дата'
            'День недели' = $_.'День недели'
            'Станок' = $_.'Станок'
            'Изделие' = $_.'Изделие'
            'Подпрограмм, шт' = [int](Convert-ToDouble $_.'Подпрограмм, шт')
            'Запусков УП' = [int](Convert-ToDouble $_.'Запусков УП')
            'Работа' = $_.'Работа'
            'Простой всего' = $_.'Простой всего'
            'Пауза (жёлтая)' = $_.'Пауза (жёлтая)'
            'Ожидание (белая)' = $_.'Ожидание (белая)'
            'Готовых изделий, шт' = $(if ((Convert-ToDouble $_.'Изделия, шт') -gt 0) { [int](Convert-ToDouble $_.'Изделия, шт') } else { $null })
            'Метраж, м2' = $(if ((Convert-ToDouble $_.'Готовая площадь, м2') -gt 0) { Convert-ToDouble $_.'Готовая площадь, м2' } else { $null })
            'Объём, м3' = $(if ((Convert-ToDouble $_.'Готовый объём, м3') -gt 0) { Convert-ToDouble $_.'Готовый объём, м3' } else { $null })
        }
    } | Sort-Object @{Expression='Дата';Descending=$true},'Станок','Изделие')
}

function Build-RussianDailySummary {
    param([object[]]$Rows)
    return @($Rows | Where-Object {
        (Convert-ToDouble (Get-PropertyValue $_ 'Работа, ч (число)' 0)) -gt 0 -or
        (Convert-ToDouble (Get-PropertyValue $_ 'Простой, ч (число)' 0)) -gt 0 -or
        (Convert-ToDouble (Get-PropertyValue $_ 'Изделия, шт' 0)) -gt 0
    } | ForEach-Object {
        [pscustomobject][ordered]@{
            'Дата' = $_.'Дата'
            'День недели' = $_.'День недели'
            'Станок' = $_.'Станок'
            'Изделие' = $_.'Изделие'
            'Отработано' = $_.'Работа'
            'Простой' = $_.'Простой всего'
            'Количество, шт' = $(if ((Convert-ToDouble $_.'Изделия, шт') -gt 0) { [int](Convert-ToDouble $_.'Изделия, шт') } else { $null })
            'Метраж, м2' = $(if ((Convert-ToDouble $_.'Готовая площадь, м2') -gt 0) { Convert-ToDouble $_.'Готовая площадь, м2' } else { $null })
            'Объём, м3' = $(if ((Convert-ToDouble $_.'Готовый объём, м3') -gt 0) { Convert-ToDouble $_.'Готовый объём, м3' } else { $null })
            'Отработано, ч (число)' = $_.'Работа, ч (число)'
            'Простой, ч (число)' = $_.'Простой, ч (число)'
        }
    } | Sort-Object @{Expression='Дата';Descending=$true},'Станок','Изделие')
}

function Get-RussianMonthLabel {
    param([string]$MonthKey)
    try {
        $date = [datetime]::ParseExact(($MonthKey + '-01'), 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        return $date.ToString('MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo('ru-RU'))
    }
    catch { return $MonthKey }
}

function Build-RussianMonthlySummary {
    param([object[]]$Rows)
    $output = New-Object System.Collections.Generic.List[object]
    foreach ($group in @($Rows | Group-Object { ([string]$_.'Дата').Substring(0,7) + '|' + [string]$_.'Станок' + '|' + [string]$_.'Изделие' })) {
        $items = @($group.Group)
        $monthKey = ([string]$items[0].'Дата').Substring(0,7)
        $workHours = Sum-Property $items 'Работа, ч (число)'
        $downtimeHours = Sum-Property $items 'Простой, ч (число)'
        $quantity = [int](Sum-Property $items 'Изделия, шт')
        $area = [math]::Round((Sum-Property $items 'Готовая площадь, м2'), 3)
        $volume = [math]::Round((Sum-Property $items 'Готовый объём, м3'), 5)
        if ($workHours -le 0 -and $downtimeHours -le 0 -and $quantity -le 0 -and $area -le 0 -and $volume -le 0) { continue }
        $output.Add([pscustomobject][ordered]@{
            'Месяц' = Get-RussianMonthLabel $monthKey
            'Период' = $monthKey
            'Станок' = $items[0].'Станок'
            'Изделие' = $items[0].'Изделие'
            'Отработано' = Format-RussianDuration ($workHours * 3600.0)
            'Простой' = Format-RussianDuration ($downtimeHours * 3600.0)
            'Количество, шт' = $(if ($quantity -gt 0) { $quantity } else { $null })
            'Метраж, м2' = $(if ($area -gt 0) { $area } else { $null })
            'Объём, м3' = $(if ($volume -gt 0) { $volume } else { $null })
            'Отработано, ч (число)' = $(if ($workHours -gt 0) { [math]::Round($workHours, 3) } else { $null })
            'Простой, ч (число)' = $(if ($downtimeHours -gt 0) { [math]::Round($downtimeHours, 3) } else { $null })
        })
    }
    return @($output | Sort-Object @{Expression='Период';Descending=$true},'Станок','Изделие')
}

function Build-UnconfiguredProducts {
    param([object[]]$Intervals)
    $output = New-Object System.Collections.Generic.List[object]
    foreach ($group in @($Intervals | Where-Object { -not [bool]$_.ProductConfigured } | Group-Object Product)) {
        $rows = @($group.Group)
        $output.Add([pscustomobject][ordered]@{
            'Изделие' = $rows[0].Product
            'Станки' = (@($rows.Machine | Sort-Object -Unique) -join ', ')
            'Первое наблюдение' = (($rows | Measure-Object -Property Timestamp -Minimum).Minimum).ToString('yyyy-MM-dd HH:mm')
            'Последнее наблюдение' = (($rows | Measure-Object -Property Timestamp -Maximum).Maximum).ToString('yyyy-MM-dd HH:mm')
            'УП / подпрограмм, шт' = @($rows.Program | Sort-Object -Unique).Count
            'Что требуется' = 'Указать изделий на шпиндель, размер изделия и шаблон финальной УП'
        })
    }
    return @($output | Sort-Object 'Изделие')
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
    $maxGap = [double]$Config.MaxTelemetryIntervalSeconds
    if ($maxGap -le 0) { $maxGap = 150 }
    foreach ($group in @($Telemetry | Group-Object { $_.Date + '|' + $_.Machine + '|' + $_.Computer })) {
        $rows = @($group.Group | Sort-Object Timestamp)
        $rule = Get-MachineRule $rows[0].Machine '' $rows[0].Computer
        $scheduled = Get-ScheduledMinutes ([datetime]::ParseExact($rows[0].Date, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)) $rule
        $running = 0.0; $paused = 0.0; $idle = 0.0; $alarm = 0.0
        $unknown = 0.0; $appOff = 0.0; $other = 0.0; $observed = 0.0
        for ($index = 0; $index -lt ($rows.Count - 1); $index++) {
            $seconds = ($rows[$index + 1].Timestamp - $rows[$index].Timestamp).TotalSeconds
            if ($seconds -le 0 -or $seconds -gt $maxGap) { continue }
            $observed += $seconds
            $state = ([string]$rows[$index].State).ToUpperInvariant()
            if ($state -eq 'RUN') { $running += $seconds }
            elseif ($state -like 'HOLD*') { $paused += $seconds }
            elseif ($state -eq 'ALARM') { $alarm += $seconds }
            elseif ($state -in @('IDLE','READY','STOP','STOPPED','DOOR','SLEEP')) { $idle += $seconds }
            elseif ($state -eq 'APP_OFF' -or -not [bool]$rows[$index].InectraRunning) { $appOff += $seconds }
            elseif ($state -eq 'PROGRAM_LOADED_UNKNOWN') { $unknown += $seconds }
            else { $other += $seconds }
        }
        $scheduledSeconds = $scheduled * 60.0
        $noSignal = [math]::Max(0, $scheduledSeconds - $observed)
        $confirmedDowntime = $paused + $idle + $alarm + $appOff
        $output.Add([pscustomobject][ordered]@{
            Date = $rows[0].Date
            'Дата' = $rows[0].Date
            'День недели' = Get-RussianWeekday $rows[0].Date
            Machine = $rows[0].Machine
            'Станок' = $rows[0].Machine
            ScheduledHours = [math]::Round($scheduled / 60.0, 3)
            RunningObservedHours = [math]::Round($running / 3600.0, 3)
            PausedHours = [math]::Round($paused / 3600.0, 3)
            IdleObservedHours = [math]::Round($idle / 3600.0, 3)
            AlarmHours = [math]::Round($alarm / 3600.0, 3)
            ProgramLoadedUnknownHours = [math]::Round(($unknown + $other) / 3600.0, 3)
            AppOffHours = [math]::Round($appOff / 3600.0, 3)
            NoSignalHours = [math]::Round($noSignal / 3600.0, 3)
            ConfirmedDowntimeHours = [math]::Round($confirmedDowntime / 3600.0, 3)
            'Работа' = Format-RussianDuration $running
            'Простой всего' = Format-RussianDuration $confirmedDowntime
            'Пауза (жёлтая)' = Format-RussianDuration $paused
            'Ожидание (белая)' = Format-RussianDuration $idle
            'Авария (красная)' = Format-RussianDuration $alarm
            'Инектра выключена' = Format-RussianDuration $appOff
            'Нет сигнала' = Format-RussianDuration $noSignal
            'Работа, ч (число)' = Get-NullableHours $running
            'Простой, ч (число)' = Get-NullableHours $confirmedDowntime
            'Пауза, ч (число)' = Get-NullableHours $paused
            'Ожидание, ч (число)' = Get-NullableHours $idle
            'Авария, ч (число)' = Get-NullableHours $alarm
            TelemetrySamples = $rows.Count
        })
    }
    return @($output | Sort-Object @{Expression='Date';Descending=$true}, Machine)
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
    $temporary = $Path + ('.{0}.tmp' -f $PID)
    try {
        if ($Rows.Count -gt 0) {
            $Rows | Export-Csv -LiteralPath $temporary -Delimiter ';' -NoTypeInformation -Encoding UTF8
        }
        else {
            '' | Set-Content -LiteralPath $temporary -Encoding UTF8
        }
        Move-Item -LiteralPath $temporary -Destination $Path -Force
    }
    catch {
        # Excel locks an opened CSV. One locked report must not prevent all
        # other reports from being rebuilt.
        Write-ServerLog ('Report export skipped (file may be open): ' + $Path + ': ' + $_.Exception.Message)
    }
    finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    }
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
    $script:ProjectAnalysisCache = @{}
    $script:MachineRules = Read-Rules ([string]$Config.MachineConfigPath)
    $script:ProductRules = Read-Rules ([string]$Config.ProductConfigPath)
    $script:OperationRules = Read-Rules ([string]$Config.OperationConfigPath)

    # Build the operator-facing telemetry reports first. G-code analysis of the
    # historical event archive can be slow on the network share and must not
    # delay fresh work/downtime figures.
    $telemetry = @(Import-Telemetry)
    $intervals = @(Build-TelemetryIntervals $telemetry)
    $russianDaily = @(Build-RussianDailyStats $intervals @())
    $russianPrograms = @(Build-RussianProgramStats $intervals)
    $unconfiguredProducts = @(Build-UnconfiguredProducts $intervals)
    $downtime = @(Build-DowntimeDaily $telemetry)
    Export-CsvSafe $russianDaily (Join-Path $ReportsRoot 'Статистика_по_изделиям_данные.csv')
    Export-CsvSafe $russianPrograms (Join-Path $ReportsRoot 'Время_по_УП_данные.csv')
    Export-CsvSafe $russianDaily (Join-Path $ReportsRoot 'Статистика_по_изделиям.csv')
    Export-CsvSafe $russianPrograms (Join-Path $ReportsRoot 'Время_по_УП.csv')
    Export-CsvSafe $unconfiguredProducts (Join-Path $ReportsRoot 'Ненастроенные_изделия.csv')
    Export-CsvSafe $downtime (Join-Path $ReportsRoot 'downtime_daily.csv')
    Export-CsvSafe $downtime (Join-Path $ReportsRoot 'Простои_станков.csv')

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

    # Reapply configured production quantities after event/G-code analysis.
    $russianDaily = @(Build-RussianDailyStats $intervals $daily)
    Export-CsvSafe $russianDaily (Join-Path $ReportsRoot 'Статистика_по_изделиям_данные.csv')
    Export-CsvSafe $russianDaily (Join-Path $ReportsRoot 'Статистика_по_изделиям.csv')
    $briefReport = @(Build-RussianBriefReport $russianDaily)
    $productProgramSummary = @(Build-RussianProductProgramSummary $russianDaily)
    $dailySummaryReport = @(Build-RussianDailySummary $russianDaily)
    $monthlySummaryReport = @(Build-RussianMonthlySummary $russianDaily)
    Export-CsvSafe $briefReport (Join-Path $ReportsRoot 'Краткий_отчёт.csv')
    Export-CsvSafe $productProgramSummary (Join-Path $ReportsRoot 'Итоги_УП_по_изделиям.csv')
    Export-CsvSafe $dailySummaryReport (Join-Path $ReportsRoot 'Сводка_по_дням.csv')
    Export-CsvSafe $monthlySummaryReport (Join-Path $ReportsRoot 'Сводка_за_месяц.csv')
    $excelBuilder = Join-Path $InstallRoot 'Build-ExcelReport.ps1'
    if (Test-Path -LiteralPath $excelBuilder) {
        try {
            $centralWorkbook = Join-Path $ReportsRoot 'Отчёт Инектра.xlsx'
            & $excelBuilder -ReportsRoot $ReportsRoot -OutputPath $centralWorkbook | Out-Null
            $desktopRoot = [Environment]::GetFolderPath('Desktop')
            if ($desktopRoot) { Copy-Item -LiteralPath $centralWorkbook -Destination (Join-Path $desktopRoot 'Отчёт Инектра.xlsx') -Force }
        }
        catch { Write-ServerLog ('Excel report build failed: ' + $_.Exception.Message) }
    }
    Build-Dashboard $daily $downtime

    $status = [ordered]@{
        GeneratedAtIso = [DateTimeOffset]::Now.ToString('o')
        ServerVersion = $ServerVersion
        EventCount = $events.Count
        OperationRecordCount = $records.Count
        DailyRowCount = $daily.Count
        TelemetryCount = $telemetry.Count
        TelemetryIntervalCount = $intervals.Count
        RussianDailyRowCount = $russianDaily.Count
        RussianProgramRowCount = $russianPrograms.Count
        BriefReportRowCount = $briefReport.Count
        MonthlySummaryRowCount = $monthlySummaryReport.Count
        UnconfiguredProductCount = $unconfiguredProducts.Count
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
