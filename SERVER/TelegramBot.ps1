param(
    [ValidateSet('Run', 'Once', 'Render')]
    [string]$Mode = 'Run',
    [string]$ConfigPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$BotVersion = '1.5.1'
$InstallRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $InstallRoot 'telegram-config.json' }

function Get-DefaultInputRoot {
    $share = ([string][char]0x0443) + ([string][char]0x043F)
    return '\\192.168.31.185\' + $share + '\_INECTRA_MONITOR'
}

$Config = [ordered]@{
    BotToken = ''
    ChatIds = @()
    InputRoot = Get-DefaultInputRoot
    OfflineAfterSeconds = 180
    ScanSeconds = 20
    LongPollSeconds = 20
    SendChangeNotifications = $true
    SummaryTimes = @('08:00', '20:00')
    ExpectedMachines = @('ТИТАН', 'ДРАКОН', 'ХИМЕРА', 'ОРЁЛ', 'ПЕГАС')
    ScreenshotWaitSeconds = 45
}

if (Test-Path -LiteralPath $ConfigPath) {
    $storedConfig = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($property in $storedConfig.PSObject.Properties) {
        $Config[$property.Name] = $property.Value
    }
}

$DataRoot = $InstallRoot
$StatePath = Join-Path $DataRoot 'telegram-state.json'
$PidPath = Join-Path $DataRoot 'telegram-bot.pid'
$LogPath = Join-Path $DataRoot 'telegram-bot.log'
$Computer = $env:COMPUTERNAME

function Write-BotLog {
    param([string]$Message)
    try {
        ('{0} {1}' -f ([DateTimeOffset]::Now.ToString('o')), $Message) |
            Add-Content -LiteralPath $LogPath -Encoding UTF8
    }
    catch {}
}

function Save-JsonAtomic {
    param([object]$Value, [string]$Path)
    $temporary = $Path + '.tmp'
    $Value | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $temporary -Encoding UTF8
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}

function Get-DefaultState {
    return [ordered]@{
        UpdateOffset = 0
        Initialized = $false
        LastSummaryKey = ''
        Machines = @()
    }
}

function Load-State {
    $result = Get-DefaultState
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $stored = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($property in $stored.PSObject.Properties) {
                if ($result.Contains($property.Name)) { $result[$property.Name] = $property.Value }
            }
        }
        catch { Write-BotLog ('State reset: ' + $_.Exception.Message) }
    }
    return $result
}

$script:State = Load-State

