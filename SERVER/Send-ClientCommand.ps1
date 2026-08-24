param(
    [ValidateSet('CAPTURE_SCREEN', 'RESTART_CLIENT', 'DIAGNOSTIC', 'UPDATE_NOW', 'REPAIR_UPDATE_CHANNEL')]
    [string]$Command = 'UPDATE_NOW',
    [string]$Machine = 'ALL',
    [string]$CentralRoot = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if (-not $CentralRoot) {
    $share = ([string][char]0x0423) + ([string][char]0x041F)
    $CentralRoot = '\\192.168.31.185\' + $share + '\_INECTRA_MONITOR'
}

$machineMap = [ordered]@{
    'ТИТАН' = 'DESKTOP-H0S7871'
    'ДРАКОН' = 'DESKTOP-RV5VSN8'
    'ХИМЕРА' = 'DESKTOP-H79J8CU'
    'ОРЁЛ' = 'DESKTOP-V0OIELV'
    'ОРЕЛ' = 'DESKTOP-V0OIELV'
    'ПЕГАС' = 'DESKTOP-LJR4B9J'
}

$targets = New-Object System.Collections.Generic.List[string]
$requested = $Machine.Trim().ToUpperInvariant()
if ($requested -eq 'ALL' -or $requested -eq 'ВСЕ') {
    foreach ($computer in @($machineMap.Values | Select-Object -Unique)) { $targets.Add([string]$computer) }
}
elseif ($machineMap.Contains($requested)) {
    $targets.Add([string]$machineMap[$requested])
}
elseif ($machineMap.Values -contains $Machine.Trim().ToUpperInvariant()) {
    $targets.Add($Machine.Trim().ToUpperInvariant())
}
else {
    throw ('Unknown machine: ' + $Machine)
}

$rows = New-Object System.Collections.Generic.List[object]
foreach ($computer in $targets) {
    $machineDir = Join-Path $CentralRoot $computer
    if (-not (Test-Path -LiteralPath $machineDir)) { throw ('Machine folder is missing: ' + $machineDir) }
    $commandToken = $Command -replace '[^A-Za-z0-9-]', '-'
    $commandId = '{0}-{1}' -f $commandToken, [guid]::NewGuid().ToString('N')
    $value = [ordered]@{
        Id = $commandId
        Command = $Command
        RequestedIso = [DateTimeOffset]::Now.ToString('o')
        RequestedBy = $env:COMPUTERNAME
    }
    $path = Join-Path $machineDir 'client-command.json'
    $temporary = $path + ('.{0}.tmp' -f $PID)
    $value | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temporary -Encoding UTF8
    Copy-Item -LiteralPath $temporary -Destination $path -Force
    Remove-Item -LiteralPath $temporary -Force
    $rows.Add([pscustomobject]@{ Computer=$computer; Command=$Command; Id=$commandId; Path=$path })
}

$rows.ToArray() | Format-Table -AutoSize -Wrap
