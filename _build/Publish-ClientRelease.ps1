param(
    [string]$ClientRoot = '',
    [string]$ReleaseVersion = '2.1.2'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if (-not $ClientRoot) { $ClientRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'CLIENT' }
$releaseFiles = @(
    'InectraClient.ps1',
    'Capture-InectraWindow.ps1',
    'Check-Client.ps1',
    'ClientSupervisor.ps1'
)

$rows = New-Object System.Collections.Generic.List[object]
foreach ($name in $releaseFiles) {
    $path = Join-Path $ClientRoot $name
    if (-not (Test-Path -LiteralPath $path)) { throw ('Missing release file: ' + $path) }
    $rows.Add([ordered]@{
        Name = $name
        Sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToUpperInvariant()
        Length = (Get-Item -LiteralPath $path).Length
    })
}

$manifest = [ordered]@{
    SchemaVersion = 1
    ReleaseVersion = $ReleaseVersion
    PublishedIso = [DateTimeOffset]::Now.ToString('o')
    Files = @($rows.ToArray())
}
$manifestPath = Join-Path $ClientRoot 'client-release.json'
$manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
Write-Output $manifestPath