function Get-Value {
    param([object]$Object, [string]$Name, [object]$Default = '')
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Resolve-MachineName {
    param([string]$Name, [string]$Folder, [string]$ComputerName)
    # A loaded program can come from another machine's network folder. The
    # physical workstation identity is authoritative for monitoring.
    switch ($ComputerName.Trim().ToUpperInvariant()) {
        'DESKTOP-H0S7871' { return 'ТИТАН' }
        'DESKTOP-RV5VSN8' { return 'ДРАКОН' }
        'DESKTOP-H79J8CU' { return 'ХИМЕРА' }
        'DESKTOP-V0OIELV' { return 'ОРЁЛ' }
        'DESKTOP-LJR4B9J' { return 'ПЕГАС' }
    }
    $text = ($Name + ' ' + $Folder + ' ' + $ComputerName).ToUpperInvariant()
    if ($text -match 'ТИТАН|TITAN') { return 'ТИТАН' }
    if ($text -match 'ДРАКОН|DRAKON') { return 'ДРАКОН' }
    if ($text -match 'ХИМЕРА|KHIMERA|CHIMERA') { return 'ХИМЕРА' }
    if ($text -match 'ОРЕЛ|ОРЁЛ|OREL|EAGLE') { return 'ОРЁЛ' }
    if ($text -match 'ПЕГАС|PEGAS|PEGASUS') { return 'ПЕГАС' }
    if ($Name) { return $Name.Trim().ToUpperInvariant() }
    return $ComputerName
}

function Get-MachineOrder {
    param([string]$Name)
    switch ($Name) {
        'ТИТАН' { return 1 }
        'ДРАКОН' { return 2 }
        'ХИМЕРА' { return 3 }
        'ОРЁЛ' { return 4 }
        'ПЕГАС' { return 5 }
        default { return 99 }
    }
}

function Clean-DisplayName {
    param([string]$Value)
    if (-not $Value) { return '—' }
    $clean = $Value.Trim()
    $clean = $clean -replace '^[\s=_-]+', ''
    $clean = $clean -replace '[\s=_-]+$', ''
    if (-not $clean) { return '—' }
    return $clean
}

function Get-AgeText {
    param([double]$AgeSeconds)
    if ([double]::IsPositiveInfinity($AgeSeconds)) { return 'никогда' }
    if ($AgeSeconds -lt 60) { return ('{0} сек назад' -f [math]::Max(0, [math]::Round($AgeSeconds))) }
    if ($AgeSeconds -lt 3600) { return ('{0} мин назад' -f [math]::Round($AgeSeconds / 60)) }
    return ('{0:N1} ч назад' -f ($AgeSeconds / 3600))
}

function Get-ElapsedSeconds {
    param([string]$StartIso, [DateTimeOffset]$EndTime = [DateTimeOffset]::Now)
    if (-not $StartIso) { return -1 }
    try { return [math]::Max(0, ($EndTime - [DateTimeOffset]::Parse($StartIso)).TotalSeconds) }
    catch { return -1 }
}

function Get-DurationText {
    param([double]$Seconds)
    if ($Seconds -lt 0) { return '—' }
    $minutes = [int][math]::Floor($Seconds / 60)
    if ($minutes -lt 1) { return 'меньше минуты' }
    $days = [int][math]::Floor($minutes / 1440)
    $hours = [int][math]::Floor(($minutes % 1440) / 60)
    $remainingMinutes = $minutes % 60
    if ($days -gt 0) { return ('{0} д {1} ч {2} мин' -f $days, $hours, $remainingMinutes) }
    if ($hours -gt 0) { return ('{0} ч {1} мин' -f $hours, $remainingMinutes) }
    return ('{0} мин' -f $remainingMinutes)
}

function Get-StateInfo {
    param([object]$Heartbeat, [double]$AgeSeconds)
    if ($null -eq $Heartbeat -or $AgeSeconds -gt [double]$Config.OfflineAfterSeconds) {
        return [pscustomobject]@{ Code='OFFLINE'; Label='🔴 НЕТ СВЯЗИ'; Group='PROBLEM' }
    }
    if (-not [bool](Get-Value $Heartbeat 'InectraRunning' $false)) {
        return [pscustomobject]@{ Code='APP_OFF'; Label='⚫ INECTRA ВЫКЛЮЧЕНА'; Group='PROBLEM' }
    }
    $observed = ([string](Get-Value $Heartbeat 'ObservedState' '')).ToUpperInvariant()
    if ($observed -eq 'RUN') { return [pscustomobject]@{ Code='WORKING'; Label='🟢 РАБОТАЕТ'; Group='WORKING' } }
    if ($observed -like 'HOLD*') { return [pscustomobject]@{ Code='PAUSED'; Label='🟠 ПАУЗА'; Group='STOPPED' } }
    if ($observed -eq 'ALARM') { return [pscustomobject]@{ Code='ALARM'; Label='🔴 АВАРИЯ'; Group='PROBLEM' } }
    if ($observed -in @('JOG','HOME','CHECK')) { return [pscustomobject]@{ Code='MANUAL'; Label=('🟢 РАБОТАЕТ ({0})' -f $observed); Group='WORKING' } }
    if ($observed -in @('IDLE','DOOR','SLEEP')) { return [pscustomobject]@{ Code='STOPPED'; Label='🟡 СТОИТ'; Group='STOPPED' } }
    $program = [string](Get-Value $Heartbeat 'Program' '')
    if ($program) { return [pscustomobject]@{ Code='LOADED_UNKNOWN'; Label='🟡 УП ЗАГРУЖЕНА, ХОД НЕ ПОДТВЕРЖДЁН'; Group='STOPPED' } }
    return [pscustomobject]@{ Code='READY'; Label='⚪ ГОТОВ, УП НЕ ЗАГРУЖЕНА'; Group='STOPPED' }
}

function Get-MachineSnapshots {
    $now = [DateTimeOffset]::Now
    $latest = @{}
    $previous = @{}
    foreach ($row in @($script:State.Machines)) {
        $previousName = [string](Get-Value $row 'Name' '')
        if ($previousName) { $previous[$previousName] = $row }
    }
    if (Test-Path -LiteralPath ([string]$Config.InputRoot)) {
        foreach ($file in @(Get-ChildItem -LiteralPath ([string]$Config.InputRoot) -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'heartbeat.json' })) {
            if (-not (Test-Path -LiteralPath $file)) { continue }
            try {
                $heartbeat = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
                $timestamp = [DateTimeOffset]::Parse([string](Get-Value $heartbeat 'TimestampIso' ''))
                $name = Resolve-MachineName ([string](Get-Value $heartbeat 'MachineName' '')) ([string](Get-Value $heartbeat 'MachineFolder' '')) ([string](Get-Value $heartbeat 'Computer' ''))
                $uiHeartbeat = $null
                $uiHeartbeatToken = ''
                $uiHeartbeatSeen = $now
                $uiPath = Join-Path (Split-Path -Parent $file) 'ui-heartbeat.json'
                if (Test-Path -LiteralPath $uiPath) {
                    try {
                        $uiHeartbeat = Get-Content -LiteralPath $uiPath -Raw -Encoding UTF8 | ConvertFrom-Json
                        $uiHeartbeatToken = [string](Get-Value $uiHeartbeat 'TimestampIso' '')
                    }
                    catch { Write-BotLog ('UI heartbeat read failed: ' + $_.Exception.Message) }
                }
                $heartbeatToken = [string](Get-Value $heartbeat 'TimestampIso' '')
                $heartbeatSeen = $now
                if ($previous.ContainsKey($name)) {
                    $oldToken = [string](Get-Value $previous[$name] 'HeartbeatToken' '')
                    $oldSeenIso = [string](Get-Value $previous[$name] 'HeartbeatSeenIso' '')
                    if ($oldToken -eq $heartbeatToken -and $oldSeenIso) {
                        try { $heartbeatSeen = [DateTimeOffset]::Parse($oldSeenIso) } catch {}
                    }
                    $oldUiToken = [string](Get-Value $previous[$name] 'UiHeartbeatToken' '')
                    $oldUiSeenIso = [string](Get-Value $previous[$name] 'UiHeartbeatSeenIso' '')
                    if ($oldUiToken -eq $uiHeartbeatToken -and $oldUiSeenIso) {
                        try { $uiHeartbeatSeen = [DateTimeOffset]::Parse($oldUiSeenIso) } catch {}
                    }
                }
                # Freshness is measured by when this bot observed a new heartbeat,
                # not by the CNC PC clock. Several stations have clock skew.
                $age = [math]::Max(0, ($now - $heartbeatSeen).TotalSeconds)
                $uiAge = if ($uiHeartbeatToken) { [math]::Max(0, ($now - $uiHeartbeatSeen).TotalSeconds) } else { [double]::PositiveInfinity }
                $effectiveAge = [math]::Min($age, $uiAge)
                if (-not $latest.ContainsKey($name) -or $timestamp -gt $latest[$name].Timestamp) {
                    $uiObservedState = ([string](Get-Value $uiHeartbeat 'UiState' '')).ToUpperInvariant()
                    $uiStateFresh = $uiAge -le [double]$Config.OfflineAfterSeconds -and $uiObservedState -in @('RUN','HOLD','IDLE','ALARM')
                    $stateInfo = if ($uiStateFresh) { Get-StateInfo $uiHeartbeat $uiAge } else { Get-StateInfo $heartbeat $age }
                    $clientState = $null
                    $statePath = Join-Path (Split-Path -Parent $file) 'state.json'
                    if (Test-Path -LiteralPath $statePath) {
                        try { $clientState = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json }
                        catch { Write-BotLog ('Client state read failed: ' + $_.Exception.Message) }
                    }

                    $programStartIso = [string](Get-Value $clientState 'ProgramStartIso' '')
                    $cycleStartIso = [string](Get-Value $clientState 'CycleStartIso' '')
                    $cycleId = [string](Get-Value $clientState 'CycleId' '')
                    $controllerState = ([string](Get-Value $clientState 'ControllerState' '')).ToUpperInvariant()
                    $controllerObservedIso = [string](Get-Value $clientState 'ControllerObservedIso' '')
                    $controllerFresh = $false
                    if ($controllerObservedIso) {
                        try {
                            $controllerAgeOnMachine = ($timestamp - [DateTimeOffset]::Parse($controllerObservedIso)).TotalSeconds
                            $controllerFresh = $controllerAgeOnMachine -ge 0 -and $controllerAgeOnMachine -le 180
                        }
                        catch {}
                    }
                    $online = $effectiveAge -le [double]$Config.OfflineAfterSeconds
                    if (-not $uiStateFresh -and $online -and $controllerFresh -and [bool](Get-Value $heartbeat 'InectraRunning' $false)) {
                        if ($cycleId -and $cycleStartIso) {
                            if ($controllerState -like 'HOLD*') {
                                $stateInfo = [pscustomobject]@{ Code='PAUSED'; Label='🟠 ПАУЗА'; Group='STOPPED' }
                            }
                            else {
                                $stateInfo = [pscustomobject]@{ Code='WORKING'; Label='🟢 РАБОТАЕТ'; Group='WORKING' }
                            }
                        }
                        elseif ($controllerState -eq 'IDLE') {
                            $stateInfo = [pscustomobject]@{ Code='STOPPED'; Label='🟡 СТОИТ'; Group='STOPPED' }
                        }
                        elseif ($controllerState -eq 'ALARM') {
                            $stateInfo = [pscustomobject]@{ Code='ALARM'; Label='🔴 АВАРИЯ'; Group='PROBLEM' }
                        }
                    }

                    # Program/cycle timestamps originate on the same CNC PC, so use
                    # its heartbeat timestamp for elapsed durations as well.
                    $durationEnd = $timestamp
                    $programElapsedSeconds = Get-ElapsedSeconds $programStartIso $durationEnd
                    $cycleElapsedSeconds = Get-ElapsedSeconds $cycleStartIso $durationEnd
                    $stateElapsedSeconds = Get-ElapsedSeconds $controllerObservedIso $durationEnd
                    $uiStateSinceIso = ''
                    if ($uiStateFresh) {
                        $uiStateSince = $now
                        if ($previous.ContainsKey($name) -and [string](Get-Value $previous[$name] 'StateCode' '') -eq [string]$stateInfo.Code) {
                            $oldUiStateSinceIso = [string](Get-Value $previous[$name] 'UiStateSinceIso' '')
                            if ($oldUiStateSinceIso) {
                                try { $uiStateSince = [DateTimeOffset]::Parse($oldUiStateSinceIso) } catch {}
                            }
                        }
                        $uiStateSinceIso = $uiStateSince.ToString('o')
                        $stateElapsedSeconds = [math]::Max(0, ($now - $uiStateSince).TotalSeconds)
                    }
                    $latest[$name] = [pscustomobject][ordered]@{
                        Name = $name
                        Order = Get-MachineOrder $name
                        StateCode = $stateInfo.Code
                        StateLabel = $stateInfo.Label
                        StateGroup = $stateInfo.Group
                        Product = Clean-DisplayName ([string](Get-Value $heartbeat 'Product' ''))
                        Program = Clean-DisplayName ([string](Get-Value $heartbeat 'Program' ''))
                        AgeSeconds = $effectiveAge
                        AgeText = Get-AgeText $effectiveAge
                        Timestamp = $timestamp
                        HeartbeatToken = $heartbeatToken
                        HeartbeatSeenIso = $heartbeatSeen.ToString('o')
                        UiHeartbeatToken = $uiHeartbeatToken
                        UiHeartbeatSeenIso = $uiHeartbeatSeen.ToString('o')
                        UiStateSinceIso = $uiStateSinceIso
                        ClientVersion = $(if ($uiStateFresh) { [string](Get-Value $uiHeartbeat 'ClientVersion' '') } else { [string](Get-Value $heartbeat 'ClientVersion' '') })
                        ProgramStartIso = $programStartIso
                        ProgramElapsedText = Get-DurationText $programElapsedSeconds
                        CycleStartIso = $cycleStartIso
                        CycleElapsedText = Get-DurationText $cycleElapsedSeconds
                        StateElapsedText = Get-DurationText $stateElapsedSeconds
                    }
                }
            }
            catch { Write-BotLog ('Heartbeat read failed: ' + $_.Exception.Message) }
        }
    }

    foreach ($expected in @($Config.ExpectedMachines)) {
        $name = Resolve-MachineName ([string]$expected) '' ''
        if (-not $latest.ContainsKey($name)) {
            $stateInfo = Get-StateInfo $null ([double]::PositiveInfinity)
            $latest[$name] = [pscustomobject][ordered]@{
                Name = $name
                Order = Get-MachineOrder $name
                StateCode = $stateInfo.Code
                StateLabel = $stateInfo.Label
                StateGroup = $stateInfo.Group
                Product = '—'
                Program = '—'
                AgeSeconds = [double]::PositiveInfinity
                AgeText = 'никогда'
                Timestamp = $null
                HeartbeatToken = ''
                HeartbeatSeenIso = ''
                UiHeartbeatToken = ''
                UiHeartbeatSeenIso = ''
                UiStateSinceIso = ''
                ClientVersion = ''
                ProgramStartIso = ''
                ProgramElapsedText = '—'
                CycleStartIso = ''
                CycleElapsedText = '—'
                StateElapsedText = '—'
            }
        }
    }
    return @($latest.Values | Sort-Object Order, Name)
}

