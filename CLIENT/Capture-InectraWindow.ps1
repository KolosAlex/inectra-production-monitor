param(
    [string]$StateLabel = 'PAUSED',
    [ValidateRange(0, 300)]
    [int]$DelaySeconds = 0,
    [switch]$NoFocusChange
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$dataRoot = Join-Path $env:LOCALAPPDATA 'InectraProductionClient'
$configPath = Join-Path $dataRoot 'client-config.json'
$localScreenRoot = Join-Path $dataRoot 'screenshots'
$centralRoot = '\\192.168.31.185\' + ([string][char]0x0423) + ([string][char]0x041F) + '\_INECTRA_MONITOR'

if (Test-Path -LiteralPath $configPath) {
    try {
        $storedConfig = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$storedConfig.CentralRoot) { $centralRoot = [string]$storedConfig.CentralRoot }
    }
    catch {}
}

if ($DelaySeconds -gt 0) { Start-Sleep -Seconds $DelaySeconds }

$process = Get-Process -Name 'InectraCNC' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $process) { throw 'INECTRA process InectraCNC is not running.' }

[IntPtr]$windowHandle = $process.MainWindowHandle
if ($windowHandle -eq [IntPtr]::Zero) { throw 'INECTRA main window was not found.' }

Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace InectraMonitor {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public static class NativeWindow {
        [DllImport("user32.dll")]
        public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

        [DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        public static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool ShowWindowAsync(IntPtr hWnd, int command);

        [DllImport("user32.dll")]
        public static extern bool SetProcessDPIAware();
    }
}
'@

[void][InectraMonitor.NativeWindow]::SetProcessDPIAware()
if ([InectraMonitor.NativeWindow]::IsIconic($windowHandle)) {
    if ($NoFocusChange) { throw 'INECTRA is minimized; background capture skipped.' }
    [void][InectraMonitor.NativeWindow]::ShowWindowAsync($windowHandle, 9)
}
if ($NoFocusChange) {
    if ([InectraMonitor.NativeWindow]::GetForegroundWindow() -ne $windowHandle) {
        throw 'INECTRA is not the foreground window; background capture skipped.'
    }
}
else {
    [void][InectraMonitor.NativeWindow]::SetForegroundWindow($windowHandle)
}
Start-Sleep -Milliseconds 750

$rect = New-Object InectraMonitor.RECT
if (-not [InectraMonitor.NativeWindow]::GetWindowRect($windowHandle, [ref]$rect)) {
    throw 'Cannot read the INECTRA window bounds.'
}

$width = $rect.Right - $rect.Left
$height = $rect.Bottom - $rect.Top
if ($width -lt 300 -or $height -lt 200) { throw ('Unexpected INECTRA window size: {0}x{1}' -f $width, $height) }

New-Item -ItemType Directory -Path $localScreenRoot -Force | Out-Null
Get-ChildItem -LiteralPath $localScreenRoot -File -Filter 'inectra-current.*.tmp.*' -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue
$timestamp = [DateTimeOffset]::Now
$safeLabel = ($StateLabel -replace '[^A-Za-z0-9_-]', '_').Trim('_')
if (-not $safeLabel) { $safeLabel = 'STATE' }
$localImagePath = Join-Path $localScreenRoot 'inectra-current.png'
$localMetadataPath = Join-Path $localScreenRoot 'inectra-current.json'
$temporaryImagePath = Join-Path $localScreenRoot ('inectra-current.{0}.tmp.png' -f $PID)
$temporaryMetadataPath = Join-Path $localScreenRoot ('inectra-current.{0}.tmp.json' -f $PID)

$bitmap = New-Object System.Drawing.Bitmap($width, $height, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
$graphics = [Drawing.Graphics]::FromImage($bitmap)
try {
    $graphics.CopyFromScreen($rect.Left, $rect.Top, 0, 0, $bitmap.Size, [Drawing.CopyPixelOperation]::SourceCopy)
    $bitmap.Save($temporaryImagePath, [Drawing.Imaging.ImageFormat]::Png)
}
finally {
    $graphics.Dispose()
    $bitmap.Dispose()
}
Copy-Item -LiteralPath $temporaryImagePath -Destination $localImagePath -Force
Remove-Item -LiteralPath $temporaryImagePath -Force

$metadata = [ordered]@{
    TimestampIso = $timestamp.ToString('o')
    Computer = $env:COMPUTERNAME
    WindowsUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    ProcessId = $process.Id
    WindowTitle = [string]$process.MainWindowTitle
    StateLabel = $safeLabel.ToUpperInvariant()
    Width = $width
    Height = $height
    LocalImage = $localImagePath
}
$metadata | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temporaryMetadataPath -Encoding UTF8
Copy-Item -LiteralPath $temporaryMetadataPath -Destination $localMetadataPath -Force
Remove-Item -LiteralPath $temporaryMetadataPath -Force

Write-Host ('Captured: ' + $localImagePath) -ForegroundColor Green

try {
    $remoteScreenRoot = Join-Path $centralRoot $env:COMPUTERNAME
    New-Item -ItemType Directory -Path $remoteScreenRoot -Force | Out-Null
    $remoteImagePath = Join-Path $remoteScreenRoot 'screen-current.png'
    $remoteMetadataPath = Join-Path $remoteScreenRoot 'screen-current.json'
    Copy-Item -LiteralPath $localImagePath -Destination $remoteImagePath -Force
    Copy-Item -LiteralPath $localMetadataPath -Destination $remoteMetadataPath -Force
    Write-Host ('Uploaded: ' + $remoteImagePath) -ForegroundColor Green
}
catch {
    Write-Warning ('Central upload failed; the local PNG is preserved. ' + $_.Exception.Message)
}