function Get-ActivityDurationLine {
    param([object]$Machine)
    switch ([string]$Machine.StateCode) {
        'WORKING' { return ('Фрезеруется: {0}' -f $Machine.CycleElapsedText) }
        'PAUSED' {
            if ($Machine.StateElapsedText -ne '—') { return ('На паузе: {0} | цикл: {1}' -f $Machine.StateElapsedText, $Machine.CycleElapsedText) }
            return ('Цикл длится: {0}' -f $Machine.CycleElapsedText)
        }
        'STOPPED' {
            if ($Machine.StateElapsedText -ne '—') { return ('Стоит: {0}' -f $Machine.StateElapsedText) }
            return 'Стоит: длительность пока неизвестна'
        }
        'ALARM' {
            if ($Machine.StateElapsedText -ne '—') { return ('Авария: {0}' -f $Machine.StateElapsedText) }
            return 'Авария: длительность пока неизвестна'
        }
        'LOADED_UNKNOWN' { return 'Ход: RUN не подтверждён' }
        'OFFLINE' { return '' }
        'APP_OFF' { return 'INECTRA выключена' }
        default { return '' }
    }
}

function Format-Details {
    param([object[]]$Machines)
    $working = @($Machines | Where-Object { $_.StateGroup -eq 'WORKING' }).Count
    $stopped = @($Machines | Where-Object { $_.StateGroup -eq 'STOPPED' }).Count
    $problems = @($Machines | Where-Object { $_.StateGroup -eq 'PROBLEM' }).Count
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('🏭 СТАНКИ • {0}' -f (Get-Date -Format 'dd.MM.yyyy HH:mm')))
    $lines.Add(('Работают: {0} | Стоят: {1} | Проблемы/офлайн: {2}' -f $working, $stopped, $problems))
    foreach ($machine in $Machines) {
        $lines.Add('')
        $lines.Add(('{0} — {1}' -f $machine.Name, $machine.StateLabel))
        $lines.Add(('Изделие: {0}' -f $machine.Product))
        $lines.Add(('УП: {0}' -f $machine.Program))
        if ($machine.ProgramElapsedText -ne '—') {
            if ($machine.StateCode -eq 'OFFLINE') { $lines.Add(('УП была загружена: {0} на момент потери связи' -f $machine.ProgramElapsedText)) }
            else { $lines.Add(('УП загружена: {0}' -f $machine.ProgramElapsedText)) }
        }
        $activityLine = Get-ActivityDurationLine $machine
        if ($activityLine) { $lines.Add($activityLine) }
        $lines.Add(('Сигнал: {0}' -f $machine.AgeText))
    }
    return ($lines -join "`n")
}

function Get-CompactProgram {
    param([string]$Value)
    if (-not $Value -or $Value -eq '—') { return '' }
    $text = Clean-DisplayName $Value
    $text = $text -replace '(?i)\.tap$', ''
    $text = $text -replace '(?i)\(?\bRUSLAN\b\)?', ''
    $text = $text -replace '_+', ' '
    $text = $text -replace '\s+', ' '
    $text = $text.Trim(' ', '-', '=')

    $operation = ''
    if ($text -match '(?i)чернов') { $operation = 'черновая' }
    elseif ($text -match '(?i)чистов') { $operation = 'чистовая' }
    elseif ($text -match '(?i)доработ') { $operation = 'доработка' }

    $parts = @($text -split '\s+-\s+' | Where-Object { $_ })
    $compact = $text
    if ($parts.Count -gt 1 -and $parts[0].Length -ge 7) {
        $compact = $parts[0].Trim()
        if ($operation -and $compact -notmatch ('(?i)' + [regex]::Escape($operation))) {
            $compact += (' · ' + $operation)
        }
    }
    $compact = ($compact -replace '\s+', ' ').Trim()
    if ($compact.Length -gt 38) { $compact = $compact.Substring(0, 37).TrimEnd() + '…' }
    return $compact
}

function Get-CompactStateIcon {
    param([string]$Code)
    switch ($Code) {
        'WORKING' { return '🟢' }
        'MANUAL' { return '🟢' }
        'PAUSED' { return '⏸' }
        'LOADED_UNKNOWN' { return '🟡' }
        'STOPPED' { return '⚪' }
        'READY' { return '⚪' }
        'APP_OFF' { return '⚫' }
        default { return '🔴' }
    }
}

function Get-CompactStateText {
    param([object]$Machine)
    switch ([string]$Machine.StateCode) {
        'WORKING' {
            if ($Machine.CycleElapsedText -ne '—') { return ('работает · {0}' -f $Machine.CycleElapsedText) }
            return 'работает'
        }
        'MANUAL' { return 'ручное управление' }
        'PAUSED' {
            if ($Machine.StateElapsedText -ne '—') { return ('пауза · {0}' -f $Machine.StateElapsedText) }
            return 'пауза'
        }
        'LOADED_UNKNOWN' {
            if ($Machine.ProgramElapsedText -ne '—') { return ('УП загружена · {0}' -f $Machine.ProgramElapsedText) }
            return 'УП загружена'
        }
        'STOPPED' {
            if ($Machine.StateElapsedText -ne '—') { return ('стоит · {0}' -f $Machine.StateElapsedText) }
            return 'стоит'
        }
        'READY' { return 'готов' }
        'APP_OFF' { return 'INECTRA выключена' }
        'OFFLINE' { return ('нет связи · {0}' -f $Machine.AgeText) }
        'ALARM' { return 'авария' }
        default { return ([string]$Machine.StateLabel -replace '^[^\p{L}]+\s*', '') }
    }
}

function Format-Status {
    param([object[]]$Machines)
    $online = @($Machines | Where-Object { $_.StateCode -ne 'OFFLINE' }).Count
    $working = @($Machines | Where-Object { $_.StateGroup -eq 'WORKING' }).Count
    $stopped = @($Machines | Where-Object { $_.StateGroup -eq 'STOPPED' }).Count
    $problems = @($Machines | Where-Object { $_.StateGroup -eq 'PROBLEM' }).Count
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('🏭 INECTRA · {0}' -f (Get-Date -Format 'dd.MM HH:mm')))
    $lines.Add(('📡 {0}/{1} онлайн  ·  ⚙️ {2} работают  ·  ⏸ {3} стоят  ·  🔴 {4}' -f $online, $Machines.Count, $working, $stopped, $problems))
    $lines.Add('')
    foreach ($machine in $Machines) {
        $icon = Get-CompactStateIcon ([string]$machine.StateCode)
        $stateText = Get-CompactStateText $machine
        $lines.Add(('{0} {1} · {2}' -f $icon, $machine.Name, $stateText))
        $details = New-Object System.Collections.Generic.List[string]
        if ($machine.Product -and $machine.Product -ne '—') { $details.Add([string]$machine.Product) }
        $shortProgram = Get-CompactProgram ([string]$machine.Program)
        if ($shortProgram) { $details.Add($shortProgram) }
        if ($details.Count -gt 0) { $lines.Add(('   ' + ($details -join ' · '))) }
    }
    return ($lines -join "`n")
}

function Format-Work {
    param([object[]]$Machines)
    $lines = @('⚙️ СОСТОЯНИЕ СТАНКОВ')
    foreach ($machine in $Machines) {
        $activityLine = Get-ActivityDurationLine $machine
        $lines += ('{0}: {1}' -f $machine.Name, $machine.StateLabel)
        if ($activityLine) { $lines += ('  {0}' -f $activityLine) }
    }
    return ($lines -join "`n")
}

function Format-Loaded {
    param([object[]]$Machines)
    $lines = @('📂 ЧТО ЗАГРУЖЕНО')
    foreach ($machine in $Machines) {
        $lines += ''
        $lines += ('{0}: {1}' -f $machine.Name, $machine.Product)
        $lines += ('УП: {0}' -f $machine.Program)
    }
    return ($lines -join "`n")
}

function Invoke-TelegramApi {
    param([string]$Method, [hashtable]$Body, [int]$TimeoutSeconds = 30)
    if (-not [string]$Config.BotToken) { throw 'Telegram BotToken is not configured.' }
    $uri = 'https://api.telegram.org/bot{0}/{1}' -f ([string]$Config.BotToken), $Method
    $json = $Body | ConvertTo-Json -Depth 10 -Compress
    $response = Invoke-RestMethod -Method Post -Uri $uri -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec $TimeoutSeconds
    if (-not $response.ok) { throw ('Telegram API error in ' + $Method) }
    return $response.result
}

function Send-TelegramText {
    param([string]$ChatId, [string]$Text)
    if ($Text.Length -gt 4000) { $Text = $Text.Substring(0, 4000) }
    $null = Invoke-TelegramApi 'sendMessage' @{ chat_id=[string]$ChatId; text=$Text; disable_web_page_preview=$true } 30
}

function Get-MachineComputerName {
    param([string]$MachineName)
    switch ($MachineName.ToUpperInvariant()) {
        'ТИТАН' { return 'DESKTOP-H0S7871' }
        'ДРАКОН' { return 'DESKTOP-RV5VSN8' }
        'ХИМЕРА' { return 'DESKTOP-H79J8CU' }
        'ОРЁЛ' { return 'DESKTOP-V0OIELV' }
        'ОРЕЛ' { return 'DESKTOP-V0OIELV' }
        'ПЕГАС' { return 'DESKTOP-LJR4B9J' }
        default { return '' }
    }
}

function Request-MachineScreenshots {
    param([object[]]$Machines)
    $requests = New-Object System.Collections.Generic.List[object]
    foreach ($machine in $Machines) {
        $computer = Get-MachineComputerName ([string]$machine.Name)
        if (-not $computer) { continue }
        $machineRoot = Join-Path ([string]$Config.InputRoot) $computer
        if (-not (Test-Path -LiteralPath $machineRoot -PathType Container)) { continue }
        $imagePath = Join-Path $machineRoot 'screen-current.png'
        $beforeUtc = [datetime]::MinValue
        if (Test-Path -LiteralPath $imagePath -PathType Leaf) {
            try { $beforeUtc = (Get-Item -LiteralPath $imagePath).LastWriteTimeUtc } catch {}
        }
        $commandId = 'CAPTURE-SCREEN-' + [guid]::NewGuid().ToString('N')
        $command = [ordered]@{
            Id = $commandId
            Command = 'CAPTURE_SCREEN'
            RequestedIso = [DateTimeOffset]::Now.ToString('o')
            RequestedBy = $Computer
        }
        $commandPath = Join-Path $machineRoot 'client-command.json'
        try {
            Save-JsonAtomic $command $commandPath
            $requests.Add([pscustomobject]@{
                Machine = $machine
                Computer = $computer
                ImagePath = $imagePath
                ResultPath = Join-Path $machineRoot 'client-command-result.json'
                CommandId = $commandId
                BeforeUtc = $beforeUtc
                WaitForAck = ([string]$machine.StateCode -ne 'OFFLINE')
            })
        }
        catch { Write-BotLog ('Screenshot request failed for ' + $computer + ': ' + $_.Exception.Message) }
    }
    return @($requests.ToArray())
}

function Wait-MachineScreenshots {
    param([object[]]$Requests)
    $deadline = [DateTimeOffset]::Now.AddSeconds([math]::Max(5, [int]$Config.ScreenshotWaitSeconds))
    while ([DateTimeOffset]::Now -lt $deadline) {
        $pending = 0
        foreach ($request in $Requests) {
            if (-not [bool]$request.WaitForAck) { continue }
            $ready = $false
            if (Test-Path -LiteralPath ([string]$request.ImagePath) -PathType Leaf) {
                try {
                    $ready = (Get-Item -LiteralPath ([string]$request.ImagePath)).LastWriteTimeUtc -gt [datetime]$request.BeforeUtc
                }
                catch {}
            }
            if (-not $ready -and (Test-Path -LiteralPath ([string]$request.ResultPath) -PathType Leaf)) {
                try {
                    $commandResult = Get-Content -LiteralPath ([string]$request.ResultPath) -Raw -Encoding UTF8 | ConvertFrom-Json
                    $ready = [string](Get-Value $commandResult 'CommandId' '') -eq [string]$request.CommandId
                }
                catch {}
            }
            if (-not $ready) { $pending++ }
        }
        if ($pending -eq 0) {
            Start-Sleep -Seconds 4
            break
        }
        Start-Sleep -Seconds 1
    }
}

function Send-TelegramPhoto {
    param([string]$ChatId, [string]$Path, [string]$Caption)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw ('Screenshot is missing: ' + $Path) }
    Add-Type -AssemblyName System.Net.Http
    $client = $null
    $form = $null
    $stream = $null
    $fileContent = $null
    $response = $null
    try {
        $client = [Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(60)
        $form = [Net.Http.MultipartFormDataContent]::new()
        $form.Add([Net.Http.StringContent]::new([string]$ChatId), 'chat_id')
        $form.Add([Net.Http.StringContent]::new($Caption, [Text.Encoding]::UTF8), 'caption')
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $fileContent = [Net.Http.StreamContent]::new($stream)
        $fileContent.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::new('image/png')
        $form.Add($fileContent, 'photo', [IO.Path]::GetFileName($Path))
        $uri = 'https://api.telegram.org/bot{0}/sendPhoto' -f ([string]$Config.BotToken)
        $response = $client.PostAsync($uri, $form).GetAwaiter().GetResult()
        $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) { throw ('Telegram sendPhoto failed: HTTP ' + [int]$response.StatusCode + ' ' + $body) }
        $payload = $body | ConvertFrom-Json
        if (-not [bool](Get-Value $payload 'ok' $false)) { throw 'Telegram sendPhoto returned ok=false.' }
    }
    finally {
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $fileContent) { $fileContent.Dispose() }
        if ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $form) { $form.Dispose() }
        if ($null -ne $client) { $client.Dispose() }
    }
}

function Send-StatusWithScreenshots {
    param([string]$ChatId)
    $machines = @(Get-MachineSnapshots)
    Send-TelegramText $ChatId (Format-Status $machines)
    Send-TelegramText $ChatId '📸 Запрашиваю свежие скриншоты станков…'
    $requests = @(Request-MachineScreenshots $machines)
    if ($requests.Count -gt 0) { Wait-MachineScreenshots $requests }

    $sent = 0
    foreach ($machine in $machines) {
        $computer = Get-MachineComputerName ([string]$machine.Name)
        $imagePath = if ($computer) { Join-Path (Join-Path ([string]$Config.InputRoot) $computer) 'screen-current.png' } else { '' }
        if ($imagePath -and (Test-Path -LiteralPath $imagePath -PathType Leaf)) {
            try {
                $fileTime = [DateTimeOffset](Get-Item -LiteralPath $imagePath).LastWriteTime
                $ageSeconds = [math]::Max(0, ([DateTimeOffset]::Now - $fileTime).TotalSeconds)
                $freshness = if ($ageSeconds -le 120) { 'свежий снимок' } else { 'последний снимок' }
                $caption = ('📷 {0} · {1}' + "`n" + '{2}: {3}') -f $machine.Name, $machine.StateLabel, $freshness, (Get-AgeText $ageSeconds)
                Send-TelegramPhoto $ChatId $imagePath $caption
                $sent++
            }
            catch { Write-BotLog ('Screenshot send failed for ' + [string]$machine.Name + ': ' + $_.Exception.Message) }
        }
        else {
            try { Send-TelegramText $ChatId ('📷 {0}: скриншот пока недоступен.' -f $machine.Name) }
            catch { Write-BotLog ('Screenshot absence notice failed: ' + $_.Exception.Message) }
        }
    }
    if ($sent -eq 0) { Send-TelegramText $ChatId 'Свежие скриншоты получить не удалось. Сводка выше актуальна.' }
}

function Send-ToConfiguredChats {
    param([string]$Text)
    foreach ($chatId in @($Config.ChatIds)) {
        if (-not [string]$chatId) { continue }
        try { Send-TelegramText ([string]$chatId) $Text }
        catch { Write-BotLog ('Send failed: ' + $_.Exception.Message) }
    }
}

function Set-TelegramCommands {
    $commands = @(
        @{ command='status'; description='Полная сводка по станкам' },
        @{ command='details'; description='Подробная диагностика станков' },
        @{ command='work'; description='Работает или стоит' },
        @{ command='loaded'; description='Загруженные изделия и УП' },
        @{ command='help'; description='Список команд' }
    )
    try { $null = Invoke-TelegramApi 'setMyCommands' @{ commands=$commands } 30 }
    catch { Write-BotLog ('Telegram command setup failed: ' + $_.Exception.Message) }
}

function Test-AuthorizedChat {
    param([string]$ChatId)
    return @($Config.ChatIds | Where-Object { [string]$_ -eq [string]$ChatId }).Count -gt 0
}

function Process-Update {
    param([object]$Update)
    $message = Get-Value $Update 'message' $null
    if ($null -eq $message) { return }
    $chat = Get-Value $message 'chat' $null
    $chatId = [string](Get-Value $chat 'id' '')
    if (-not (Test-AuthorizedChat $chatId)) {
        Write-BotLog ('Ignored unauthorized chat: ' + $chatId)
        return
    }
    $text = ([string](Get-Value $message 'text' '')).Trim()
    $command = (($text -split '\s+')[0] -replace '@[^\s]+$','').ToLowerInvariant()
    switch ($command) {
        '/start' { Send-TelegramText $chatId ("✅ Бот мониторинга INECTRA работает.`n`n" + (Format-Status (Get-MachineSnapshots))); break }
        '/status' { Send-StatusWithScreenshots $chatId; break }
        '/details' { Send-TelegramText $chatId (Format-Details (Get-MachineSnapshots)); break }
        '/work' { Send-TelegramText $chatId (Format-Work (Get-MachineSnapshots)); break }
        '/loaded' { Send-TelegramText $chatId (Format-Loaded (Get-MachineSnapshots)); break }
        '/help' { Send-TelegramText $chatId "Команды:`n/status — сводка и свежие скриншоты станков`n/details — полная диагностика`n/work — работает или стоит`n/loaded — загруженные изделия и УП`n/help — помощь"; break }
        default {
            if ($text) { Send-TelegramText $chatId 'Не понял команду. Нажми /status или /help.' }
        }
    }
}

function Get-OldFingerprints {
    $result = @{}
    foreach ($row in @($script:State.Machines)) {
        $key = [string](Get-Value $row 'Name' '')
        if ($key) { $result[$key] = [string](Get-Value $row 'Fingerprint' '') }
    }
    return $result
}

function Invoke-StatusScan {
    param([bool]$SendStartup = $false)
    $machines = Get-MachineSnapshots
    $old = Get-OldFingerprints
    $newRows = New-Object System.Collections.Generic.List[object]
    $changes = New-Object System.Collections.Generic.List[string]
    foreach ($machine in $machines) {
        $fingerprint = '{0}|{1}|{2}' -f $machine.StateCode, $machine.Product, $machine.Program
        if ([bool]$script:State.Initialized -and $old.ContainsKey($machine.Name) -and $old[$machine.Name] -ne $fingerprint) {
            $shortProgram = Get-CompactProgram ([string]$machine.Program)
            $changes.Add(("🔄 {0} · {1}`n{2} · {3}" -f $machine.Name, (Get-CompactStateText $machine), $machine.Product, $shortProgram))
        }
        $newRows.Add([pscustomobject]@{
            Name = $machine.Name
            Fingerprint = $fingerprint
            HeartbeatToken = $machine.HeartbeatToken
            HeartbeatSeenIso = $machine.HeartbeatSeenIso
        })
    }
    # Windows PowerShell 5 can throw "Argument types do not match" when a
    # generic List[object] is wrapped directly with @(). Convert explicitly.
    $script:State.Machines = @($newRows.ToArray())
    $wasInitialized = [bool]$script:State.Initialized
    $script:State.Initialized = $true

    if ($SendStartup -or -not $wasInitialized) {
        Send-ToConfiguredChats ("✅ Бот INECTRA запущен на компьютере {0}.`n`n{1}" -f $Computer, (Format-Status $machines))
    }
    elseif ([bool]$Config.SendChangeNotifications) {
        foreach ($change in $changes) { Send-ToConfiguredChats $change }
    }

    $timeText = Get-Date -Format 'HH:mm'
    $summaryKey = Get-Date -Format 'yyyy-MM-dd HH:mm'
    if (@($Config.SummaryTimes | Where-Object { [string]$_ -eq $timeText }).Count -gt 0 -and [string]$script:State.LastSummaryKey -ne $summaryKey) {
        Send-ToConfiguredChats (Format-Status $machines)
        $script:State.LastSummaryKey = $summaryKey
    }
    Save-JsonAtomic $script:State $StatePath
    return $machines
}

if ($Mode -eq 'Render') {
    Write-Output (Format-Status (Get-MachineSnapshots))
    exit 0
}

if (-not [string]$Config.BotToken -or @($Config.ChatIds).Count -eq 0) {
    throw 'Telegram bot is not configured. Run Install-TelegramBot.ps1 first.'
}

if ($Mode -eq 'Once') {
    foreach ($chatId in @($Config.ChatIds)) {
        if ([string]$chatId) { Send-StatusWithScreenshots ([string]$chatId) }
    }
    exit 0
}

$mutex = New-Object Threading.Mutex($false, 'Local\InectraProductionTelegramBot')
if (-not $mutex.WaitOne(0, $false)) { exit 0 }
$PID | Set-Content -LiteralPath $PidPath -Encoding ASCII

try {
    Write-BotLog ('Bot started, version ' + $BotVersion)
    Set-TelegramCommands
    $null = Invoke-StatusScan $true
    $lastScan = [DateTimeOffset]::Now
    while ($true) {
        try {
            $timeout = [int]$Config.LongPollSeconds
            $updates = @(Invoke-TelegramApi 'getUpdates' @{
                offset = [int64]$script:State.UpdateOffset
                timeout = $timeout
                allowed_updates = @('message')
            } ($timeout + 15))
            foreach ($update in $updates) {
                $updateId = [int64](Get-Value $update 'update_id' 0)
                if ($updateId -ge [int64]$script:State.UpdateOffset) { $script:State.UpdateOffset = $updateId + 1 }
                Process-Update $update
            }
            if ($updates.Count -gt 0) { Save-JsonAtomic $script:State $StatePath }
        }
        catch {
            Write-BotLog ('Polling failed: ' + $_.Exception.Message)
            Start-Sleep -Seconds 5
        }

        if (([DateTimeOffset]::Now - $lastScan).TotalSeconds -ge [int]$Config.ScanSeconds) {
            try { $null = Invoke-StatusScan $false }
            catch { Write-BotLog ('Status scan failed: ' + $_.Exception.Message) }
            $lastScan = [DateTimeOffset]::Now
        }
    }
}
catch {
    Write-BotLog ('Fatal bot error: ' + $_.Exception.ToString())
    throw
}
finally {
    try { Save-JsonAtomic $script:State $StatePath } catch {}
    try { Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue } catch {}
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
}
